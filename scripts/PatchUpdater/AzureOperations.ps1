# AKS exposes operation status on the cluster and agent-pool resource scopes.
# Use az rest so an aks-preview extension is not installed implicitly.
function Get-SpunOperationScope {
    param($Context, [string]$PoolName)
    $scope = '/subscriptions/'+[uri]::EscapeDataString($Context.SubscriptionId)+'/resourceGroups/'+
        [uri]::EscapeDataString($Context.ResourceGroup)+'/providers/Microsoft.ContainerService/managedClusters/'+
        [uri]::EscapeDataString($Context.ClusterName)
    if ($PoolName) {
        $scope += '/agentPools/'+[uri]::EscapeDataString($PoolName)
    }
    $scope
}

function Get-SpunAzureOperation {
    param($Context, [string]$Scope, [string]$OperationId = 'latest', [switch]$AllowMissing)
    $url = 'https://management.azure.com'+$Scope+'/operations/'+[uri]::EscapeDataString($OperationId)+'?api-version=2026-09-02-preview'
    try {
        $operation = Invoke-SpunAz $Context @('rest', '--method', 'get', '--url', $url)
    } catch {
        if ($AllowMissing -and $_.Exception.Message -match '\b(NotFound|OperationNotFound)\b') { return $null }
        throw
    }
    if ($null -eq $operation -or $operation -is [array] -or
        -not $operation.PSObject.Properties['id'] -or $operation.id -isnot [string]) {
        throw 'SPUN-OPERATION: Azure returned an invalid operation response or ID.'
    }
    $id = $operation.id
    $prefix = $Scope+'/operations/'
    if (-not $id.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
        $id.Substring($prefix.Length) -notmatch '^[A-Za-z0-9._-]+$' -or
        $id.Substring($prefix.Length) -eq 'latest') {
        throw 'SPUN-OPERATION: Azure returned an invalid or differently scoped operation ID.'
    }
    if ($OperationId -ne 'latest' -and $id -ine ($prefix+$OperationId)) {
        throw 'SPUN-OPERATION: Azure operation identity changed while polling.'
    }
    # Validate before saving so a bad response cannot overwrite the last known state.
    if (-not $operation.PSObject.Properties['status'] -or $operation.status -isnot [string] -or
        [string]::IsNullOrWhiteSpace($operation.status)) {
        throw "SPUN-OPERATION: Azure operation $id returned a missing or invalid status."
    }
    $operation.status = $operation.status.Trim()
    $operation
}

function Save-SpunAzureOperations {
    param($Context, $Result)
    $path = Get-SpunValue $Context 'OperationJournalPath'
    if ($path) {
        # Persist only selected operation fields, never request headers, tokens or raw responses.
        $json = ConvertTo-Json -InputObject @($Result.AzureOperations.ToArray()) -Depth 15
        [IO.File]::WriteAllText($path, $json, (New-Object Text.UTF8Encoding($false)))
    }
}

function Update-SpunAzureOperationRecord {
    param($Context, $Result, $Record, $Operation)
    $Record.OperationId = [string]$Operation.id
    $Record.Status = [string](Get-SpunValue $Operation 'status')
    $Record.PercentComplete = Get-SpunValue $Operation 'percentComplete'
    $Record.StartTime = Get-SpunValue $Operation 'startTime'
    $Record.EndTime = Get-SpunValue $Operation 'endTime'
    $Record.ErrorCode = Get-SpunValue (Get-SpunValue $Operation 'error') 'code'
    $Record.ObservedAtUtc = (Get-SpunNow).ToString('o')
    Save-SpunAzureOperations $Context $Result
}

function Wait-SpunAzureOperation {
    param($Context, $Result, $Record, [switch]$AllowFailed)
    $operationName = $Record.OperationId.Substring(($Record.Scope+'/operations/').Length)
    $seconds = [int][Math]::Min([int]::MaxValue, [Math]::Max(1, ($Context.DeadlineUtc-(Get-SpunNow)).TotalSeconds))
    Wait-SpunCondition $Context {
        $operation = Get-SpunAzureOperation $Context $Record.Scope $operationName
        Update-SpunAzureOperationRecord $Context $Result $Record $operation
        if ($Record.Status -in @('Failed', 'Canceled', 'Cancelled')) {
            if ($AllowFailed) { return $true }
            throw "SPUN-OPERATION: Azure operation $($Record.OperationId) ended $($Record.Status). Error code: $($Record.ErrorCode)."
        }
        if ($Record.Status -eq 'Succeeded') { return $true }
        # Azure reports phase names during upgrades. Keep polling this ID until the deadline.
        return $false
    } ("Azure operation "+$Record.OperationId) -TimeoutSeconds $seconds
}

function Invoke-SpunAzureOperation {
    param($Context, [string[]]$Arguments, $Result, [string]$Stage, [string]$PoolName, [string]$ExpectedPreviousId,
        [string]$ExpectedPoolETag)
    $scope = Get-SpunOperationScope $Context $PoolName
    # Verify operation visibility before submission; missing history is allowed, missing permissions are not.
    $previous = Get-SpunAzureOperation $Context $scope -AllowMissing
    if ($ExpectedPreviousId -and ((Get-SpunValue $previous 'id') -ne $ExpectedPreviousId -or
        (Get-SpunValue $previous 'status') -ne 'Succeeded')) {
        throw 'SPUN-OPERATION: The failed validation no longer belongs to the latest pool operation.'
    }
    if ($previous -and (Get-SpunValue $previous 'status') -notin @('Succeeded', 'Failed', 'Canceled', 'Cancelled')) {
        throw 'SPUN-OPERATION: An existing Azure operation must finish before submitting another.'
    }
    # Last Azure read before journalling a rollback. A local comparison cannot lock the pool.
    if ($Stage -eq 'PoolRollback') {
        if ([string]::IsNullOrWhiteSpace($ExpectedPoolETag)) {
            throw 'SPUN-ROLLBACK: Missing original pool ETag.'
        }
        $pool = Invoke-SpunAz $Context @('aks','nodepool','show','--resource-group',$Context.ResourceGroup,
            '--cluster-name',$Context.ClusterName,'--name',$PoolName)
        $currentETag = [string](Get-SpunValue $pool 'eTag')
        if ($pool.name -ne $PoolName -or $pool.provisioningState -ne 'Succeeded') {
            throw 'SPUN-ROLLBACK: Cannot confirm the affected pool is still idle.'
        }
        if ([string]::IsNullOrWhiteSpace($currentETag)) {
            throw 'SPUN-ROLLBACK: Missing current pool ETag.'
        }
        if ($currentETag -cne $ExpectedPoolETag) {
            throw 'SPUN-ROLLBACK: Pool ETag changed before submission.'
        }
    }
    Assert-SpunTime $Context -Mutation
    $record = [pscustomobject]@{
        Stage = $Stage
        Scope = $scope
        PoolName = $PoolName
        OperationId = $null
        PreviousOperationId = (Get-SpunValue $previous 'id')
        SubmittedAtUtc = (Get-SpunNow).ToString('o')
        Status = 'Submitting'
        PercentComplete = $null
        StartTime = $null
        EndTime = $null
        ErrorCode = $null
        ObservedAtUtc = $null
    }
    [void]$Result.AzureOperations.Add($record)
    Save-SpunAzureOperations $Context $Result
    Assert-SpunTime $Context -Mutation
    $submitted = Get-SpunNow
    $record.SubmittedAtUtc = $submitted.ToString('o')
    $submissionError = $null
    try {
        [void](Invoke-SpunAz $Context $Arguments -NoJson)
    } catch { $submissionError = $_.Exception.Message }
    $record.Status = 'Unconfirmed'
    Save-SpunAzureOperations $Context $Result
    try {
        # The latest endpoint can lag after submission. Do not accept the previous operation as success.
        Wait-SpunCondition $Context {
            $candidate = Get-SpunAzureOperation $Context $scope -AllowMissing
            if (-not $candidate -or $candidate.id -eq $record.PreviousOperationId) { return $false }
            $operationStart = [datetime]::MinValue
            if (-not [datetime]::TryParse([string](Get-SpunValue $candidate 'startTime'), [ref]$operationStart) -or
                $operationStart.ToUniversalTime() -lt $submitted.AddSeconds(-5)) {
                throw 'SPUN-OPERATION: Latest Azure operation cannot be correlated with this submission.'
            }
            Update-SpunAzureOperationRecord $Context $Result $record $candidate
            return $true
        } 'a new Azure operation ID for the submitted action' -TimeoutSeconds 120
        Add-SpunEvidence $Result 'AzureOperation' $scope 'Captured' $record.OperationId
        Wait-SpunAzureOperation $Context $Result $record
        # Resource and node/workload validation remain separate from operation success.
        Wait-SpunAzureIdle $Context
    } catch {
        Save-SpunAzureOperations $Context $Result
        if ($submissionError) {
            throw ($submissionError+' Operation capture/status: '+$_.Exception.Message)
        }
        throw
    }
    if ($submissionError) {
        throw $submissionError
    }
}


# An operator or an earlier run may already have started work. Record it and wait.
function Wait-SpunExistingOperation {
    param($Context, $Result, $poolName, [switch]$AllowFailed)
    $scope = Get-SpunOperationScope $Context $poolName
    $operation = Get-SpunAzureOperation $Context $scope -AllowMissing
    if (-not $operation) { return }

    $record = @($Result.AzureOperations | Where-Object OperationId -eq $operation.id | Select-Object -Last 1)
    if ($record.Count -eq 0) {
        $item = [pscustomobject]@{
            Stage = 'ExistingOperation'
            Scope = $scope
            PoolName = $poolName
            OperationId = $null
            PreviousOperationId = $null
            SubmittedAtUtc = $null
            Status = 'Observed'
            PercentComplete = $null
            StartTime = $null
            EndTime = $null
            ErrorCode = $null
            ObservedAtUtc = $null
        }
        [void]$Result.AzureOperations.Add($item)
    } else { $item = $record[0] }
    Update-SpunAzureOperationRecord $Context $Result $item $operation
    Wait-SpunAzureOperation $Context $Result $item -AllowFailed:$AllowFailed
}
