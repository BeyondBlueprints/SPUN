#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$executionAttempt = "$($env:SYSTEM_STAGEATTEMPT)-$($env:SYSTEM_JOBATTEMPT)"
$module = Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'SPUN.psd1') -PassThru
$output = Join-Path $env:PIPELINE_WORKSPACE "spun-results/$($env:BUILD_BUILDID)/$($env:SPUN_ENVIRONMENT)/$executionAttempt"
[void][IO.Directory]::CreateDirectory($output)
$statusPath = Join-Path $output 'maintenance-status.json'
$preview = $env:SPUN_PLAN_ONLY -eq 'true'
if ($preview) {
    if ($env:BUILD_REASON -ne 'Manual' -or $env:SPUN_ENVIRONMENT_TYPE -ne 'Test') {
        throw 'Only manual Test runs can send preview records.'
    }
    $statusPath = Join-Path $output 'maintenance-plan.json'
}
$recordId = "$($env:SYSTEM_TEAMPROJECTID)/$($env:BUILD_BUILDID)/$($env:SPUN_ENVIRONMENT)"
$inputError = $null
$validationStarted = [datetime]::UtcNow.ToString('o')
try {
    # Patch Updater owns both maintenance files. Read the status without rewriting it.
    $status = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $rows = @(& $module {
        param($status, $attempt, $isPreview)
        Assert-SpunFinalStatusIdentity $status $env:BUILD_BUILDID $env:BUILD_BUILDID $env:SPUN_ENVIRONMENT $env:SPUN_ENVIRONMENT_TYPE $attempt
        if ($isPreview) {
            $status = ConvertTo-SpunPreviewReport $status
        } else {
            Assert-SpunMaintenanceStatus $status
        }
        ConvertTo-SpunLogRows $status
    } $status $executionAttempt $preview)
} catch {
    # Never use fields from rejected input, including its identity or versions.
    $inputError = 'SPUN-FINAL: Maintenance status is missing, invalid or belongs to a different deployment. Check the ADO run.'
    if ($preview) { $inputError = 'SPUN-FINAL: Test plan is missing, invalid or belongs to another run. Check maintenance-plan.json.' }
    $clusterId = $null
    if ($env:SPUN_SUBSCRIPTION -and $env:SPUN_RESOURCE_GROUP -and $env:SPUN_CLUSTER) {
        $clusterId = "/subscriptions/$($env:SPUN_SUBSCRIPTION)/resourceGroups/$($env:SPUN_RESOURCE_GROUP)/providers/Microsoft.ContainerService/managedClusters/$($env:SPUN_CLUSTER)"
    }
    $failure = [pscustomobject]@{
        SchemaVersion = '1.0'
        BuildId = $env:BUILD_BUILDID
        RunId = $env:BUILD_BUILDID
        ExecutionAttempt = $executionAttempt
        Environment = $env:SPUN_ENVIRONMENT
        EnvironmentType = $env:SPUN_ENVIRONMENT_TYPE
        ClusterResourceId = $clusterId
        ChangeReference = $env:SPUN_CHANGE
        StartedAtUtc = $validationStarted
        FinishedAtUtc = [datetime]::UtcNow.ToString('o')
        SubscriptionId = $env:SPUN_SUBSCRIPTION
        ResourceGroup = $env:SPUN_RESOURCE_GROUP
        ClusterName = $env:SPUN_CLUSTER
        Activities = @([pscustomobject]@{
            SPUNOperation = 'notifier'
            Component = 'cluster'
            Status = 'Failed'
            Reason = $inputError
            ScriptName = 'Invoke-SpunNotifier.ps1'
        })
    }
    if ($preview) { $failure | Add-Member NoteProperty Mode PlanOnly }
    $rows = @(& $module { param($failure) ConvertTo-SpunLogRows $failure } $failure)
}

$summary = Join-Path $output 'maintenance-summary.md'
if (-not $inputError -and $status.OverallStatus -eq 'Failed') {
    $failureDetail = & $module {
        param($record, $items)
        $failed = $items | Where-Object Status -eq 'Failed' | Select-Object -First 1
        $scriptName = Get-SpunValue $record 'FailureScript' (Get-SpunValue $failed 'ScriptName')
        Format-SpunFailure (Get-SpunValue $record 'Error' (Get-SpunValue $failed 'Reason')) $scriptName
    } $status $rows
    # Keep permission details and other pipe-separated text in a single cell.
    $failureDetail = [Net.WebUtility]::HtmlEncode($failureDetail).Replace('|','&#124;').Replace('[','&#91;')
}
if ($inputError) {
    $lines = @('# SPUN reporting failed', '', $inputError)
} elseif ($preview) {
    $lines = @('# SPUN Test preview', '', 'Success means the check completed. No upgrade was performed.', '',
        '| Operation | Component | Pool | Current version | Status | Reason |', '|---|---|---|---|---|---|')
    foreach ($row in $rows) {
        $reason = $row.Reason
        if ($row.Status -eq 'Failed') { $reason = $failureDetail }
        $lines += "| $($row.SPUNOperation) | $($row.Component) | $($row.PoolName) | $($row.OldVersion) | $($row.Status) | $reason |"
    }
} else {
    $lines = @('# SPUN maintenance status', '', ('Overall: **'+$status.OverallStatus+'**'), '')
    if ($status.OverallStatus -eq 'Failed') { $lines += "**Failure** $failureDetail" }
    foreach ($name in @('AKS', 'Istio', 'NodeImage')) {
        $lines += ('- '+$name+': '+$status.Components.$name.Status)
    }
    $lines += @('', 'See maintenance-status.json for versions and maintenance-result.json for detailed evidence.')
}
$lines | Set-Content -LiteralPath $summary -Encoding UTF8
Write-Host "##vso[task.uploadsummary]$summary"

$receiptPath = Join-Path $output 'notifier-delivery.json'
try {
    $runNumber = $rows[0].ADORunNumber
    if ([string]::IsNullOrWhiteSpace($runNumber) -or $runNumber -eq '$(Build.BuildNumber)') {
        throw 'SPUN-NOTIFIER: Missing ADORunNumber. Check the Build.BuildNumber mapping in the Notifier task.'
    }
    Write-Host "SPUN: Sending $($rows.Count) rows to Log Analytics for ADORunNumber $runNumber."
    $receipt = & $module {
        param($batch, $id, $isPreview)
        Send-SpunLogBatch $batch $id $env:SPUN_LOGS_ENDPOINT $env:SPUN_LOGS_DCR $env:SPUN_LOGS_STREAM -Preview:$isPreview
    } $rows $recordId $preview
} catch {
    $deliveryError = 'Log Analytics delivery failed or is unconfirmed. Check the reporting task in ADO.'
    if ($_.Exception.Message -like 'SPUN-NOTIFIER:*') { $deliveryError = $_.Exception.Message }
    $receipt = [pscustomobject]@{
        RecordId = $recordId
        SPUNOperation = 'notifier'
        ScriptName = 'Send-SpunStatus.ps1'
        Status = 'Failed'
        Reason = $deliveryError
    }
    $receipt | ConvertTo-Json | Set-Content -LiteralPath $receiptPath -Encoding UTF8
    throw $receipt.Reason
}
$receipt | ConvertTo-Json | Set-Content -LiteralPath $receiptPath -Encoding UTF8
# HTTP 204 can acknowledge the error row. The original reporting task still failed.
if ($inputError) { throw $inputError }
