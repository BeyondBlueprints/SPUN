#requires -Version 5.1
Describe 'SPUN pipeline interface' {
    BeforeEach {
        $folder = Join-Path $PSScriptRoot '..'
        $pipeline = Get-Content (Join-Path $folder 'azure-pipelines.yml') -Raw
        $stage = Get-Content (Join-Path $folder 'pipelines/deploy.yml') -Raw
    }

    It 'waits after approval only for scheduled runs and passes both deadlines to the deployment' {
        $calendar = Get-Content (Join-Path $folder 'pipelines/calendar.yml') -Raw
        $stage | Should Match "if eq.*'Schedule'.*\s+- template: calendar.yml"
        $stage | Should Match 'dependsOn: .*WaitSecond'
        $calendar | Should Match "stageDependencies.*Calendar.outputs.*window.LocalDate"
        $calendar | Should Match 'pool: server'
        $calendar | Should Match 'name: windowSettings\s+type: object'
        $calendar.Contains('${{ variables.') | Should Be $false
        $stage | Should Match 'template: calendar.yml\s+parameters:\s+windowSettings:'
        $fields = @{ week = 'Week'; day = 'Day'; start = 'StartTime'; end = 'EndTime'; zone = 'TimeZone' }
        foreach ($key in $fields.Keys) {
            $source = $key + ': ${{ variables.maintenance' + $fields[$key] + ' }}'
            $binding = 'SPUN_' + $key.ToUpperInvariant() + ': ${{ parameters.windowSettings.' + $key + ' }}'
            $stage.Contains($source) | Should Be $true
            $calendar.Contains($binding) | Should Be $true
        }
        $calendar | Should Match 'task: Delay@1'
        $calendar | Should Match 'dependsOn: \[Calendar, WaitFirst\]'
        $stage | Should Match "scheduledOpen: .*Calendar.outputs.*window.OpenUtc"
        $stage | Should Match "scheduledClose: .*Calendar.outputs.*window.CloseUtc"
        $stage.Contains('SPUN_WINDOW_OPEN: $(scheduledOpen)') | Should Be $true
        $stage.Contains('SPUN_WINDOW_CLOSE: $(scheduledClose)') | Should Be $true
    }

    It 'offers three choices and defaults to a full preview with URL validation' {
        $form = ($pipeline -split '(?m)^variables:')[0]
        ([regex]::Matches($form, '(?m)^- name: (\w+)') | ForEach-Object { $_.Groups[1].Value }) -join ',' |
            Should Be 'upgradeScope,executionMode,applicationUrlValidation'
        ([regex]::Matches($form, '(?m)^  default: (.+)') | ForEach-Object { $_.Groups[1].Value.Trim() }) -join ',' |
            Should Be 'Full,Plan only - Preview changes,Enabled'
        $pipeline.Contains("ne('`${{ parameters.executionMode }}', 'Execute - Apply changes')") | Should Be $true
        $pipeline.Contains("eq(parameters.applicationUrlValidation, 'Disabled')") | Should Be $true
    }

    It 'maps the operator choices to the existing component names and schedules Full' {
        $pipeline | Should Match "Schedule'.*'Full'.*\s+upgradeScope: Full"
        foreach ($choice in @{'AKS Version only'='AKSVersion'; 'Node OS Image Version only'='NodeOSImage'; 'Istio Version only'='Istio'}.GetEnumerator()) {
            $pipeline | Should Match ("'" + $choice.Key + "'.*\s+upgradeScope: " + $choice.Value)
        }
        $pipeline | Should Match 'upgradeScope: Full\s+environment: .*\s+environmentType: Production'
    }

    It 'requires the public Test configuration and keeps Production dependent on Test' {
        foreach ($target in 'testTarget', 'productionTarget') {
            $setting = [regex]::Match($pipeline, "- name: $target\s+value: ([a-z0-9_-]+)")
            $setting.Success | Should Be $true
            if ($target -eq 'testTarget' -or $env:BUILD_REASON -eq 'Schedule') {
                $file = 'config/' + $setting.Groups[1].Value + '.yaml'
                Test-Path (Join-Path $folder $file) | Should Be $true
            }
        }
        $pipeline.Contains('environment: ${{ variables.testTarget }}') | Should Be $true
        $pipeline.Contains('environment: ${{ variables.productionTarget }}') | Should Be $true
        $pipeline.Contains('previousStage: Test') | Should Be $true
        $pipeline.Contains('parameters.testEnvironment') | Should Be $false
        $pipeline | Should Match "if ne\(variables\['Build.Reason'\], 'Manual'\).*\s+- template: pipelines/deploy.yml"
        $stage.Contains('config/${{ parameters.environment }}.yaml') | Should Be $true
    }

    It 'passes the environment rollback reserve to every maintenance step with zero as the default' {
        $stage.Contains("SPUN_ROLLBACK_RESERVE_MINUTES: `${{ coalesce(variables.rollbackReserveMinutes, '0') }}") | Should Be $true
        $entry = Get-Content (Join-Path $folder 'scripts/Invoke-SpunDeployment.ps1') -Raw
        $entry.Contains('RollbackReserveMinutes = $reserve') | Should Be $true
    }

    It 'rejects invalid reserve values before any deployment tasks' {
        $previous = $env:SPUN_ROLLBACK_RESERVE_MINUTES
        $minutes = $env:SPUN_TEST_MINUTES
        try {
            $env:SPUN_TEST_MINUTES = '120'
            foreach ($value in '-1','1.5','invalid','2147483648') {
                $env:SPUN_ROLLBACK_RESERVE_MINUTES = $value
                { & (Join-Path $folder 'scripts/Invoke-SpunDeployment.ps1') } | Should Throw 'rollbackReserveMinutes'
            }
        } finally {
            $env:SPUN_ROLLBACK_RESERVE_MINUTES = $previous
            $env:SPUN_TEST_MINUTES = $minutes
        }
    }

    It 'restricts the hosted agent, installer and window override to manual Test' {
        $guard = "and(eq(parameters.environmentType, 'Test'), eq(variables['Build.Reason'], 'Manual')"
        $hosted = $guard + ", eq(variables.useHostedTestAgent, 'true'))"
        [regex]::Matches($stage, [regex]::Escape($hosted)).Count | Should Be 2
        $stage | Should Match ([regex]::Escape($guard) + "\) }}:\s+SPUN_SKIP_URL: .*\s+SPUN_TEST_MINUTES: .*variables.testWindowMinutes")
        $stage | Should Match "SPUN_SKIP_URL: 'false'\s+SPUN_TEST_MINUTES: '0'"
        $stage.Contains('name: $(agentPool)') | Should Be $true
    }
}
