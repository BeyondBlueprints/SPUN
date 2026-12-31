function Get-SpunValue {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
    } elseif ($Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $Default
}

function Get-SpunNow { [datetime]::UtcNow }

# Only SPUN diagnostics belong in the ADO task and Summary. Raw exceptions
# can contain command arguments, response bodies or credentials.
function Format-SpunFailure {
    param([string]$Message, [string]$ScriptName)
    if ($ScriptName -notmatch '^[a-z0-9_-]+\.ps1$') { $ScriptName = 'Patch Updater' }
    if ($Message -notmatch '^SPUN-[A-Z0-9-]+:') {
        return "$ScriptName - Unexpected error. Review the maintenance evidence."
    }
    $line = ($Message -split '[\r\n]', 2)[0]
    $line = $line -replace '##(vso)?\[', '['
    $line = $line -replace '(?i)https?://\S+|Bearer\s+\S+|(?:token|secret|password|sig)\s*[:=]\s*\S+', '[redacted]'
    return "$ScriptName - $line"
}

function Write-SpunTaskFailure {
    param($Result)
    $message = [string]$Result.Error
    if ($message -match '^SPUN-KUBECTL:') { return } # Already logged at the command.
    $code = 'SPUN-FAILED'
    if ($message -match '^(SPUN-[A-Z0-9-]+):') { $code = $Matches[1] }
    $detail = Format-SpunFailure $message (Get-SpunValue $Result 'FailureScript' 'Invoke-SpunPatchUpdater.ps1')
    $detail = $detail.Replace('%','%AZP25')
    Write-Host "##vso[task.logissue type=error;code=$code;]$detail"
}

function Assert-SpunTime {
    param($Context, [switch]$Mutation)
    $remaining = ($Context.DeadlineUtc - (Get-SpunNow)).TotalMinutes
    if ($remaining -le 0 -or ($Mutation -and $remaining -le 15)) {
        throw 'SPUN-TIMEOUT: Change window exhausted or validation/reporting reserve reached. Azure operations may still be running.'
    }
    if ($Mutation -and ($remaining - 15) -le (Get-SpunValue $Context rollbackReserveMinutes 0)) {
        throw 'SPUN-TIMEOUT: Rollback reserve reached. No new upgrades or workload changes can start.'
    }
}

function New-SpunRecoveryContext {
    param($Context)
    # Only recovery can use the rollback reserve. Keep the same close and final 15 minutes.
    $recovery = $Context.PSObject.Copy()
    $recovery.RollbackReserveMinutes = 0
    return $recovery
}

function Wait-SpunCondition {
    param($Context, [scriptblock]$Condition, [string]$Description, [int]$TimeoutSeconds = 600, [switch]$PoolValidation)
    $end = (Get-SpunNow).AddSeconds($TimeoutSeconds)
    if ($end -gt $Context.DeadlineUtc) { $end = $Context.DeadlineUtc }
    $previousEnd = Get-SpunValue $Context 'WaitDeadlineUtc'
    if ($previousEnd -and $previousEnd -lt $end) { $end = $previousEnd }
    $Context | Add-Member -NotePropertyName WaitDeadlineUtc -NotePropertyValue $end -Force
    try {
        do {
            Assert-SpunTime $Context
            if (& $Condition) { Assert-SpunTime $Context; return }
            $remaining = ($end - (Get-SpunNow)).TotalSeconds
            # A final partial sleep can leave a fraction of a second for a new poll.
            # If the next 30-second poll would have less than one second to run,
            # finish the validation wait and use the pool timeout below.
            if ($PoolValidation -and $remaining -lt 31) {
                if ($remaining -gt 0) {
                    Start-Sleep -Milliseconds ([int][Math]::Ceiling($remaining * 1000))
                }
                break
            }
            if ($remaining -lt 1) { break }
            Start-Sleep -Seconds ([int][Math]::Min(30, [Math]::Floor($remaining)))
        } while ((Get-SpunNow) -lt $end)
        $timeout = [TimeoutException]::new("SPUN-VALIDATION: Timed out waiting for $Description.")
        if ($PoolValidation) { $timeout.Data['SpunPoolValidation'] = $true }
        throw $timeout
    } finally { $Context.WaitDeadlineUtc = $previousEnd }
}

function Format-SpunKubectlFailure {
    param([string[]]$Arguments, [string]$ErrorText, [int]$ExitCode)

    # Show the operation, never the temporary kubeconfig, authentication flags or payloads.
    $parts = @('kubectl')
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $arg = $Arguments[$i]
        if ($arg -in '--kubeconfig','--token','--password','--client-key','--client-certificate') {
            $i++
            continue
        }
        if ($arg -match '^--request-timeout=\d+s$') { continue }
        if ($arg -in '-n','-l','-o','--resource-version') {
            $i++
            if ($i -ge $Arguments.Count) { break }
            $value = $Arguments[$i]
            if ($value -match '^(?:(?:kubernetes\.azure\.com/agentpool|istio\.io/rev)=)?[a-z0-9._-]{1,253}$') {
                $parts += $arg, $value
            }
        } elseif ($arg -match '^(--all-namespaces|--ignore-not-found|--overwrite|istio\.io/rev=[a-z0-9.-]+)$') {
            $parts += $arg
        } elseif ($arg -match '^(deployment/)?[a-z0-9][a-z0-9._-]{0,252}$') {
            $parts += $arg
        } else {
            # Unknown options may carry credentials. Do not copy their values.
            $parts += '[omitted]'
            break
        }
    }

    $command = $parts -join ' '
    $reason = 'Command failed'
    if ($ErrorText -match '\bForbidden\b') { $reason = 'Forbidden' }
    elseif ($ErrorText -match '\b(Unauthorized|NotFound|Conflict|BadRequest|Invalid|AlreadyExists)\b') {
        $reason = $Matches[1]
    }
    $message = "SPUN-KUBECTL: $command failed: $reason (exit $ExitCode)."
    if ($reason -ne 'Forbidden') { return $message }

    # Use only fields actually supplied by the Kubernetes API. Never infer the caller from az login.
    $identity = 'not reported by Kubernetes'
    $permission = 'not reported by Kubernetes'
    $scope = 'not reported by Kubernetes'
    if ($ErrorText -match '\bUser "([a-z0-9_:@.+#/-]{1,256})" cannot ') {
        $identity = $Matches[1]
    }
    if ($ErrorText -match '\bcannot ([a-z]+) resource "([a-z0-9./-]+)"(?: in API group "([a-z0-9.-]*)")?') {
        $permission = "$($Matches[1]) $($Matches[2])"
        if ($Matches.ContainsKey(3)) {
            $group = $Matches[3]
            if (-not $group) { $group = 'core' }
            $permission += " (API group $group)"
        }
    }
    if ($ErrorText -match 'in the namespace "([a-z0-9.-]+)"') { $scope = "namespace $($Matches[1])" }
    elseif ($ErrorText -match 'at the cluster scope') { $scope = 'cluster' }
    return "$message Identity: $identity | Denied: $permission | Scope: $scope"
}

function Invoke-SpunCommand {
    <# Native commands run in a child Windows PowerShell process. Arguments are
       transported as base64 JSON, never interpolated into a shell command.
       Service-connection Azure CLI environment variables are inherited.
       No token, response body or complete raw stderr is copied into evidence. #>
    param($Context, [ValidateSet('az', 'kubectl', 'kubelogin')][string]$Command,
        [string[]]$Arguments, [switch]$Json, [int]$TimeoutSeconds = 120)
    Assert-SpunTime $Context
    $commandEnd = $Context.DeadlineUtc
    $waitEnd = Get-SpunValue $Context 'WaitDeadlineUtc'
    if ($waitEnd -and $waitEnd -lt $commandEnd) { $commandEnd = $waitEnd }
    $seconds = [Math]::Min($TimeoutSeconds, ($commandEnd - (Get-SpunNow)).TotalSeconds)
    if ($seconds -le 0) {
        throw 'SPUN-TIMEOUT: No time remains for a command.'
    }
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(
        (@{
        Command = $Command
        Arguments = @($Arguments)
    } | ConvertTo-Json -Compress -Depth 10)))
    $child = @'
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
try {
    $p = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD__')) | ConvertFrom-Json
    $nativeArguments = @($p.Arguments)
    & $p.Command @nativeArguments
    exit $LASTEXITCODE
} catch { [Console]::Error.WriteLine($_.Exception.Message); exit 1 }
'@.Replace('__PAYLOAD__', $payload)
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $info.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' +
        [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $info
    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit([int][Math]::Max(1, [Math]::Floor($seconds * 1000)))) {
            $process.Kill()
            throw "SPUN-TIMEOUT: $Command request timed out; inspect Azure operation state before a new approved run."
        }
        $output = $stdout.Result
        $errorText = $stderr.Result
        if ($process.ExitCode -ne 0) {
            if ($Command -eq 'kubectl') {
                $failure = Format-SpunKubectlFailure $Arguments $errorText $process.ExitCode
                # The caller can catch the exception during recovery. Keep the original denial visible.
                Write-Host "##vso[task.logissue type=error;code=SPUN-KUBECTL;]$failure"
                throw $failure
            }
            # Preserve a safe Azure error code (quota/subnet errors included), not raw output.
            $code = 'NativeCommandFailed'
            if ($errorText -match '(?m)(?:ERROR:\s*)?\(([A-Za-z][A-Za-z0-9._-]+)\)') { $code = $Matches[1] }
            elseif ($errorText -match '"code"\s*:\s*"([A-Za-z][A-Za-z0-9._-]+)"') { $code = $Matches[1] }
            elseif ($errorText -match '(?im)^ERROR:\s*(?:\(404\)\s*)?Not Found') { $code = 'NotFound' }
            throw "SPUN-AZURE: $Command $($Arguments[0..([Math]::Min(2,$Arguments.Count-1))] -join ' ') failed: $code (exit $($process.ExitCode))."
        }
        if ($Json) {
            if ([string]::IsNullOrWhiteSpace($output)) {
                throw "SPUN-CONTRACT: $Command returned no JSON."
            }
            return ($output | ConvertFrom-Json)
        }
        return $output
    } finally { $process.Dispose() }
}

function Invoke-SpunAz {
    param($Context, [string[]]$Arguments, [switch]$NoJson)
    $format = 'json'
    if ($NoJson) { $format = 'none' }
    Invoke-SpunCommand $Context az ($Arguments + @('--subscription', $Context.SubscriptionId,
        '--only-show-errors', '--output', $format)) -Json:(-not $NoJson)
}

function Invoke-SpunKubectl {
    param($Context, [string[]]$Arguments, [switch]$NoJson)
    $argsWithConfig = @('--kubeconfig', $Context.KubeconfigPath, '--request-timeout=30s') + $Arguments
    if (-not $NoJson) { $argsWithConfig += @('-o', 'json') }
    Invoke-SpunCommand $Context kubectl $argsWithConfig -Json:(-not $NoJson)
}

function Get-SpunCluster {
    param($Context)
    Invoke-SpunAz $Context @('aks', 'show', '--resource-group', $Context.ResourceGroup, '--name', $Context.ClusterName)
}

function Get-SpunPools {
    param($Context)
    @(Invoke-SpunAz $Context @('aks', 'nodepool', 'list', '--resource-group', $Context.ResourceGroup, '--cluster-name', $Context.ClusterName))
}

function Get-SpunPoolProfile {
    param($Context, [string]$Name)
    Invoke-SpunAz $Context @('aks', 'nodepool', 'get-upgrades', '--resource-group', $Context.ResourceGroup,
        '--cluster-name', $Context.ClusterName, '--nodepool-name', $Name)
}

function Wait-SpunAzureIdle {
    param($Context, [switch]$AllowFailed, $Result)
    Wait-SpunCondition $Context {
        $resources = @((Get-SpunCluster $Context)) + @(Get-SpunPools $Context)
        $busy = $false
        foreach ($resource in $resources) {
            $state = [string](Get-SpunValue $resource 'provisioningState')
            if ($state -eq 'Succeeded') { continue }
            $terminalFailure = $state -in @('Failed', 'Canceled', 'Cancelled')
            if (-not $terminalFailure) { $busy = $true }
            if ($Result) {
                $poolName = $null
                if ($resource -ne $resources[0]) { $poolName = [string]$resource.name }
                Wait-SpunExistingOperation $Context $Result $poolName -AllowFailed:$AllowFailed
            }
            if ($terminalFailure -and -not $AllowFailed) {
                throw "SPUN-AZURE: $($resource.name) operation state is $state. Operator recovery is required."
            }
        }
        return (-not $busy)
    } 'Azure cluster and pool operations to finish' -TimeoutSeconds ([int][Math]::Min(
        [int]::MaxValue, [Math]::Max(1, ($Context.DeadlineUtc - (Get-SpunNow)).TotalSeconds)))
}

function Test-SpunHttp {
    param($Context, $Started = (Get-SpunNow))
    # The outer failure handler uses the active component if this check throws.
    $previousComponent = $Context.CheckComponent
    $Context.CheckComponent = 'appurlcheck'
    # Check the configured URL once, then retry up to three times a minute apart.
    for ($attempt = 0; $attempt -le 3; $attempt++) {
        Assert-SpunTime $Context
        $seconds = [int][Math]::Min(30, [Math]::Floor(($Context.DeadlineUtc - (Get-SpunNow)).TotalSeconds))
        if ($seconds -lt 1) {
            throw 'SPUN-TIMEOUT: Application request cannot finish within the window.'
        }
        try {
            $response = Invoke-WebRequest -Uri $Context.ApplicationUrl -UseBasicParsing -Method Get `
                -MaximumRedirection 0 -TimeoutSec $seconds -ErrorAction Stop
            $detail = 'HTTP '+[int]$response.StatusCode
        } catch {
            $detail = 'request failed'
            $reply = Get-SpunValue $_.Exception 'Response'
            if ($reply) { $detail = 'HTTP '+[int]$reply.StatusCode }
            elseif ($_.Exception -is [Net.WebException]) { $detail = [string]$_.Exception.Status }
        }
        Assert-SpunTime $Context
        if ($detail -eq 'HTTP 200') {
            if ($Context.PSObject.Properties['Activities'] -and $null -ne $Context.Activities) {
                Add-SpunActivity $Context.Activities validator appurlcheck '' Success "$($Context.CheckStage) GET returned HTTP 200 on attempt $($attempt+1)." 'Runtime.ps1' -Timing (New-SpunTiming $Started)
            }
            $Context.CheckComponent = $previousComponent
            return
        }
        if ($attempt -lt 3) {
            if (($Context.DeadlineUtc - (Get-SpunNow)).TotalSeconds -le 60) { break }
            Start-Sleep -Seconds 60
        }
    }
    $count = [Math]::Min(4, $attempt + 1)
    throw "SPUN-HTTP: Application URL did not return HTTP 200 without redirects. GET returned $detail after $count attempt(s)."
}
