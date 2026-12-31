function Test-SpunPodReady {
    param($Pod)
    if ($null -ne (Get-SpunValue $Pod.metadata 'deletionTimestamp')) { return $false }
    return @($Pod.status.conditions | Where-Object {
        $_.type -eq 'Ready' -and $_.status -eq 'True'
    }).Count -eq 1
}

function Get-SpunContainerIdentity {
    param($Pod, [string]$Name)
    $statuses = @(Get-SpunValue $Pod.status 'containerStatuses' @()) + @(Get-SpunValue $Pod.status 'initContainerStatuses' @())
    $status = @($statuses | Where-Object { $_.name -eq $Name })
    if ($status.Count -ne 1 -or [string]::IsNullOrWhiteSpace([string](Get-SpunValue $status[0] 'imageID'))) {
        return $null
    }
    $identity = [string]$status[0].imageID -replace '^[a-zA-Z0-9+.-]+://', ''
    if ($identity -match '(sha256:[a-fA-F0-9]{64})$') { return $Matches[1].ToLowerInvariant() }
    return $identity
}

function Get-SpunImageBuild {
    param([string]$Image)
    # A tag identifies corresponding pilot/proxy builds across distinct repositories.
    # A digest alone cannot establish cross-repository build equivalence.
    $withoutDigest = ($Image -split '@')[0]
    $lastPart = ($withoutDigest -split '/')[-1]
    if ($lastPart -notmatch '^.+:([^:]+)$' -or $Matches[1] -eq 'latest') {
        throw 'SPUN-ISTIO: Cannot verify a stable corresponding build from the managed component image tag.'
    }
    return $Matches[1]
}

function Get-SpunIstioState {
    param($Context, [string]$Revision)
    $cluster = Get-SpunCluster $Context
    $mesh = Get-SpunValue $cluster 'serviceMeshProfile'
    $istio = Get-SpunValue $mesh 'istio'
    $mode = [string](Get-SpunValue $mesh 'mode')
    $revisions = @(Get-SpunValue $istio 'revisions' @())
    if ($Revision) { $revisions = @($Revision) }
    if ($mode -ne 'Istio' -and $revisions.Count -eq 0) {
        return [pscustomobject]@{
            Enabled = $false
            Revisions = @()
            Ready = $true
            Consistent = $true
            IstiodImages = @()
            GatewayImages = @()
            SidecarImage = $null
            IstiodImageIds = @()
            GatewayImageIds = @()
            SidecarImageId = $null
            Workloads = @()
        }
    }
    if ($revisions.Count -ne 1) {
        throw 'SPUN-ISTIO: Resolve the existing Istio transition. Patch Updater requires exactly one installed revision.'
    }
    $selector = @()
    if ($Revision) { $selector = @('-l', "istio.io/rev=$Revision") }
    $controlPods = (Invoke-SpunKubectl $Context (@('get', 'pods', '-n', 'aks-istio-system')+$selector)).items
    $gatewayPods = (Invoke-SpunKubectl $Context (@('get', 'pods', '-n', 'aks-istio-ingress')+$selector)).items
    $pilots = @()
    $proxies = @()
    $pilotIds = @()
    $proxyIds = @()
    $ready = $true
    foreach ($pod in @($controlPods)) {
        foreach ($container in @($pod.spec.containers)) {
            if ($container.name -eq 'discovery') {
                $pilots += $container.image
                $identity = Get-SpunContainerIdentity $pod 'discovery'
                if ($identity) { $pilotIds += $identity } else { $ready = $false }
                if (-not (Test-SpunPodReady $pod)) { $ready = $false }
            }
        }
    }
    # Verify all configured managed ingress gateways, including the internal gateway.
    foreach ($pod in @($gatewayPods)) {
        foreach ($container in @($pod.spec.containers)) {
            if ($container.name -eq 'istio-proxy') {
                $proxies += $container.image
                $identity = Get-SpunContainerIdentity $pod 'istio-proxy'
                if ($identity) { $proxyIds += $identity } else { $ready = $false }
                if (-not (Test-SpunPodReady $pod)) { $ready = $false }
            }
        }
    }
    $pilots = @($pilots | Sort-Object -Unique)
    $proxies = @($proxies | Sort-Object -Unique)
    $pilotIds = @($pilotIds | Sort-Object -Unique)
    $proxyIds = @($proxyIds | Sort-Object -Unique)
    $consistent = $pilots.Count -eq 1 -and $proxies.Count -eq 1 -and $pilotIds.Count -eq 1 -and $proxyIds.Count -eq 1
    if ($consistent) {
        $consistent = (Get-SpunImageBuild $pilots[0]) -eq (Get-SpunImageBuild $proxies[0])
    }
    if ($pilots.Count -eq 0 -or $proxies.Count -eq 0) { $ready = $false }
    $proxyImage = $null
    if ($proxies.Count -eq 1) { $proxyImage = $proxies[0] }
    $proxyId = $null
    if ($proxyIds.Count -eq 1) { $proxyId = $proxyIds[0] }
    [pscustomobject]@{
        Enabled = $true
        Revisions = $revisions
        Ready = $ready
        Consistent = $consistent
        IstiodImages = $pilots
        GatewayImages = $proxies
        SidecarImage = $proxyImage
        IstiodImageIds = $pilotIds
        GatewayImageIds = $proxyIds
        SidecarImageId = $proxyId
        Workloads = @()
    }
}

function Assert-SpunIstioStable {
    param($Context)
    if ($null -eq $Context.IstioTarget -or -not $Context.IstioTarget.Enabled) { return }
    $observed = Get-SpunIstioState $Context
    $changed = -not $observed.Enabled -or
        ($observed.Revisions -join ',') -ne ($Context.IstioTarget.Revisions -join ',')
    foreach ($field in @('IstiodImages', 'GatewayImages', 'IstiodImageIds', 'GatewayImageIds')) {
        # Node drains can temporarily remove managed pods. Absence is not a new
        # image; readiness must recover before any application restart.
        if (@($observed.$field).Count -gt 0 -and
            ($observed.$field -join ',') -ne ($Context.IstioTarget.$field -join ',')) { $changed = $true }
    }
    if ($changed) {
        throw 'SPUN-ISTIO-DRIFT: Managed Istio patch images or revision changed during the run. Remaining work is untouched.'
    }
}

function Get-SpunDeploymentState {
    param($Context, $Workload)
    $namespace = [string]$Workload.namespace
    $deploymentName = [string]$Workload.deployment
    $deployment = Invoke-SpunKubectl $Context @('get', 'deployment', $deploymentName, '-n', $namespace)
    $template = Get-SpunValue $deployment.spec 'template'
    $templateMetadata = Get-SpunValue $template 'metadata'
    $override = [string](Get-SpunValue (Get-SpunValue $templateMetadata 'labels') 'istio.io/rev')
    $inject = [string](Get-SpunValue (Get-SpunValue $templateMetadata 'annotations') 'sidecar.istio.io/inject')
    if ($inject -eq 'false' -or ($override -and $override -ne $Context.IstioTarget.Revisions[0])) {
        throw "SPUN-DEPLOYMENT: $namespace/$deploymentName overrides the intended Istio injection; operator review is required."
    }
    $replicas = [int](Get-SpunValue $deployment.spec 'replicas' 1)
    if ($replicas -le 0) {
        throw "SPUN-DEPLOYMENT: $namespace/$deploymentName is scaled to zero."
    }
    $replicaSets = (Invoke-SpunKubectl $Context @('get', 'replicasets', '-n', $namespace)).items
    $ownedSets = @($replicaSets | Where-Object {
        @($_.metadata.ownerReferences | Where-Object {
            $_.uid -eq $deployment.metadata.uid -and $_.kind -eq 'Deployment'
        }).Count -gt 0
    } | ForEach-Object { $_.metadata.uid })
    $pods = @((Invoke-SpunKubectl $Context @('get', 'pods', '-n', $namespace)).items | Where-Object {
        $owners = @(Get-SpunValue $_.metadata 'ownerReferences' @())
        $null -eq (Get-SpunValue $_.metadata 'deletionTimestamp') -and
            @($owners | Where-Object {
            $_.kind -eq 'ReplicaSet' -and $_.uid -in $ownedSets
        }).Count -gt 0
    })
    $images = @()
    $imageIds = @()
    $ready = $pods.Count -eq $replicas -and
        [long](Get-SpunValue $deployment.status 'observedGeneration' -1) -ge [long]$deployment.metadata.generation -and
        [int](Get-SpunValue $deployment.status 'updatedReplicas' 0) -eq $replicas -and
        [int](Get-SpunValue $deployment.status 'availableReplicas' 0) -eq $replicas -and
        [int](Get-SpunValue $deployment.status 'readyReplicas' 0) -eq $replicas -and
        [int](Get-SpunValue $deployment.status 'replicas' 0) -eq $replicas
    foreach ($pod in $pods) {
        # Native sidecar injection may use a restartable init container.
        $containers = @($pod.spec.containers) + @(Get-SpunValue $pod.spec 'initContainers' @())
        $sidecars = @($containers | Where-Object { $_.name -eq 'istio-proxy' })
        if ($sidecars.Count -ne 1) {
            throw "SPUN-DEPLOYMENT: $namespace/$deploymentName has a pod without an Istio sidecar."
        }
        $images += $sidecars[0].image
        $identity = Get-SpunContainerIdentity $pod 'istio-proxy'
        if ($identity) { $imageIds += $identity } else { $ready = $false }
        if (-not (Test-SpunPodReady $pod)) { $ready = $false }
    }
    if ($pods.Count -eq 0) { $ready = $false }
    [pscustomobject]@{
        Namespace = $namespace
        Deployment = $deploymentName
        Ready = $ready
        Images = @($images | Sort-Object -Unique)
        ImageIds = @($imageIds | Sort-Object -Unique)
        PodCount = $pods.Count
        PodNames = @($pods | ForEach-Object { $_.metadata.name })
        InjectionOverride = $override
    }
}

function Test-SpunSidecarParity {
    param($State, $Target)
    return ($State.Ready -and $State.Images.Count -eq 1 -and $State.Images[0] -eq $Target.SidecarImage -and
        $State.ImageIds.Count -eq 1 -and $State.ImageIds[0] -eq $Target.SidecarImageId)
}

function Assert-SpunSidecarTarget {
    param($State, [string]$Target)
    $targetBuild = Get-SpunImageBuild $Target
    foreach ($image in $State.Images) {
        if ($image -eq $Target) { continue }
        # Replacing a different/newer build is not an implicit rollback.
        $build = Get-SpunImageBuild $image
        if ($build -eq $targetBuild) {
            throw 'SPUN-ISTIO: Sidecar has the same build tag but a different image identity; operator review is required.'
        }
        if ($build -notmatch '^(\d+\.\d+\.\d+)(?:[-._].*)?$') {
            throw 'SPUN-ISTIO: Cannot establish sidecar build ordering.'
        }
        $oldVersion = [version]$Matches[1]
        if ($targetBuild -notmatch '^(\d+\.\d+\.\d+)(?:[-._].*)?$') {
            throw 'SPUN-ISTIO: Cannot establish target patch build ordering.'
        }
        $newVersion = [version]$Matches[1]
        if ($oldVersion.Major -ne $newVersion.Major -or $oldVersion.Minor -ne $newVersion.Minor -or $newVersion -lt $oldVersion) {
            throw 'SPUN-ISTIO: Sidecar synchronization would change minor version or downgrade; ask the operator to review the revision plan.'
        }
    }
}
