#requires -Version 5.1
Import-Module (Join-Path $PSScriptRoot '../scripts/SPUN.psd1') -Force
InModuleScope SPUN {
    Describe 'ADO environment window and single maintenance attempt' {
        BeforeEach {
            $script:oldBuildReason = $env:BUILD_REASON
            $env:BUILD_REASON = 'Manual'
            $script:oldEnvironmentId = $env:ENVIRONMENT_ID
            $env:ENVIRONMENT_ID = '17'
            $script:SpunJobToken = 'fixture'
            $script:now = [datetime]::Parse('2026-12-07T10:00:00Z').ToUniversalTime()
            $script:rules = @{timeZone='UTC';businessDays='Monday, Tuesday';startTime='09:00';endTime='18:00'}
            $script:check = @{settings=@{definitionRef=@{id='445fde2f-6c39-441c-807f-8a59ff2e075f'};inputs=$script:rules}}
            $script:ctx = New-SpunContext @{subscriptionId='sub';resourceGroup='rg';clusterName='aks';applicationUrl='https://app.example'} $script:now.AddSeconds(30)
            $script:result = [pscustomobject]@{BuildId='12';SourceCommit='abc';EnvironmentType='Test';Environment='poc'
                DeadlineUtc=$null;PlanOnly=$false;ExecutionAttempt='1-1';Evidence=(New-Object 'Collections.Generic.List[object]')
                AzureOperations=(New-Object 'Collections.Generic.List[object]')}
            Mock Get-SpunNow { $script:now }
            Mock Invoke-RestMethod {
                param($Uri,$Body)
                if ($Body -or $Uri -notlike '*checks/configurations*') { throw 'Unexpected ADO request' }
                return @{value=@($script:check)}
            }
        }
        AfterEach {
            $env:BUILD_REASON = $script:oldBuildReason
            $env:ENVIRONMENT_ID = $script:oldEnvironmentId
            $script:SpunJobToken = $null
        }
        It 'publishes the Test opening date and uses it to anchor Production in the same run' {
            $saved = @{}
            $inputs = @{SYSTEM_STAGEATTEMPT='1';SYSTEM_JOBATTEMPT='1';SPUN_TARGET='Test';BUILD_BUILDID='12'
                SPUN_WEEK='Last';SPUN_DAY='Saturday';SPUN_START='22:00';SPUN_END='01:00';SPUN_ZONE='GMT Standard Time'
                SPUN_TEST_DATE='';SPUN_BUILD_TOKEN='fixture'}
            foreach ($key in $inputs.Keys) {
                $saved[$key] = [Environment]::GetEnvironmentVariable($key)
                [Environment]::SetEnvironmentVariable($key,$inputs[$key])
            }
            try {
                Mock Invoke-RestMethod { @{id=12;queueTime=$script:queueTime.ToString('o')} }
                $script:messages=@()
                Mock Write-Host { $script:messages += [string]$Object }
                $script:queueTime=[datetimeoffset]::Parse('2027-01-01T08:00Z').UtcDateTime
                Publish-SpunCalendar -NowUtc $script:queueTime
                $localDate='2027-01-30'
                ($script:messages -join ' ') | Should Match ('LocalDate;isOutput=true.' + $localDate)
                $env:SPUN_TARGET='Production'
                $env:SPUN_TEST_DATE=$localDate
                $script:messages=@()
                Publish-SpunCalendar -NowUtc $script:queueTime.AddDays(30)
                ($script:messages -join ' ') | Should Match ('LocalDate;isOutput=true.' + $script:queueTime.AddMonths(1).ToString('yyyy-MM'))
                Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It
            } finally {
                foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key,$saved[$key]) }
            }
        }
        It 'calculates First through Fourth and Last in four and five occurrence months' {
            $jan = [datetime]'2027-01-01'
            $days = foreach ($week in 'First','Second','Third','Fourth','Last') {
                (Get-SpunCalendarDate $jan $week Saturday).Day
            }
            ($days -join ',') | Should Be '2,9,16,23,30'
            (Get-SpunCalendarDate $jan.AddMonths(1) Last Saturday).Day | Should Be 27
            (Get-SpunCalendarDate ([datetime]'2024-02-01') Last Thursday).Day | Should Be 29
        }
        It 'rejects invalid calendar fields instead of selecting another date' {
            { Get-SpunCalendarDate $script:now Fifth Sunday } | Should Throw
            { Get-SpunCalendarDate $script:now Last 1 } | Should Throw
            { Get-SpunCalendarWindow First Sunday '24:00' '22:00' UTC $script:now } | Should Throw
            { Get-SpunCalendarWindow First Sunday '22:00' '22:00' UTC $script:now } | Should Throw
            { Get-SpunCalendarWindow First Sunday '20:00' '22:00' unknown $script:now } | Should Throw
        }
        It 'uses the local queue month even when UTC is still in the previous month' {
            $queued = [datetimeoffset]::Parse('2027-06-30T23:30Z').UtcDateTime
            (Get-SpunCalendarWindow Second Saturday '21:30' '23:30' 'GMT Standard Time' $queued).Date | Should Be '2027-07-10'
        }
        It 'keeps London opening time unchanged across GMT and BST' {
            $winter = Get-SpunCalendarWindow Second Saturday '21:30' '23:30' 'GMT Standard Time' $script:now
            $summer = Get-SpunCalendarWindow Second Saturday '21:30' '23:30' 'GMT Standard Time' $script:now.AddMonths(7)
            $winter.Open.Hour | Should Be 21
            $summer.Open.Hour | Should Be 20
            $summer.Open.Minute | Should Be 30
            $summer.Open.Kind | Should Be 'Utc'
        }
        It 'uses a later Production opening in the same month and closes overnight' {
            $w = Get-SpunCalendarWindow Third Saturday '22:00' '01:00' UTC -Production -TestDate '2027-01-09'
            $w.Date | Should Be '2027-01-16'
            $w.Close.Day | Should Be 17
            ($w.Close-$w.Open).TotalMinutes | Should Be 180
        }
        It 'recomputes earlier and equal occurrences in the following month including December' {
            $p = @{Production=$true;Start='20:00';End='23:00';TimeZone='UTC';Day='Saturday'}
            (Get-SpunCalendarWindow @p -Week First -TestDate '2027-01-30').Date | Should Be '2027-02-06'
            (Get-SpunCalendarWindow @p -Week Last -TestDate '2027-01-30').Date | Should Be '2027-02-27'
            (Get-SpunCalendarWindow @p -Week First -TestDate '2026-12-05').Date | Should Be '2027-01-02'
            { Get-SpunCalendarWindow @p -Week First } | Should Throw 'Test opening date'
        }
        It 'rejects missing and ambiguous UK clock times including overnight closes' {
            foreach ($month in 3,10) {
                $queued = [datetime]::new(2027,$month,1,0,0,0,[DateTimeKind]::Utc)
                { Get-SpunCalendarWindow Last Sunday '01:30' '03:30' 'GMT Standard Time' $queued } | Should Throw 'clock change'
                { Get-SpunCalendarWindow Last Saturday '22:00' '01:30' 'GMT Standard Time' $queued } | Should Throw 'clock change'
            }
        }
        It 'splits waits beyond 30 days and never extends an expired cycle' {
            $w = @{Open=$script:now.AddDays(35);Close=$script:now.AddDays(35).AddHours(2)}
            $parts = Get-SpunCalendarDelay $w $script:now
            ($parts.First+$parts.Second) | Should Be 50400
            $parts.First | Should BeLessThan 43200
            (Get-SpunCalendarDelay $w $w.Open.AddSeconds(-1)).First | Should Be 1
            (Get-SpunCalendarDelay $w $w.Open.AddMinutes(1)).First | Should Be 0
            { Get-SpunCalendarDelay $w $w.Close } | Should Throw 'expired'
        }
        It 'checks both UTC boundaries and never accepts a missing output' {
            $open=$script:now.ToString('o')
            $close=$script:now.AddHours(2).ToString('o')
            { Read-SpunApprovedWindow $open $close $script:now.AddSeconds(-1) } | Should Throw 'Outside'
            { Read-SpunApprovedWindow $open $close $script:now.AddHours(2) } | Should Throw 'Outside'
            { Read-SpunApprovedWindow '' $close $script:now } | Should Throw 'invalid'
        }
        It 'uses the approved scheduled deadline without reading Business Hours' {
            $env:BUILD_REASON='Schedule'
            $previousOpen=$env:SPUN_WINDOW_OPEN
            $previousClose=$env:SPUN_WINDOW_CLOSE
            try {
                $env:SPUN_WINDOW_OPEN=$script:now.ToString('o')
                $env:SPUN_WINDOW_CLOSE=$script:now.AddHours(2).ToString('o')
                $script:SpunJobToken=$null
                Initialize-SpunWindow $script:ctx $script:result $script:now
                $script:ctx.DeadlineUtc | Should Be $script:now.AddHours(2)
                $env:SPUN_WINDOW_OPEN=''
                { Initialize-SpunWindow $script:ctx $script:result $script:now } | Should Throw 'invalid'
                Assert-MockCalled Invoke-RestMethod -Times 0 -Exactly -Scope It
            } finally {
                $env:SPUN_WINDOW_OPEN=$previousOpen
                $env:SPUN_WINDOW_CLOSE=$previousClose
            }
        }
        It 'ends pool validation at the deadline without starting a subsecond final poll' {
            $start = $script:now
            $script:ctx.DeadlineUtc = $start.AddHours(1)
            $script:polls = 0
            Mock Start-Sleep {
                param($Seconds, $Milliseconds)
                $script:now = $script:now.AddSeconds($Seconds).AddMilliseconds($Milliseconds)
            }
            $timeout = $null
            try {
                Wait-SpunCondition $script:ctx {
                    $script:polls++
                    if ($script:polls -gt 1) { throw 'Unexpected command with less than a second left' }
                    # Reproduce the final failed check with 4.92 seconds remaining.
                    $script:now = $script:now.AddMilliseconds(595080)
                    return $false
                } 'pool readiness' -PoolValidation
            } catch [TimeoutException] { $timeout = $_.Exception }
            $script:polls | Should Be 1
            $script:now | Should Be $start.AddSeconds(600)
            $timeout.Data['SpunPoolValidation'] | Should Be $true
            $script:ctx.WaitDeadlineUtc | Should BeNullOrEmpty
        }
        It 'propagates a real command failure without marking it as failed pool readiness' {
            $script:ctx.DeadlineUtc = $script:now.AddHours(1)
            { Wait-SpunCondition $script:ctx { throw 'SPUN-KUBECTL: Forbidden' } 'pool readiness' -PoolValidation } |
                Should Throw 'SPUN-KUBECTL: Forbidden'
        }
        It 'protects rollback at minute 75, reporting at 105 and close at 120' {
            Mock Invoke-RestMethod { @{value=@()} }
            $start = $script:now
            $script:result | Add-Member NoteProperty TestWindowMinutes 120
            $script:ctx.RollbackReserveMinutes = 30
            Initialize-SpunWindow $script:ctx $script:result $start
            $recovery = New-SpunRecoveryContext $script:ctx
            Assert-SpunTime $recovery -Mutation
            $script:now = $start.AddMinutes(75).AddSeconds(-1)
            Assert-SpunTime $script:ctx -Mutation
            $script:now = $start.AddMinutes(75)
            { Assert-SpunTime $script:ctx -Mutation } | Should Throw 'Rollback reserve'
            Assert-SpunTime $recovery -Mutation
            $script:now = $start.AddMinutes(105).AddSeconds(-1)
            Assert-SpunTime $recovery -Mutation
            $script:now = $start.AddMinutes(105)
            { Assert-SpunTime $recovery -Mutation } | Should Throw 'validation/reporting'
            Assert-SpunTime $script:ctx
            $script:now = $start.AddMinutes(120)
            { Assert-SpunTime $recovery } | Should Throw 'SPUN-TIMEOUT'
        }
        It 'uses the configured reserve against the earlier Business Hours close' {
            $script:now = $script:now.AddHours(7)
            $script:ctx.DeadlineUtc = $script:now.AddSeconds(30)
            $script:result | Add-Member NoteProperty TestWindowMinutes 120
            $script:ctx.RollbackReserveMinutes = 10
            Initialize-SpunWindow $script:ctx $script:result $script:now
            $script:now = $script:now.AddMinutes(34)
            Assert-SpunTime $script:ctx -Mutation
            $script:now = $script:now.AddMinutes(1)
            { Assert-SpunTime $script:ctx -Mutation } | Should Throw 'Rollback reserve'
        }
        It 'blocks new work if the reserves consume the whole window' {
            $script:ctx.RollbackReserveMinutes = 30
            $script:ctx.DeadlineUtc = $script:now.AddMinutes(45)
            { Assert-SpunTime $script:ctx -Mutation } | Should Throw 'Rollback reserve'
        }
        It 'bounds manual Test without Business Hours from the original start and keeps the reserve' {
            Mock Invoke-RestMethod { @{value=@()} }
            $script:result | Add-Member NoteProperty TestWindowMinutes 45
            Initialize-SpunWindow $script:ctx $script:result $script:now.AddMinutes(-5)
            $script:ctx.DeadlineUtc | Should Be $script:now.AddMinutes(40)
            $script:now=$script:now.AddMinutes(25)
            { Assert-SpunTime $script:ctx -Mutation } | Should Throw 'reserve'
            Assert-SpunTime $script:ctx
            $script:now=$script:now.AddMinutes(15)
            { Assert-SpunTime $script:ctx } | Should Throw 'SPUN-TIMEOUT'
        }
        It 'a Test duration cannot extend Business Hours or override a closed or ambiguous window' {
            (Get-SpunBusinessWindow $script:check $script:now 600).Close | Should Be $script:now.AddHours(8)
            (Get-SpunBusinessWindow $script:check $script:now 30).Close | Should Be $script:now.AddMinutes(30)
            { Get-SpunBusinessWindow $script:check $script:now.AddHours(9) 60 } | Should Throw 'Outside'
            { Get-SpunBusinessWindow @($script:check,$script:check) $script:now 60 } | Should Throw 'Expected one'
        }
        It 'uses the configured window on the first attempt' {
            Initialize-SpunWindow $script:ctx $script:result $script:now
            $script:ctx.DeadlineUtc | Should Be $script:now.AddHours(8)
            Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It
        }
        It 'rejects a job retry even within the open window' {
            $script:result.ExecutionAttempt='1-2'
            { Initialize-SpunWindow $script:ctx $script:result $script:now } | Should Throw 'SPUN-RERUN'
            Assert-MockCalled Invoke-RestMethod -Times 0 -Exactly -Scope It
        }
        It 'rejects a stage retry even in another open window' {
            $script:now=$script:now.AddDays(1)
            $script:ctx.DeadlineUtc=$script:now.AddSeconds(30)
            $script:result.ExecutionAttempt='2-1'
            { Initialize-SpunWindow $script:ctx $script:result $script:now } | Should Throw 'SPUN-RERUN'
            Assert-MockCalled Invoke-RestMethod -Times 0 -Exactly -Scope It
        }
        It 'requires both attempt numbers' {
            $script:result.ExecutionAttempt='-'
            { Initialize-SpunWindow $script:ctx $script:result $script:now } | Should Throw 'SPUN-RERUN'
        }
        It 'rejects new work at the reserve and rejects a closed window' {
            $script:rules.endTime='10:15'
            { Initialize-SpunWindow $script:ctx $script:result $script:now } | Should Throw 'reserve'
            $script:rules.endTime='10:00'
            { Initialize-SpunWindow $script:ctx $script:result $script:now } | Should Throw 'Outside'
        }
        It 'uses the opening weekday across midnight and converts the environment time zone' {
            $script:rules.timeZone='Central Europe Standard Time'
            $script:rules.businessDays='Monday'
            $script:rules.startTime='22:00'
            $script:rules.endTime='02:00'
            $at=$script:now.Date.AddHours(23.5)
            (Get-SpunBusinessWindow $script:check $at).Close | Should Be $at.AddHours(1.5)
        }
        It 'blocks missing, disabled, duplicated and unreadable checks' {
            { Get-SpunBusinessWindow @() $script:now } | Should Throw
            { Get-SpunBusinessWindow @($script:check,$script:check) $script:now } | Should Throw
            $script:check.isDisabled=$true
            { Get-SpunBusinessWindow $script:check $script:now } | Should Throw
            $script:check.isDisabled=$false
            $script:rules.timeZone='unknown-zone'
            { Get-SpunBusinessWindow $script:check $script:now } | Should Throw
        }
        It 'reads only the environment checks in preview' {
            $script:result.PlanOnly=$true
            Initialize-SpunWindow $script:ctx $script:result $script:now
        }
    }
}
