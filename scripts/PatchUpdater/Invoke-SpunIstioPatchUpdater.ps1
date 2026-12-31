function Invoke-SpunIstioPatchUpdater {
    param($Context, $Plan, $Baseline, $ExpectedImages, $Result)
    $targetRevision = $Plan.IstioTarget
    $source = $Baseline.Istio.Revisions[0]
    # Preserve the observed mesh and deployment builds before Istio work starts.
    $Result.Components.Istio.PreviousVersion = $Baseline.Istio
    if ($source -eq $targetRevision) {
        Sync-SpunSidecars $Context $source $ExpectedImages $Plan $Result
        return
    }
    $changedNamespaces = New-Object 'Collections.Generic.List[object]'
    $touchedWorkloads = New-Object 'Collections.Generic.List[object]'
    $startAttempted = $false
    $completionAttempted = $false
    $Context.IstioTarget = $null # Two revisions are intentional only inside this canary workflow.
    try {
        Assert-SpunTime $Context -Mutation
        $startAttempted = $true
        Invoke-SpunAzureOperation $Context @('aks', 'mesh', 'upgrade', 'start', '--resource-group', $Context.ResourceGroup,
            '--name', $Context.ClusterName, '--revision', $targetRevision, '--no-wait') $Result -Stage 'IstioStart'
        [void](Wait-SpunMeshRevision $Context $source)
        $target = Wait-SpunMeshRevision $Context $targetRevision
        # A minor revision API does not pin arbitrary managed patch builds. Reject
        # different actual builds before application migration in Production.
        Assert-SpunExpectedIstio $target $ExpectedImages
        # Move the namespace label once, then restart its deployments one at a time.
        foreach ($workload in $Context.Workloads) {
            Assert-SpunCanaryImageStable $Context $target
            $namespaceState = @($Baseline.Namespaces | Where-Object Namespace -eq $workload.namespace)[0]
            if ($namespaceState.Namespace -notin @($changedNamespaces | ForEach-Object { $_.Namespace })) {
                [void]$changedNamespaces.Add($namespaceState) # Include failed/uncertain label mutations in recovery.
                Set-SpunNamespaceRevision $Context $namespaceState.Namespace $targetRevision @($namespaceState.Label)
            }
            [void]$touchedWorkloads.Add($workload)
            Restart-SpunDeployment $Context $workload $target -Canary
            Add-SpunEvidence $Result 'IstioCanaryWorkload' "$($workload.namespace)/$($workload.deployment)" 'Success' $target.SidecarImage
        }

        # Keep the old control plane until every workload is accounted for.
        $states = @()
        foreach ($workload in $Context.Workloads) {
            $state = Get-SpunDeploymentState $Context $workload
            if (-not (Test-SpunSidecarParity $state $target)) {
                throw 'SPUN-ISTIO: Deployment readiness or sidecar identity changed before canary completion.'
            }
            $states += $state
        }
        Assert-SpunCanaryScope $Context $states
        Assert-SpunCanaryImageStable $Context $target
        [void](Wait-SpunMeshRevision $Context $source)
        Assert-SpunExpectedIstio (Wait-SpunMeshRevision $Context $targetRevision) $target
        Assert-SpunTime $Context -Mutation
        $completionAttempted = $true # A timed-out completion may already have removed the old plane.
        Invoke-SpunAzureOperation $Context @('aks', 'mesh', 'upgrade', 'complete', '--resource-group', $Context.ResourceGroup,
            '--name', $Context.ClusterName, '--yes', '--no-wait') $Result -Stage 'IstioComplete'
        Wait-SpunCondition $Context {
            $revisions = @(Get-SpunInstalledRevision (Get-SpunCluster $Context) -AllowCanary)
            return ($revisions.Count -eq 1 -and $revisions[0] -eq $targetRevision)
        } 'completed Istio canary'
        $Context.IstioTarget = Wait-SpunMeshRevision $Context $targetRevision
        Assert-SpunExpectedIstio $Context.IstioTarget $target
        $Result.Components.Istio.Status = 'Success'
        $Result.Components.Istio.Reason = 'Canary completed and the Istio revision, control plane, gateways and workload sidecars were verified.'
    } catch {
        if ($startAttempted -and -not $completionAttempted) {
            try {
                Restore-SpunCanary $Context $Baseline $changedNamespaces $touchedWorkloads $targetRevision $Result
            } catch {
                $Result.Recovery = 'Istio rollback incomplete or unsafe. Check the recovery evidence in ADO.'
                Add-SpunEvidence $Result 'IstioRollback' $Context.ClusterName 'Failed' $_.Exception.Message
            }
        } elseif ($completionAttempted) {
            $Result.Recovery = 'Completion was submitted; inspect actual Azure state before recovery. No automatic downgrade attempted.'
        }
        throw
    }
}

# A patch keeps the installed revision. Only restart deployments with a different sidecar.
function Sync-SpunSidecars {
    param($Context, $source, $ExpectedImages, $Plan, $Result)
    Assert-SpunIstioStable $Context
    $target = Wait-SpunMeshRevision $Context $source
    Assert-SpunExpectedIstio $target $ExpectedImages
    $restarted = 0
    foreach ($workload in $Context.Workloads) {
        $state = Get-SpunDeploymentState $Context $workload
        Assert-SpunSidecarTarget $state $target.SidecarImage
        if (-not (Test-SpunSidecarParity $state $target)) {
            # Upgrade mode with an unchanged revision is a verified no-op.
            if (-not $Plan.SyncSidecars) {
                throw 'SPUN-ISTIO: Unchanged-revision sidecar mismatch requires a Patch run.'
            }
            Add-SpunEvidence $Result 'BeforeIstioSidecar' "$($workload.namespace)/$($workload.deployment)" 'Recorded' $state.Images
            Restart-SpunDeployment $Context $workload $target
            $restarted++
            Add-SpunEvidence $Result 'IstioSidecar' "$($workload.namespace)/$($workload.deployment)" 'Success' $target.SidecarImage
        }
    }
    $Result.Components.Istio.Status = 'Skipped'
    $Result.Components.Istio.Reason = ''
    if ($restarted) {
        $Result.Components.Istio.Status = 'Success'
        $Result.Components.Istio.Reason = 'Allow-listed sidecars synchronized.'
    }
}
