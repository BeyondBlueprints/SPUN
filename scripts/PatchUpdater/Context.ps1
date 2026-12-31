function New-SpunContext {
    param($Configuration, [datetime]$DeadlineUtc, [switch]$SkipUrl)
    foreach ($key in @('subscriptionId', 'resourceGroup', 'clusterName')) {
        if ([string]::IsNullOrWhiteSpace([string](Get-SpunValue $Configuration $key))) {
            throw "SPUN-CONFIG: $key is required."
        }
    }
    $uri = $null
    $url = Get-SpunValue $Configuration applicationUrl
    if (-not $SkipUrl -and (-not [uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -notin @('http', 'https') -or $uri.UserInfo)) {
        $failure = [ArgumentException]::new('SPUN-CONFIG: Invalid application URL.')
        $failure.Data['Component'] = 'appurlcheck'
        throw $failure
    }
    [pscustomobject]@{
        SubscriptionId = $Configuration.subscriptionId
        ResourceGroup = $Configuration.resourceGroup
        ClusterName = $Configuration.clusterName
        ApplicationUrl = $url
        SkipUrl = [bool]$SkipUrl
        RollbackReserveMinutes = Get-SpunValue $Configuration rollbackReserveMinutes 0
        DeadlineUtc = $DeadlineUtc.ToUniversalTime()
        KubeconfigPath = Join-Path ([IO.Path]::GetTempPath()) ('spun-' + [guid]::NewGuid().ToString('N') + '.yaml')
        Workloads = @(Get-SpunValue $Configuration 'istioWorkloads' @())
        OperationJournalPath = Get-SpunValue $Configuration 'operationJournalPath'
        IstioTarget = $null
        Activities = $null
        CheckComponent = 'cluster'
        CheckPool = ''
        CheckStage = 'Preflight'
        Connected = $false
    }
}

function Connect-SpunCluster {
    param($Context)
    foreach ($tool in @('az', 'kubectl', 'kubelogin')) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "SPUN-TOOLS: $tool is missing."
        }
    }
    [void](Invoke-SpunAz $Context @('aks', 'get-credentials', '--resource-group', $Context.ResourceGroup,
        '--name', $Context.ClusterName, '--file', $Context.KubeconfigPath, '--overwrite-existing') -NoJson)
    [void](Invoke-SpunCommand $Context kubelogin @('convert-kubeconfig', '-l', 'azurecli', '--kubeconfig', $Context.KubeconfigPath))
    $Context.Connected = $true
}

function Remove-SpunCredentials {
    param($Context)
    if ($Context -and (Test-Path -LiteralPath $Context.KubeconfigPath)) {
        Remove-Item -LiteralPath $Context.KubeconfigPath -Force -ErrorAction Stop
    }
}

function Get-SpunInstalledRevision {
    param($Cluster, [switch]$AllowCanary)
    $mesh = Get-SpunValue $Cluster 'serviceMeshProfile'
    $revisions = @(Get-SpunValue (Get-SpunValue $mesh 'istio') 'revisions' @())
    if ($revisions.Count -eq 0 -and (Get-SpunValue $mesh 'mode') -ne 'Istio') { return $null }
    if ($revisions.Count -ne 1 -and -not $AllowCanary) {
        throw 'SPUN-ISTIO: A canary is already active. Resolve the outstanding transition before this run.'
    }
    if ($AllowCanary) { return $revisions }
    return [string]$revisions[0]
}

function Get-SpunWorkloadKeys {
    param($Workloads)
    $keys = @()
    foreach ($workload in @($Workloads)) {
        $ns = [string](Get-SpunValue $workload 'namespace')
        $deployment = [string](Get-SpunValue $workload 'deployment')
        if ($ns -notmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$' -or $ns -match '^aks-istio-' -or
            $deployment -notmatch '^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$') {
            throw 'SPUN-CONFIG: Invalid application workload allow-list.'
        }
        $key = "$ns/$deployment"
        if ($key -in $keys) {
            throw "SPUN-CONFIG: Duplicate workload $key."
        }
        $keys += $key
    }
    return @($keys | Sort-Object)
}
