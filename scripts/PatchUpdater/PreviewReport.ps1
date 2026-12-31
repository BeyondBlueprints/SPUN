# Project a saved Test assessment into the existing log schema, in memory only.
function ConvertTo-SpunPreviewReport {
    param($Result)
    if ($Result.PlanOnly -isnot [bool] -or -not $Result.PlanOnly -or $Result.EnvironmentType -ne 'Test' -or
        $Result.OverallStatus -notin 'Planned','Failed') {
        throw 'Expected a manual Test plan.'
    }
    $report = $Result.PSObject.Copy()
    $report | Add-Member NoteProperty Mode PlanOnly -Force
    $rows = [Collections.ArrayList]::new()
    $report.Activities = $rows
    foreach ($check in $Result.Activities) {
        if ($check.SPUNOperation -ne 'validator') { throw 'Unexpected maintenance activity in a preview.' }
        [void]$rows.Add($check)
    }
    if ($Result.OverallStatus -eq 'Failed') {
        if (-not ($rows | Where-Object Status -eq 'Failed')) {
            # Istio discovery records the error on the component instead of a validator row.
            if ($Result.Components.Istio.Status -ne 'Failed') { throw 'Missing failure evidence in Test plan.' }
            $reason = $Result.Components.Istio.Reason
            if (Get-SpunValue $Result 'Evidence' @() | Where-Object Stage -eq 'IstioBaseline') {
                $assessment = $Result.Plan.Actions | Where-Object Component -eq 'Istio'
                $reason = $assessment.Reason+' '+$reason
            }
            $actions = Get-SpunValue (Get-SpunValue $Result 'Plan') 'Actions' @()
            $mesh = $actions | Where-Object Component -eq 'Istio'
            Add-SpunActivity $rows patchupdater istio '' Failed $reason $Result.FailureScript -Timing (Get-SpunValue $mesh 'Timing' $Result)
        }
        return $report
    }
    if ($Result.Plan.Status -ne 'Ready' -or -not $Result.Plan.Actions) { throw 'Incomplete Test plan.' }
    # A successful preview reports each assessment once. Skip actions can mean "already current".
    foreach ($item in $Result.Plan.Actions) {
        if ($item.Component -eq 'IstioDeployment') { continue }
        $pool = ''
        switch ($item.Component) {
            'AKS' {
                $selected = $Result.Plan.ManageAKS
                $component = 'cluster'
                if ($item.Resource -ne 'ControlPlane') {
                    $pool = $item.Resource
                    $role = ($Result.Plan.Pools | Where-Object Name -eq $pool).Mode
                    if ($role -notin 'System','User') { throw 'Unknown pool role.' }
                    $component = $role.ToLowerInvariant() + 'nodepool'
                }
            }
            'NodeImage' {
                $selected = $Result.Plan.ManageNodeImages
                $component = 'nodeos'
                $pool = $item.Resource
            }
            'Istio' {
                $selected = $Result.Plan.ManageIstio -and $item.Current
                $component = 'istio'
            }
            default { throw 'Unknown plan component.' }
        }
        $reason = $item.Reason
        $status = if ($selected) { 'Success' } else { 'Skipped' }
        switch ($item.Action) {
            'Upgrade' {
                $reason = "Proposed version $($item.Target). No upgrade was performed."
                if ($item.Component -eq 'Istio') { $reason = $item.Reason+' '+$reason }
                if ($item.Component -eq 'AKS' -and $pool -and ([version]$item.Target).Minor -gt ([version]$item.Current).Minor + 1) {
                    $reason += ' Multiple pool steps required. Azure offers are checked at each step.'
                }
            }
            'CheckSidecars' {
                $restarts = @($Result.Plan.Actions | Where-Object { $_.Component -eq 'IstioDeployment' -and $_.Action -eq 'Restart' })
                if ($restarts.Count) { $reason += " Planned deployment restarts: $($restarts.Count)." }
            }
            'Assess' {
                # The offer is unavailable until the pool reaches the new AKS version.
                $status = 'Skipped'
                $reason = 'Node OS image assessment deferred until after the AKS upgrade.'
            }
            'Skip' { }
            default { throw 'Unknown plan action.' }
        }
        # A proposed version has never been installed by this run.
        Add-SpunActivity $rows patchupdater $component $pool $status $reason 'Get-SpunMaintenancePlan.ps1' $item.Current $item.Current -Timing (Get-SpunValue $item 'Timing' $Result)
    }
    return $report
}
