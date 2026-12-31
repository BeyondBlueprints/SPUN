Set-StrictMode -Version 2.0
$script:SpunModuleRoot = $PSScriptRoot
$script:SpunOperations = @('patchupdater', 'validator', 'notifier')
foreach ($directory in @('Scheduler','PatchUpdater','Notifier')) {
    Get-ChildItem (Join-Path $PSScriptRoot $directory) -Filter '*.ps1' -File |
        # The deployment entry scripts run only when called by the pipeline.
        Where-Object { $_.Name -notlike '*.Tests.ps1' -and $_.Name -notin @('Invoke-SpunPatchUpdater.ps1','Invoke-SpunNotifier.ps1') } |
        Sort-Object FullName | ForEach-Object { . $_.FullName }
}
# Existing automation can keep calling the same implementation by its original name.
Set-Alias -Name Invoke-SpunMaintenance -Value Invoke-SpunPatchUpdater
Export-ModuleMember -Function New-SpunBuildManifest,Get-SpunMaintenancePlan,Invoke-SpunPatchUpdater,Send-SpunStatus -Alias Invoke-SpunMaintenance
