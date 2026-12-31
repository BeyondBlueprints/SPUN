function Set-SpunNamespaceRevision {
    param($Context, [string]$Namespace, [string]$Label, [string[]]$ExpectedLabels)
    Assert-SpunTime $Context -Mutation
    $live = Invoke-SpunKubectl $Context @('get', 'namespace', $Namespace)
    $current = [string](Get-SpunValue (Get-SpunValue $live.metadata 'labels') 'istio.io/rev')
    $resourceVersion = [string](Get-SpunValue $live.metadata 'resourceVersion')
    if (-not $resourceVersion -or $current -notin $ExpectedLabels) {
        throw 'SPUN-ISTIO: Namespace injection changed after pre-flight; refusing to overwrite it.'
    }
    Assert-SpunTime $Context -Mutation
    [void](Invoke-SpunKubectl $Context @('label', 'namespace', $Namespace, "istio.io/rev=$Label", '--overwrite', '--resource-version', $resourceVersion) -NoJson)
    $read = Invoke-SpunKubectl $Context @('get', 'namespace', $Namespace)
    if ((Get-SpunValue (Get-SpunValue $read.metadata 'labels') 'istio.io/rev') -ne $Label) {
        throw 'SPUN-ISTIO: Namespace revision label verification failed.'
    }
}

function Assert-SpunMeshConfig {
    param($Context, [string]$Source, [string]$Target)
    $sourceName = "istio-shared-configmap-$Source"
    $targetName = "istio-shared-configmap-$Target"
    $exists = Invoke-SpunKubectl $Context @('get', 'configmap', $sourceName, '-n', 'aks-istio-system', '--ignore-not-found', '-o', 'name') -NoJson
    if ($exists) {
        $targetExists = Invoke-SpunKubectl $Context @('get', 'configmap', $targetName, '-n', 'aks-istio-system', '--ignore-not-found', '-o', 'name') -NoJson
        if (-not $targetExists) {
            throw 'SPUN-ISTIO: A reviewed target-revision MeshConfig is required before starting the canary.'
        }
    }
}

function Wait-SpunMeshRevision {
    param($Context, [string]$Revision)
    Wait-SpunCondition $Context {
        $meshState = Get-SpunIstioState $Context -Revision $Revision
        return ($meshState.Ready -and $meshState.Consistent)
    } "Istio $Revision control-plane and gateway readiness"
    Get-SpunIstioState $Context -Revision $Revision
}

function Assert-SpunCanaryImageStable {
    param($Context, $Target)
    $observed = Get-SpunIstioState $Context -Revision $Target.Revisions[0]
    Assert-SpunExpectedIstio $observed $Target
}

function Restart-SpunDeployment {
    param($Context, $Workload, $Target, [switch]$Canary)
    Assert-SpunIstioStable $Context
    if ($Canary) { Assert-SpunCanaryImageStable $Context $Target }
    $readyTarget = Wait-SpunMeshRevision $Context $Target.Revisions[0]
    Assert-SpunExpectedIstio $readyTarget $Target
    Assert-SpunTime $Context -Mutation
    [void](Invoke-SpunKubectl $Context @('rollout', 'restart', ('deployment/'+$Workload.deployment), '-n', $Workload.namespace) -NoJson)
    Wait-SpunCondition $Context {
        if ($Canary) { Assert-SpunCanaryImageStable $Context $Target }
        Test-SpunSidecarParity (Get-SpunDeploymentState $Context $Workload) $Target
    } "rollout and sidecar parity for $($Workload.namespace)/$($Workload.deployment)"
}

function Restore-SpunCanary {
    param($Context, $Baseline, $ChangedNamespaces, $TouchedWorkloads, [string]$TargetRevision, $Result)
    $Context = New-SpunRecoveryContext $Context
    # This is the revision verified against live AKS at Istio entry.
    # Recovery stays in the same canary and does not select versions again.
    $original = $Baseline.Istio.Revisions[0]
    $Context.IstioTarget = $null
    Assert-SpunTime $Context -Mutation
    Wait-SpunAzureIdle $Context -AllowFailed -Result $Result
    $installed = @(Get-SpunInstalledRevision (Get-SpunCluster $Context) -AllowCanary)
    if ($installed.Count -eq 1 -and $installed[0] -eq $original) {
        if ($TouchedWorkloads.Count -gt 0) {
            throw 'SPUN-ROLLBACK: Original plane is restored but applications need operator reconciliation.'
        }
        $Result.Recovery = 'Only the original revision was observed. No rollback operation was submitted.'
        return
    }
    if ($original -notin $installed -or $TargetRevision -notin $installed) {
        throw 'SPUN-ROLLBACK: Unexpected revision state; automatic recovery stopped.'
    }
    $old = Wait-SpunMeshRevision $Context $original
    foreach ($ns in $ChangedNamespaces) {
        Set-SpunNamespaceRevision $Context $ns.Namespace $ns.Label @($TargetRevision, $ns.Label)
    }
    $errors = New-Object 'Collections.Generic.List[string]'
    foreach ($workload in $TouchedWorkloads) {
        try {
            Restart-SpunDeployment $Context $workload $old -Canary
        }
        catch {
            [void]$errors.Add("$($workload.namespace)/$($workload.deployment): $($_.Exception.Message)")
        }
    }
    if ($errors.Count) {
        throw "SPUN-ROLLBACK: Workload recovery incomplete; canary retained. $($errors -join '; ')"
    }
    # Do not remove a plane if a workload not restored by this run still needs it.
    $states = @()
    foreach ($workload in $Context.Workloads) {
        $states += Get-SpunDeploymentState $Context $workload
    }
    Assert-SpunCanaryScope $Context $states
    foreach ($state in $states) {
        if (-not (Test-SpunSidecarParity $state $old)) {
            throw 'SPUN-ROLLBACK: A workload still needs the target plane; canary retained.'
        }
    }
    Assert-SpunTime $Context -Mutation
    Invoke-SpunAzureOperation $Context @('aks', 'mesh', 'upgrade', 'rollback', '--resource-group', $Context.ResourceGroup,
        '--name', $Context.ClusterName, '--yes', '--no-wait') $Result -Stage 'IstioRollback'
    Wait-SpunCondition $Context {
        $revisions = @(Get-SpunInstalledRevision (Get-SpunCluster $Context) -AllowCanary)
        return ($revisions.Count -eq 1 -and $revisions[0] -eq $original)
    } 'original Istio revision after rollback'
    $restored = Wait-SpunMeshRevision $Context $original
    Assert-SpunExpectedIstio $restored $old
    $Result.Components.Istio.NewVersion = $restored
    $Result.Recovery = 'Istio rollback completed. The original revision was restored.'
    Add-SpunEvidence $Result 'IstioRollback' $Context.ClusterName 'Success' $original
}
