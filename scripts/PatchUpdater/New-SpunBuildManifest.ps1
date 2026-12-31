# CI records only the identity and contents of the package.
function New-SpunBuildManifest {
    param([Parameter(Mandatory)][string]$BuildId, [Parameter(Mandatory)][string]$SourceCommit)
    [pscustomobject]@{
        schemaVersion = '4.0'
        buildId = $BuildId
        sourceCommit = $SourceCommit
        pipelineId = $env:SYSTEM_DEFINITIONID
        repositoryId = $env:BUILD_REPOSITORY_ID
        moduleVersion = '0.3.0'
        moduleFiles = @(Get-SpunModuleInventory)
    }
}
