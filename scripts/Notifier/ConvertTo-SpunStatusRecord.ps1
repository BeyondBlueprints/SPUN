function ConvertTo-SpunStatusRecord {
    param($Result)
    $record = $Result | Select-Object SchemaVersion, BuildId, SourceCommit, RunId, ExecutionAttempt, Environment, EnvironmentType, Mode,
        Activities, Location, SubscriptionId, ResourceGroup, ClusterName, ClusterResourceId, ChangeReference, StartedAtUtc, FinishedAtUtc, OverallStatus, PreviousPoolKubernetesVersions,
        PoolKubernetesVersions, NodeImageResults, Workloads, Error
    $components = [ordered]@{}
    foreach ($name in @('AKS', 'Istio', 'NodeImage')) {
        $component = $Result.Components[$name]
        $previous = $component.PreviousVersion
        $new = $component.NewVersion
        if ($name -eq 'Istio') {
            $previous = Get-SpunIstioVersionSummary $previous
            $new = Get-SpunIstioVersionSummary $new
        }
        $components[$name] = [ordered]@{
            Status = $component.Status
            PreviousVersion = $previous
            NewVersion = $new
            Reason = $component.Reason
        }
    }
    $record | Add-Member -NotePropertyName Components -NotePropertyValue $components
    $record
}

function Assert-SpunFinalStatusIdentity {
    param($Status, [string]$RunId, [string]$BuildId,
        [string]$Environment, [string]$EnvironmentType, [string]$ExecutionAttempt)
    if ((Get-SpunValue $Status 'ExecutionAttempt') -ne $ExecutionAttempt -or
        (Get-SpunValue $Status 'EnvironmentType') -ne $EnvironmentType -or
        (Get-SpunValue $Status 'RunId') -ne $RunId -or
        (Get-SpunValue $Status 'Environment') -ne $Environment -or
        (Get-SpunValue $Status 'BuildId') -ne $BuildId) {
        throw 'SPUN-FINAL: Status belongs to a different run, environment or execution attempt.'
    }
}

# Only send version information to Log Analytics. Pod names and health details stay in ADO.
function Get-SpunIstioVersionSummary {
    param($state)
    if ($null -eq $state) { return $null }

    $version = $state | Select-Object Revisions, IstiodImages, GatewayImages,
        IstiodImageIds, GatewayImageIds, SidecarImage, SidecarImageId
    $workloads = @($state.Workloads | Select-Object Namespace, Deployment, Images, ImageIds)
    $version | Add-Member -NotePropertyName Workloads -NotePropertyValue $workloads
    return $version
}
