# The deployment job has already passed environment approvals and holds the exclusive lock.
# Use the job token only for the current project's environment checks.
function Invoke-SpunAdo {
    param($Context, [string]$Path)
    $seconds = [Math]::Floor(($Context.DeadlineUtc - (Get-SpunNow)).TotalSeconds)
    if ($seconds -lt 1) { throw 'SPUN-TIMEOUT: No time remains for ADO verification.' }
    $request = @{
        Uri = "$($env:SYSTEM_COLLECTIONURI)$($env:SYSTEM_TEAMPROJECTID)/_apis/$Path"
        Headers = @{Authorization = "Bearer $script:SpunJobToken"}
        TimeoutSec = [int][Math]::Min(30, $seconds)
        MaximumRedirection = 0
        ErrorAction = 'Stop'
        UseBasicParsing = $true
    }
    try { Invoke-RestMethod @request }
    catch { throw 'SPUN-ADO: Cannot verify environment checks. Check job permissions and connectivity.' }
}

function Get-SpunBusinessWindow {
    param($Checks, [datetime]$NowUtc, [int]$TestWindowMinutes = 0)
    # ADO Evaluate Business Hours task. Display names can be changed by Operations.
    $hours = @($Checks | Where-Object {
        $settings = Get-SpunValue $_ 'settings'
        (Get-SpunValue (Get-SpunValue $settings 'definitionRef') 'id') -eq '445fde2f-6c39-441c-807f-8a59ff2e075f' -and
            -not (Get-SpunValue $_ 'isDisabled' $false)
    })
    # A manual Test duration can supply a missing window, never extend an existing one.
    if ($TestWindowMinutes -gt 0) {
        $testClose = $NowUtc.AddMinutes($TestWindowMinutes)
        if ($hours.Count -eq 0) {
            return [pscustomobject]@{Open=$NowUtc; Close=$testClose}
        }
    }
    if ($hours.Count -ne 1) { throw 'SPUN-TIME: Expected one enabled Business Hours check on this ADO environment.' }
    try {
        $rules = $hours[0].settings.inputs
        $zone = [TimeZoneInfo]::FindSystemTimeZoneById($rules.timeZone)
        $local = [TimeZoneInfo]::ConvertTimeFromUtc($NowUtc, $zone)
        $days = $rules.businessDays -split '\s*,\s*'
        $from = [timespan]::ParseExact($rules.startTime, 'hh\:mm', $null)
        $to = [timespan]::ParseExact($rules.endTime, 'hh\:mm', $null)
    } catch { throw 'SPUN-TIME: Cannot verify the Business Hours days, time zone or times.' }
    $day = $local.Date
    if ($from -gt $to -and $local.TimeOfDay -lt $to) { $day = $day.AddDays(-1) }
    $open = $day.Add($from)
    $close = $day.Add($to)
    if ($from -gt $to) { $close = $close.AddDays(1) }
    foreach ($boundary in @($open,$close)) {
        if ($zone.IsInvalidTime($boundary) -or $zone.IsAmbiguousTime($boundary)) {
            throw 'SPUN-TIME: Business Hours boundary is ambiguous or invalid at the clock change.'
        }
    }
    if ($day.DayOfWeek.ToString() -notin $days -or $local -lt $open -or $local -ge $close) {
        throw 'SPUN-TIME: Outside the approved Business Hours window.'
    }
    $closeUtc = [TimeZoneInfo]::ConvertTimeToUtc($close, $zone)
    if ($TestWindowMinutes -gt 0 -and $testClose -lt $closeUtc) { $closeUtc = $testClose }
    [pscustomobject]@{
        Open = [TimeZoneInfo]::ConvertTimeToUtc($open, $zone)
        Close = $closeUtc
    }
}

function Initialize-SpunWindow {
    param($Context, $Result, [datetime]$StartedUtc)
    $id = $env:ENVIRONMENT_ID
    if ($Result.ExecutionAttempt -ne '1-1') {
        throw 'SPUN-RERUN: Maintenance allows one attempt per environment. Investigate the failure and use a new approved pipeline run.'
    }
    if ($env:BUILD_REASON -eq 'Schedule') {
        if ($id -notmatch '^\d+$' -or $Result.BuildId -notmatch '^\d+$') { throw 'SPUN-ADO: Missing build or environment.' }
        $window = Read-SpunApprovedWindow $env:SPUN_WINDOW_OPEN $env:SPUN_WINDOW_CLOSE $StartedUtc
    } else {
        if ($id -notmatch '^\d+$' -or -not $script:SpunJobToken -or $Result.BuildId -notmatch '^\d+$') {
            throw 'SPUN-ADO: Missing deployment environment, build or job token.'
        }
        $checks = Invoke-SpunAdo $Context ('pipelines/checks/configurations?resourceType=environment&resourceId='+$id+'&$expand=settings&api-version=7.1-preview.1')
        $minutes = Get-SpunValue $Result 'TestWindowMinutes' 0
        $window = Get-SpunBusinessWindow $checks.value $StartedUtc $minutes
    }
    $Context.DeadlineUtc = $window.Close
    $Result.DeadlineUtc = $window.Close.ToString('o')
    Assert-SpunTime $Context
    if ($Result.PlanOnly) { return }
    Assert-SpunTime $Context -Mutation
    Add-SpunEvidence $Result 'ChangeWindow' $id 'Verified' $Result.DeadlineUtc
}
