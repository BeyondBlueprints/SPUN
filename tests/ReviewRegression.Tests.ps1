#requires -Version 5.1
Import-Module (Join-Path $PSScriptRoot '../scripts/SPUN.psd1') -Force
InModuleScope SPUN {
    Describe 'ADO build provenance and final attempt identity' {
        It 'accepts the current pipeline package without requiring the run to have finished' {
            $package=[pscustomobject]@{schemaVersion='4.0';moduleVersion='0.3.0';buildId='12';pipelineId='3';repositoryId='repo';sourceCommit='abc'}
            Assert-SpunBuildProvenance $package '12' '3' 'repo' 'abc'
        }
        It 'rejects a package from a different run, pipeline, repository or commit' {
            foreach ($field in @('buildId','pipelineId','repositoryId','sourceCommit')) {
                $package=[pscustomobject]@{schemaVersion='4.0';moduleVersion='0.3.0';buildId='12';pipelineId='3';repositoryId='repo';sourceCommit='abc'}
                $package.$field='other'
                { Assert-SpunBuildProvenance $package '12' '3' 'repo' 'abc' } | Should Throw
            }
        }
        It 'keeps Test and Production results separate within one run' {
            $status=[pscustomobject]@{ExecutionAttempt='1-1';RunId='12';BuildId='12';Environment='poc';EnvironmentType='Test'}
            { Assert-SpunFinalStatusIdentity $status '12' '12' 'prod' 'Production' '1-1' } | Should Throw
        }
        It 'does not reuse a successful status from an earlier deployment attempt' {
            $status=[pscustomobject]@{ExecutionAttempt='1';RunId='34';BuildId='12';Environment='poc';EnvironmentType='Test'}
            Assert-SpunFinalStatusIdentity $status '34' '12' 'poc' 'Test' '1'
            {Assert-SpunFinalStatusIdentity $status '34' '12' 'poc' 'Test' '2'} | Should Throw
        }
    }
}

Describe 'ADO deployment task exit codes' {
    It 'fails the originating task and preserves its evidence for the results task' {
        # An invalid URL stops before any Azure request. Use a separate process for each ADO task.
        $entry = (Resolve-Path (Join-Path $PSScriptRoot '../scripts/Invoke-SpunDeployment.ps1')).Path
        $settings = @{
            BUILD_BUILDID = '501'
            SYSTEM_DEFAULTWORKINGDIRECTORY = $TestDrive
            AGENT_TEMPDIRECTORY = $TestDrive
            PIPELINE_WORKSPACE = $TestDrive
            BUILD_REPOSITORY_ID = 'mock'
            BUILD_SOURCEVERSION = 'commit'
            SYSTEM_DEFINITIONID = '1'
            SYSTEM_STAGEATTEMPT = '1'
            SYSTEM_JOBATTEMPT = '1'
            SYSTEM_JOBID = 'offline'
            SPUN_ENVIRONMENT = 'dummy'
            SPUN_ENVIRONMENT_TYPE = 'Test'
            SPUN_PLAN_ONLY = 'True'
            SPUN_CHANGE = 'demo'
            SPUN_UPGRADE_SCOPE = 'AKSVersion'
            SPUN_URL = 'invalid'
            SPUN_SKIP_URL = 'false'
            SPUN_SUBSCRIPTION = 'mock'
            SPUN_CLUSTER = 'mock'
            SPUN_RESOURCE_GROUP = 'mock'
            SPUN_TEST_MINUTES = '0'
            SPUN_JOB_TOKEN = ''
        }
        $dir = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'spun')
        $package = New-SpunBuildManifest '501' 'commit'
        $package.pipelineId = '1'
        $package.repositoryId = 'mock'
        $package | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $dir.FullName 'package.json')
        foreach ($step in 'Window','Results') {
            $info = New-Object Diagnostics.ProcessStartInfo
            $info.FileName = "$PSHOME/powershell.exe"
            $info.Arguments = "-NoProfile -File `"$entry`""
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $info.RedirectStandardOutput = $true
            foreach ($key in $settings.Keys) { $info.EnvironmentVariables[$key] = $settings[$key] }
            $info.EnvironmentVariables['SPUN_TASK'] = $step
            $process = [Diagnostics.Process]::Start($info)
            $log = $process.StandardOutput.ReadToEnd()
            $process.WaitForExit()
            $process.ExitCode | Should Be 1
            if ($step -eq 'Window') { $log | Should Match 'spunNextTask\]Results' }
            $process.Dispose()
        }
        $plan = Get-Content (Join-Path $TestDrive 'spun-results/501/dummy/1-1/maintenance-plan.json') -Raw | ConvertFrom-Json
        $plan.OverallStatus | Should Be Failed
        $plan.Activities[0].Component | Should Be appurlcheck
    }
}
