#requires -Version 5.1
$ErrorActionPreference = 'Stop'

$package = Join-Path $env:BUILD_ARTIFACTSTAGINGDIRECTORY 'spun-package'
if (Test-Path -LiteralPath $package) {
    throw 'Package staging already exists. Use a clean staging directory.'
}
$scripts = Join-Path $package 'scripts'
$source = Split-Path $PSScriptRoot -Parent
$module = Import-Module (Join-Path $source 'SPUN.psd1') -Force -PassThru
$manifest = New-SpunBuildManifest -BuildId $env:BUILD_BUILDID -SourceCommit $env:BUILD_SOURCEVERSION
[void][IO.Directory]::CreateDirectory($package)
Copy-Item -LiteralPath $source -Destination $scripts -Recurse
& $module {
    param($identity, $root)
    Assert-SpunModuleFiles $identity $root
    Assert-SpunBuildProvenance $identity $env:BUILD_BUILDID $env:SYSTEM_DEFINITIONID $env:BUILD_REPOSITORY_ID $env:BUILD_SOURCEVERSION
} $manifest $scripts
$manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $package 'package.json') -Encoding UTF8
$config = Join-Path (Split-Path $source -Parent) 'config'
$destination = Join-Path $package 'config'
[void][IO.Directory]::CreateDirectory($destination)
Get-ChildItem -LiteralPath $config -File -Filter '*.json' | Copy-Item -Destination $destination
