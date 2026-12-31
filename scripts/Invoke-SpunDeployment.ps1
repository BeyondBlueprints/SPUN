#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$started = [datetime]::UtcNow
$executionAttempt = "$($env:SYSTEM_STAGEATTEMPT)-$($env:SYSTEM_JOBATTEMPT)"

$requiredSettings = @(
    'SPUN_TASK'
    'SPUN_ENVIRONMENT'
    'SPUN_ENVIRONMENT_TYPE'
    'SPUN_SUBSCRIPTION'
    'SPUN_RESOURCE_GROUP'
    'SPUN_CLUSTER'
    'SPUN_CHANGE'
    'SPUN_UPGRADE_SCOPE'
    'SPUN_PLAN_ONLY'
    'BUILD_BUILDID'
)
$includeIstio = $env:SPUN_UPGRADE_SCOPE -in @('Full','Istio')
if ($env:SPUN_ENVIRONMENT_TYPE -eq 'Production') { $requiredSettings += 'SPUN_TEST_ENVIRONMENT' }
if ($includeIstio) { $requiredSettings += 'SPUN_WORKLOADS' }
$skipUrl = $env:SPUN_SKIP_URL -eq 'true'
if (-not $skipUrl) { $requiredSettings += 'SPUN_URL' }
if ($env:SPUN_TEST_MINUTES -notmatch '^[0-9]+$') {
    throw 'SPUN-TIME: Enter zero or a positive whole number of minutes.'
}
$reserve = 0
if ($null -ne $env:SPUN_ROLLBACK_RESERVE_MINUTES -and
    ($env:SPUN_ROLLBACK_RESERVE_MINUTES -notmatch '^[0-9]+$' -or
     -not [int]::TryParse($env:SPUN_ROLLBACK_RESERVE_MINUTES, [ref]$reserve))) {
    throw 'SPUN-TIME: rollbackReserveMinutes must be a non-negative whole number.'
}
foreach ($name in $requiredSettings) {
    $value = [Environment]::GetEnvironmentVariable($name)
    if ([string]::IsNullOrWhiteSpace($value) -or $value -match '^\$\(') {
        throw "Configure required pipeline value: $name"
    }
}
# Both stages run under the same build. Check the package against this job's ADO identity.
$module = Import-Module (Join-Path $PSScriptRoot 'SPUN.psd1') -Force -PassThru
$manifestPath = Join-Path $env:SYSTEM_DEFAULTWORKINGDIRECTORY 'spun/package.json'
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
& $module {
    param($package)
    Assert-SpunBuildProvenance $package $env:BUILD_BUILDID $env:SYSTEM_DEFINITIONID $env:BUILD_REPOSITORY_ID $env:BUILD_SOURCEVERSION
} $manifest
# Validate the reporting destination before any real maintenance mutation.
if ($env:SPUN_PLAN_ONLY -ne 'true') {
    & $module {
        param($endpoint, $dcr, $stream)
        [void](Assert-SpunNotifierConfiguration $endpoint $dcr $stream)
    } `
        $env:SPUN_LOGS_ENDPOINT $env:SPUN_LOGS_DCR $env:SPUN_LOGS_STREAM
}
# Approval waiting is outside this execution; all wrapper/preflight time shares the same start.
if ($env:SPUN_PLAN_ONLY -notin @('true', 'false')) { throw 'Invalid SPUN plan setting.' }
$parameters = @{
    TaskName = $env:SPUN_TASK
    TaskFile = Join-Path $env:AGENT_TEMPDIRECTORY "spun-$($env:BUILD_BUILDID)-$($env:SYSTEM_JOBID)-$executionAttempt.xml"
    ManifestPath = $manifestPath
    ExpectedBuildId = $env:BUILD_BUILDID
    Environment = $env:SPUN_ENVIRONMENT
    EnvironmentType = $env:SPUN_ENVIRONMENT_TYPE
    SubscriptionId = $env:SPUN_SUBSCRIPTION
    ResourceGroup = $env:SPUN_RESOURCE_GROUP
    ClusterName = $env:SPUN_CLUSTER
    ApplicationUrl = $env:SPUN_URL
    SkipApplicationUrlValidation = $skipUrl
    RollbackReserveMinutes = $reserve
    TestWindowMinutes = [int]$env:SPUN_TEST_MINUTES
    ChangeReference = $env:SPUN_CHANGE
    RunId = $env:BUILD_BUILDID
    ExecutionAttempt = $executionAttempt
    ExecutionStartedAtUtc = $started
    OutputDirectory = (Join-Path $env:PIPELINE_WORKSPACE "spun-results/$($env:BUILD_BUILDID)/$($env:SPUN_ENVIRONMENT)/$executionAttempt")
    UpgradeScope = $env:SPUN_UPGRADE_SCOPE
    PlanOnly = ($env:SPUN_PLAN_ONLY -eq 'true')
}
if ($includeIstio) {
    $parameters.WorkloadsPath = Join-Path (Split-Path $PSScriptRoot -Parent) $env:SPUN_WORKLOADS
}
if ($env:SPUN_ENVIRONMENT_TYPE -eq 'Production') {
    $parameters.ExpectedTestEnvironment = $env:SPUN_TEST_ENVIRONMENT
    $parameters.TestValidationPath = Join-Path $env:PIPELINE_WORKSPACE "spun-evidence/$($env:BUILD_BUILDID)/spun-test-validation/maintenance-result.json"
}
& (Join-Path $PSScriptRoot 'PatchUpdater/Invoke-SpunPatchUpdater.ps1') @parameters
exit $LASTEXITCODE
