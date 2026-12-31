function Get-SpunNamespaceInjection {
    param($Context, [string]$Namespace, [string]$ExpectedRevision)
    $object = Invoke-SpunKubectl $Context @('get', 'namespace', $Namespace)
    $label = [string](Get-SpunValue (Get-SpunValue $object.metadata 'labels') 'istio.io/rev')
    if (-not $label) {
        throw "SPUN-ISTIO: Namespace $Namespace lacks a revision/tag label."
    }
    $resolved = $label
    if ($label -ne $ExpectedRevision) {
        $webhook = Invoke-SpunKubectl $Context @('get', 'mutatingwebhookconfiguration', ('istio-revision-tag-'+$label))
        $resolved = [string](Get-SpunValue (Get-SpunValue $webhook.metadata 'labels') 'istio.io/rev')
    }
    if ($resolved -ne $ExpectedRevision) {
        throw "SPUN-ISTIO: Namespace $Namespace does not inject the installed revision."
    }
    [pscustomobject]@{
        Namespace = $Namespace
        Label = $label
        Revision = $resolved
    }
}

function Assert-SpunCanaryScope {
    param($Context, $States)
    $allowed = @()
    foreach ($state in $States) {
        foreach ($pod in $state.PodNames) { $allowed += "$($state.Namespace)/$pod" }
    }
    $all = (Invoke-SpunKubectl $Context @('get', 'pods', '--all-namespaces')).items
    foreach ($pod in @($all)) {
        if ($pod.metadata.namespace -match '^aks-istio-' -or $pod.status.phase -in @('Succeeded', 'Failed')) { continue }
        $containers = @($pod.spec.containers)+@(Get-SpunValue $pod.spec 'initContainers' @())
        if (@($containers | Where-Object { $_.name -eq 'istio-proxy' }).Count -and
            "$($pod.metadata.namespace)/$($pod.metadata.name)" -notin $allowed) {
            throw 'SPUN-SCOPE: A meshed workload is outside the deployment allow-list. The old revision cannot be removed safely.'
        }
    }
}

function Invoke-SpunPreflight {
    param($Context, $Plan)
    $cluster = Get-SpunCluster $Context
    $channels = Get-SpunValue $cluster 'autoUpgradeProfile'
    if ([string](Get-SpunValue $channels 'upgradeChannel' 'none') -notin @('none', '') -or
        [string](Get-SpunValue $channels 'nodeOSUpgradeChannel' 'None') -notin @('None', '')) {
        throw 'SPUN-CONFIG: Competing automatic upgrade channels must be disabled through the approved infrastructure cutover.'
    }

    # Check every pool, but only check eviction budgets where nodes could move.
    $pools = @(Get-SpunPools $Context)
    $poolsNeedingEviction = @()
    foreach ($pool in $Plan.Pools) {
        Wait-SpunCondition $Context { Test-SpunNodes $Context $pool.Name } "Ready nodes in $($pool.Name)"
        if ($Plan.UpgradeScope -eq 'Istio') { continue }
        $settings = Get-SpunValue @($pools | Where-Object name -eq $pool.Name)[0] 'upgradeSettings'
        if ([string](Get-SpunValue $settings 'maxSurge' '1') -match '^0%?$' -and
            [string](Get-SpunValue $settings 'maxUnavailable' '0') -match '^0%?$') {
            throw "SPUN-SURGE: $($pool.Name) permits neither surge nor unavailable nodes."
        }
        if ($pool.KubernetesUpdateRequired -or ($Plan.ManageNodeImages -and
            -not (Test-SpunNodes $Context $pool.Name $pool.TargetNodeImage))) { $poolsNeedingEviction += $pool.Name }
    }

    Wait-SpunCondition $Context { Test-SpunDisruptionBudgets $Context $poolsNeedingEviction } 'PDBs permitting node eviction'
    if ($Context.SkipUrl) {
        Add-SpunActivity $Context.Activities validator appurlcheck '' Skipped 'Application URL validation explicitly disabled for manual Test. Both URL checks skipped.' 'Preflight.ps1'
    }
}

# Only the Istio step checks the mesh, gateway and application workloads.
function Get-SpunMeshBaseline {
    param($Context, $Plan)
    $istio = Get-SpunIstioState $Context
    if ([bool]$Plan.InstalledIstio -ne [bool]$istio.Enabled -or
        ($istio.Enabled -and $istio.Revisions[0] -ne $Plan.InstalledIstio)) {
        throw 'SPUN-ISTIO-DRIFT: Managed Istio changed since planning. Recheck compatibility before making changes.'
    }
    $namespaces = @()
    $states = @()
    if ($istio.Enabled) {
        if ($Context.Workloads.Count -eq 0) {
            throw 'SPUN-CONFIG: Managed Istio requires an explicit deployment allow-list.'
        }
        Wait-SpunCondition $Context {
            $meshState = Get-SpunIstioState $Context
            return ($meshState.Ready -and $meshState.Consistent)
        } 'Istio control-plane and gateway readiness'
        $istio = Get-SpunIstioState $Context
        if (-not $istio.Enabled -or $istio.Revisions[0] -ne $Plan.InstalledIstio) {
            throw 'SPUN-ISTIO-DRIFT: The installed revision changed during readiness checks.'
        }
        $Context.IstioTarget = $istio
        $changingRevision = $istio.Revisions[0] -ne $Plan.IstioTarget
        foreach ($workload in $Context.Workloads) {
            if ($workload.namespace -notin @($namespaces | ForEach-Object { $_.Namespace })) {
                $namespaces += Get-SpunNamespaceInjection $Context $workload.namespace $istio.Revisions[0]
            }
            Wait-SpunCondition $Context {
                (Get-SpunDeploymentState $Context $workload).Ready
            } "healthy deployment $($workload.namespace)/$($workload.deployment)"
            $state = Get-SpunDeploymentState $Context $workload
            if ($changingRevision -and $state.InjectionOverride) {
                throw 'SPUN-SCOPE: Pod-template revision overrides must be reconciled before namespace-based canary migration.'
            }
            if (-not $changingRevision -and $Plan.SyncSidecars) {
                Assert-SpunSidecarTarget $state $istio.SidecarImage
            }
            $states += $state
        }
        if ($changingRevision) { Assert-SpunCanaryScope $Context $states }
        $istio.Workloads = $states
    }
    [pscustomobject]@{ Istio = $istio; Namespaces = $namespaces; Deployments = $states }
}
