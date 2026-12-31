@{
    RootModule = 'SPUN.psm1'
    ModuleVersion = '0.3.0'
    GUID = '50285cdf-d040-4b19-a783-e9d1c183c49e'
    Author = 'SPUN Project'
    Description = 'SPUN - Scheduler, Patch Updater and Notifier. Test selects targets. Production uses validated Test results.'
    PowerShellVersion = '5.1'
    FunctionsToExport = @('New-SpunBuildManifest','Get-SpunMaintenancePlan','Invoke-SpunPatchUpdater','Send-SpunStatus')
    CmdletsToExport = @()
    VariablesToExport = @()
    AliasesToExport = @('Invoke-SpunMaintenance')
}
