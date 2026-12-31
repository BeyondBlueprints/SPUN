function Assert-SpunNotifierConfiguration {
    param([string]$IngestionEndpoint, [string]$DcrImmutableId, [string]$StreamName)
    $endpoint = $null
    if (-not [uri]::TryCreate($IngestionEndpoint, [UriKind]::Absolute, [ref]$endpoint) -or
        $endpoint.Scheme -ne 'https' -or $endpoint.UserInfo -or $endpoint.Query -or $endpoint.Fragment -or
        $endpoint.AbsolutePath -ne '/' -or $endpoint.Host -notmatch '\.ingest\.monitor\.azure\.com$') {
        throw 'SPUN-NOTIFIER: Configure an Azure public-cloud HTTPS Logs Ingestion endpoint.'
    }
    if ($DcrImmutableId -notmatch '^dcr-[a-fA-F0-9]{32}$' -or $StreamName -notmatch '^Custom-[A-Za-z0-9_]+$') {
        throw 'SPUN-NOTIFIER: Configure the DCR immutable ID and custom stream name.'
    }
    return $endpoint
}

function Send-SpunStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$StatusRecord,
        [Parameter(Mandatory)][string]$IngestionEndpoint,
        [Parameter(Mandatory)][string]$DcrImmutableId,
        [Parameter(Mandatory)][string]$StreamName)
    Assert-SpunMaintenanceStatus $StatusRecord
    $recordId = Get-SpunValue $StatusRecord 'RecordId' ($StatusRecord.RunId+'/'+$StatusRecord.Environment)
    $rows = @(ConvertTo-SpunLogRows $StatusRecord)
    Send-SpunLogBatch $rows $recordId $IngestionEndpoint $DcrImmutableId $StreamName
}

function Assert-SpunMaintenanceStatus {
    param($StatusRecord)
    if ((Get-SpunValue $StatusRecord 'PlanOnly' $false) -or
        $StatusRecord.OverallStatus -isnot [string] -or $StatusRecord.OverallStatus -cnotin @('Success', 'Failed')) {
        throw 'SPUN-NOTIFIER: Only a final executed maintenance status may be sent.'
    }
    $components = Get-SpunValue $StatusRecord 'Components'
    foreach ($name in @('AKS', 'Istio', 'NodeImage')) {
        $value = Get-SpunValue (Get-SpunValue $components $name) 'Status'
        if ($value -isnot [string] -or $value -cnotin @('Success','Failed','Skipped')) {
            throw "SPUN-NOTIFIER: Missing or invalid $name maintenance status."
        }
    }
}

# Prepare all rows before sending anything. A malformed record rejects the whole batch.
function ConvertTo-SpunLogRows {
    param($StatusRecord)
    foreach ($name in @('BuildId', 'RunId', 'Environment', 'FinishedAtUtc')) {
        if ([string]::IsNullOrWhiteSpace([string](Get-SpunValue $StatusRecord $name))) {
            throw 'SPUN-NOTIFIER: Final correlation fields are missing.'
        }
    }
    $runNumber = $env:SPUN_ADO_RUN_NUMBER
    if ([string]::IsNullOrWhiteSpace($runNumber)) { $runNumber = $env:BUILD_BUILDNUMBER }
    $common = [ordered]@{
        ADORunNumber = [string]$runNumber
        Environment = [string]$StatusRecord.Environment
        ClusterResourceId = (Get-SpunValue $StatusRecord 'ClusterResourceId')
        ChangeReference = (Get-SpunValue $StatusRecord 'ChangeReference')
        Location = Get-SpunValue $StatusRecord 'Location'
        SubscriptionId = Get-SpunValue $StatusRecord 'SubscriptionId'
        ResourceGroup = Get-SpunValue $StatusRecord 'ResourceGroup'
        ClusterName = Get-SpunValue $StatusRecord 'ClusterName'
    }
    # Maintenance owns every decision. Validate the transport contract only.
    $activities = @(Get-SpunValue $StatusRecord 'Activities' @())
    if (-not $activities.Count) { throw 'SPUN-NOTIFIER: No activity records.' }
    foreach ($item in $activities) {
        if ($item.Status -isnot [string] -or $item.Status -cnotin @('Success','Failed','Skipped') -or
            $item.SPUNOperation -isnot [string] -or $item.SPUNOperation -cnotin $script:SpunOperations -or
            $item.Component -isnot [string] -or $item.Component -cnotin @('cluster','istio','nodeos','systemnodepool','usernodepool','appurlcheck') -or
            ($item.Component -eq 'appurlcheck' -and $item.SPUNOperation -ne 'validator') -or
            $item.Reason -isnot [string] -or -not $item.Reason -or $item.ScriptName -isnot [string] -or -not $item.ScriptName) {
            throw 'SPUN-NOTIFIER: Invalid activity record.'
        }
        # Older artifacts only have deployment times. Never use the batch send time.
        $finished = Get-SpunValue $item 'FinishedAtUtc' $StatusRecord.FinishedAtUtc
        $row = [ordered]@{
            TimeGenerated = $finished
            StartedAtUtc = Get-SpunValue $item 'StartedAtUtc' (Get-SpunValue $StatusRecord 'StartedAtUtc')
            FinishedAtUtc = $finished
        }
        foreach ($key in $common.Keys) { $row[$key] = $common[$key] }
        foreach ($key in @('SPUNOperation','Component','PoolName','OldVersion','NewVersion','Status','Reason','ScriptName','AzureOperationId')) {
            $row[$key] = [string](Get-SpunValue $item $key)
        }
        [pscustomobject]$row
    }
}

function Send-SpunLogBatch {
    param([object[]]$Rows, [string]$RecordId, [string]$IngestionEndpoint, [string]$DcrImmutableId, [string]$StreamName, [switch]$Preview)
    $endpoint = Assert-SpunNotifierConfiguration $IngestionEndpoint $DcrImmutableId $StreamName
    $body = ConvertTo-Json -InputObject @($rows) -Depth 50 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    if ($bytes.Length -gt 900000) {
        throw 'SPUN-NOTIFIER: Component batch exceeds the single-request size limit.'
    }
    $context = [pscustomobject]@{ DeadlineUtc = (Get-SpunNow).AddMinutes(2) }
    $token = Invoke-SpunCommand $context az @('account', 'get-access-token', '--resource', 'https://monitor.azure.com', '--only-show-errors', '--output', 'json') -Json -TimeoutSeconds 30
    if (-not (Get-SpunValue $token 'accessToken')) {
        throw 'SPUN-NOTIFIER: Azure Monitor token was not returned.'
    }
    $uri = $endpoint.AbsoluteUri.TrimEnd('/')+'/dataCollectionRules/'+$DcrImmutableId+'/streams/'+$StreamName+'?api-version=2023-01-01'
    $previousTls = [Net.ServicePointManager]::SecurityProtocol
    try {
        [Net.ServicePointManager]::SecurityProtocol = $previousTls -bor [Net.SecurityProtocolType]::Tls12
        try {
            $response = Invoke-WebRequest -UseBasicParsing -Uri $uri -Method Post -ContentType 'application/json; charset=utf-8' `
                -Headers @{ Authorization = ('Bearer '+$token.accessToken) } -Body $bytes -MaximumRedirection 0 -TimeoutSec 30 -ErrorAction Stop
        } catch {
            if ($Preview) {
                $response = Get-SpunValue $_.Exception 'Response'
                $code = [int](Get-SpunValue $response 'StatusCode')
                if ($code -in 401,403) { throw "SPUN-NOTIFIER: HTTP $code. Check the Test service connection identity and DCR write access." }
                if ($code -eq 400) { throw 'SPUN-NOTIFIER: HTTP 400. Check the DCR stream name, columns and data types.' }
                if ($code) { throw "SPUN-NOTIFIER: HTTP $code. Check the Test ingestion endpoint and DCR." }
            }
            throw 'SPUN-NOTIFIER: Log Analytics delivery failed or is unconfirmed. Check the ADO receipt. No automatic resend was attempted.'
        }
        if ([int]$response.StatusCode -ne 204) {
            throw 'SPUN-NOTIFIER: Log Analytics did not acknowledge the component batch with HTTP 204.'
        }
    } finally {
        [Net.ServicePointManager]::SecurityProtocol = $previousTls
        $token = $null
    }
    # One delivery receipt covers every row in the request.
    [pscustomobject]@{
        RecordId = $RecordId
        SPUNOperation = 'notifier'
        ScriptName = 'Send-SpunStatus.ps1'
        Rows = $rows.Count
        Status = 'Accepted'
        AcceptedAtUtc = (Get-SpunNow).ToString('o')
    }
}
