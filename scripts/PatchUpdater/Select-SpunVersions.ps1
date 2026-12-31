# Test only. Production gets the exact Kubernetes and Istio targets from successful Test evidence.
function Get-SpunStableTarget {
    param($Context, [string]$Location, [version]$Current)

    # The cluster upgrade list alone cannot tell us the newest regional minor.
    $catalog = Invoke-SpunAz $Context @('aks', 'get-versions', '--location', $Location)
    $versions = $catalog
    if ($catalog -isnot [array]) { $versions = Get-SpunValue $catalog 'values' $catalog }
    $minors = foreach ($entry in $versions) {
        if ((Get-SpunValue $entry 'isPreview' $false) -eq $true) { continue }
        $plans = @(Get-SpunValue (Get-SpunValue $entry 'capabilities') 'supportPlan' @())
        if ($plans.Count -and 'KubernetesOfficial' -notin $plans) { continue }
        $number = [string](Get-SpunValue $entry 'version')
        if ($number -notmatch '^\d+\.\d+(\.\d+)?$') { continue }
        $version = [version]$number
        if ($version.Major -eq $Current.Major) { $version.Minor }
    }
    $latest = $minors | Sort-Object -Descending | Select-Object -First 1
    if ($null -eq $latest -or ($latest - 1) -notin $minors) {
        throw 'SPUN-ASSESSMENT: Cannot establish the regional stable minor from the AKS version catalog.'
    }

    $stableMinor = $latest - 1
    if ($Current.Minor -gt $stableMinor) {
        Write-Host "SPUN: Kubernetes $Current is ahead of stable. Keeping the installed version."
        return $Current.ToString()
    }

    # Follow the supported path one minor at a time. Never use a preview or a downgrade.
    $nextMinor = [Math]::Min($stableMinor, $Current.Minor + 1)
    $profile = Invoke-SpunAz $Context @('aks', 'get-upgrades', '--resource-group', $Context.ResourceGroup, '--name', $Context.ClusterName)
    $plane = Get-SpunValue $profile 'controlPlaneProfile'
    if (-not $plane -or -not $plane.PSObject.Properties['upgrades']) {
        throw 'SPUN-ASSESSMENT: Missing AKS control plane upgrade list.'
    }
    $eligible = foreach ($item in $plane.upgrades) {
        if ((Get-SpunValue $item 'isPreview' $false) -eq $true) { continue }
        $number = [string](Get-SpunValue $item 'kubernetesVersion' (Get-SpunValue $item 'orchestratorVersion'))
        if ($number -notmatch '^\d+\.\d+\.\d+$') { throw 'SPUN-ASSESSMENT: Invalid AKS upgrade entry.' }
        $candidate = [version]$number
        if ($candidate.Major -eq $Current.Major -and $candidate.Minor -le $nextMinor -and $candidate -gt $Current) {
            $candidate
        }
    }
    $target = $eligible | Sort-Object -Descending | Select-Object -First 1
    if ($target) { return $target.ToString() }
    if ($Current.Minor -lt $stableMinor) {
        throw 'SPUN-ASSESSMENT: AKS offers no supported step toward stable. Check the cluster upgrade profile.'
    }
    return $Current.ToString()
}

# Call only in the Istio step. Preview uses the versions installed today.
function Set-SpunMeshTarget {
    param($Context, $Plan, $Result, [switch]$Discover, [switch]$Preview)
    if ($Preview) {
        $cluster = Get-SpunCluster $Context
    } else {
        $cluster = Get-SpunRunningCluster $Context $Result 'Istio'
    }
    $aks = [string](Get-SpunValue $cluster 'currentKubernetesVersion' $cluster.kubernetesVersion)
    $installed = [string](Get-SpunInstalledRevision $cluster)
    if ($installed -ne $Plan.InstalledIstio) {
        throw 'SPUN-ISTIO-DRIFT: The installed Istio revision changed.'
    }

    if ($Plan.Mode -eq 'Patch' -and $installed -ne $Plan.IstioTarget) {
        throw 'SPUN-VERSION: Patch cannot change Istio revision or enable/disable the add-on.'
    }
    if ([bool]$installed -ne [bool]$Plan.IstioTarget) {
        throw 'SPUN-COMPATIBILITY: Enabling or disabling managed Istio is outside maintenance scope.'
    }
    if (-not $installed) { return }

    # Azure supplies the upgrade path for this cluster. Test advances one
    # supported step. Production can only use the revision verified in Test.
    Add-SpunEvidence $Result 'IstioBaseline' $installed 'Observed' $aks
    $action = $Plan.Actions | Where-Object Component -eq 'Istio'
    $summary = "Running AKS $aks. Current Istio revision $installed."
    $action.Reason = "$summary Upgrade availability was not checked because the target revision is already installed."
    $desired = $Plan.IstioTarget
    if ($Discover -or $desired -ne $installed) {
        $action.Reason = "$summary Upgrade availability could not be determined."
        $offered = @(Get-SpunOfferedMeshTargets $Context $Result)
        $newer = @(Get-SpunNewerMeshRevisions $installed $offered | Sort-Object Version)
        if ($newer.Count) {
            $action.Reason = "$summary Upgrade available to $($newer[0].Revision)."
        } else {
            $action.Reason = "$summary No newer supported Istio revision is available."
        }
        if ($Discover) {
            $desired = $installed
            if ($newer.Count) { $desired = $newer[0].Revision }
        } elseif ($desired -notin @($newer | ForEach-Object { $_.Revision })) {
            throw "SPUN-ISTIO: Test revision $desired is not offered by this cluster on AKS $aks. Istio unchanged."
        }
    }

    $Plan.IstioTarget = $desired
    $action.Target = $desired
    $action.Action = if ($desired -eq $installed) { 'CheckSidecars' } else { 'Upgrade' }
}

function Get-SpunNewerMeshRevisions {
    param($Installed, $Offered)
    if ($Installed -notmatch '^asm-(\d+)-(\d+)$') { throw 'SPUN-ASSESSMENT: Invalid installed Istio revision.' }
    $current = [version]::new([int]$Matches[1], [int]$Matches[2])
    foreach ($revision in ($Offered | Sort-Object -Unique)) {
        if ([string]::IsNullOrWhiteSpace($revision)) { continue }
        if ($revision -notmatch '^asm-(\d+)-(\d+)$') { throw 'SPUN-ASSESSMENT: Invalid offered Istio revision.' }
        $version = [version]::new([int]$Matches[1], [int]$Matches[2])
        if ($version -gt $current) {
            [pscustomobject]@{ Revision = $revision; Version = $version }
        }
    }
}
