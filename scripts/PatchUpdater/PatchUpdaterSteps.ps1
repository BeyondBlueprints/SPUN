# Both Test and Production execute one Patch Updater plan in the validated resource order.
function Invoke-SpunPatchUpdater {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Configuration, [Parameter(Mandatory)]$BuildManifest,
        [Parameter(Mandatory)][string]$ExpectedBuildId,
        [Parameter(Mandatory)][ValidateSet('Test', 'Production')][string]$EnvironmentType,
        [Parameter(Mandatory)][string]$ChangeReference, [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][datetime]$ExecutionStartedAtUtc,
        $TestValidation, [switch]$PlanOnly, [string]$ExecutionAttempt = '1',
        [ValidateSet('Full','AKSVersion','NodeOSImage','Istio')][string]$UpgradeScope = 'Full',
        [switch]$SkipApplicationUrlValidation,
        [ValidateRange(0,2147483647)][int]$TestWindowMinutes = 0,
        [string]$TaskName = 'All', [string]$TaskFile)
    $start = Get-SpunNow
    $context = $null
    $phase = 'Preflight'
    $versionsObserved = $false
    $finalUrlPending = $false
    $result = [ordered]@{
        SchemaVersion = '1.0'
        BuildId = $ExpectedBuildId
        ModuleVersion = '0.3.0'
        SourceCommit = Get-SpunValue $BuildManifest 'sourceCommit'
        Mode = Get-SpunValue $BuildManifest 'mode'
        UpgradeScope = $UpgradeScope
        SkipApplicationUrlValidation = [bool]$SkipApplicationUrlValidation
        TestWindowMinutes = $TestWindowMinutes
        PlanOnly = [bool]$PlanOnly
        EnvironmentType = $EnvironmentType
        Environment = Get-SpunValue $Configuration 'environment'
        RunId = $RunId
        ExecutionAttempt = $ExecutionAttempt
        ChangeReference = $ChangeReference
        ClusterResourceId = $null
        Location = $null
        SubscriptionId = Get-SpunValue $Configuration 'subscriptionId'
        ResourceGroup = Get-SpunValue $Configuration 'resourceGroup'
        ClusterName = Get-SpunValue $Configuration 'clusterName'
        Activities = (New-Object 'Collections.Generic.List[object]')
        StopReason = 'Read-only plan.'
        FailureScript = $null
        StartedAtUtc = $start.ToString('o')
        FinishedAtUtc = $null
        DeadlineUtc = $null
        OverallStatus = 'Failed'
        Error = $null
        Recovery = $null
        Plan = $null
        Workloads = @()
        Components = [ordered]@{
            AKS = (New-SpunComponent)
            Istio = (New-SpunComponent)
            NodeImage = (New-SpunComponent)
        }
        AzureOperations = (New-Object 'Collections.Generic.List[object]')
        PreviousPoolKubernetesVersions = @()
        PoolKubernetesVersions = @()
        NodeImageResults = @()
        Evidence = (New-Object 'Collections.Generic.List[object]')
    }

    # Direct callers run the same steps in one process. ADO calls one named step at a time.
    $split = $TaskName -ne 'All'
    $packageOnly = $BuildManifest.schemaVersion -eq '4.0'
    $plan = $null
    $steps = @('Window','Infrastructure')
    if (-not $SkipApplicationUrlValidation) { $steps += 'BeforeUrl' }
    if ($UpgradeScope -in 'Full','AKSVersion') { $steps += 'ControlPlane','SystemAKS','UserAKS' }
    if ($UpgradeScope -in 'Full','NodeOSImage') { $steps += 'SystemImage','UserImage' }
    if ($UpgradeScope -in 'Full','Istio') { $steps += 'Istio' }
    if (-not $PlanOnly) {
        $steps += 'FinalValidation'
        if (-not $SkipApplicationUrlValidation) { $steps += 'AfterUrl' }
    }
    $steps += 'Results'
    $next = 'Window'
    if ($split) {
        if (-not $TaskFile -or $TaskName -notin $steps) {
            throw 'SPUN-TASK: Invalid deployment task or scope.'
        }
        if ($TaskName -eq 'Window') {
            if (Test-Path -LiteralPath $TaskFile) { throw 'SPUN-TASK: This job has already started.' }
        } else {
            # Consume once. A missing, stale or out-of-order handoff must never authorize work.
            $saved = Import-Clixml -LiteralPath $TaskFile -ErrorAction Stop
            $prior = $saved.Result
            if ($saved.Next -ne $TaskName -or $prior.BuildId -ne $ExpectedBuildId -or
                $prior.RunId -ne $RunId -or $prior.ExecutionAttempt -ne $ExecutionAttempt -or
                $prior.SourceCommit -ne $result.SourceCommit -or
                $prior.Environment -ne $result.Environment -or $prior.EnvironmentType -ne $EnvironmentType -or
                $prior.SubscriptionId -ne $result.SubscriptionId -or $prior.ResourceGroup -ne $result.ResourceGroup -or
                $prior.ClusterName -ne $result.ClusterName -or $prior.UpgradeScope -ne $UpgradeScope -or
                $prior.PlanOnly -ne [bool]$PlanOnly -or $prior.SkipApplicationUrlValidation -ne [bool]$SkipApplicationUrlValidation) {
                throw 'SPUN-TASK: Unexpected task or deployment identity.'
            }
            Remove-Item -LiteralPath $TaskFile -ErrorAction Stop
            $result = $prior
            $plan = $result.Plan
            $BuildManifest = $saved.Manifest
            $finalUrlPending = $saved.FinalUrlPending
            $versionsObserved = $saved.VersionsObserved
            $next = $TaskName
        }
    }

    while ($next -ne 'Results') {
        $step = $next
        if ($step -eq 'AfterUrl') { $finalUrlPending = $false }
        $next = $steps[[array]::IndexOf($steps,$step) + 1]
        $stepStarted = Get-SpunNow
        $before = $result.Evidence.Count
        $failure = $null
        try {
            if ($split -and $step -ne 'Window') {
                $deadline = [datetime]::Parse($result.DeadlineUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
                $context = New-SpunContext $Configuration $deadline -SkipUrl:$SkipApplicationUrlValidation
                $context.Activities = $result.Activities
                Assert-SpunTime $context
                if ($step -notin 'Infrastructure','BeforeUrl','AfterUrl' -and
                    (-not $PlanOnly -or $step -eq 'Istio')) {
                    Connect-SpunCluster $context
                }
            }
            switch ($step) {
                'Window' {
                    if (($SkipApplicationUrlValidation -or $TestWindowMinutes) -and
                        ($EnvironmentType -ne 'Test' -or $env:BUILD_REASON -ne 'Manual')) {
                        throw 'SPUN-CONFIG: Test exceptions require a manual Test run.'
                    }
                    $context = New-SpunContext $Configuration $start.AddSeconds(30) -SkipUrl:$SkipApplicationUrlValidation
                    $context.Activities = $result.Activities
                    if ($ExecutionStartedAtUtc.ToUniversalTime() -gt $start.AddSeconds(5)) {
                        throw 'SPUN-TIME: Execution start is in the future.'
                    }
                    if ($packageOnly) {
                        if ($BuildManifest.buildId -ne $ExpectedBuildId -or $BuildManifest.moduleVersion -ne '0.3.0' -or
                            -not $BuildManifest.sourceCommit) { throw 'SPUN-BUILD: Invalid package identity.' }
                        $result.Mode = 'Auto'
                    } else {
                        if ($UpgradeScope -ne 'Full') { throw 'SPUN-SCOPE: Selective upgrades require a pipeline package.' }
                        Assert-SpunBuildManifest $BuildManifest $ExpectedBuildId
                    }
                    Assert-SpunModuleFiles $BuildManifest
                    if ($UpgradeScope -in @('Full','Istio')) {
                        $result.Workloads = @(Get-SpunWorkloadKeys $context.Workloads)
                    }
                    Initialize-SpunWindow $context $result $ExecutionStartedAtUtc.ToUniversalTime()
                    if ($EnvironmentType -eq 'Production') {
                        # Reject missing or inconsistent Test evidence before any Azure request.
                        if ($packageOnly) {
                            $BuildManifest = Resolve-SpunTargets $context $null $BuildManifest $result.Workloads Production $TestValidation $UpgradeScope
                        }
                        $expectedTestEnvironment = Get-SpunValue $Configuration 'expectedTestEnvironment'
                        Assert-SpunTestValidation $TestValidation $BuildManifest $expectedTestEnvironment
                    }
                    Wait-SpunAzureIdle $context -Result $result

                    $initialCluster = Get-SpunCluster $context
                    $result.ClusterResourceId = $initialCluster.id
                    $result.Location = $initialCluster.location
                }
                'Infrastructure' {
                    $BuildManifest = Initialize-SpunInfrastructure $context $Configuration $BuildManifest $result
                    $plan = $result.Plan

                }
                'BeforeUrl' {
                    $stepStarted = Get-SpunNow
                    Test-SpunHttp $context $stepStarted
                }
                { $_ -in 'ControlPlane','SystemAKS','UserAKS','SystemImage','UserImage' } {
                    if ($PlanOnly) {
                        Show-SpunPlannedStep $plan $step
                    } elseif ($step -like '*Image') {
                        $phase = 'NodeImage'
                        if ($plan.ManageNodeImages) {
                            Invoke-SpunNodeImages $context $plan $result ($step -replace 'Image$','')
                        }
                    } else {
                        $phase = 'AKS'
                        Invoke-SpunAksPatchUpdater $context $plan $result $step
                    }
                }
                'Istio' {
                    $phase = 'Istio'
                    $context.CheckStage = 'Istio'
                    $context.CheckComponent = 'istio'
                    $action = $plan.Actions | Where-Object Component -eq 'Istio'
                    $started = Get-SpunNow
                    try {
                        Invoke-SpunIstioStep $context $plan $result $BuildManifest $TestValidation $packageOnly
                    } finally {
                        $action.Timing = New-SpunTiming $started
                    }
                }
                'FinalValidation' {
                    # Check the whole cluster again, including pools we skipped.
                    $phase = 'FinalValidation'
                    $context.CheckStage = $phase
                    $context.CheckComponent = 'cluster'
                    Set-SpunObservedVersions $context $result
                    $versionsObserved = $true
                    Assert-SpunFinalPools $context $plan $result
                }
                'AfterUrl' {
                    $phase = 'FinalValidation'
                    $context.CheckStage = $phase
                    $stepStarted = Get-SpunNow
                    Test-SpunHttp $context $stepStarted
                }
            }
            if ($step -in 'BeforeUrl','Infrastructure' -and $next -ne 'BeforeUrl') {
                $finalUrlPending = -not $PlanOnly -and -not $SkipApplicationUrlValidation
            }
            # A failed image update ends the entire image pass, including the other role.
            $failure = $result.Evidence | Select-Object -Skip $before |
                Where-Object { $_.Stage -in 'ControlPlaneFailure','PoolKubernetesFailure','NodeImageFailure','IstioFailure' } |
                Select-Object -First 1
            if ($failure -and $next -eq 'UserImage') {
                $next = $steps[[array]::IndexOf($steps,'UserImage') + 1]
            }
        } catch {
            $firstError = $result.Error
            $firstScript = $result.FailureScript
            $firstReason = $result.StopReason
            $result.Error = $_.Exception.Message
            $result.OverallStatus = 'Failed'
            $result.FailureScript = [IO.Path]::GetFileName($_.InvocationInfo.ScriptName)
            if (Get-SpunValue $result.Plan 'ScriptName') { $result.FailureScript = $result.Plan.ScriptName }
            if (-not $result.FailureScript) { $result.FailureScript = 'PatchUpdaterSteps.ps1' }
            $component = Get-SpunValue $context 'CheckComponent' 'cluster'
            $pool = Get-SpunValue $context 'CheckPool'
            # A missing or invalid URL can fail before the context exists.
            if ($_.Exception.Data['Component'] -eq 'appurlcheck') { $component = 'appurlcheck' }
            if ($component -eq 'appurlcheck') { $pool = '' }
            $result.StopReason = "Stopped at $phase $component $pool. "+$result.Error
            if ($phase -eq 'Istio') {
                $result.Components.Istio.Status = 'Failed'
                $result.Components.Istio.Reason = $result.Error
            }
            # Component failures have their own rows. Record shared checks separately.
            if ($phase -ne 'Istio') {
                Add-SpunActivity $result.Activities validator $component $pool Failed ($result.FailureScript+' - '+$result.StopReason) $result.FailureScript -Timing (New-SpunTiming $stepStarted)
            }
            Add-SpunEvidence $result $phase ([string](Get-SpunValue $Configuration 'clusterName')) 'Failed' $result.Error
            $failedScript = $result.FailureScript
            if ($firstError) {
                $result.Error = $firstError
                $result.FailureScript = $firstScript
                $result.StopReason = $firstReason
            }

            $failure = [pscustomobject]@{ Data = [pscustomobject]@{ Reason = $_.Exception.Message; ScriptName = $failedScript } }
            $next = 'Results'
            if ($finalUrlPending -and (Get-SpunNow) -lt $context.DeadlineUtc) { $next = 'AfterUrl' }
        }

        if ($split -or $next -eq 'Results') {
            if (-not $versionsObserved -and $result.Error -and $context -and $context.Connected -and
                $next -in 'Results','AfterUrl') {
                try { Set-SpunObservedVersions $context $result } catch {
                    Add-SpunEvidence $result 'Observation' $context.ClusterName 'Unavailable' 'Final versions could not be refreshed; unknown values are not fabricated.'
                }
            }
            try { Remove-SpunCredentials $context } catch {
                $cleanupError = 'SPUN-CLEANUP: Temporary kubeconfig removal failed.'
                if (-not $result.Error) { $result.Error = $cleanupError }
                Add-SpunActivity $result.Activities validator cluster '' Failed $cleanupError 'PatchUpdaterSteps.ps1'
                $failure = [pscustomobject]@{ Data = [pscustomobject]@{ Reason = $cleanupError; ScriptName = 'PatchUpdaterSteps.ps1' } }
                $next = 'Results'
            }
        }
        if ($split) {
            # Only the current job's plan and evidence cross processes. Never export credentials or context.
            [pscustomobject]@{
                Next = $next
                Result = $result
                Manifest = $BuildManifest
                FinalUrlPending = $finalUrlPending
                VersionsObserved = $versionsObserved
            } | Export-Clixml -LiteralPath $TaskFile -Depth 60 -NoClobber -ErrorAction Stop
            return [pscustomobject]@{ Next = $next; Failure = $failure }
        }
    }

    if ($result.Error) {
        $result.OverallStatus = 'Failed'
    } elseif ($PlanOnly) {
        if (-not $plan.ManageIstio) { Set-SpunPreview @{ Deployments = @() } $plan $result }
    } else {
        $result.OverallStatus = 'Success'
    }
    if (-not $PlanOnly) {
        Complete-SpunActivities $result
        if ($result.OverallStatus -eq 'Success') {
            $result.OverallStatus = Get-SpunOverallStatus $result.Components
        }
    }
    $result.FinishedAtUtc = (Get-SpunNow).ToString('o')
    [pscustomobject]$result
}

function Set-SpunPreview {
    param($baseline, $plan, $result)
    foreach ($deployment in $baseline.Deployments) {
        if (-not $plan.ManageIstio) { break }
        $action = 'Skip'
        $reason = 'Sidecar already matches the observed managed patch build'
        if ($baseline.Istio.Revisions[0] -ne $plan.IstioTarget) {
            $action = 'Restart'
            $reason = 'Approved Istio canary migration'
        }
        elseif (-not (Test-SpunSidecarParity $deployment $baseline.Istio)) {
            if (-not $plan.SyncSidecars) {
                throw 'SPUN-ISTIO: Unchanged-revision sidecar mismatch requires a Patch run.'
            }
            $action = 'Restart'
            $reason = 'Sidecar patch synchronization required'
        }
        [void]$plan.Actions.Add([pscustomobject]@{
            Component = 'IstioDeployment'
            Resource = ($deployment.Namespace+'/'+$deployment.Deployment)
            Action = $action
            Target = $plan.IstioTarget
            Reason = $reason
        })
    }
    $result.OverallStatus = 'Planned'
    foreach ($key in $result.Components.Keys) {
        $result.Components[$key].Status = 'Skipped'
        $result.Components[$key].Reason = 'Read-only plan; no maintenance execution.'
    }
}

function Initialize-SpunInfrastructure {
    param($context, $Configuration, $BuildManifest, $result)
    $ExpectedBuildId = $result.BuildId
    $UpgradeScope = $result.UpgradeScope
    $EnvironmentType = $result.EnvironmentType
    $packageOnly = $BuildManifest.schemaVersion -eq '4.0'
    # Capture available before-state before readiness/PDB/HTTP checks can fail.
    $initialCluster = Get-SpunCluster $context
    if ($initialCluster.id -ne $result.ClusterResourceId) {
        throw 'SPUN-STATE: AKS identity changed during initial checks.'
    }
    $initialPools = @(Get-SpunPools $context)
    $result.Components.AKS.PreviousVersion = [string](Get-SpunValue $initialCluster 'currentKubernetesVersion' $initialCluster.kubernetesVersion)
    $result.PreviousPoolKubernetesVersions = @($initialPools | ForEach-Object {
        [pscustomobject]@{
            Pool = $_.name
            KubernetesVersion = Get-SpunValue $_ 'currentOrchestratorVersion' $_.orchestratorVersion
        }
    })
    $result.Components.NodeImage.PreviousVersion = @($initialPools | ForEach-Object {
        [pscustomobject]@{
            Pool = $_.name
            Mode = Get-SpunValue $_ 'mode'
            NodeCount = Get-SpunValue $_ 'count'
            OsSku = $_.osSKU
            NodeImageVersion = $_.nodeImageVersion
        }
    })

    $assessmentStarted = Get-SpunNow
    if ($packageOnly -and $EnvironmentType -eq 'Test') {
        $BuildManifest = Resolve-SpunTargets $context $initialCluster $BuildManifest $result.Workloads Test -UpgradeScope $UpgradeScope
    }
    $plan = Get-SpunMaintenancePlan $Configuration $BuildManifest $ExpectedBuildId -Context $context -Preview:$result.PlanOnly -AssessmentStarted $assessmentStarted
    $result.Plan = $plan
    if ($plan.ManageNodeImages) {
        $result.NodeImageResults = @($initialPools | ForEach-Object {
            [pscustomobject]@{
                Pool = $_.name
                Status = 'Skipped'
                Reason = 'Maintenance did not reach this pool.'
                PreviousVersion = $_.nodeImageVersion
                NewVersion = $null
            }
        })
    }
    if ($plan.Status -ne 'Ready') {
        throw $plan.Reason
    }
    Connect-SpunCluster $context
    Invoke-SpunPreflight $context $plan

    if (-not $plan.ManageIstio) { $result.Components.Istio.Reason = "Excluded by upgrade scope $UpgradeScope." }
    return $BuildManifest
}

function Invoke-SpunIstioStep {
    param($context, $plan, $result, $BuildManifest, $TestValidation, $packageOnly)
    $EnvironmentType = $result.EnvironmentType
    $PlanOnly = $result.PlanOnly
    try {
        $discover = $packageOnly -and $EnvironmentType -eq 'Test'
        Set-SpunMeshTarget $context $plan $result -Discover:$discover -Preview:$PlanOnly
        $baseline = Get-SpunMeshBaseline $context $plan
        $result.Components.Istio.PreviousVersion = $baseline.Istio
        if ($baseline.Istio.Enabled) {
            $installedRevision = $baseline.Istio.Revisions[0]
            $expected = Get-SpunValue $BuildManifest.targets 'istioImages'
            if ($EnvironmentType -eq 'Production') {
                $expected = $TestValidation.Components.Istio.NewVersion
                if (-not $expected -or $expected.Revisions[0] -ne $plan.IstioTarget) {
                    throw 'SPUN-TEST: Observed Test Istio revision does not match the validated target.'
                }
            } elseif ($discover -and $installedRevision -eq $plan.IstioTarget) {
                $expected = $baseline.Istio
            }
            if ($installedRevision -eq $plan.IstioTarget) {
                Assert-SpunExpectedIstio $baseline.Istio $expected
            } else {
                Assert-SpunMeshConfig $context $installedRevision $plan.IstioTarget
            }
            if (-not $PlanOnly) {
                Invoke-SpunIstioPatchUpdater $context $plan $baseline $expected $result
                Assert-SpunIstioStable $context
                Set-SpunObservedIstio $context $result
                Assert-SpunExpectedIstio $result.Components.Istio.NewVersion $expected
                foreach ($deployment in $result.Components.Istio.NewVersion.Workloads) {
                    if (-not (Test-SpunSidecarParity $deployment $context.IstioTarget)) {
                        throw 'SPUN-ISTIO: Final deployment readiness or sidecar parity failed.'
                    }
                }
            }
        } else {
            $result.Components.Istio.NewVersion = $baseline.Istio
            $result.Components.Istio.Reason = 'Managed Istio is not enabled.'
        }
    } catch {
        if ($PlanOnly) { throw }
        Save-SpunComponentFailure $result 'Istio' '' $_
        $result.Components.Istio.Status = 'Failed'
        $result.Components.Istio.Reason = $_.Exception.Message
        try { Set-SpunObservedIstio $context $result } catch {
            Add-SpunEvidence $result 'Observation' 'Istio' 'Unavailable' $_.Exception.Message
        }
    }

    if ($PlanOnly) { Set-SpunPreview $baseline $plan $result }
}

function Assert-SpunFinalPools {
    param($context, $plan, $result)
    $finalPools = @(Get-SpunPools $context)
    $actualPoolNames = ($finalPools.name | Sort-Object) -join ','
    $plannedPoolNames = ($plan.Pools.Name | Sort-Object) -join ','
    if ($actualPoolNames -ne $plannedPoolNames) {
        throw 'SPUN-TOPOLOGY: Node pools changed during maintenance.'
    }
    $planeFailed = $result.Evidence | Where-Object Stage -eq 'ControlPlaneFailure'
    if (-not $planeFailed -and $result.Components.AKS.NewVersion -ne $plan.KubernetesTarget) {
        throw 'SPUN-AKS: Final Kubernetes versions differ from the assessed target.'
    }
    foreach ($pool in $plan.Pools) {
        $observed = $result.PoolKubernetesVersions | Where-Object Pool -eq $pool.Name
        $verifiedPool = $result.Evidence | Where-Object { $_.Resource -eq $pool.Name -and $_.Stage -eq 'PoolKubernetes' -and $_.Outcome -eq 'Verified' }
        if (($verifiedPool -or -not $result.Error) -and $observed.KubernetesVersion -ne $pool.TargetKubernetes) {
            throw 'SPUN-AKS: Final pool version differs from the assessed target.'
        }
        $nodeImage = $null
        $verifiedImage = $result.Evidence | Where-Object { $_.Resource -eq $pool.Name -and $_.Stage -eq 'NodeImage' -and $_.Outcome -eq 'Verified' }
        if ($verifiedImage) { $nodeImage = $verifiedImage.Data }
        if (-not $observed.KubernetesVersion -or -not (Test-SpunNodes $context $pool.Name $nodeImage $observed.KubernetesVersion)) {
            $context.CheckPool = $pool.Name
            $context.CheckComponent = $pool.Mode.ToLowerInvariant()+'nodepool'
            throw 'SPUN-NODE: Final node readiness or version validation failed.'
        }
    }
}

function Show-SpunPlannedStep {
    param($plan, $step)
    # Use the recorded assessment. A preview never calls an upgrade command.
    $component = 'AKS'
    if ($step -like '*Image') { $component = 'NodeImage' }
    $resources = @($plan.Pools | Where-Object Mode -eq ($step -replace 'AKS$|Image$','') | ForEach-Object Name)
    if ($step -eq 'ControlPlane') { $resources = @('ControlPlane') }
    foreach ($item in $plan.Actions) {
        if ($item.Component -eq $component -and $item.Resource -in $resources) {
            Write-Host "SPUN preview: $($item.Resource) $($item.Action) $($item.Current) -> $($item.Target)"
        }
    }
}
