# Only Test selects versions. Production receives the successful Test snapshot.
function Resolve-SpunTargets {
    param($Context, $Cluster, $Package, $Workloads, $EnvironmentType, $TestValidation, $UpgradeScope = 'Full')
    if ($EnvironmentType -eq 'Production') {
        $targets = Get-SpunValidatedTargets $TestValidation
    } else {
        $current = [string](Get-SpunValue $Cluster 'currentKubernetesVersion' $Cluster.kubernetesVersion)
        $aks = $current
        if ($UpgradeScope -in @('Full','AKSVersion')) {
            $aks = Get-SpunStableTarget $Context $Cluster.location $current
        }
        $revision = ''
        if ($UpgradeScope -in @('Full','Istio')) {
            $revision = (Get-SpunInstalledRevision $Cluster -AllowCanary) -join ','
        }
        $targets = [pscustomobject]@{kubernetes=$aks; istioRevision=[string]$revision; istioImages=$null}
    }
    # The existing planning functions also support explicit standalone Patch and Upgrade requests.
    [pscustomobject]@{
        schemaVersion = '3.0'
        buildId = $Package.buildId
        sourceCommit = $Package.sourceCommit
        moduleVersion = $Package.moduleVersion
        mode = 'Auto'
        upgradeScope = $UpgradeScope
        targets = $targets
        workloads = @($Workloads)
        moduleFiles = $Package.moduleFiles
    }
}

function Get-SpunValidatedTargets {
    param($Validation)
    $plan = Get-SpunValue $Validation 'Plan'
    $aks = [string](Get-SpunValue $plan 'KubernetesTarget')
    $pools = @(Get-SpunValue $Validation 'PoolKubernetesVersions' @())
    $expectedPools = @((Get-SpunValue $plan 'Pools' @()) | ForEach-Object { $_.Name } | Sort-Object)
    $aksSelected = (Get-SpunValue $Validation 'UpgradeScope' 'Full') -in @('Full','AKSVersion')
    if ($aks -notmatch '^\d+\.\d+\.\d+$' -or -not $pools.Count -or $pools.Count -ne $expectedPools.Count -or
        ($expectedPools -join ',') -ne (($pools.Pool | Sort-Object -Unique) -join ',') -or
        @($pools | Where-Object { -not $_.KubernetesVersion -or ($aksSelected -and $_.KubernetesVersion -ne $aks) }).Count) {
        throw 'SPUN-TEST: Missing or inconsistent Test pool AKS Versions.'
    }
    if ((Get-SpunValue $Validation 'UpgradeScope' 'Full') -notin @('Full','Istio')) {
        return [pscustomobject]@{kubernetes=$aks; istioRevision=''; istioImages=$null}
    }
    $mesh = $Validation.Components.Istio.NewVersion
    $revision = [string]$plan.IstioTarget
    if ($null -eq $mesh -or $mesh.Enabled -ne [bool]$revision -or
        ($mesh.Revisions -join ',') -ne $revision -or -not $mesh.Ready -or -not $mesh.Consistent) {
        throw 'SPUN-TEST: Test Istio state does not match the validated plan.'
    }
    if ($mesh.Enabled) {
        foreach ($key in @('IstiodImages','GatewayImages','IstiodImageIds','GatewayImageIds')) {
            if (@($mesh.$key).Count -ne 1 -or -not $mesh.$key[0]) { throw 'SPUN-TEST: Missing Test Istio image identity.' }
        }
    }
    [pscustomobject]@{kubernetes=$aks; istioRevision=$revision; istioImages=$mesh}
}
