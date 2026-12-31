# Scheduled runs only. Dates are local calendar dates until both boundaries are known.
function Get-SpunCalendarDate {
    param([datetime]$Month, [string]$Week, [string]$Day)
    $weeks = @('First','Second','Third','Fourth','Last')
    if ($Week -notin $weeks -or $Day -notin [Enum]::GetNames([DayOfWeek])) {
        throw 'SPUN-TIME: Set maintenanceWeek to First, Second, Third, Fourth or Last and use a full weekday name.'
    }
    $first = [datetime]::new($Month.Year,$Month.Month,1)
    $weekday = [int][DayOfWeek]$Day
    if ($Week -eq 'Last') {
        $last = $first.AddMonths(1).AddDays(-1)
        return $last.AddDays(-((7 + [int]$last.DayOfWeek - $weekday) % 7))
    }
    $offset = (7 + $weekday - [int]$first.DayOfWeek) % 7
    return $first.AddDays($offset + 7 * [array]::IndexOf($weeks,($weeks -eq $Week)[0]))
}

function Get-SpunCalendarWindow {
    param([string]$Week, [string]$Day, [string]$Start, [string]$End, [string]$TimeZone,
          [datetime]$QueuedUtc, [string]$TestDate, [switch]$Production)
    $culture = [Globalization.CultureInfo]::InvariantCulture
    try {
        $zone = [TimeZoneInfo]::FindSystemTimeZoneById($TimeZone)
        $from = [timespan]::ParseExact($Start,'hh\:mm',$culture)
        $to = [timespan]::ParseExact($End,'hh\:mm',$culture)
    } catch { throw 'SPUN-TIME: Set a valid time zone and use 24-hour HH:mm for both times.' }
    if ($from -eq $to) { throw 'SPUN-TIME: Opening and closing times must differ.' }
    if ($Production) {
        try { $test = [datetime]::ParseExact($TestDate,'yyyy-MM-dd',$culture) }
        catch { throw 'SPUN-TIME: Missing or invalid Test opening date from this run.' }
        $date = Get-SpunCalendarDate $test $Week $Day
        if ($date -le $test) { $date = Get-SpunCalendarDate $test.AddMonths(1) $Week $Day }
    } else {
        if ($QueuedUtc.Kind -ne 'Utc') { throw 'SPUN-TIME: Missing UTC queue time.' }
        $month = [TimeZoneInfo]::ConvertTimeFromUtc($QueuedUtc,$zone)
        $date = Get-SpunCalendarDate $month $Week $Day
    }
    $open = $date.Add($from)
    $close = $date.Add($to)
    if ($to -lt $from) { $close = $close.AddDays(1) }
    foreach ($boundary in @($open,$close)) {
        if ($zone.IsInvalidTime($boundary) -or $zone.IsAmbiguousTime($boundary)) {
            throw 'SPUN-TIME: Invalid or ambiguous local window boundary at the clock change.'
        }
    }
    [pscustomobject]@{
        Date = $date.ToString('yyyy-MM-dd',$culture)
        Open = [TimeZoneInfo]::ConvertTimeToUtc($open,$zone)
        Close = [TimeZoneInfo]::ConvertTimeToUtc($close,$zone)
    }
}

function Get-SpunCalendarDelay {
    param($Window,[datetime]$NowUtc)
    if ($NowUtc -ge $Window.Close) { throw 'SPUN-TIME: Approved YAML window has expired. No rollover.' }
    $minutes = [Math]::Max(0.0,[Math]::Ceiling(($Window.Open - $NowUtc).TotalMinutes))
    # A server job can run for 30 days. Two parts cover even a 35-day gap.
    $first = [Math]::Min(40320.0,$minutes)
    if ($minutes - $first -gt 40320) { throw 'SPUN-TIME: Wait exceeds the supported two server jobs.' }
    [pscustomobject]@{First=[int]$first; Second=[int]($minutes - $first)}
}

function Read-SpunApprovedWindow {
    param([string]$OpenUtc,[string]$CloseUtc,[datetime]$NowUtc)
    try {
        $open = [datetime]::ParseExact($OpenUtc,'o',[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind)
        $close = [datetime]::ParseExact($CloseUtc,'o',[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind)
    } catch { throw 'SPUN-TIME: Missing or invalid UTC calendar outputs.' }
    if ($open.Kind -ne 'Utc' -or $close.Kind -ne 'Utc' -or $NowUtc -lt $open -or $NowUtc -ge $close) {
        throw 'SPUN-TIME: Outside the approved YAML window. No rollover.'
    }
    [pscustomobject]@{Open=$open; Close=$close}
}

function Publish-SpunCalendar {
    param([datetime]$NowUtc)
    if ($env:SYSTEM_STAGEATTEMPT -ne '1' -or $env:SYSTEM_JOBATTEMPT -ne '1') {
        throw 'SPUN-RERUN: Start a new approved run.'
    }
    $settings = @{
        Week=$env:SPUN_WEEK; Day=$env:SPUN_DAY; Start=$env:SPUN_START
        End=$env:SPUN_END; TimeZone=$env:SPUN_ZONE
    }
    if ($env:SPUN_TARGET -eq 'Test') {
        # Approval may arrive in another month. Never anchor the cycle to approval time.
        $uri = "$($env:SYSTEM_COLLECTIONURI)$($env:SYSTEM_TEAMPROJECTID)/_apis/build/builds/$($env:BUILD_BUILDID)?api-version=7.1"
        $run = Invoke-RestMethod -Uri $uri -Headers @{Authorization="Bearer $env:SPUN_BUILD_TOKEN"} -TimeoutSec 30 -MaximumRedirection 0 -ErrorAction Stop
        if (!$run.queueTime -or $run.id -ne $env:BUILD_BUILDID) { throw 'SPUN-TIME: Cannot verify this build queue time.' }
        $settings.QueuedUtc = ([datetimeoffset]$run.queueTime).UtcDateTime
    } elseif ($env:SPUN_TARGET -eq 'Production') {
        $settings.Production = $true
        $settings.TestDate = $env:SPUN_TEST_DATE
    } else { throw 'SPUN-TIME: Unknown deployment target.' }
    $window = Get-SpunCalendarWindow @settings
    if (!$PSBoundParameters.ContainsKey('NowUtc')) { $NowUtc = [datetime]::UtcNow }
    $delay = Get-SpunCalendarDelay $window $NowUtc
    $open = $window.Open.ToString('o')
    $close = $window.Close.ToString('o')
    Write-Host "SPUN $env:SPUN_TARGET | $($window.Date) $env:SPUN_START to $env:SPUN_END ($env:SPUN_ZONE) | $open to $close"
    Write-Host "##vso[task.setvariable variable=LocalDate;isOutput=true]$($window.Date)"
    Write-Host "##vso[task.setvariable variable=OpenUtc;isOutput=true]$open"
    Write-Host "##vso[task.setvariable variable=CloseUtc;isOutput=true]$close"
    Write-Host "##vso[task.setvariable variable=First;isOutput=true]$($delay.First)"
    Write-Host "##vso[task.setvariable variable=Second;isOutput=true]$($delay.Second)"
}
