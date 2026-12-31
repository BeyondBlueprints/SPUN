# Record the actual versions immediately before ONE change. An AKS upgrade may
# already have replaced the image before the separate image update starts.
function Get-SpunPoolBaseline {
    param($Context, $Pool, $ExpectedAKS, $ExpectedImage)
    $live = @(Get-SpunPools $Context | Where-Object name -eq $Pool.Name)
    if ($live.Count -ne 1 -or $live[0].provisioningState -ne 'Succeeded' -or
        $live[0].mode -ne $Pool.Mode -or $live[0].osSKU -ne $Pool.OsSku -or
        (Get-SpunValue $live[0] 'currentOrchestratorVersion' $live[0].orchestratorVersion) -ne $ExpectedAKS -or
        -not $ExpectedImage -or $live[0].nodeImageVersion -ne $ExpectedImage) {
        throw 'SPUN-STATE: Pool changed before submission. Refresh the maintenance plan.'
    }
    [pscustomobject]@{ Pool = $Pool.Name; AKS = $ExpectedAKS; Image = $ExpectedImage; OsSku = $Pool.OsSku }
}

# The CLI selects the newest entry itself. Never search farther back to find a match.
function Assert-SpunRollbackOffer {
    param($Context, $Before)
    # A history entry alone does not establish that the AKS Version is still supported.
    $cluster = Get-SpunCluster $Context
    $region = Invoke-SpunAz $Context @('aks','get-versions','--location',$cluster.location)
    $supported = $false
    foreach ($entry in (Get-SpunValue $region 'values' $region)) {
        if (Get-SpunValue $entry 'isPreview' $false) { continue }
        $plans = @(Get-SpunValue (Get-SpunValue $entry 'capabilities') 'supportPlan' @())
        if ($plans.Count -and 'KubernetesOfficial' -notin $plans) { continue }
        $patches = Get-SpunValue $entry 'patchVersions'
        if ($entry.version -eq $Before.AKS -or ($null -ne (Get-SpunValue $patches $Before.AKS))) {
            $supported = $true
            break
        }
    }
    if (-not $supported) { throw 'The regional AKS catalog does not confirm the previous AKS Version.' }
    $history = @(Invoke-SpunAz $Context @('aks','nodepool','get-rollback-versions',
        '--resource-group',$Context.ResourceGroup,'--cluster-name',$Context.ClusterName,'--name',$Before.Pool))
    if (-not $history.Count) { throw 'Azure offers no rollback target.' }
    $now = Get-SpunNow
    foreach ($entry in $history) {
        if (-not (Get-SpunValue $entry 'timestamp')) { throw 'Azure rollback history lacks a timestamp.' }
    }
    $recent = @($history | Sort-Object { [datetimeoffset]$_.timestamp } -Descending)
    $first = $recent[0]
    $when = ([datetimeoffset]$first.timestamp).UtcDateTime
    if ($when -lt $now.AddDays(-7) -or $when -gt $now -or
        ($recent.Count -gt 1 -and $when -eq ([datetimeoffset]$recent[1].timestamp).UtcDateTime)) {
        throw 'Rollback history is expired, inconsistent or ambiguous.'
    }
    if ($first.orchestratorVersion -ne $Before.AKS -or $first.nodeImageVersion -cne $Before.Image) {
        throw 'The latest Azure rollback target does not match both versions before this operation.'
    }
}

function Assert-SpunPoolRecoveryState {
    param($Context, $Result, $Before, $Stage, [switch]$Restored)
    $cluster = Get-SpunCluster $Context
    $plane = Get-SpunValue $cluster 'currentKubernetesVersion'
    $entry = $Result.Evidence | Where-Object {
        $_.Stage -eq 'RunningAKS' -and $_.Resource -eq "$Stage $($Before.Pool)"
    } | Select-Object -Last 1
    if ($cluster.id -ne $Result.ClusterResourceId -or $cluster.location -ne $Result.Location -or
        -not $entry -or $plane -ne $entry.Data -or $cluster.provisioningState -ne 'Succeeded' -or
        $cluster.powerState.code -ne 'Running') { throw 'AKS Control Plane state changed or is not ready.' }
    if ($cluster.autoUpgradeProfile.upgradeChannel -ne 'none' -or
        $cluster.autoUpgradeProfile.nodeOSUpgradeChannel -ne 'None') {
        throw 'Cannot confirm both automatic upgrade channels are disabled.'
    }

    $pools = @(Get-SpunPools $Context)
    if ($pools.Count -ne $Result.Plan.Pools.Count) { throw 'Pool membership changed.' }
    foreach ($planned in $Result.Plan.Pools) {
        $matchesByName = @($pools | Where-Object name -eq $planned.Name)
        if ($matchesByName.Count -ne 1) { throw 'Pool membership is missing or ambiguous.' }
        $live = $matchesByName[0]
        if ($live.provisioningState -ne 'Succeeded' -or $live.powerState.code -ne 'Running' -or
            $live.mode -ne $planned.Mode -or $live.osSKU -ne $planned.OsSku -or $live.count -le 0) {
            throw "Pool $($live.name) is busy, stopped or changed."
        }
        $version = [string](Get-SpunValue $live 'currentOrchestratorVersion' $live.orchestratorVersion)
        if ($live.name -eq $Before.Pool) {
            $affected = $live
            if ($live.osSKU -ne $Before.OsSku) { throw 'OS SKU changed since submission.' }
            if ($Restored) {
                if ($version -ne $Before.AKS -or $live.nodeImageVersion -cne $Before.Image) {
                    throw 'Azure did not restore both recorded versions.'
                }
            } elseif ($version -ne $plane -or -not $live.nodeImageVersion -or
                ($Stage -eq 'NodeImage' -and $live.nodeImageVersion -ne $planned.TargetNodeImage)) {
                throw 'The affected pool no longer matches the submitted change.'
            }
            $version = $Before.AKS
        }
        # The approved SPUN path permits one minor step at most.
        Assert-SpunKubernetesPath $version $plane Auto
    }
    return $affected
}

function Restore-SpunPool {
    param($Context, $Result, $Before, $Stage, $Upgrade)
    $Context = New-SpunRecoveryContext $Context
    $name = $Before.Pool
    $component = $Context.CheckComponent
    $recoveryStarted = Get-SpunNow
    $operationStart = $Result.AzureOperations.Count
    $status = 'Skipped'
    $from = $null
    $to = $null
    try {
        Assert-SpunTime $Context -Mutation
        if ($Upgrade.Stage -ne $Stage -or $Upgrade.PoolName -ne $name -or
            $Upgrade.Status -ne 'Succeeded' -or -not $Upgrade.OperationId) {
            throw 'The pool upgrade did not have a confirmed Azure success.'
        }
        $live = Assert-SpunPoolRecoveryState $Context $Result $Before $Stage
        $etag = [string](Get-SpunValue $live 'eTag')
        if ([string]::IsNullOrWhiteSpace($etag)) { throw 'Missing pool ETag. Cannot guard against concurrent changes.' }
        $from = Get-SpunValue $live 'currentOrchestratorVersion' $live.orchestratorVersion
        if ($Stage -eq 'NodeImage') { $from = $live.nodeImageVersion }
        $settings = Get-SpunValue $live 'upgradeSettings'
        if ((Get-SpunValue $settings 'maxSurge' '1') -match '^0%?$' -and
            (Get-SpunValue $settings 'maxUnavailable' '0') -match '^0%?$') {
            throw 'Pool settings do not allow node replacement.'
        }
        if (-not (Test-SpunDisruptionBudgets $Context @($name))) { throw 'Eviction is blocked by a PDB.' }
        $expectedAKS = [string]$from
        if ($Stage -eq 'NodeImage') { $expectedAKS = $Before.AKS }
        if (Test-SpunNodes $Context $name $live.nodeImageVersion $expectedAKS) {
            throw 'Pool recovered before submission. No rollback required.'
        }
        Assert-SpunRollbackOffer $Context $Before
        Assert-SpunTime $Context -Mutation
        Invoke-SpunAzureOperation $Context @('aks','nodepool','rollback','--resource-group',$Context.ResourceGroup,
            '--cluster-name',$Context.ClusterName,'--name',$name,'--no-wait') $Result -Stage 'PoolRollback' -PoolName $name `
            -ExpectedPreviousId $Upgrade.OperationId -ExpectedPoolETag $etag
        Wait-SpunCondition $Context {
            Test-SpunNodes $Context $name $Before.Image $Before.AKS
        } "restored node readiness and both versions on $name"
        [void](Assert-SpunPoolRecoveryState $Context $Result $Before $Stage -Restored)
        $to = $Before.AKS
        if ($Stage -eq 'NodeImage') { $to = $Before.Image }
        $status = 'Success'
        $reason = "Restored AKS Version $($Before.AKS) and Node OS Image Version $($Before.Image)."
    } catch {
        $reason = $_.Exception.Message
    }
    $operation = $null
    if ($Result.AzureOperations.Count -gt $operationStart) {
        $operation = $Result.AzureOperations[-1]
    }
    if ($operation -and $status -ne 'Success') { $status = 'Failed' }
    $operationId = Get-SpunValue $operation 'OperationId'
    $category = 'AKS Version'
    if ($Stage -eq 'NodeImage') { $category = 'Node OS Image Version' }
    $Result.Recovery = "Pool rollback $status for $name after $category validation failed. $reason"
    Add-SpunEvidence $Result 'PoolRollback' $name $status $Result.Recovery
    if ($Stage -eq 'NodeImage') {
        Add-SpunEvidence $Result 'NodeImageRollback' $name $status $Result.Recovery
        # The final nodeos row carries the failure. Keep the recovery ID in ADO.
        if ($status -eq 'Success') { Add-SpunEvidence $Result 'RestoredNodeImage' $name 'Verified' $to }
    } else {
        Add-SpunActivity $Result.Activities patchupdater $component $name $status $Result.Recovery 'PoolRollback.ps1' $from $to $operationId -Timing (New-SpunTiming $recoveryStarted)
    }
}

# Only a confirmed pool change followed by a persistent technical failure
# can reach recovery. Read errors, deadlines and Azure failures propagate.
function Confirm-SpunPoolChange {
    param($Context, $Result, $Before, $Stage, $TargetAKS, $TargetImage)
    $upgrade = $Result.AzureOperations[-1]
    $name = $Before.Pool
    try {
        Wait-SpunCondition $Context {
            Test-SpunNodes $Context $name $TargetImage $TargetAKS
        } "node readiness and versions after $Stage on $name" -PoolValidation
    } catch {
        if ($_.Exception -is [TimeoutException] -and $_.Exception.Data['SpunPoolValidation']) {
            Restore-SpunPool $Context $Result $Before $Stage $upgrade
        }
        throw
    }
}
