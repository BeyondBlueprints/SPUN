#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ManifestPath,
    [Parameter(Mandatory)][string]$ExpectedBuildId,
    [Parameter(Mandatory)][string]$Environment,
    [Parameter(Mandatory)][ValidateSet('Test', 'Production')][string]$EnvironmentType,
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$ClusterName,
    [string]$ApplicationUrl,
    [Parameter(Mandatory)][string]$ChangeReference,
    [Parameter(Mandatory)][string]$RunId,
    [Parameter(Mandatory)][datetime]$ExecutionStartedAtUtc,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [ValidateSet('All','Window','Infrastructure','BeforeUrl','ControlPlane','SystemAKS','UserAKS',
        'SystemImage','UserImage','Istio','FinalValidation','AfterUrl','Results')]
    [string]$TaskName = 'All',
    [string]$TaskFile,
    [string]$WorkloadsPath,
    [string]$TestValidationPath,
    [string]$ExpectedTestEnvironment,
    [switch]$PlanOnly,
    [string]$ExecutionAttempt = '1',
    [ValidateSet('Full','AKSVersion','NodeOSImage','Istio')][string]$UpgradeScope = 'Full',
    [switch]$SkipApplicationUrlValidation,
    [ValidateRange(0,2147483647)][int]$TestWindowMinutes = 0,
    [ValidateRange(0,2147483647)][int]$RollbackReserveMinutes = 0
)
$ErrorActionPreference = 'Stop'
$module = Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'SPUN.psd1') -Force -PassThru
# Keep the ADO token out of Azure CLI and kubectl child processes.
& $module { $script:SpunJobToken = $env:SPUN_JOB_TOKEN }
$env:SPUN_JOB_TOKEN = $null
[void][IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory))

# Confirm the agent can save evidence before starting maintenance.
$probe = Join-Path $OutputDirectory ('.spun-probe-'+[guid]::NewGuid().ToString('N'))
[IO.File]::WriteAllText($probe, '')
Remove-Item -LiteralPath $probe -Force
try {
    $manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    $config = [pscustomobject]@{
        expectedTestEnvironment = $ExpectedTestEnvironment
        environment = $Environment
        subscriptionId = $SubscriptionId
        resourceGroup = $ResourceGroup
        clusterName = $ClusterName
        applicationUrl = $ApplicationUrl
        rollbackReserveMinutes = $RollbackReserveMinutes
        istioWorkloads = @()
        operationJournalPath = (Join-Path $OutputDirectory 'azure-operations.json')
    }
    if ($UpgradeScope -in @('Full','Istio') -and $WorkloadsPath) {
        $config.istioWorkloads = Get-Content -LiteralPath $WorkloadsPath -Raw | ConvertFrom-Json
    }
    $parameters = @{
        TaskName = $TaskName
        TaskFile = $TaskFile
        Configuration = $config
        BuildManifest = $manifest
        ExpectedBuildId = $ExpectedBuildId
        EnvironmentType = $EnvironmentType
        ChangeReference = $ChangeReference
        RunId = $RunId
        ExecutionStartedAtUtc = $ExecutionStartedAtUtc
        UpgradeScope = $UpgradeScope
        SkipApplicationUrlValidation = [bool]$SkipApplicationUrlValidation
        TestWindowMinutes = $TestWindowMinutes
        PlanOnly = $PlanOnly
        ExecutionAttempt = $ExecutionAttempt
    }
    if ($TestValidationPath) {
        $parameters.TestValidation = Get-Content -LiteralPath $TestValidationPath -Raw | ConvertFrom-Json
    }
    $result = Invoke-SpunPatchUpdater @parameters
    if ($TaskName -notin 'All','Results') {
        Write-Host "##vso[task.setvariable variable=spunNextTask]$($result.Next)"
        if ($result.Failure) {
            $detail = $result.Failure.Data
            & $module { param($issue) Write-SpunTaskFailure $issue } @{
                Error = $detail.Reason
                FailureScript = $detail.ScriptName
            }
            exit 1
        }
        exit 0
    }
} catch {
    $errorCode = 'SPUN-INPUT: Required build/configuration/Test evidence could not be loaded.'
    if ($_.Exception.Message -like 'SPUN-TASK:*') { $errorCode = $_.Exception.Message }
    $components = [ordered]@{}
    foreach ($name in @('AKS', 'Istio', 'NodeImage')) {
        $components[$name] = [ordered]@{
            Status = 'Failed'
            PreviousVersion = $null
            NewVersion = $null
            Reason = $errorCode
        }
    }
    $result = [pscustomobject]@{
        SchemaVersion = '1.0'
        BuildId = $ExpectedBuildId
        RunId = $RunId
        ExecutionAttempt = $ExecutionAttempt
        Environment = $Environment
        EnvironmentType = $EnvironmentType
        Mode = $null
        UpgradeScope = $UpgradeScope
        SkipApplicationUrlValidation = [bool]$SkipApplicationUrlValidation
        TestWindowMinutes = $TestWindowMinutes
        PlanOnly = [bool]$PlanOnly
        ChangeReference = $ChangeReference
        StartedAtUtc = $ExecutionStartedAtUtc.ToUniversalTime().ToString('o')
        FinishedAtUtc = [datetime]::UtcNow.ToString('o')
        OverallStatus = 'Failed'
        Components = $components
        SubscriptionId = $SubscriptionId
        ResourceGroup = $ResourceGroup
        ClusterName = $ClusterName
        Activities = @([pscustomobject]@{
            StartedAtUtc = $ExecutionStartedAtUtc.ToUniversalTime().ToString('o')
            FinishedAtUtc = [datetime]::UtcNow.ToString('o')
            SPUNOperation = 'validator'
            Component = 'cluster'
            Status = 'Failed'
            Reason = $components.AKS.Reason
            ScriptName = 'Invoke-SpunPatchUpdater.ps1'
        })
        Error = $errorCode
        Evidence = @()
        PreviousPoolKubernetesVersions = @()
        PoolKubernetesVersions = @()
        Workloads = @()
    }
}
$resultName = 'maintenance-result.json'
if ($PlanOnly) { $resultName = 'maintenance-plan.json' }
$result | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath (Join-Path $OutputDirectory $resultName) -Encoding UTF8
if (-not $PlanOnly) {
    $status = & $module {
        param($maintenanceResult)
        ConvertTo-SpunStatusRecord $maintenanceResult
    } $result
    $status | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath (Join-Path $OutputDirectory 'maintenance-status.json') -Encoding UTF8
}
Write-Host "SPUN maintenance: $($result.OverallStatus)"
Write-Host "##vso[task.setvariable variable=overallStatus;isOutput=true]$($result.OverallStatus)"
if ($result.OverallStatus -eq 'Failed') {
    & $module { param($failed) Write-SpunTaskFailure $failed } $result
    exit 1
}
exit 0
