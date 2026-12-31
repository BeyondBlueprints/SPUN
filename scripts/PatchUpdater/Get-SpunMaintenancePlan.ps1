function Get-SpunMaintenancePlan {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Configuration, [Parameter(Mandatory)]$BuildManifest,
        [Parameter(Mandatory)][string]$ExpectedBuildId, $Context, [switch]$Preview, $AssessmentStarted)
    $actions = New-Object 'Collections.Generic.List[object]'
    $scope = Get-SpunValue $BuildManifest 'upgradeScope' 'Full'
    $excluded = "Excluded by upgrade scope $scope."
    $plan = [ordered]@{
        Status = 'Blocked'
        BuildId = $ExpectedBuildId
        Mode = Get-SpunValue $BuildManifest 'mode'
        UpgradeScope = $scope
        ManageAKS = $scope -in @('Full','AKSVersion')
        ManageNodeImages = $scope -in @('Full','NodeOSImage') -and (Get-SpunValue $BuildManifest 'mode') -ne 'Upgrade'
        ManageIstio = $scope -in @('Full','Istio')
        SyncSidecars = $scope -in @('Full','Istio') -and (Get-SpunValue $BuildManifest 'mode') -ne 'Upgrade'
        InstalledIstio = $null
        KubernetesTarget = $null
        IstioTarget = $null
        Order = @()
        PoolObservations = @()
        Pools = @()
        Actions = $actions
        Reason = $null
    }
    try {
        if (-not $Context) {
            $Context = New-SpunContext $Configuration ((Get-SpunNow).AddMinutes(10))
        }
        Assert-SpunBuildManifest $BuildManifest $ExpectedBuildId
        if ($plan.ManageIstio -and (@(Get-SpunWorkloadKeys $Context.Workloads) -join ',') -ne (@($BuildManifest.workloads | Sort-Object) -join ',')) {
            throw 'SPUN-BUILD: Workload allow-list differs from the Test assessment.'
        }
        if (-not $AssessmentStarted) { $AssessmentStarted = Get-SpunNow }
        $cluster = Get-SpunCluster $Context
        # Sort by role first and then by pool name within each role.
        $systemFirst = @{
            Expression = {
                if ((Get-SpunValue $_ 'mode') -eq 'System') { 0 } else { 1 }
            }
        }
        $pools = @(Get-SpunPools $Context | Sort-Object $systemFirst, name)
        if ($pools.Count -eq 0) {
            throw 'SPUN-POOL: No node pools were discovered.'
        }
        foreach ($resource in @($cluster)+$pools) {
            if ($resource.provisioningState -ne 'Succeeded' -or
                (Get-SpunValue (Get-SpunValue $resource 'powerState') 'code' 'Running') -ne 'Running') {
                throw 'SPUN-STATE: An Azure operation is active, failed, or the cluster/pool is stopped.'
            }
        }

        # Kubernetes targets come from Test assessment or validated Test results.
        $current = [string](Get-SpunValue $cluster 'currentKubernetesVersion' $cluster.kubernetesVersion)
        $target = [string]$BuildManifest.targets.kubernetes
        if ($plan.ManageAKS) { $plan.Order += 'AKS' } else { $target = $current }
        $plan.KubernetesTarget = $target
        Assert-SpunKubernetesPath $current $target $BuildManifest.mode
        if ($BuildManifest.mode -eq 'Upgrade' -and $current -ne $target -and
            ([version]$current).Minor -eq ([version]$target).Minor) {
            throw 'SPUN-MODE: A standalone same-minor Kubernetes patch requires Patch mode.'
        }
        if ($current -ne $target) {
            $profile = Invoke-SpunAz $Context @('aks', 'get-upgrades', '--resource-group', $Context.ResourceGroup, '--name', $Context.ClusterName)
            if (-not (Test-SpunKubernetesOffered (Get-SpunValue $profile 'controlPlaneProfile') $target)) {
                throw 'SPUN-VERSION: The selected Kubernetes target is not offered by AKS.'
            }
        }
        $action = 'Skip'
        if ($current -ne $target) { $action = 'Upgrade' }
        [void]$actions.Add([pscustomobject]@{
            Component = 'AKS'
            Resource = 'ControlPlane'
            Timing = if (-not $plan.ManageAKS) { New-SpunTiming } elseif ($Preview) { New-SpunTiming $AssessmentStarted } else { $null }
            Action = $action
            Target = $target
            Current = $current
            DependsOn = 'Approved change window'
            Reason = if (-not $plan.ManageAKS) { $excluded } elseif ($action -eq 'Skip') { 'Control plane already at target.' } else { 'Exact assessed target' }
        })
        $imageActions = @()
        foreach ($pool in $pools) {
            $poolStarted = Get-SpunNow
            # Record this Azure response before validation, including a pool that blocks the plan.
            $mode = Get-SpunValue $pool 'mode'
            $count = Get-SpunValue $pool 'count'
            $plan.PoolObservations += [pscustomobject]@{
                Name = $pool.name
                Mode = $mode
                NodeCount = $count
                ProvisioningState = $pool.provisioningState
            }
            $summary = "Pool '$($pool.name)' (mode='$mode', count='$count', state='$($pool.provisioningState)')"
            Write-Host "SPUN: Assessing $summary"
            if ([string]::IsNullOrWhiteSpace($mode)) {
                throw "SPUN-POOL: $summary is missing its pool mode."
            }
            if ($mode -notin @('System', 'User')) {
                throw "SPUN-POOL: $summary has an unsupported pool mode."
            }
            # A missing Azure count is not evidence that the pool has zero nodes.
            if ($null -eq $count -or [string]::IsNullOrWhiteSpace($count)) {
                throw "SPUN-POOL: $summary is missing its Azure node count."
            }
            $nodeCount = 0
            if ($count -is [array] -or -not [int]::TryParse([string]$count, [ref]$nodeCount) -or $nodeCount -lt 0) {
                throw "SPUN-POOL: $summary has an invalid Azure node count."
            }
            if ($nodeCount -eq 0) {
                throw "SPUN-POOL: $summary has zero nodes in Azure."
            }
            $version = [string](Get-SpunValue $pool 'currentOrchestratorVersion' $pool.orchestratorVersion)
            # A component-only run preserves each pool's installed AKS Version.
            $poolTarget = $version
            if ($plan.ManageAKS) { $poolTarget = $target }
            # Validate direction now. Check the one-minor limit on each live pool step.
            Assert-SpunKubernetesPath $version $poolTarget $BuildManifest.mode -PoolPlan
            # The same Azure profile can supply both AKS and image information.
            $imageStarted = Get-SpunNow
            $profile = $null
            if ($plan.ManageNodeImages -or ($current -eq $target -and $version -ne $poolTarget)) {
                $profile = Get-SpunPoolProfile $Context $pool.name
            }
            if ($current -eq $target -and $version -ne $poolTarget) {
                [void](Get-SpunPoolStep $profile $pool.name $version $target $BuildManifest.mode)
            }
            if (-not (Get-SpunValue $pool 'nodeImageVersion')) {
                throw "SPUN-NODE: Missing current node image for $($pool.name)."
            }
            $latest = [string](Get-SpunValue $profile 'latestNodeImageVersion')
            if ($plan.ManageNodeImages -and $version -eq $poolTarget -and -not $latest) {
                throw 'SPUN-NODE: Latest node image could not be discovered.'
            }
            $plan.Pools += [pscustomobject]@{
                Name = $pool.name
                Mode = $pool.mode
                OsSku = $pool.osSKU
                PreviousKubernetes = $version
                TargetKubernetes = $poolTarget
                PreviousNodeImage = $pool.nodeImageVersion
                TargetNodeImage = $latest
                KubernetesUpdateRequired = ($version -ne $poolTarget)
            }
            $action = 'Skip'
            if ($version -ne $poolTarget) { $action = 'Upgrade' }
            [void]$actions.Add([pscustomobject]@{
                Component = 'AKS'
                Timing = if (-not $plan.ManageAKS) { New-SpunTiming } elseif ($Preview) { New-SpunTiming $poolStarted } else { $null }
                Resource = $pool.name
                Action = $action
                Target = $poolTarget
                Current = $version
                DependsOn = 'ControlPlane'
                Reason = if (-not $plan.ManageAKS) { $excluded } elseif ($action -eq 'Skip') { 'Pool already at target.' } else { 'Check live offers after control plane validation and after each pool step.' }
            })
            $action = 'Skip'
            $reason = 'Upgrade mode: incidental node image changes are audit-only'
            if ($scope -notin @('Full','NodeOSImage')) { $reason = $excluded }
            if ($plan.ManageNodeImages) {
                $reason = 'Latest local node image'
                if (-not $latest) {
                    $action = 'Assess'
                    $reason = 'Check the local offer after the AKS Version change.'
                } elseif ($pool.nodeImageVersion -ne $latest) { $action = 'Upgrade' }
            }
            $imageActions += [pscustomobject]@{
                Component = 'NodeImage'
                Timing = if (-not $plan.ManageNodeImages) { New-SpunTiming } elseif ($Preview) { New-SpunTiming $imageStarted } else { $null }
                Resource = $pool.name
                Action = $action
                Target = $latest
                Current = $pool.nodeImageVersion
                DependsOn = 'Running AKS and pool version'
                Reason = if ($action -eq 'Skip' -and $plan.ManageNodeImages) { 'Latest local node image already installed.' } else { $reason }
            }
        }
        if ($plan.ManageNodeImages) { $plan.Order += 'NodeImage' }
        foreach ($image in $imageActions) { [void]$actions.Add($image) }

        # Record Azure metadata only. Validate the installed revision in the Istio step.
        $installed = ''
        $desired = ''
        if ($plan.ManageIstio) {
            $installed = (Get-SpunInstalledRevision $cluster -AllowCanary) -join ','
            $desired = [string](Get-SpunValue $BuildManifest.targets 'istioRevision')
        }
        $plan.InstalledIstio = $installed
        $plan.IstioTarget = $desired
        if ($plan.ManageIstio -and $installed) { $plan.Order += 'Istio' }
        [void]$actions.Add([pscustomobject]@{
            Component = 'Istio'
            Resource = 'ManagedMesh'
            Timing = if (-not $plan.ManageIstio) { New-SpunTiming } else { $null }
            Action = if ($plan.ManageIstio -and $installed) { 'Assess' } else { 'Skip' }
            Target = $desired
            Current = $installed
            DependsOn = 'Running AKS version'
            Reason = if (-not $plan.ManageIstio) { $excluded } elseif ($installed) { 'Assess against the running AKS Version.' } else { 'Managed Istio disabled.' }
        })
        $plan.Status = 'Ready'
    } catch {
        $plan.Reason = $_.Exception.Message
        $plan.ScriptName = [IO.Path]::GetFileName($_.InvocationInfo.ScriptName)
        [void]$actions.Add([pscustomobject]@{
            Component = 'Maintenance'
            Resource = 'Cluster'
            Action = 'Block'
            Target = $null
            Reason = $plan.Reason
        })
    }
    [pscustomobject]$plan
}
