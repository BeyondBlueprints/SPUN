function Get-SpunPoolNodes {
    param($Context, [string]$PoolName)
    $list = Invoke-SpunKubectl $Context @('get', 'nodes', '-l', "kubernetes.azure.com/agentpool=$PoolName")
    @($list.items)
}

function Test-SpunNodes {
    param($Context, [string]$PoolName, [string]$NodeImage, [string]$KubernetesVersion)
    $nodes = @(Get-SpunPoolNodes $Context $PoolName)
    $pools = @(Get-SpunPools $Context | Where-Object name -eq $PoolName)
    # A partial list of Ready nodes can hide a missing node.
    if ($pools.Count -ne 1) { return $false }
    if ($KubernetesVersion -and (Get-SpunValue $pools[0] 'currentOrchestratorVersion' $pools[0].orchestratorVersion) -ne $KubernetesVersion) { return $false }
    $expectedCount = [int]$pools[0].count
    if ($expectedCount -le 0 -or $nodes.Count -lt $expectedCount) { return $false }
    if ($NodeImage -and $pools[0].nodeImageVersion -ne $NodeImage) { return $false }
    foreach ($node in $nodes) {
        if ($null -ne (Get-SpunValue $node.metadata 'deletionTimestamp')) { return $false }
        $ready = @($node.status.conditions | Where-Object {
            $_.type -eq 'Ready' -and $_.status -eq 'True'
        })
        if ($ready.Count -ne 1) { return $false }
        if ($NodeImage -and (Get-SpunValue $node.metadata.labels 'kubernetes.azure.com/node-image-version') -ne $NodeImage) { return $false }
        if ($KubernetesVersion -and ([string]$node.status.nodeInfo.kubeletVersion).TrimStart('v') -ne $KubernetesVersion) { return $false }
    }
    return $true
}

function Test-SpunSelector {
    param($Labels, $Selector)
    foreach ($property in @((Get-SpunValue $Selector 'matchLabels' ([pscustomobject]@{})).PSObject.Properties)) {
        if ((Get-SpunValue $Labels $property.Name) -ne $property.Value) { return $false }
    }
    foreach ($expression in @(Get-SpunValue $Selector 'matchExpressions' @())) {
        $value = Get-SpunValue $Labels $expression.key
        switch ($expression.operator) {
            'In' {
                if ($null -eq $value -or $value -notin @($expression.values)) { return $false }
            }
            'NotIn' {
                if ($null -ne $value -and $value -in @($expression.values)) { return $false }
            }
            'Exists' {
                if ($null -eq $value) { return $false }
            }
            'DoesNotExist' {
                if ($null -ne $value) { return $false }
            }
            default {
                throw 'SPUN-PDB: Unsupported label selector operator.'
            }
        }
    }
    return $true
}

function Test-SpunDisruptionBudgets {
    param($Context, [string[]]$PoolNames)
    if ($PoolNames.Count -eq 0) { return $true }
    $nodeNames = @()
    foreach ($poolName in $PoolNames) {
        $nodeNames += @(Get-SpunPoolNodes $Context $poolName | ForEach-Object { $_.metadata.name })
    }
    $pods = Invoke-SpunKubectl $Context @('get', 'pods', '--all-namespaces')
    $budgets = Invoke-SpunKubectl $Context @('get', 'pdb', '--all-namespaces')
    foreach ($pod in @($pods.items)) {
        if ((Get-SpunValue $pod.spec 'nodeName') -notin $nodeNames -or $pod.status.phase -in @('Succeeded', 'Failed')) { continue }
        $owners = @(Get-SpunValue $pod.metadata 'ownerReferences' @())
        if (@($owners | Where-Object { $_.kind -eq 'DaemonSet' }).Count -gt 0 -or
            $null -ne (Get-SpunValue (Get-SpunValue $pod.metadata 'annotations') 'kubernetes.io/config.mirror')) { continue }
        $matchingBudgetCount = 0
        foreach ($pdb in @($budgets.items)) {
            if ($pdb.metadata.namespace -ne $pod.metadata.namespace) { continue }
            $selector = Get-SpunValue $pdb.spec 'selector'
            if ($null -eq $selector) { continue }
            if (Test-SpunSelector $pod.metadata.labels $selector) {
                $matchingBudgetCount++
                if ([long](Get-SpunValue $pdb.status 'observedGeneration' -1) -lt [long]$pdb.metadata.generation -or
                    [int](Get-SpunValue $pdb.status 'disruptionsAllowed' 0) -le 0) { return $false }
            }
        }
        # Overlapping budgets make eviction unsafe. Leave them for the operator.
        if ($matchingBudgetCount -gt 1) { return $false }
    }
    return $true
}
