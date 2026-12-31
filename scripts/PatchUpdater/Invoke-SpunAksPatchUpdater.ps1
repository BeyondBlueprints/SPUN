# Read the actual AKS version for this component. Never substitute the requested version.
function Get-SpunRunningCluster {
    param($Context, $Result, $Stage, $PoolName = '')
    Assert-SpunTime $Context
    $cluster = Get-SpunCluster $Context
    $version = [string](Get-SpunValue $cluster 'currentKubernetesVersion')
    if ($version -notmatch '^\d+\.\d+\.\d+$' -or $cluster.id -ne $Result.ClusterResourceId) {
        throw 'SPUN-STATE: Cannot confirm the running AKS version and cluster identity.'
    }
    Add-SpunEvidence $Result 'RunningAKS' "$Stage $PoolName".Trim() 'Observed' $version
    Write-Host "SPUN: $Stage $PoolName - running AKS $version."
    if ($cluster.provisioningState -ne 'Succeeded' -or $cluster.powerState.code -ne 'Running') {
        throw "SPUN-STATE: AKS $version is not ready for maintenance ($($cluster.provisioningState))."
    }
    if ($Result.Error) {
        # An earlier failure requires a fresh safety check, not an automatic retry.
        foreach ($operation in $Result.AzureOperations) {
            if ($operation.Status -notin @('Succeeded','Failed','Canceled','Cancelled')) {
                throw 'SPUN-OPERATION: A submitted Azure operation still has an unresolved outcome.'
            }
        }
        foreach ($planned in $Result.Plan.Pools) {
            $live = Get-SpunLivePool $Context $planned
            if (-not (Test-SpunNodes $Context $planned.Name -KubernetesVersion $live.currentOrchestratorVersion)) {
                throw "SPUN-NODE: Cannot confirm ready nodes in $($planned.Name) after the earlier failure."
            }
        }
    }
    return $cluster
}

function Invoke-SpunAksPatchUpdater {
    param($Context, $Plan, $Result, $Step)
    if ($Step -eq 'ControlPlane') {
        $Context.CheckStage = 'Control plane'
        $action = $Plan.Actions | Where-Object { $_.Component -eq 'AKS' -and $_.Resource -eq 'ControlPlane' }
        $started = Get-SpunNow
        try {
            Update-SpunControlPlane $Context $Plan.KubernetesTarget $Plan.Mode $Result
        } catch {
            Save-SpunComponentFailure $Result 'ControlPlane' '' $_
        } finally {
            $action.Timing = New-SpunTiming $started
        }
        return
    }

    # Stop within the affected group. Assess the next group against live AKS.
    $role = $Step -replace 'AKS$', ''
    foreach ($pool in $Plan.Pools) {
        if ($pool.Mode -ne $role) { continue }
        $Context.CheckPool = $pool.Name
        $Context.CheckComponent = $role.ToLowerInvariant()+'nodepool'
        $Context.CheckStage = 'Pool '+$pool.Name
        $action = $Plan.Actions | Where-Object { $_.Component -eq 'AKS' -and $_.Resource -eq $pool.Name }
        $started = Get-SpunNow
        try {
            Update-SpunPoolKubernetes $Context $Plan $Result $pool
        } catch {
            Save-SpunComponentFailure $Result 'PoolKubernetes' $pool.Name $_
            break
        } finally {
            $action.Timing = New-SpunTiming $started
        }
    }
    $Context.CheckPool = ''
    $Context.CheckComponent = 'cluster'
}

function Update-SpunPoolKubernetes {
    param($Context, $Plan, $Result, $pool)
    $cluster = Get-SpunRunningCluster $Context $Result 'PoolKubernetes' $pool.Name
    $target = $cluster.currentKubernetesVersion
    $pool.TargetKubernetes = $target
    $livePool = Get-SpunLivePool $Context $pool
    $version = [string]$livePool.currentOrchestratorVersion
    Assert-SpunKubernetesPath $version $target $Plan.Mode -PoolPlan
    if ($version -eq $target) {
        Wait-SpunCondition $Context {
            Test-SpunNodes $Context $pool.Name -KubernetesVersion $target
        } "Ready nodes in $($pool.Name)"
    }
    while ($version -ne $target) {
        $profile = Get-SpunPoolProfile $Context $pool.Name
        $step = Get-SpunPoolStep $profile $pool.Name $version $target $Plan.Mode
        Wait-SpunCondition $Context {
            Test-SpunDisruptionBudgets $Context @($pool.Name)
        } "PDB for $($pool.Name)"
        Assert-SpunTime $Context -Mutation
        $before = Get-SpunPoolBaseline $Context $pool $version $livePool.nodeImageVersion
        Add-SpunEvidence $Result 'BeforePoolKubernetes' $pool.Name 'Recorded' $before
        Write-Host "SPUN: $($pool.Mode) pool $($pool.Name) upgrading AKS $version to $step (control plane $target)."
        Invoke-SpunAzureOperation $Context @('aks', 'nodepool', 'upgrade', '--resource-group', $Context.ResourceGroup,
            '--cluster-name', $Context.ClusterName, '--name', $pool.Name, '--kubernetes-version', $step, '--yes', '--no-wait') $Result -Stage 'PoolKubernetes' -PoolName $pool.Name
        Confirm-SpunPoolChange $Context $Result $before 'PoolKubernetes' $step
        $livePool = Get-SpunLivePool $Context $pool
        $version = [string]$livePool.currentOrchestratorVersion
        if ($version -ne $step) {
            throw "SPUN-STATE: Pool $($pool.Name) reported $version after validation of $step."
        }
        Add-SpunEvidence $Result 'PoolKubernetesStep' $pool.Name 'Verified' $step
        Write-Host "SPUN: $($pool.Name) verified at AKS $step. Nodes Ready."
        if ($version -ne $target) {
            $cluster = Get-SpunRunningCluster $Context $Result 'PoolKubernetes' $pool.Name
            if ($cluster.currentKubernetesVersion -ne $target) { throw 'SPUN-STATE: AKS changed during a pool upgrade.' }
        }
    }
    Add-SpunEvidence $Result 'PoolKubernetes' $pool.Name 'Verified' $target
    if (-not $Plan.ManageNodeImages) { Add-SpunEvidence $Result 'PoolComplete' $pool.Name 'Success' $pool }
}

function Get-SpunLivePool {
    param($Context, $pool)
    $live = @(Get-SpunPools $Context | Where-Object name -eq $pool.Name)
    if ($live.Count -ne 1 -or $live[0].provisioningState -ne 'Succeeded') {
        throw 'SPUN-STATE: Pool topology or operation state changed.'
    }
    $livePool = $live[0]
    if ([string](Get-SpunValue $livePool 'currentOrchestratorVersion') -notmatch '^\d+\.\d+\.\d+$') {
        throw "SPUN-STATE: Cannot confirm the running AKS version for $($pool.Name)."
    }
    if ([int]$livePool.count -le 0 -or $livePool.mode -ne $pool.Mode -or $livePool.osSKU -ne $pool.OsSku -or
        (Get-SpunValue (Get-SpunValue $livePool 'powerState') 'code' 'Running') -ne 'Running') {
        throw 'SPUN-STATE: Pool stopped, scaled to zero or changed mode/OS SKU during maintenance.'
    }
    return $livePool
}

function Invoke-SpunNodeImages {
    param($Context, $Plan, $Result, $Role)
    $Context.CheckComponent = 'nodeos'
    foreach ($pool in $Plan.Pools) {
        if ($pool.Mode -ne $Role) { continue }
        $Context.CheckPool = $pool.Name
        $Context.CheckStage = 'Node OS Image '+$pool.Name
        $action = $Plan.Actions | Where-Object { $_.Component -eq 'NodeImage' -and $_.Resource -eq $pool.Name }
        $started = Get-SpunNow
        try {
            $cluster = Get-SpunRunningCluster $Context $Result 'NodeImage' $pool.Name
            Update-SpunNodeImage $Context $pool $cluster.currentKubernetesVersion $Result
        } catch {
            Save-SpunComponentFailure $Result 'NodeImage' $pool.Name $_
            break
        } finally {
            $action.Timing = New-SpunTiming $started
        }
        Add-SpunEvidence $Result 'PoolComplete' $pool.Name 'Success' $pool
    }
    $Context.CheckPool = ''
    $Context.CheckComponent = 'cluster'
}

function Update-SpunControlPlane {
    param($Context, $target, $Mode, $Result)
    $cluster = Get-SpunRunningCluster $Context $Result 'ControlPlane'
    $current = $cluster.currentKubernetesVersion
    Assert-SpunKubernetesPath $current $target $Mode
    Write-Host "SPUN: AKS Control Plane $current. Target $target."
    if ($current -ne $target) {
        $profile = Invoke-SpunAz $Context @('aks', 'get-upgrades', '--resource-group', $Context.ResourceGroup, '--name', $Context.ClusterName)
        if (-not (Test-SpunKubernetesOffered (Get-SpunValue $profile 'controlPlaneProfile') $target)) {
            throw 'SPUN-AKS: Selected target is no longer offered.'
        }
        Assert-SpunTime $Context -Mutation
        Invoke-SpunAzureOperation $Context @('aks', 'upgrade', '--resource-group', $Context.ResourceGroup, '--name', $Context.ClusterName,
            '--kubernetes-version', $target, '--control-plane-only', '--yes', '--no-wait') $Result -Stage 'ControlPlane'
        Wait-SpunCondition $Context {
            $observedCluster = Get-SpunCluster $Context
            return ($observedCluster.provisioningState -eq 'Succeeded' -and
                [string](Get-SpunValue $observedCluster 'currentKubernetesVersion') -eq $target)
        } 'control plane at the exact assessed target'
    }
    Add-SpunEvidence $Result 'ControlPlane' '' 'Verified' $target
}

function Update-SpunNodeImage {
    param($Context, $pool, $plane, $Result)
    $live = Get-SpunLivePool $Context $pool
    $target = [string](Get-SpunValue $live 'currentOrchestratorVersion')
    Assert-SpunKubernetesPath $target $plane Auto -PoolPlan
    Write-Host "SPUN: Node OS Image for $($pool.Name) on pool AKS $target."
    # Keep the actual post-AKS image even when no image-only update is needed.
    Add-SpunEvidence $Result 'NodeImageAssessment' $pool.Name 'Recorded' $live.nodeImageVersion
    $latest = [string](Get-SpunPoolProfile $Context $pool.Name).latestNodeImageVersion
    if (-not $latest) { throw 'SPUN-NODE: Missing local node image offer.' }
    $pool.TargetNodeImage = $latest
    $action = $Result.Plan.Actions | Where-Object { $_.Component -eq 'NodeImage' -and $_.Resource -eq $pool.Name }
    $action.Current = $live.nodeImageVersion
    $action.Target = $latest
    $action.Action = 'Skip'
    $action.Reason = 'Latest local node image already installed.'
    if (-not $live -or -not $live.nodeImageVersion) { throw 'SPUN-NODE: Missing current pool node image.' }
    if ($live.nodeImageVersion -ne $latest) {
        $action.Action = 'Upgrade'
        $action.Reason = 'Latest local node image offered after AKS validation.'
        Wait-SpunCondition $Context {
            Test-SpunDisruptionBudgets $Context @($pool.Name)
        } "PDB for $($pool.Name)"
        if ([string](Get-SpunPoolProfile $Context $pool.Name).latestNodeImageVersion -ne $latest) {
            throw 'SPUN-NODE-DRIFT: Latest node image changed while waiting.'
        }
        Assert-SpunTime $Context -Mutation
        $before = Get-SpunPoolBaseline $Context $pool $target $live.nodeImageVersion
        Add-SpunEvidence $Result 'BeforeNodeImage' $pool.Name 'Recorded' $before
        Invoke-SpunAzureOperation $Context @('aks', 'nodepool', 'upgrade', '--resource-group', $Context.ResourceGroup,
            '--cluster-name', $Context.ClusterName, '--name', $pool.Name, '--node-image-only', '--yes', '--no-wait') $Result -Stage 'NodeImage' -PoolName $pool.Name
        Confirm-SpunPoolChange $Context $Result $before 'NodeImage' $target $latest
    } else {
        Wait-SpunCondition $Context {
            Test-SpunNodes $Context $pool.Name $latest $target
        } "Ready nodes and node image in $($pool.Name)"
    }
    Add-SpunEvidence $Result 'NodeImage' $pool.Name 'Verified' $latest
}
