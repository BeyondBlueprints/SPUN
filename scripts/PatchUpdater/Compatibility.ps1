function Get-SpunProfileBody {
    param($Profile)
    Get-SpunValue $Profile 'properties' $Profile
}

function Assert-SpunKubernetesPath {
    param([string]$Current, [string]$Target, [string]$Mode, [switch]$PoolPlan)
    if ($Current -notmatch '^\d+\.\d+\.\d+$' -or $Target -notmatch '^\d+\.\d+\.\d+$') {
        throw 'SPUN-VERSION: Full Kubernetes major.minor.patch versions are required.'
    }
    $from = [version]$Current
    $to = [version]$Target
    $minorSteps = $to.Minor - $from.Minor
    $patchOnly = $Mode -notin @('Auto', 'Upgrade')
    if ($to -lt $from -or $to.Major -ne $from.Major -or ($patchOnly -and $minorSteps -gt 0) -or
        (-not $PoolPlan -and $minorSteps -gt 1)) {
        throw 'SPUN-VERSION: Downgrade, wrong operation mode or more than one minor hop.'
    }
}

# A pool may need several upgrades. Each submission must stay within one minor.
function Get-SpunPoolStep {
    param($Profile, [string]$PoolName, [version]$Current, [version]$Target, [string]$Mode)
    $next = $Target
    if ($Target.Minor -gt $Current.Minor + 1) {
        $next = $null
        $body = Get-SpunProfileBody $Profile
        foreach ($offer in @(Get-SpunValue $body 'upgrades' @())) {
            if (Get-SpunValue $offer 'isPreview' $false) { continue }
            $number = [string](Get-SpunValue $offer 'kubernetesVersion' (Get-SpunValue $offer 'orchestratorVersion'))
            if ($number -notmatch '^\d+\.\d+\.\d+$') { continue }
            $candidate = [version]$number
            if ($candidate.Major -eq $Current.Major -and $candidate.Minor -eq $Current.Minor + 1 -and $candidate -gt $next) {
                $next = $candidate
            }
        }
        if (-not $next) {
            throw "SPUN-VERSION: Pool $PoolName has no supported next minor from $Current toward $Target."
        }
    } elseif (-not (Test-SpunKubernetesOffered $Profile $Target.ToString())) {
        throw "SPUN-VERSION: Pool $PoolName cannot use the exact assessed target $Target from $Current."
    }
    Assert-SpunKubernetesPath $Current $next $Mode
    return $next.ToString()
}

function Test-SpunKubernetesOffered {
    param($Profile, [string]$Target)
    $body = Get-SpunProfileBody $Profile
    foreach ($candidate in @(Get-SpunValue $body 'upgrades' @())) {
        $version = [string](Get-SpunValue $candidate 'kubernetesVersion' (Get-SpunValue $candidate 'orchestratorVersion'))
        if ($version -eq $Target -and (Get-SpunValue $candidate 'isPreview' $false) -ne $true) { return $true }
    }
    return $false
}

function Get-SpunOfferedMeshTargets {
    param($Context, $Result)
    $response = Invoke-SpunAz $Context @('aks', 'mesh', 'get-upgrades', '--resource-group', $Context.ResourceGroup, '--name', $Context.ClusterName)
    # Preserve the cluster response before checking, filtering or sorting the offers.
    if ($Result) { Add-SpunEvidence $Result 'IstioUpgradeOffer' 'ManagedMesh' 'Observed' $response }
    $body = Get-SpunProfileBody $response
    if ($null -eq $body -or -not $body.PSObject.Properties['upgrades']) {
        throw 'SPUN-ISTIO: az aks mesh get-upgrades returned no upgrades field.'
    }
    @(Get-SpunValue $body 'upgrades')
}
