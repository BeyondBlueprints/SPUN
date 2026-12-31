function Assert-SpunBuildManifest {
    param($Manifest, [string]$ExpectedBuildId)
    if ($null -eq $Manifest -or (Get-SpunValue $Manifest 'schemaVersion') -ne '3.0' -or
        [string](Get-SpunValue $Manifest 'buildId') -ne $ExpectedBuildId -or
        [string]::IsNullOrWhiteSpace($ExpectedBuildId) -or
        [string]::IsNullOrWhiteSpace([string](Get-SpunValue $Manifest 'sourceCommit')) -or
        (Get-SpunValue $Manifest 'mode') -notin @('Auto', 'Patch', 'Upgrade') -or
        (Get-SpunValue $Manifest 'moduleVersion') -ne '0.3.0') {
        throw 'SPUN-BUILD: Invalid build identity, mode or schema.'
    }
    $target = [string](Get-SpunValue (Get-SpunValue $Manifest 'targets') 'kubernetes')
    if ($target -notmatch '^\d+\.\d+\.\d+$') {
        throw 'SPUN-BUILD: Assessment must contain an exact Kubernetes target.'
    }
}

function Assert-SpunModuleFiles {
    param($Manifest, [string]$ModuleRoot = $script:SpunModuleRoot)
    $records = @(Get-SpunValue $Manifest 'moduleFiles' @())
    if ($records.Count -eq 0) {
        throw 'SPUN-BUILD: Module file hashes are missing.'
    }
    $root = [IO.Path]::GetFullPath($ModuleRoot).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $seen = @{}
    foreach ($record in $records) {
        $relative = [string]$record.path
        $file = [IO.Path]::GetFullPath((Join-Path $ModuleRoot $relative))
        if ([IO.Path]::IsPathRooted($relative) -or -not $file.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -or
            $seen.ContainsKey($file) -or -not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw 'SPUN-BUILD: Invalid module file inventory.'
        }
        $seen[$file] = $true
        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $record.sha256) {
            throw "SPUN-BUILD: Packaged module differs from the build: $relative."
        }
    }
    $actual = @(Get-ChildItem -LiteralPath $ModuleRoot -File -Recurse |
        Where-Object {
        $_.Extension -in @('.ps1', '.psm1', '.psd1') -and $_.Name -notlike '*.Tests.ps1'
    })
    if ($actual.Count -ne $records.Count -or @($actual | Where-Object { -not $seen.ContainsKey($_.FullName) }).Count) {
        throw 'SPUN-BUILD: Unexpected executable files are present in the artifact.'
    }
}

function Get-SpunModuleInventory {
    param([string]$ModuleRoot = $script:SpunModuleRoot)
    @(Get-ChildItem -LiteralPath $ModuleRoot -File -Recurse |
        Where-Object {
        $_.Extension -in @('.ps1', '.psm1', '.psd1') -and $_.Name -notlike '*.Tests.ps1'
    } |
        Sort-Object FullName | ForEach-Object {
        [pscustomobject]@{
            path = $_.FullName.Substring($ModuleRoot.TrimEnd('\', '/').Length+1).Replace('\', '/')
            sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        }
    })
}

function Assert-SpunTestValidation {
    param($Validation, $Manifest, [string]$ExpectedTestEnvironment)
    $scope = Get-SpunValue $Manifest 'upgradeScope' 'Full'
    if ((Get-SpunValue $Validation 'UpgradeScope' 'Full') -ne $scope -or
        (Get-SpunValue (Get-SpunValue $Validation 'Plan') 'UpgradeScope' 'Full') -ne $scope) {
        throw 'SPUN-TEST: Upgrade scope differs from Test.'
    }
    if ($null -eq $Validation -or (Get-SpunValue $Validation 'BuildId') -ne $Manifest.buildId -or
        (Get-SpunValue $Validation 'RunId') -ne $Manifest.buildId -or
        [string]::IsNullOrWhiteSpace($ExpectedTestEnvironment) -or
        (Get-SpunValue $Validation 'Environment') -ne $ExpectedTestEnvironment -or
        (Get-SpunValue $Validation 'OverallStatus') -ne 'Success' -or
        (Get-SpunValue $Validation 'EnvironmentType') -ne 'Test' -or
        (Get-SpunValue $Validation 'Mode') -ne $Manifest.mode -or
        (Get-SpunValue $Validation 'SourceCommit') -ne $Manifest.sourceCommit -or
        (Get-SpunValue $Validation 'SkipApplicationUrlValidation' $false) -or
        (Get-SpunValue $Validation 'TestWindowMinutes' 0) -ne 0 -or
        (Get-SpunValue $Validation 'PlanOnly' $false) -eq $true -or
        (Get-SpunValue (Get-SpunValue (Get-SpunValue $Validation 'Components') 'AKS') 'NewVersion') -ne $Manifest.targets.kubernetes) {
        throw 'SPUN-TEST: Successful Test validation for this same build is required from the configured Test environment.'
    }
    foreach ($name in @('AKS', 'Istio', 'NodeImage')) {
        $status = Get-SpunValue (Get-SpunValue (Get-SpunValue $Validation 'Components') $name) 'Status'
        if ($status -notin @('Success', 'Skipped')) {
            throw 'SPUN-TEST: Test evidence contains an incomplete or failed component.'
        }
    }
    foreach ($row in (Get-SpunValue $Validation 'Activities')) {
        if ($row.Status -notin @('Success','Skipped')) { throw 'SPUN-TEST: Failed or invalid Test activity.' }
    }
    $expectedKeys = @($Manifest.workloads | Sort-Object)
    if (($expectedKeys -join ',') -ne (@($Validation.Workloads | Sort-Object) -join ',')) {
        throw 'SPUN-TEST: Test evidence workload scope differs from Production.'
    }
}

function Assert-SpunExpectedIstio {
    param($State, $Expected)
    if ($null -eq $Expected) { return }
    if ($State.Revisions.Count -ne 1 -or $State.Revisions[0] -ne $Expected.Revisions[0]) {
        throw 'SPUN-ISTIO-PARITY: Istio revision does not match the Test evidence.'
    }
    foreach ($field in @('IstiodImages', 'GatewayImages', 'IstiodImageIds', 'GatewayImageIds')) {
        if (($State.$field -join ',') -ne ($Expected.$field -join ',')) {
            throw "SPUN-ISTIO-PARITY: $field differs from the validated Test evidence."
        }
    }
}

function Assert-SpunBuildProvenance {
    param($Manifest, [string]$RunId, [string]$PipelineId, [string]$RepositoryId, [string]$Commit)
    if ($Manifest.schemaVersion -ne '4.0' -or $Manifest.moduleVersion -ne '0.3.0' -or
        $RunId -notmatch '^[1-9][0-9]*$' -or -not $PipelineId -or -not $RepositoryId -or -not $Commit -or
        $Manifest.buildId -ne $RunId -or $Manifest.pipelineId -ne $PipelineId -or
        $Manifest.repositoryId -ne $RepositoryId -or $Manifest.sourceCommit -ne $Commit) {
        throw 'SPUN-PROVENANCE: Package does not match the current run, pipeline, repository or commit.'
    }
}
