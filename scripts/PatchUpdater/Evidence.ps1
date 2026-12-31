# Keep the first pipeline error and the exact error for each affected component.
function Save-SpunComponentFailure {
    param($Result, $Stage, $Pool, $Failure)
    $scriptName = [IO.Path]::GetFileName($Failure.InvocationInfo.ScriptName)
    if (-not $scriptName) {
        $scriptName = 'Invoke-SpunAksPatchUpdater.ps1'
        if ($Stage -eq 'Istio') { $scriptName = 'Invoke-SpunIstioPatchUpdater.ps1' }
    }
    $reason = $Failure.Exception.Message
    $detail = [pscustomobject]@{ ScriptName = $scriptName; Reason = $reason }
    Add-SpunEvidence $Result ($Stage+'Failure') $Pool 'Failed' $detail
    if (-not $Result.Error) {
        $Result.Error = $reason
        $Result.FailureScript = $scriptName
        $Result.StopReason = "$Stage $Pool failed. $reason"
    }
    $Result.OverallStatus = 'Failed'
    Write-Host "SPUN: $Stage $Pool failed. $(Format-SpunFailure $reason $scriptName)"
}

function New-SpunComponent {
    [ordered]@{
        Status = 'Skipped'
        PreviousVersion = $null
        NewVersion = $null
        Reason = 'Required validation has not completed.'
    }
}

function Get-SpunOverallStatus {
    param($Components)
    foreach ($name in @('Istio', 'AKS', 'NodeImage')) {
        if ($Components[$name].Status -notin @('Success', 'Skipped')) { return 'Failed' }
    }
    return 'Success'
}

function Add-SpunEvidence {
    param($Result, [string]$Stage, [string]$Resource, [string]$Outcome, $Data)
    [void]$Result.Evidence.Add([pscustomobject]@{
        AtUtc = (Get-SpunNow).ToString('o')
        Stage = $Stage
        Resource = $Resource
        Outcome = $Outcome
        Data = $Data
    })
}

function Set-SpunObservedVersions {
    param($Context, $Result)
    $cluster = Get-SpunCluster $Context
    $Result.Components.AKS.NewVersion = [string](Get-SpunValue $cluster 'currentKubernetesVersion' $cluster.kubernetesVersion)
    $pools = @(Get-SpunPools $Context)
    $Result.Components.NodeImage.NewVersion = @($pools | ForEach-Object {
        [pscustomobject]@{
            Pool = $_.name
            Mode = $_.mode
            OsSku = $_.osSKU
            NodeImageVersion = $_.nodeImageVersion
        }
    })
    $Result.PoolKubernetesVersions = @($pools | ForEach-Object {
        [pscustomobject]@{
            Pool = $_.name
            KubernetesVersion = Get-SpunValue $_ 'currentOrchestratorVersion' $_.orchestratorVersion
        }
    })
}

function Set-SpunObservedIstio {
    param($Context, $Result)
    if ((Get-SpunNow) -lt $Context.DeadlineUtc) {
        # Recovery can leave both revisions installed. Observe them separately
        # without relaxing the single-revision checks for normal maintenance.
        if ($Result.Components.Istio.Status -eq 'Failed') {
            $cluster = Get-SpunCluster $Context
            $installed = @(Get-SpunInstalledRevision $cluster -AllowCanary)
            if ($installed.Count -gt 1) {
                foreach ($revision in $installed) {
                    $observed = $null
                    try { $observed = Get-SpunIstioState $Context -Revision $revision } catch {
                        Add-SpunEvidence $Result 'Observation' $revision 'Unavailable' 'Istio build could not be read.'
                    }
                    Add-SpunEvidence $Result 'IstioFinalRevision' $revision 'Recorded' $observed
                }
                return
            }
        }
        $istio = Get-SpunIstioState $Context
        $Result.Components.Istio.NewVersion = $istio
        if ($istio.Enabled) {
            foreach ($workload in $Context.Workloads) {
                $istio.Workloads += Get-SpunDeploymentState $Context $workload
            }
        }
    }
}

# Capture UTC at the work site. A decision to skip unstarted work has no elapsed work time.
function New-SpunTiming {
    param($Started)
    $finished = (Get-SpunNow).ToUniversalTime().ToString('o')
    $begin = $finished
    if ($Started) { $begin = $Started.ToUniversalTime().ToString('o') }
    [pscustomobject]@{ StartedAtUtc = $begin; FinishedAtUtc = $finished }
}

function Get-SpunActionTiming {
    param($Result, $Component, $Resource)
    $actions = Get-SpunValue $Result.Plan 'Actions' @()
    $action = $actions | Where-Object { $_.Component -eq $Component -and $_.Resource -eq $Resource }
    $timing = Get-SpunValue $action 'Timing'
    if ($timing) { return $timing }
    # The pass stopped before reaching this resource. Stamp only the skip decision.
    return New-SpunTiming
}

function Add-SpunActivity {
    param($List, $Operation, $Component, $Pool, $Status, $Reason, $ScriptName, $Old, $New, $OperationId, $Timing)
    if ($Operation -cnotin $script:SpunOperations) { throw 'SPUN-STATUS: Invalid SPUNOperation.' }
    if (-not $Timing) { $Timing = New-SpunTiming }
    [void]$List.Add([pscustomobject]@{
        StartedAtUtc = Get-SpunValue $Timing 'StartedAtUtc'
        FinishedAtUtc = Get-SpunValue $Timing 'FinishedAtUtc'
        SPUNOperation = $Operation
        Component = $Component
        PoolName = [string]$Pool
        Status = $Status
        Reason = $Reason
        ScriptName = $ScriptName
        OldVersion = [string]$Old
        NewVersion = [string]$New
        AzureOperationId = [string]$OperationId
    })
}

# A successful Azure update and the application check that follows it have separate outcomes.
function Add-SpunVersionResult {
    param($Result, $Stage, $Component, $Pool, $Old, $New)
    $azure = $Result.AzureOperations | Where-Object {
        $_.Stage -eq $Stage -and [string]$_.PoolName -eq [string]$Pool
    } | Select-Object -Last 1
    $verified = $Result.Evidence | Where-Object { $_.Stage -eq $Stage -and $_.Resource -eq $Pool -and $_.Outcome -eq 'Verified' }
    $status = 'Skipped'
    $scriptName = 'Invoke-SpunAksPatchUpdater.ps1'
    $reason = $Result.StopReason
    $failure = $Result.Evidence | Where-Object { $_.Stage -eq ($Stage+'Failure') -and $_.Resource -eq $Pool }
    if ($failure) {
        $status = 'Failed'
        $scriptName = $failure.Data.ScriptName
        $reason = $scriptName+' - '+$failure.Data.Reason
    } elseif ($Result.UpgradeScope -in @('NodeOSImage','Istio')) {
        $reason = "Excluded by upgrade scope $($Result.UpgradeScope)."
    } elseif ($verified) {
        $new = $verified.Data
        $reason = 'Already at the eligible version. No update required.'
        if ($azure) {
            $status = 'Success'
            $reason = 'Azure update completed and version verified.'
        }
    } elseif ($azure) {
        $status = 'Failed'
        $scriptName = $Result.FailureScript
        $reason = $scriptName+' - '+$Result.StopReason
    }
    $resource = $Pool
    if ($Stage -eq 'ControlPlane') { $resource = 'ControlPlane' }
    $timing = Get-SpunActionTiming $Result AKS $resource
    Add-SpunActivity $Result.Activities patchupdater $Component $Pool $status $reason $scriptName $Old $New (Get-SpunValue $azure 'OperationId') -Timing $timing
}

# One maintenance outcome per pool. The original preflight image stays in Components.
function Add-SpunNodeImageResult {
    param($Result, $Pool)
    $name = $Pool.Pool
    $evidence = @($Result.Evidence | Where-Object Resource -eq $name)
    $assessment = $evidence | Where-Object Stage -eq 'NodeImageAssessment'
    $before = $evidence | Where-Object Stage -eq 'BeforeNodeImage'
    $verified = $evidence | Where-Object { $_.Stage -eq 'NodeImage' -and $_.Outcome -eq 'Verified' }
    $failure = $evidence | Where-Object Stage -eq 'NodeImageFailure'
    $upgrade = $Result.AzureOperations | Where-Object { $_.Stage -eq 'NodeImage' -and $_.PoolName -eq $name }
    $final = $Result.Components.NodeImage.NewVersion | Where-Object { $_ -and $_.Pool -eq $name }
    $new = Get-SpunValue $final 'NodeImageVersion'
    $old = Get-SpunValue $assessment 'Data'
    if ($before) { $old = $before.Data.Image }
    $status = 'Skipped'
    $scriptName = 'Invoke-SpunAksPatchUpdater.ps1'
    $reason = $Result.StopReason

    if ($failure -or ($upgrade -and -not $verified)) {
        $status = 'Failed'
        $scriptName = $Result.FailureScript
        if ($failure) {
            $scriptName = $failure.Data.ScriptName
            $reason = $scriptName+' - '+$failure.Data.Reason
        }
        $rollback = $evidence | Where-Object Stage -eq 'NodeImageRollback'
        if ($rollback) {
            $reason += ' '+$rollback.Data
            $restored = $evidence | Where-Object Stage -eq 'RestoredNodeImage'
            if (-not $new -and $restored) { $new = $restored.Data }
        }
    } elseif ($verified) {
        $new = $verified.Data
        $reason = 'Latest eligible node image already installed. No image-only update needed.'
        if ($upgrade) {
            $status = 'Success'
            $reason = 'Node OS Image Version updated and verified.'
        }
    } else {
        # No image-only work was reached. Report only the observed state.
        if (-not $old) { $old = $new }
        if ($Result.UpgradeScope -in @('AKSVersion','Istio')) { $reason = "Excluded by upgrade scope $($Result.UpgradeScope)." }
        if ($Result.Mode -eq 'Upgrade') { $reason = 'Image-only updates excluded in Upgrade mode.' }
    }

    $aksChange = $Result.AzureOperations | Where-Object { $_.Stage -eq 'PoolKubernetes' -and $_.PoolName -eq $name }
    if ($aksChange -and $old -and $old -ne $Pool.NodeImageVersion) {
        $reason = 'The AKS Version upgrade changed the node image. '+$reason
    }
    Add-SpunActivity $Result.Activities patchupdater nodeos $name $status $reason $scriptName $old $new (Get-SpunValue $upgrade 'OperationId') -Timing (Get-SpunActionTiming $Result NodeImage $name)
    $item = $Result.NodeImageResults | Where-Object Pool -eq $name
    if ($item) {
        $item.Status = $status
        $item.Reason = $reason
        $item.PreviousVersion = $old
        $item.NewVersion = $new
    }
}

function Complete-SpunActivities {
    param($Result)
    $aks = $Result.Components.AKS
    Add-SpunVersionResult $Result ControlPlane cluster '' $aks.PreviousVersion $aks.NewVersion
    foreach ($pool in $Result.Components.NodeImage.PreviousVersion) {
        $name = $pool.Pool
        $role = ([string]$pool.Mode).ToLowerInvariant()+'nodepool'
        if ($role -notin @('systemnodepool','usernodepool')) { $role = 'cluster' }
        $old = $Result.PreviousPoolKubernetesVersions | Where-Object Pool -eq $name
        $new = $Result.PoolKubernetesVersions | Where-Object Pool -eq $name
        Add-SpunVersionResult $Result PoolKubernetes $role $name $old.KubernetesVersion (Get-SpunValue $new 'KubernetesVersion')
        Add-SpunNodeImageResult $Result $pool
    }
    Add-SpunIstioResult $Result

    foreach ($key in @('AKS','NodeImage')) {
        $summary = $Result.Components[$key]
        $names = @('cluster','systemnodepool','usernodepool')
        if ($key -eq 'NodeImage') { $names = @('nodeos') }
        $rows = @($Result.Activities | Where-Object { $_.Component -in $names -and $_.SPUNOperation -ceq 'patchupdater' })
        if (@($rows | ForEach-Object Status) -contains 'Failed') {
            $summary.Status = 'Failed'
            $summary.Reason = ($rows | Where-Object Status -eq 'Failed' | ForEach-Object Reason) -join ' '
        } elseif (@($rows | ForEach-Object Status) -contains 'Success') {
            $summary.Status = 'Success'
            $summary.Reason = 'Completed updates recorded individually. See activity results for skipped work.'
        } else {
            $summary.Status = 'Skipped'
            $summary.Reason = ($rows | ForEach-Object Reason | Select-Object -Unique) -join ' '
        }
    }
}

# Reporting must never invent a version or mask the original failure.
function Format-SpunIstioVersion {
    param([string]$Revision, $Images)
    if (-not $Revision) { return '' }
    $builds = foreach ($image in $Images) {
        try { Get-SpunImageBuild $image } catch { return $Revision }
    }
    if (-not $builds) { return $Revision }
    return $Revision+' / '+(($builds | Sort-Object -Unique) -join ', ')
}

function Add-SpunIstioResult {
    param($Result)
    $mesh = $Result.Components.Istio
    $before = $mesh.PreviousVersion
    $after = $mesh.NewVersion
    $oldRevision = (Get-SpunValue $before 'Revisions') -join ','
    $newRevision = (Get-SpunValue $after 'Revisions') -join ','
    $old = Format-SpunIstioVersion $oldRevision (Get-SpunValue $before 'IstiodImages')
    $new = Format-SpunIstioVersion $newRevision (Get-SpunValue $after 'IstiodImages')

    # A sidecar patch can change workloads without changing the managed control plane.
    $restarts = @($Result.Evidence | Where-Object Stage -eq 'BeforeIstioSidecar')
    if ($restarts.Count) {
        $old = Format-SpunIstioVersion $oldRevision ($restarts | ForEach-Object Data)
        $deployments = @(Get-SpunValue $after 'Workloads' @() | Where-Object {
            "$($_.Namespace)/$($_.Deployment)" -in $restarts.Resource
        })
        $new = ''
        if ($deployments.Count -eq $restarts.Count) {
            $new = Format-SpunIstioVersion $newRevision ($deployments | ForEach-Object Images)
        }
    }

    # Never substitute a completion or rollback ID for the original upgrade ID.
    $start = $Result.AzureOperations | Where-Object Stage -eq 'IstioStart' | Select-Object -First 1
    $scriptName = 'Invoke-SpunIstioPatchUpdater.ps1'
    if ($mesh.Status -eq 'Failed') {
        $scriptName = $Result.FailureScript
        $meshFailure = $Result.Evidence | Where-Object Stage -eq 'IstioFailure'
        if ($meshFailure) { $scriptName = $meshFailure.Data.ScriptName }
        if ($start) {
            $mesh.Reason = "Istio upgrade to $($Result.Plan.IstioTarget) failed. "+$mesh.Reason
        }
        if ($Result.Recovery -and $Result.Recovery -notlike "Pool rollback *") { $mesh.Reason += ' '+$Result.Recovery }
        $remaining = @($Result.Evidence | Where-Object Stage -eq 'IstioFinalRevision')
        if ($remaining.Count) {
            $new = ($remaining | ForEach-Object {
                Format-SpunIstioVersion $_.Resource (Get-SpunValue $_.Data 'IstiodImages')
            }) -join ', '
        }
    }
    if ($Result.UpgradeScope -in @('AKSVersion','NodeOSImage')) {
        $mesh.Reason = "Excluded by upgrade scope $($Result.UpgradeScope)."
    }
    if ($mesh.Status -eq 'Skipped' -and $mesh.Reason -eq 'Required validation has not completed.') {
        $mesh.Reason = $Result.StopReason
    }
    if ($Result.Evidence | Where-Object Stage -eq 'IstioBaseline') {
        $assessment = $Result.Plan.Actions | Where-Object Component -eq 'Istio'
        $mesh.Reason = ($assessment.Reason+' '+$mesh.Reason).Trim()
    }
    Add-SpunActivity $Result.Activities patchupdater istio '' $mesh.Status $mesh.Reason $scriptName $old $new (Get-SpunValue $start 'OperationId') -Timing (Get-SpunActionTiming $Result Istio ManagedMesh)
}
