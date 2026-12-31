#requires -Version 5.1
Import-Module (Join-Path $PSScriptRoot '../scripts/SPUN.psd1') -Force
InModuleScope SPUN {
    Describe 'Log Analytics component records' {
        BeforeEach {
            $script:status=[pscustomobject]@{BuildId='12';RunId='34';Environment='poc'
                EnvironmentType='Test';Mode='Patch';FinishedAtUtc='2026-12-07T10:00:00Z';OverallStatus='Success'
                ClusterResourceId='/subscriptions/sub/resourceGroups/rg/providers/Microsoft.ContainerService/managedClusters/aks'
                Location='region'
                Activities=@(
                    @{SPUNOperation='patchupdater';Component='cluster';OldVersion='1.30.1';NewVersion='1.30.2';Status='Success';Reason='Updated';ScriptName='aks.ps1'},
                    @{SPUNOperation='patchupdater';Component='istio';Status='Skipped';Reason='Disabled';ScriptName='mesh.ps1'},
                    @{SPUNOperation='patchupdater';Component='nodeos';PoolName='system1';Status='Success';Reason='Updated';ScriptName='aks.ps1'}
                )
                Components=[ordered]@{
                    AKS=@{Status='Success';PreviousVersion='1.30.1';NewVersion='1.30.2'}
                    Istio=@{Status='Skipped';PreviousVersion=$null;NewVersion=$null}
                    NodeImage=@{Status='Success';PreviousVersion=@();NewVersion=@()}}}
            $script:send=@{StatusRecord=$script:status;IngestionEndpoint='https://example.ingest.monitor.azure.com'
                DcrImmutableId=('dcr-'+('a'*32));StreamName='Custom-SPUNStatus'}
            Mock Invoke-SpunCommand { [pscustomobject]@{accessToken='mock-token'} }
            Mock Invoke-WebRequest { [pscustomobject]@{StatusCode=204} }
        }
        It 'preserves each activity time in one batch and supports older records' {
            $script:status | Add-Member NoteProperty StartedAtUtc '2026-12-07T09:00:00Z'
            $script:status.Activities[0].StartedAtUtc = '2026-12-07T09:10:01.1110000Z'
            $script:status.Activities[0].FinishedAtUtc = '2026-12-07T09:10:05.2220000Z'
            $script:status.Activities[1].StartedAtUtc = '2026-12-07T09:12:00Z'
            $script:status.Activities[1].FinishedAtUtc = '2026-12-07T09:12:00Z'
            Mock Invoke-WebRequest {
                $script:batch = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($Body))
                [pscustomobject]@{StatusCode=204}
            }
            (Send-SpunStatus @script:send).Rows | Should Be 3
            $script:batch[0].StartedAtUtc | Should Be '2026-12-07T09:10:01.1110000Z'
            $script:batch[0].TimeGenerated | Should Be '2026-12-07T09:10:05.2220000Z'
            $script:batch[1].TimeGenerated | Should Be '2026-12-07T09:12:00Z'
            $script:batch[2].StartedAtUtc | Should Be $script:status.StartedAtUtc
            $script:batch[2].FinishedAtUtc | Should Be $script:status.FinishedAtUtc
            Assert-MockCalled Invoke-WebRequest -Times 1 -Exactly -Scope It
        }
        It 'sends one UTF8 JSON array with final component versions and cluster correlation' {
            $receipt=Send-SpunStatus @script:send
            $receipt.Status | Should Be 'Accepted'
            Assert-MockCalled Invoke-WebRequest -Times 1 -Exactly -Scope It -ParameterFilter {
                $payload=[Text.Encoding]::UTF8.GetString($Body)
                $rows=ConvertFrom-Json $payload
                $payload.StartsWith('[') -and @($rows).Count -eq 3 -and
                $rows[0].Location -eq 'region' -and $rows[0].OldVersion -eq '1.30.1' -and
                $payload -notmatch '"(RecordId|EnvironmentType|ExecutionAttempt|Mode|BuildId|RunId|SourceCommit|RunNumber)"\s*:' -and
                $rows[0].Environment -eq 'poc' -and
                $rows[0].NewVersion -eq '1.30.2' -and
                $rows[0].ClusterResourceId -eq $script:status.ClusterResourceId -and
                $MaximumRedirection -eq 0 -and $TimeoutSec -eq 30 -and $Method -eq 'Post'
            }
        }
        It 'reports a failed maintenance outcome without converting delivery success into maintenance success' {
            $script:status.Components.AKS.Status='Failed';$script:status.OverallStatus='Failed'
            (Send-SpunStatus @script:send).Status | Should Be 'Accepted'
            $script:status.OverallStatus | Should Be 'Failed'
        }
        It 'passes through individual outcomes without deriving an alert or an aggregate status' {
            $script:status.Components.AKS.Status='Failed'
            $script:status.Activities[0].Status='Failed'
            $script:status.Activities+=@{SPUNOperation='patchupdater';Component='nodeos';PoolName='user1';Status='Skipped';Reason='Earlier failure';ScriptName='aks.ps1'}
            (Send-SpunStatus @script:send).Rows | Should Be 4
            Assert-MockCalled Invoke-WebRequest -Times 1 -Scope It -ParameterFilter {
                $rows = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($Body))
                $rows[0].Status -eq 'Failed' -and $rows[1].Status -eq 'Skipped' -and
                $rows[2].PoolName -eq 'system1' -and $rows[3].Status -eq 'Skipped' -and
                $rows[0].PSObject.Properties.Name -notcontains 'OverallStatus'
            }
        }
        It 'sends the three allowed SPUNOperation values unchanged' {
            $script:status.Activities[1].SPUNOperation='validator'
            $script:status.Activities[2].SPUNOperation='notifier'
            $receipt=Send-SpunStatus @script:send
            $receipt.SPUNOperation | Should BeExactly 'notifier'
            Assert-MockCalled Invoke-WebRequest -Times 1 -Exactly -Scope It -ParameterFilter {
                $rows=ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($Body))
                ($rows.SPUNOperation -join ',') -ceq 'patchupdater,validator,notifier'
            }
        }
        It 'rejects obsolete, unknown and incorrectly cased operations before delivery' {
            foreach ($value in @('patch','updater','PatchUpdater','unknown','')) {
                $script:status.Activities[0].SPUNOperation=$value
                { Send-SpunStatus @script:send } | Should Throw 'Invalid activity record'
            }
            Assert-MockCalled Invoke-SpunCommand -Times 0 -Exactly -Scope It
        }
        It 'rejects plan output before requesting a token' {
            $script:status.OverallStatus='Planned'
            {Send-SpunStatus @script:send} | Should Throw
            Assert-MockCalled Invoke-SpunCommand -Times 0 -Exactly -Scope It
        }
        It 'rejects blank destinations and insecure or foreign endpoints without sending data' {
            foreach($url in @('', 'http://example.ingest.monitor.azure.com', 'https://other.example', 'https://example.ingest.monitor.azure.com/path')) {
                $script:send.IngestionEndpoint=$url
                {Send-SpunStatus @script:send} | Should Throw
            }
            Assert-MockCalled Invoke-WebRequest -Times 0 -Exactly -Scope It
        }
        It 'does not automatically resend after an ambiguous transport failure or leak response details' {
            Mock Invoke-WebRequest {throw 'private-response-with-mock-token'}
            try {Send-SpunStatus @script:send;throw 'Expected failure'} catch {
                $_.Exception.Message | Should Match 'delivery failed or is unconfirmed'
                $_.Exception.Message | Should Not Match 'private-response|mock-token'
            }
            Assert-MockCalled Invoke-WebRequest -Times 1 -Exactly -Scope It
        }
        It 'requires the HTTP 204 ingestion acknowledgement' {
            Mock Invoke-WebRequest {[pscustomobject]@{StatusCode=200}}
            {Send-SpunStatus @script:send} | Should Throw
        }
    }
}

InModuleScope SPUN {
    Describe 'ADO Notifier reporting boundary' {
        BeforeEach {
            $script:expectedRunNumber = 'sample.001'
            $script:entry = Join-Path $script:SpunModuleRoot 'Notifier/Invoke-SpunNotifier.ps1'
            $settings = @{
                PIPELINE_WORKSPACE=(Join-Path $TestDrive ([guid]::NewGuid().ToString())); SYSTEM_TEAMPROJECTID='project'; BUILD_BUILDID='12'
                SPUN_ADO_RUN_NUMBER=$script:expectedRunNumber; BUILD_BUILDNUMBER='different'
                SPUN_ENVIRONMENT='poc'; SPUN_ENVIRONMENT_TYPE='Test'
                SPUN_PLAN_ONLY='false'; BUILD_REASON='Manual'
                SYSTEM_STAGEATTEMPT='1'; SYSTEM_JOBATTEMPT='1'
                SPUN_SUBSCRIPTION='sub'; SPUN_RESOURCE_GROUP='rg'; SPUN_CLUSTER='aks'
                SPUN_LOGS_ENDPOINT='https://example.ingest.monitor.azure.com'
                SPUN_LOGS_DCR=('dcr-'+('a'*32)); SPUN_LOGS_STREAM='Custom-SPUN'
            }
            $script:oldSettings=@{}
            foreach ($key in $settings.Keys) {
                $script:oldSettings[$key]=[Environment]::GetEnvironmentVariable($key)
                [Environment]::SetEnvironmentVariable($key,$settings[$key])
            }
            $script:folder=Join-Path $env:PIPELINE_WORKSPACE 'spun-results/12/poc/1-1'
            [void][IO.Directory]::CreateDirectory($script:folder)
            $script:file=Join-Path $script:folder 'maintenance-status.json'
            $script:resultFile=Join-Path $script:folder 'maintenance-result.json'
            $script:receiptFile=Join-Path $script:folder 'notifier-delivery.json'
            Set-Content -LiteralPath $script:resultFile -Value '{"original":"unchanged"}'
            $script:resultHash=(Get-FileHash $script:resultFile).Hash
            $script:inputRecord=@{
                BuildId='12';RunId='12';Environment='poc';EnvironmentType='Test'
                ExecutionAttempt='1-1';FinishedAtUtc='2026-12-07T10:00:00Z';OverallStatus='Failed'
                Components=@{AKS=@{Status='Success'};Istio=@{Status='Failed'};NodeImage=@{Status='Skipped'}}
                Activities=@(
                    @{SPUNOperation='patchupdater';Component='cluster';Status='Success';Reason='Updated';ScriptName='aks.ps1';OldVersion='1.30.1';NewVersion='1.30.2'},
                    @{SPUNOperation='validator';Component='istio';Status='Failed';Reason='Mesh unhealthy';ScriptName='mesh.ps1'}
                )
            }
            Mock Write-Host {}
            $script:sentRows=$null
            Mock Invoke-SpunCommand { [pscustomobject]@{accessToken='mock-token'} }
            Mock Invoke-WebRequest {
                $script:sentRows=ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($Body))
                [pscustomobject]@{StatusCode=204}
            }
        }
        AfterEach {
            foreach ($key in $script:oldSettings.Keys) {
                [Environment]::SetEnvironmentVariable($key,$script:oldSettings[$key])
            }
            (Get-FileHash $script:resultFile).Hash | Should Be $script:resultHash
            foreach ($row in $script:sentRows) {
                foreach ($field in 'ExecutionAttempt','RecordId','EnvironmentType','Mode','BuildId','RunId','SourceCommit','RunNumber') {
                    ($row.PSObject.Properties.Name -contains $field) | Should Be $false
                }
                $row.Environment | Should Be 'poc'
                $row.ADORunNumber | Should BeExactly $script:expectedRunNumber
            }
        }
        It 'sends a manual Test plan without treating a target as installed or modifying JSON' {
            $env:SPUN_PLAN_ONLY='true'
            $plan=Join-Path $script:folder 'maintenance-plan.json'
            $script:inputRecord.PlanOnly=$true
            $script:inputRecord.OverallStatus='Planned'
            $script:inputRecord.Activities=@()
            $script:inputRecord.Plan=@{Status='Ready';ManageAKS=$true;ManageNodeImages=$true;ManageIstio=$true;Pools=@(@{Name='pool';Mode='System'});Actions=@(
                @{Component='AKS';Resource='pool';Current='1.34.0';Target='1.35.10';Action='Upgrade';Reason='Upgrade'},
                @{Component='NodeImage';Resource='pool';Current='img';Action='Skip';Reason='Already current.'},
                @{Component='Istio';Current='asm-1-25';Action='CheckSidecars';Reason='Check'},
                @{Component='IstioDeployment';Action='Restart'}
            )}
            $script:inputRecord | ConvertTo-Json -Depth 10 | Set-Content $plan
            $hash=(Get-FileHash $plan).Hash
            . $script:entry
            (Get-FileHash $plan).Hash | Should Be $hash
            Test-Path $script:file | Should Be $false
            @($script:sentRows).Count | Should Be 3
            @($script:sentRows | Where-Object Status -ne Success).Count | Should Be 0
            $script:sentRows[0].Component | Should Be systemnodepool
            $script:sentRows[0].NewVersion | Should Be '1.34.0'
            $script:sentRows[0].Reason | Should Match '1.35.10'
            $script:sentRows[2].Reason | Should Match 'restarts: 1'
            $summary=Get-Content (Join-Path $script:folder 'maintenance-summary.md') -Raw
            $summary | Should Match 'Success means the check completed'
            $summary | Should Not Match 'Assessment passed'
        }
        It 'reports only the URL check and six component rows for a two-pool preview' {
            $r=$script:inputRecord
            $r.PlanOnly=$true
            $r.OverallStatus='Planned'
            $r.Activities=@(@{SPUNOperation='validator';Component='appurlcheck';Status='Skipped';Reason='URL disabled';ScriptName='Preflight.ps1'})
            $r.Plan=@{Status='Ready';Pools=@(@{Name='sys';Mode='System'},@{Name='usr';Mode='User'});Actions=@(
                @{Component='AKS';Resource='ControlPlane';Current='1.34.0';Action='Skip';Reason='Current'},
                @{Component='AKS';Resource='sys';Current='1.34.0';Action='Skip';Reason='Current'},
                @{Component='AKS';Resource='usr';Current='1.34.0';Action='Skip';Reason='Current'},
                @{Component='NodeImage';Resource='sys';Current='img';Action='Skip';Reason='Current'},
                @{Component='NodeImage';Resource='usr';Current='img';Action='Skip';Reason='Current'},
                @{Component='Istio';Current='';Action='Skip';Reason='Managed Istio disabled.'}
            )}
            foreach ($scope in 'AKSVersion','NodeOSImage','Istio','Full') {
                $r.Plan.ManageAKS=$scope -in 'Full','AKSVersion'
                $r.Plan.ManageNodeImages=$scope -in 'Full','NodeOSImage'
                $r.Plan.ManageIstio=$scope -in 'Full','Istio'
                $report=ConvertTo-SpunPreviewReport (ConvertFrom-Json ($r|ConvertTo-Json -Depth 10))
                $items=$report.Activities
                $items.Count | Should Be 7
                @($items | Where-Object SPUNOperation -eq validator).Count | Should Be 1
                $items[0].Reason | Should Be 'URL disabled'
                $sent=@(ConvertTo-SpunLogRows $report)
                $sent[0].Component | Should Be 'appurlcheck'
                $sent[1].Component | Should Be 'cluster'
                foreach ($i in 1..3) { ($items[$i].Status -eq 'Success') | Should Be $r.Plan.ManageAKS }
                foreach ($i in 4..5) { ($items[$i].Status -eq 'Success') | Should Be $r.Plan.ManageNodeImages }
                $items[6].Status | Should Be Skipped
            }
            $r.Plan.Actions[3].Action='Assess'
            $report=ConvertTo-SpunPreviewReport (ConvertFrom-Json ($r|ConvertTo-Json -Depth 10))
            $report.Activities[4].Status | Should Be Skipped
            $report.Activities[4].Reason | Should Match 'deferred'
        }
        It 'keeps the actual Istio assessment error instead of adding a cluster assessment' {
            $r=$script:inputRecord
            $r.PlanOnly=$true
            $r.Activities=@()
            $r.Components.Istio.Reason='No compatible revision'
            $r.FailureScript='Select-SpunVersions.ps1'
            $report=ConvertTo-SpunPreviewReport (ConvertFrom-Json ($r|ConvertTo-Json -Depth 10))
            $report.Activities.Count | Should Be 1
            $report.Activities[0].Component | Should Be istio
            $report.Activities[0].Status | Should Be Failed
            $report.Activities[0].Reason | Should Be 'No compatible revision'
        }
        It 'keeps the offer in the artifact and sends the assessment and error in a failed preview' {
            $env:SPUN_PLAN_ONLY='true'
            $r=$script:inputRecord
            $r.PlanOnly=$true
            $r.Activities=@()
            $r.FailureScript='Preflight.ps1'
            $r.Components.Istio.Reason='Gateway not ready.'
            $r.Evidence=@(@{Stage='IstioBaseline';Data='1.36.6'},@{Stage='IstioUpgradeOffer';Data=@{upgrades=@('asm-1-32','asm-1-33')}})
            $r.Plan=@{Actions=@(@{Component='Istio';Reason='Running AKS 1.36.6. Current Istio revision asm-1-31. Upgrade available to asm-1-32.'})}
            $r | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $script:folder 'maintenance-plan.json')
            . $script:entry
            @($script:sentRows).Count | Should Be 1
            $script:sentRows.Reason | Should Match '1.36.6.*asm-1-31.*asm-1-32.*Gateway not ready'
            ($script:sentRows | ConvertTo-Json) | Should Not Match 'asm-1-33|IstioUpgradeOffer'
        }
        It 'shows the same Istio compatibility error in the pipeline task and preview summary' {
            $env:SPUN_PLAN_ONLY='true'
            $r=$script:inputRecord
            $r.PlanOnly=$true
            $r.Activities=@()
            $r.FailureScript='Select-SpunVersions.ps1'
            $r.Error='SPUN-COMPATIBILITY: Cannot confirm installed Istio asm-1-30 as a safe recovery revision on AKS 1.34.0. Istio unchanged.'
            $r.Components.Istio.Reason=$r.Error
            $r | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $script:folder 'maintenance-plan.json')
            Write-SpunTaskFailure $r
            Assert-MockCalled Write-Host -Scope It -ParameterFilter {
                "$Object" -like '*task.logissue*Select-SpunVersions.ps1*asm-1-30*1.34.0*Istio unchanged*'
            }
            . $script:entry
            $summary=Get-Content (Join-Path $script:folder 'maintenance-summary.md') -Raw
            $summary | Should Match 'istio.*Failed.*Select-SpunVersions.ps1.*asm-1-30.*1.34.0.*Istio unchanged'
            $script:sentRows.Reason | Should Be $r.Error
        }
        It 'keeps command output and credentials out of ADO errors' {
            $msg=Format-SpunFailure "SPUN-TEST: token=private ##vso[task.setvariable]x`nraw-output" 'check.ps1'
            $msg | Should Not Match 'private|##vso|raw-output'
            Format-SpunFailure 'unexpected private response' 'check.ps1' | Should Not Match 'private'
        }
        It 'reports failed assessments without inventing upgrade outcomes' {
            $env:SPUN_PLAN_ONLY='true'
            $script:inputRecord.PlanOnly=$true
            $script:inputRecord.Activities=@($script:inputRecord.Activities[1])
            $script:inputRecord | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $script:folder 'maintenance-plan.json')
            . $script:entry
            $script:sentRows.Status | Should Be Failed
            $script:sentRows.SPUNOperation | Should Be validator
        }
        It 'marks missing preview evidence as a reporting failure even when accepted' {
            $env:SPUN_PLAN_ONLY='true'
            { . $script:entry } | Should Throw 'Test plan'
            $script:sentRows.SPUNOperation | Should Be notifier
            $script:sentRows.Status | Should Be Failed
        }
        It 'reports denied preview ingestion without exposing the server response' {
            $env:SPUN_PLAN_ONLY='true'
            Mock Invoke-WebRequest {
                $errorResponse = New-Object System.Exception 'private-response'
                $errorResponse | Add-Member NoteProperty Response ([pscustomobject]@{StatusCode=403})
                throw $errorResponse
            }
            { . $script:entry } | Should Throw 'HTTP 403'
            $receipt=Get-Content $script:receiptFile -Raw | ConvertFrom-Json
            $receipt.Status | Should Be Failed
            $receipt.Reason | Should Not Match 'private-response'
        }
        It 'blocks preview delivery outside manual Test' {
            $env:SPUN_PLAN_ONLY='true'
            $env:BUILD_REASON='Schedule'
            { . $script:entry } | Should Throw 'Only manual Test'
            $env:BUILD_REASON='Manual'
            $env:SPUN_ENVIRONMENT_TYPE='Production'
            { . $script:entry } | Should Throw 'Only manual Test'
            $script:sentRows | Should BeNullOrEmpty
        }
        It 'forwards real outcomes and preserves the exact status file even when maintenance failed' {
            $script:inputRecord.Error='SPUN-ISTIO: Mesh unhealthy | Gateway unavailable'
            $script:inputRecord | ConvertTo-Json -Depth 10 | Set-Content $script:file
            $hash=(Get-FileHash $script:file).Hash
            . $script:entry
            (Get-FileHash $script:file).Hash | Should Be $hash
            ($script:sentRows.Status -join ',') | Should Be 'Success,Failed'
            (Get-Content (Join-Path $script:folder 'maintenance-summary.md') -Raw) | Should Match 'mesh.ps1.*Mesh unhealthy &#124; Gateway unavailable'
            $script:sentRows[0].NewVersion | Should Be '1.30.2'
            (Get-Content $script:receiptFile -Raw | ConvertFrom-Json).RecordId | Should Be 'project/12/poc'
            (Get-Content $script:receiptFile -Raw | ConvertFrom-Json).Status | Should Be 'Accepted'
        }
        It 'reports only a notifier failure for missing evidence and fails even after HTTP 204' {
            { . $script:entry } | Should Throw 'SPUN-FINAL'
            Test-Path $script:file | Should Be $false
            @($script:sentRows).Count | Should Be 1
            $script:sentRows.SPUNOperation | Should BeExactly 'notifier'
            $script:sentRows.Component | Should Be 'cluster'
            $script:sentRows.Status | Should Be 'Failed'
            $script:sentRows.ScriptName | Should Be 'Invoke-SpunNotifier.ps1'
            $script:sentRows.OldVersion | Should BeNullOrEmpty
            $script:sentRows.NewVersion | Should BeNullOrEmpty
            (Get-Content $script:receiptFile -Raw | ConvertFrom-Json).Status | Should Be 'Accepted'
            (Get-Content (Join-Path $script:folder 'maintenance-summary.md') -Raw) | Should Not Match 'Overall:|AKS:|Istio:|NodeImage:'
        }
        It 'rejects invalid JSON, mismatched runs and invalid activities without replacing the input or sending partial results' {
            $script:inputRecord.RunId='other-run'
            $wrongRun=$script:inputRecord | ConvertTo-Json -Depth 10
            $script:inputRecord.RunId='12'
            $script:inputRecord.Components.Istio.Status='Unknown'
            $invalidComponent=$script:inputRecord | ConvertTo-Json -Depth 10
            $script:inputRecord.Components.Istio.Status='Failed'
            $script:inputRecord.Activities[1].Status='invalid'
            $invalid=$script:inputRecord | ConvertTo-Json -Depth 10
            foreach ($value in @('{invalid-json',$wrongRun,$invalidComponent,$invalid)) {
                Set-Content $script:file $value
                $hash=(Get-FileHash $script:file).Hash
                { . $script:entry } | Should Throw 'SPUN-FINAL'
                (Get-FileHash $script:file).Hash | Should Be $hash
                @($script:sentRows).Count | Should Be 1
                $script:sentRows.SPUNOperation | Should Be 'notifier'
                $script:sentRows.ADORunNumber | Should BeExactly 'sample.001'
                $script:sentRows.Reason | Should Not Match 'other-run|invalid-json|Mesh unhealthy'
            }
            Assert-MockCalled Invoke-WebRequest -Times 4 -Exactly -Scope It
        }
        It 'uses the agent build number when the explicit mapping is absent' {
            $env:SPUN_ADO_RUN_NUMBER=$null
            $script:expectedRunNumber = 'sample.002'
            $env:BUILD_BUILDNUMBER=$script:expectedRunNumber
            $script:inputRecord | ConvertTo-Json -Depth 10 | Set-Content $script:file
            . $script:entry
            $script:sentRows[0].ADORunNumber | Should BeExactly 'sample.002'
        }
        It 'reports a missing run number before uploading an unidentified batch' {
            $env:SPUN_ADO_RUN_NUMBER=$null
            $env:BUILD_BUILDNUMBER=$null
            $script:inputRecord | ConvertTo-Json -Depth 10 | Set-Content $script:file
            { . $script:entry } | Should Throw 'Missing ADORunNumber'
            Assert-MockCalled Invoke-WebRequest -Times 0 -Exactly -Scope It
        }
        It 'keeps a failed delivery separate and never sends another batch' {
            $script:inputRecord | ConvertTo-Json -Depth 10 | Set-Content $script:file
            $hash=(Get-FileHash $script:file).Hash
            Mock Invoke-WebRequest {throw 'private-response'}
            { . $script:entry } | Should Throw 'delivery failed'
            (Get-FileHash $script:file).Hash | Should Be $hash
            $receipt=Get-Content $script:receiptFile -Raw | ConvertFrom-Json
            $receipt.Status | Should Be 'Failed'
            $receipt.Reason | Should Not Match 'private-response'
            Assert-MockCalled Invoke-WebRequest -Times 1 -Exactly -Scope It
        }
    }
}
