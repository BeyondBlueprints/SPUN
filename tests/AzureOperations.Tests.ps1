#requires -Version 5.1
Import-Module (Join-Path $PSScriptRoot '../scripts/SPUN.psd1') -Force
InModuleScope SPUN {
    Describe 'Azure operation capture and pinned polling' {
        BeforeEach {
            $script:now=[datetime]::Parse('2026-12-07T10:00:00Z').ToUniversalTime()
            $script:scenario='success';$script:submitted=$false;$script:pins=0
            $script:ctx=[pscustomobject]@{SubscriptionId='sub';ResourceGroup='rg';ClusterName='aks'
                DeadlineUtc=$script:now.AddHours(1);IstioTarget=$null;OperationJournalPath=(Join-Path $TestDrive 'azure-operations.json')}
            $script:result=[pscustomobject]@{AzureOperations=(New-Object 'Collections.Generic.List[object]')
                Evidence=(New-Object 'Collections.Generic.List[object]')}
            $script:args=@('aks','nodepool','upgrade','--name','system1','--node-image-only','--no-wait')
            Mock Get-SpunNow {$script:now}
            Mock Start-Sleep {param($Seconds)$script:now=$script:now.AddSeconds($Seconds)}
            Mock Assert-SpunIstioStable {}
            Mock Wait-SpunAzureIdle {}
            Mock Invoke-SpunAz {
                param($Context,$Arguments,$NoJson)
                if($Arguments[0] -ne 'rest'){
                    $script:submitted=$true
                    if($script:scenario -eq 'never-finish'){$script:ctx.DeadlineUtc=$script:now.AddSeconds(35)}
                    if($script:scenario -eq 'submission-timeout'){throw 'SPUN-TIMEOUT: Request timed out'}
                    return
                }
                $url=[uri]$Arguments[4];$path=$url.AbsolutePath
                $scope=$path.Substring(0,$path.LastIndexOf('/operations/'))
                $id='old';$status='Succeeded';$time=$script:now.AddHours(-1)
                if(-not $script:submitted -and $script:scenario -eq 'no-history'){throw 'SPUN-AZURE: (NotFound)'}
                if($script:submitted -and $script:scenario -ne 'stale'){$id='new';$status='InProgress';$time=[datetime]::Parse('2026-12-07T10:00:00Z')}
                if($script:scenario -eq 'busy' -and -not $script:submitted){$status='InProgress'}
                if($script:scenario -eq 'missing-id'){return [pscustomobject]@{status='Succeeded'}}
                if($script:scenario -eq 'access-denied'){throw 'SPUN-AZURE: (AuthorizationFailed)'}
                if(-not $path.EndsWith('/latest')){
                    $script:pins++
                    if($script:pins -ge 2){$status='Succeeded'}
                    if($script:scenario -eq 'failed'){$status='Failed'}
                    if($script:scenario -eq 'canceled'){$status='Canceled'}
                    if($script:scenario -eq 'cancelled'){$status='Cancelled'}
                    if($script:scenario -eq 'multi-phase-upgrade'){
                        $status=@('ProvisioningControlPlane','UpgradingAgentPools','ReconcilingAddons','Succeeded')[$script:pins-1]
                    }
                    if($script:scenario -eq 'invalid'){$status=$script:badStatus}
                    if($script:scenario -eq 'missing'){return [pscustomobject]@{id=($scope+'/operations/'+$id)}}
                    if($script:scenario -eq 'wrong-id'){$id='other'}
                }
                if($script:scenario -eq 'never-finish' -and $script:submitted){$status='AnotherAzurePhase'}
                if($script:scenario -eq 'old-timestamp' -and $script:submitted){$time=$script:now.AddHours(-1)}
                [pscustomobject]@{id=($scope+'/operations/'+$id);status=$status;startTime=$time.ToString('o')
                    percentComplete=40;error=[pscustomobject]@{code='ExampleAzureCode'}}
            }
        }
        It 'captures the pool operation, persists it immediately and polls that exact ID every 30 seconds' {
            Invoke-SpunAzureOperation $script:ctx $script:args $script:result -Stage NodeImage -PoolName system1
            $record=$script:result.AzureOperations[0]
            $record.OperationId | Should Match '/agentPools/system1/operations/new$'
            $record.Status | Should Be 'Succeeded'
            $script:pins | Should Be 2
            $journal=Get-Content -LiteralPath $script:ctx.OperationJournalPath -Raw | ConvertFrom-Json
            @($journal)[0].OperationId | Should Be $record.OperationId
            Assert-MockCalled Start-Sleep -Times 1 -Exactly -Scope It -ParameterFilter {$Seconds -eq 30}
            Assert-MockCalled Invoke-SpunAz -Times 2 -Exactly -Scope It -ParameterFilter {
                $Arguments[0] -eq 'rest' -and $Arguments[4] -match '/operations/new\?'
            }
        }
        It 'tracks the control plane upgrade to completion without querying Istio ingress' {
            $script:ctx.IstioTarget=@{Enabled=$true}
            Mock Assert-SpunIstioStable { throw 'Unauthorized' }
            Mock Invoke-SpunKubectl { throw 'Unauthorized' }
            Invoke-SpunAzureOperation $script:ctx @('aks','upgrade','--control-plane-only','--no-wait') $script:result -Stage ControlPlane
            $script:result.AzureOperations[0].Status | Should Be 'Succeeded'
            Assert-MockCalled Assert-SpunIstioStable -Times 0 -Exactly -Scope It
            Assert-MockCalled Invoke-SpunKubectl -Times 0 -Exactly -Scope It
        }
        It 'tracks all control plane upgrade phases without resubmitting the operation' {
            $script:scenario='multi-phase-upgrade'
            Invoke-SpunAzureOperation $script:ctx @('aks','upgrade','--control-plane-only','--no-wait') $script:result -Stage ControlPlane
            $script:result.AzureOperations[0].Status | Should Be 'Succeeded'
            $script:pins | Should Be 4
            Assert-MockCalled Start-Sleep -Times 3 -Exactly -Scope It -ParameterFilter {$Seconds -eq 30}
            Assert-MockCalled Invoke-SpunAz -Times 1 -Exactly -Scope It -ParameterFilter {$Arguments[0] -eq 'aks'}
            Assert-MockCalled Wait-SpunAzureIdle -Times 1 -Exactly -Scope It
        }
        It 'rejects a missing status without losing the last valid operation record' {
            $script:scenario='missing'
            {Invoke-SpunAzureOperation $script:ctx $script:args $script:result -Stage NodeImage -PoolName system1} | Should Throw 'missing or invalid status'
            $script:result.AzureOperations[0].Status | Should Be 'InProgress'
            $script:pins | Should Be 1
        }
        It 'rejects null, blank and non-text statuses instead of polling or assuming success' {
            $script:scenario='invalid'
            foreach($bad in @($null,'','   ',42,@('Succeeded'),[pscustomobject]@{value='Succeeded'})){
                $script:submitted=$false
                $script:badStatus=$bad
                {Invoke-SpunAzureOperation $script:ctx $script:args $script:result -Stage IstioStart} | Should Throw 'missing or invalid status'
            }
            Assert-MockCalled Start-Sleep -Times 0 -Exactly -Scope It
        }
        It 'supports a cluster operation and absent prior operation history' {
            $script:scenario='no-history'
            Invoke-SpunAzureOperation $script:ctx @('aks','upgrade','--no-wait') $script:result -Stage ControlPlane
            $script:result.AzureOperations[0].OperationId | Should Match '/managedClusters/aks/operations/new$'
        }
        It 'never mistakes a stale successful operation for the newly submitted action' {
            $script:scenario='stale'
            {Invoke-SpunAzureOperation $script:ctx $script:args $script:result -Stage NodeImage -PoolName system1} | Should Throw
            $script:result.AzureOperations[0].Status | Should Be 'Unconfirmed'
            $script:result.AzureOperations[0].OperationId | Should BeNullOrEmpty
            $script:pins | Should Be 0
        }
        It 'retains failed and canceled operation IDs and safe Azure error codes' {
            foreach($scenario in @('failed','canceled','cancelled')){
                $script:scenario=$scenario;$script:submitted=$false
                {Invoke-SpunAzureOperation $script:ctx $script:args $script:result -Stage NodeImage -PoolName system1} | Should Throw
                $record=$script:result.AzureOperations[$script:result.AzureOperations.Count-1]
                $record.OperationId | Should Match '/operations/new$'
                $record.ErrorCode | Should Be 'ExampleAzureCode'
                $record.Status | Should Be $scenario
            }
        }
        It 'captures an accepted operation after submission times out but preserves the submission failure' {
            $script:scenario='submission-timeout'
            {Invoke-SpunAzureOperation $script:ctx $script:args $script:result -Stage NodeImage -PoolName system1} | Should Throw
            $script:result.AzureOperations[0].OperationId | Should Match '/operations/new$'
            $script:result.AzureOperations[0].Status | Should Be 'Succeeded'
        }
        It 'stops pinned polling at the shared deadline without cancelling Azure' {
            $script:scenario='never-finish'
            {Invoke-SpunAzureOperation $script:ctx $script:args $script:result -Stage NodeImage -PoolName system1} | Should Throw
            $script:now | Should Be $script:ctx.DeadlineUtc
            $script:result.AzureOperations[0].Status | Should Be 'AnotherAzurePhase'
        }
        It 'blocks mutation if the operation API is inaccessible or another operation is already active' {
            foreach($scenario in @('busy','access-denied','missing-id')){
                $script:scenario=$scenario
                {Invoke-SpunAzureOperation $script:ctx $script:args $script:result -Stage NodeImage -PoolName system1} | Should Throw
                $script:submitted | Should Be $false
            }
        }
        It 'rejects changed identities and uncorrelated old timestamps' {
            foreach($scenario in @('wrong-id','old-timestamp')){
                $script:scenario=$scenario;$script:submitted=$false
                {Invoke-SpunAzureOperation $script:ctx $script:args $script:result -Stage NodeImage -PoolName system1} | Should Throw
            }
        }
    }
    Describe 'Operations already running when maintenance starts' {
        BeforeEach {
            $script:now=[datetime]::Parse('2026-12-07T10:00:00Z').ToUniversalTime()
            $script:ctx=[pscustomobject]@{SubscriptionId='sub';ResourceGroup='rg';ClusterName='aks'
                DeadlineUtc=$script:now.AddHours(1);IstioTarget=$null}
            $script:result=[pscustomobject]@{AzureOperations=(New-Object 'Collections.Generic.List[object]')}
            $script:clusterState='Updating';$script:poolState='Updating'
            $script:existingPolls=0
            Mock Get-SpunNow {$script:now}
            Mock Start-Sleep {param($Seconds)$script:now=$script:now.AddSeconds($Seconds)}
            Mock Assert-SpunIstioStable {}
            Mock Get-SpunCluster {[pscustomobject]@{name='aks';provisioningState=$script:clusterState}}
            Mock Get-SpunPools {@([pscustomobject]@{name='system1';provisioningState=$script:poolState})}
            Mock Invoke-SpunAz {throw 'No Azure mutations expected'}
            Mock Get-SpunAzureOperation {
                param($Context,$Scope,$OperationId,$AllowMissing)
                $status='InProgress'
                if($OperationId -and $OperationId -ne 'latest'){
                    $script:existingPolls++
                    if($script:existingPolls -eq 1){
                        return [pscustomobject]@{id=($Scope+'/operations/existing');status='ReconcilingAddons'}
                    }
                    $status='Succeeded'
                    if($Scope -match '/agentPools/'){$script:poolState='Succeeded'}else{$script:clusterState='Succeeded'}
                }
                [pscustomobject]@{id=($Scope+'/operations/existing');status=$status;startTime='2026-12-07T09:00:00Z'}
            }
        }
        It 'records existing cluster and pool operation IDs and waits without resubmitting them' {
            Wait-SpunAzureIdle $script:ctx -Result $script:result
            $script:existingPolls | Should Be 3
            $script:result.AzureOperations.Count | Should Be 2
            @($script:result.AzureOperations | Where-Object Status -ne 'Succeeded').Count | Should Be 0
            @($script:result.AzureOperations | Where-Object {$_.Scope -match '/agentPools/system1$'}).Count | Should Be 1
            Assert-MockCalled Invoke-SpunAz -Times 0 -Exactly -Scope It
        }
    }

}
