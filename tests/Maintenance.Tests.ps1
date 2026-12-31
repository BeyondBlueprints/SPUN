#requires -Version 5.1
Import-Module (Join-Path $PSScriptRoot '../scripts/SPUN.psd1') -Force

InModuleScope SPUN {
    function New-MaintenanceFixture {
        $script:denyIngress=$false
        $script:secondReadyNodePool=''
        $script:fixtureOperations=@{};$script:operationNumber=0
        $script:clock=[datetime]::Parse('2026-12-07T10:00:00Z').ToUniversalTime()
        $script:changes=New-Object 'Collections.Generic.List[string]'
        $script:httpCalls=0;$script:failHttp=$false;$script:failPool='';$script:failNewRollout=$false
        $script:failRecovery=$false;$script:extraMeshedPod=$false;$script:missingSidecar=$false
        $script:finalETag='pool-tag';$script:checkedPool=''
        $script:intervene=$false;$script:badRestore=$false;$script:unsupported=$false
        $script:invalidAfter='';$script:failRollback=$false;$script:blockRecovery=$false;$script:meshDrift=$false
        $script:offerReads=0; $script:offerAt=''
        $script:offer=[pscustomobject]@{orchestratorVersion='1.30.1';nodeImageVersion='node-image-1';timestamp=$script:clock.ToString('o')}
        $script:failMeshStart=$false
        $script:regionalLatest=32
        $script:withdrawFinalOffer=$false
        $script:planeFailure=''
        $script:failImage=''

        $script:imageInstalledByAks='incidental-image'
        $script:meshOffers=$null
        $script:postAksOffers=$null
        $script:pdbBlocked=$false;$script:ready=$true;$script:replicas=1
        $script:label='asm-1-24';$script:sidecar='mcr.example/proxyv2:1.24.0'
        $script:cluster=[pscustomobject]@{name='aks';id='/subscriptions/sub/resourceGroups/rg/providers/Microsoft.ContainerService/managedClusters/aks'
            location='region';provisioningState='Succeeded';kubernetesVersion='1.30.1';currentKubernetesVersion='1.30.1'
            powerState=[pscustomobject]@{code='Running'};autoUpgradeProfile=[pscustomobject]@{upgradeChannel='none';nodeOSUpgradeChannel='None'}
            serviceMeshProfile=[pscustomobject]@{mode='Disabled'}}
        $script:pools=@('user2','system2','user1','system1')|ForEach-Object{
            $mode='User';if($_ -like 'system*'){$mode='System'}
            [pscustomobject]@{name=$_;mode=$mode;osSKU='Ubuntu';eTag='pool-tag';count=1;provisioningState='Succeeded'
                powerState=[pscustomobject]@{code='Running'};currentOrchestratorVersion='1.30.1';orchestratorVersion='1.30.1'
                nodeImageVersion='node-image-1';upgradeSettings=[pscustomobject]@{maxSurge='1'}}}
        $script:config=[pscustomobject]@{environment='poc';expectedTestEnvironment='poc';subscriptionId='sub';resourceGroup='rg'
            clusterName='aks';applicationUrl='https://app.example/health';istioWorkloads=@()}
        $script:manifest=[pscustomobject]@{schemaVersion='3.0';moduleVersion='0.3.0';buildId='build-1';sourceCommit='commit-1'
            mode='Patch';targets=[pscustomobject]@{kubernetes='1.30.2';istioRevision='';istioImages=$null}
            workloads=@();moduleFiles=@(Get-SpunModuleInventory)}
        $script:invoke=@{Configuration=$script:config;BuildManifest=$script:manifest;ExpectedBuildId='build-1';EnvironmentType='Test'
            ChangeReference='CHG';RunId='run-1';ExecutionStartedAtUtc=$script:clock}
    }
    function Enable-FixtureMesh {
        $script:cluster.serviceMeshProfile=[pscustomobject]@{mode='Istio';istio=[pscustomobject]@{revisions=@('asm-1-24')}}
        $script:config.istioWorkloads=@([pscustomobject]@{namespace='app';deployment='api'})
        $script:manifest.workloads=@('app/api');$script:manifest.targets.istioRevision='asm-1-24'
    }
    function Enable-FixtureUpgrade {
        Enable-FixtureMesh
        $script:manifest.mode='Upgrade';$script:manifest.targets.kubernetes='1.31.2';$script:manifest.targets.istioRevision='asm-1-25'
        $script:sidecar='mcr.example/proxyv2:1.24.1'
    }
    function Get-FixtureArgument {
        param($Arguments,$Name)
        $i=[array]::IndexOf($Arguments,$Name);if($i -ge 0){return $Arguments[$i+1]};return ''
    }
    function New-FixturePod {
        param([string]$Name,[string]$Image,[string]$Container='istio-proxy')
        [pscustomobject]@{metadata=[pscustomobject]@{name=$Name;namespace='app';labels=[pscustomobject]@{app='api'}
                ownerReferences=@([pscustomobject]@{kind='ReplicaSet';uid='rs-uid'})}
            spec=[pscustomobject]@{nodeName='system1-node';containers=@([pscustomobject]@{name=$Container;image=$Image})}
            status=[pscustomobject]@{phase='Running';conditions=@([pscustomobject]@{type='Ready';status='True'})
                containerStatuses=@([pscustomobject]@{name=$Container;imageID=$Image})}}
    }
    Describe 'Combined maintenance and same-build contract' {
        BeforeEach {
            New-MaintenanceFixture
            Mock Get-SpunNow {$script:clock}
            $script:close = $script:clock.AddHours(6)
            Mock Initialize-SpunWindow {
                param($Context,$Result)
                $Context.DeadlineUtc = $script:close
                $Result.DeadlineUtc = $script:close.ToString('o')
                Assert-SpunTime $Context -Mutation
            }
            Mock Get-Command {[pscustomobject]@{Name='tool'}}
            Mock Start-Sleep {
                param($Seconds)
                if($script:invalidAfter -and $script:changes.Contains($script:invalidAfter)) {
                    $Seconds=600
                    if($script:blockRecovery){$script:pdbBlocked=$true}
                    if($script:meshDrift){$script:cluster.serviceMeshProfile.istio.revisions=@('asm-1-25')}
                }
                $script:clock=$script:clock.AddSeconds($Seconds)
            }
            Mock Invoke-SpunCommand {''}
            Mock Invoke-WebRequest {
                $script:httpCalls++
                if($script:failHttp){throw 'HTTP failure'}
                [pscustomobject]@{StatusCode=200}
            }
            Mock Invoke-SpunAz {
                param($Context,$Arguments,$NoJson)
                if($Arguments[0] -eq 'rest'){
                    $url=Get-FixtureArgument $Arguments '--url'
                    $path=([uri]$url).AbsolutePath
                    $scope=$path.Substring(0,$path.LastIndexOf('/operations/'))
                    if(-not $script:fixtureOperations.ContainsKey($scope)){
                        $script:fixtureOperations[$scope]=[pscustomobject]@{id=($scope+'/operations/old');status='Succeeded';startTime=$script:clock.AddHours(-1).ToString('o')}
                    }
                    $op=$script:fixtureOperations[$scope]
                    if(-not $path.EndsWith('/latest') -and $path -ne $op.id){throw 'Unexpected pinned operation'}
                    return $op
                }
                if(($Arguments[0..1] -join ' ') -eq 'aks upgrade' -or
                    ($Arguments[0..2] -join ' ') -in @('aks nodepool upgrade','aks nodepool rollback') -or
                    ($Arguments[0..2] -join ' ') -eq 'aks mesh upgrade'){
                    $poolName=$null
                    if(($Arguments[0..2] -join ' ') -in @('aks nodepool upgrade','aks nodepool rollback')){$poolName=Get-FixtureArgument $Arguments '--name'}
                    $scope=Get-SpunOperationScope $Context $poolName
                    $script:operationNumber++
                    $status='Succeeded'
                    if($script:failRollback -and $Arguments[2] -eq 'rollback'){$status='Failed'}
                    if($Arguments[1] -eq 'upgrade' -and $script:planeFailure){$status='Failed'}
                    if($poolName -and $poolName -eq $script:failPool -and '--node-image-only' -notin $Arguments){$status='Failed'}
                    if($poolName -and $poolName -eq $script:failImage -and '--node-image-only' -in $Arguments){$status='Failed'}
                    if(($Arguments[0..3] -join ' ') -eq 'aks mesh upgrade start' -and $script:failMeshStart){$status='Failed'}
                    $script:fixtureOperations[$scope]=[pscustomobject]@{id=($scope+'/operations/op'+$script:operationNumber)
                        status=$status;startTime=$script:clock.ToString('o');percentComplete=100}
                }
                $action=$Arguments[0..2] -join ' '
                switch($action){
                    'aks get-versions --location' {
                        if (!$script:regionalLatest) {throw 'Cannot determine stable'}
                        $versions = @(30..$script:regionalLatest | ForEach-Object { [pscustomobject]@{version="1.$_"} })
                        if(-not $script:unsupported){
                            $versions[0] | Add-Member -NotePropertyName patchVersions -NotePropertyValue ([pscustomobject]@{'1.30.1'=@{};'1.30.2'=@{}})
                        }
                        $versions += [pscustomobject]@{version='1.34';isPreview=$true}
                        return [pscustomobject]@{values=$versions}
                    }
                    'aks show --resource-group' {return $script:cluster}
                    'aks nodepool list' {return $script:pools}
                    'aks get-credentials --resource-group' {return}
                    'aks get-upgrades --resource-group' {return [pscustomobject]@{controlPlaneProfile=[pscustomobject]@{upgrades=@(
                        [pscustomobject]@{kubernetesVersion='1.30.2';isPreview=$false},
                        [pscustomobject]@{kubernetesVersion='1.31.2';isPreview=$false},
                        [pscustomobject]@{kubernetesVersion='1.30.9';isPreview=$true})}}}
                    'aks nodepool get-upgrades' {
                        if ($script:withdrawFinalOffer -and $script:changes.Contains('kubernetes:system1')) {
                            return [pscustomobject]@{upgrades=@()}
                        }
                        return [pscustomobject]@{latestNodeImageVersion='node-image-2';upgrades=@(
                        [pscustomobject]@{kubernetesVersion='1.30.2'},[pscustomobject]@{kubernetesVersion='1.31.2'})}}
                    'aks mesh get-upgrades' {
                        $script:offerReads++
                        if ($script:changes.Count) { $script:offerAt=$script:changes[-1] }
                        $offers=@()
                        if($script:cluster.currentKubernetesVersion -like '1.31.*'){$offers=@('asm-1-25')}
                        if ($null -ne $script:meshOffers) { $offers=$script:meshOffers }
                        if ($script:cluster.currentKubernetesVersion -like '1.31.*' -and $null -ne $script:postAksOffers) {
                            $offers=$script:postAksOffers
                        }
                        return [pscustomobject]@{upgrades=$offers}
                    }
                    'aks upgrade --resource-group' {
                        [void]$script:changes.Add('control-plane')
                        if($script:planeFailure -eq 'busy'){$script:cluster.provisioningState='Updating';return}
                        if($script:planeFailure -eq 'retained'){return}
                        $script:cluster.currentKubernetesVersion=Get-FixtureArgument $Arguments '--kubernetes-version';return
                    }
                    'aks nodepool get-rollback-versions' {
                        if($script:intervene){
                            $scope=Get-SpunOperationScope $Context (Get-FixtureArgument $Arguments '--name')
                            $script:fixtureOperations[$scope].id=$scope+'/operations/other'
                        }
                        return $script:offer
                    }
                    'aks nodepool show' {
                        $script:checkedPool=Get-FixtureArgument $Arguments '--name'
                        return [pscustomobject]@{name=$script:checkedPool;provisioningState='Succeeded';eTag=$script:finalETag}
                    }
                    'aks nodepool rollback' {
                        $name=Get-FixtureArgument $Arguments '--name'
                        if($script:checkedPool -ne $name -or '--if-match' -in $Arguments -or '--no-wait' -notin $Arguments){
                            throw 'Expected a local ETag check and a standard asynchronous rollback'
                        }
                        [void]$script:changes.Add("rollback:$name")
                        if($script:failRollback){return}
                        $pool=$script:pools | Where-Object name -eq $name
                        $pool.currentOrchestratorVersion=$script:offer.orchestratorVersion
                        $pool.nodeImageVersion=$script:offer.nodeImageVersion
                        if($script:badRestore){$pool.nodeImageVersion='unexpected'}
                        return
                    }
                    'aks nodepool upgrade' {
                        $name=Get-FixtureArgument $Arguments '--name'
                        if($name -eq $script:failPool -and '--node-image-only' -notin $Arguments){throw 'SPUN-AZURE: InsufficientVCPUQuota'}
                        if($name -eq $script:failImage -and '--node-image-only' -in $Arguments){throw 'SPUN-NODE: Image rejected'}
                        $pool=@($script:pools|Where-Object name -eq $name)[0]
                        if('--node-image-only' -in $Arguments){[void]$script:changes.Add("image:$name");$pool.nodeImageVersion='node-image-2'}
                        else{[void]$script:changes.Add("kubernetes:$name");$pool.currentOrchestratorVersion=Get-FixtureArgument $Arguments '--kubernetes-version';$pool.nodeImageVersion=$script:imageInstalledByAks}
                        return
                    }
                    'aks mesh upgrade' {
                        $kind=$Arguments[3];[void]$script:changes.Add("mesh:$kind")
                        switch($kind){
                            'start' {$script:cluster.serviceMeshProfile.istio.revisions=@('asm-1-24','asm-1-25')
                                if($script:failMeshStart){$script:cluster.provisioningState='Failed';throw 'SPUN-AZURE: Canary start failed'}}
                            'complete' {$script:cluster.serviceMeshProfile.istio.revisions=@('asm-1-25')}
                            'rollback' {$script:cluster.serviceMeshProfile.istio.revisions=@('asm-1-24');$script:cluster.provisioningState='Succeeded'}
                        };return
                    }
                    default{throw "Unexpected Azure request: $action"}
                }
            }
            Mock Invoke-SpunKubectl {
                param($Context,$Arguments,$NoJson)
                $ns=Get-FixtureArgument $Arguments '-n'
                if($Arguments[0] -eq 'label'){
                    $script:label=($Arguments[3] -split '=')[1];[void]$script:changes.Add("label:$script:label");return
                }
                if($Arguments[0] -eq 'rollout'){
                    [void]$script:changes.Add("restart:$script:label")
                    if($script:failNewRollout -and $script:label -eq 'asm-1-25'){throw 'Target rollout failed'}
                    if($script:failRecovery -and $script:label -eq 'asm-1-24'){throw 'Recovery rollout failed'}
                    $script:sidecar='mcr.example/proxyv2:1.24.1';if($script:label -eq 'asm-1-25'){$script:sidecar='mcr.example/proxyv2:1.25.1'};return
                }
                switch($Arguments[1]){
                    'nodes' {
                        $poolName=(Get-FixtureArgument $Arguments '-l').Split('=')[-1]
                        $pool=@($script:pools|Where-Object name -eq $poolName)[0]
                        $ready='True';if(-not $script:ready){$ready='False'}
                        if($script:invalidAfter -like "*:$poolName" -and $script:changes.Contains($script:invalidAfter) -and
                           -not $script:changes.Contains("rollback:$poolName")){$ready='False'}
                        # Kubernetes registration can differ from the Azure pool count.
                        $names=@("$poolName-node")
                        if ($poolName -eq $script:secondReadyNodePool) { $names += "$poolName-node2" }
                        $items = foreach ($nodeName in $names) {
                            [pscustomobject]@{metadata=[pscustomobject]@{name=$nodeName
                            labels=[pscustomobject]@{'kubernetes.azure.com/node-image-version'=$pool.nodeImageVersion}}
                            status=[pscustomobject]@{conditions=@([pscustomobject]@{type='Ready';status=$ready});nodeInfo=[pscustomobject]@{kubeletVersion=('v'+$pool.currentOrchestratorVersion)}}}
                        }
                        return [pscustomobject]@{items=@($items)}
                    }
                    'namespace' {return [pscustomobject]@{metadata=[pscustomobject]@{name='app';resourceVersion='1';labels=[pscustomobject]@{'istio.io/rev'=$script:label}}}}
                    'configmap' {return ''}
                    'deployment' {return [pscustomobject]@{metadata=[pscustomobject]@{uid='dep-uid';generation=1};spec=[pscustomobject]@{replicas=$script:replicas}
                        status=[pscustomobject]@{observedGeneration=1;replicas=1;readyReplicas=1;updatedReplicas=1;availableReplicas=1}}}
                    'replicasets' {return [pscustomobject]@{items=@([pscustomobject]@{metadata=[pscustomobject]@{uid='rs-uid';ownerReferences=@([pscustomobject]@{uid='dep-uid';kind='Deployment'})}})}}
                    'pods' {
                        if ($script:denyIngress -and $ns -eq 'aks-istio-ingress') { throw 'Unauthorized' }
                        $pod=New-FixturePod 'api-pod' $script:sidecar
                        if($script:missingSidecar){$pod=New-FixturePod 'api-pod' 'app:1.0' 'app'}
                        if($ns -in @('aks-istio-system','aks-istio-ingress')){
                            $rev=(Get-FixtureArgument $Arguments '-l') -replace '^istio.io/rev=',''
                            if(-not $rev){$rev=@($script:cluster.serviceMeshProfile.istio.revisions)[0]}
                            if($rev -notin @($script:cluster.serviceMeshProfile.istio.revisions)){return [pscustomobject]@{items=@()}}
                            $tag='1.24.1';if($rev -eq 'asm-1-25'){$tag='1.25.1'}
                            $pod=New-FixturePod 'gateway' "mcr.example/proxyv2:$tag"
                            if($ns -eq 'aks-istio-system'){$pod=New-FixturePod 'istiod' "mcr.example/pilot:$tag" 'discovery'}
                        }
                        $items=@($pod)
                        if('--all-namespaces' -in $Arguments -and $script:extraMeshedPod){
                            $extra=New-FixturePod 'outside' 'mcr.example/proxyv2:1.24.1';$extra.metadata.namespace='unapproved';$items+=$extra
                        }
                        return [pscustomobject]@{items=$items}
                    }
                    'pdb' {
                        $allowed=1;if($script:pdbBlocked){$allowed=0}
                        return [pscustomobject]@{items=@([pscustomobject]@{metadata=[pscustomobject]@{namespace='app';generation=1}
                            spec=[pscustomobject]@{selector=[pscustomobject]@{matchLabels=[pscustomobject]@{app='api'}}}
                            status=[pscustomobject]@{observedGeneration=1;disruptionsAllowed=$allowed}})}
                    }
                    default{throw "Unexpected Kubernetes request: $($Arguments -join ' ')"}
                }
            }
        }
        It 'Patch applies the build patch target and local node images in system/user name order' {
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should BeNullOrEmpty
            $r.OverallStatus|Should Be 'Success'
            ($script:changes -join ',')|Should Be 'control-plane,kubernetes:system1,kubernetes:system2,kubernetes:user1,kubernetes:user2,image:system1,image:system2,image:user1,image:user2'
            $r.Components.AKS.NewVersion|Should Be '1.30.2'
            $r.Components.NodeImage.NewVersion.Count|Should Be 4
            $images=@($r.Activities | Where-Object Component -eq 'nodeos')
            $images.Count | Should Be 4
            foreach ($image in $images) {
                $image.Status | Should Be 'Success'
                $image.OldVersion | Should Be 'incidental-image'
                $image.NewVersion | Should Be 'node-image-2'
                $image.Reason | Should Match 'AKS Version upgrade changed'
            }
            $script:httpCalls | Should Be 2
        }
        It 'skips image-only work when AKS installed the latest image and preserves the preflight image' {
            $script:imageInstalledByAks='node-image-2'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus | Should Be 'Success'
            $images=@($r.Activities | Where-Object Component -eq 'nodeos')
            $images.Count | Should Be 4
            foreach ($image in $images) {
                $image.OldVersion | Should Be 'node-image-2'
                $image.NewVersion | Should Be 'node-image-2'
                $image.Status | Should Be 'Skipped'
                $image.Reason | Should Match 'AKS Version upgrade changed.*already installed'
                $image.AzureOperationId | Should BeNullOrEmpty
            }
            $r.Components.NodeImage.PreviousVersion[0].NodeImageVersion | Should Be 'node-image-1'
            @($script:changes | Where-Object {$_ -like 'image:*'}).Count | Should Be 0
        }
        function Invoke-FixtureTasks {
            param([string]$Scope = 'Full', [switch]$Preview)
            $script:invoke.BuildManifest = New-SpunBuildManifest 'build-1' 'abc'
            $file = Join-Path $TestDrive 'current-job.xml'
            $script:stepsRun = @()
            $script:failedSteps = @()
            $step = 'Window'
            do {
                $script:stepsRun += $step
                $reply = Invoke-SpunPatchUpdater @script:invoke -TaskName $step -TaskFile $file -UpgradeScope $Scope -PlanOnly:$Preview
                if ($step -eq 'Results') {
                    if (Test-Path $file) { throw 'Completed job left its task file behind' }
                    return $reply
                }
                if ($reply.Failure) { $script:failedSteps += $step }
                $step = $reply.Next
            } while ($step -and $script:stepsRun.Count -lt 14)
            throw 'Invalid task sequence'
        }
        It 'times each executed component and pool independently across ADO tasks and JSON' {
            Enable-FixtureMesh
            Mock Get-SpunNow { $script:clock = $script:clock.AddMilliseconds(10); $script:clock }
            $r = Invoke-FixtureTasks
            $r.OverallStatus | Should Be Success
            $status = ConvertTo-SpunStatusRecord $r | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            $rows = @(ConvertTo-SpunLogRows $status | Sort-Object StartedAtUtc)
            $rows.Count | Should Be 12
            ($rows.Component -join ',') | Should Be 'appurlcheck,cluster,systemnodepool,systemnodepool,usernodepool,usernodepool,nodeos,nodeos,nodeos,nodeos,istio,appurlcheck'
            ($rows.PoolName -join ',') | Should Be ',,system1,system2,user1,user2,system1,system2,user1,user2,,'
            $previous = $status.StartedAtUtc
            foreach ($row in $rows) {
                ($row.StartedAtUtc -gt $previous) | Should Be $true
                ($row.FinishedAtUtc -gt $row.StartedAtUtc) | Should Be $true
                $row.TimeGenerated | Should Be $row.FinishedAtUtc
                $previous = $row.FinishedAtUtc
            }
            ($previous -lt $status.FinishedAtUtc) | Should Be $true
        }
        It 'keeps preview assessment times when Notifier projects the saved plan later' {
            Enable-FixtureMesh
            Mock Get-SpunNow { $script:clock = $script:clock.AddMilliseconds(10); $script:clock }
            $plan = Invoke-FixtureTasks Full -Preview | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            $plan.OverallStatus | Should Be Planned
            $script:clock = $script:clock.AddMinutes(20)
            $rows = @(ConvertTo-SpunLogRows (ConvertTo-SpunPreviewReport $plan))
            $rows.Count | Should Be 11
            @($rows.StartedAtUtc | Sort-Object -Unique).Count | Should Be 11
            foreach ($row in $rows) {
                ($row.StartedAtUtc -lt $row.FinishedAtUtc) | Should Be $true
                $row.TimeGenerated | Should Be $row.FinishedAtUtc
                ($row.TimeGenerated -lt $plan.FinishedAtUtc) | Should Be $true
            }
            $script:changes.Count | Should Be 0
        }
        It 'includes retry waits in a failed URL interval and stamps untouched work as a skip' {
            $script:failHttp = $true
            $r = Invoke-FixtureTasks AKSVersion
            $rows = @(ConvertTo-SpunLogRows (ConvertTo-SpunStatusRecord $r))
            $url = $rows | Where-Object Component -eq appurlcheck
            $url.Status | Should Be Failed
            (([datetime]$url.FinishedAtUtc)-([datetime]$url.StartedAtUtc)).TotalSeconds | Should Be 180
            $url.TimeGenerated | Should Be $url.FinishedAtUtc
            foreach ($row in $rows | Where-Object Status -eq Skipped) {
                $row.StartedAtUtc | Should Be $row.FinishedAtUtc
            }
        }
        It 'retains a failed pool interval across rollback and records recovery separately' {
            $script:invalidAfter = 'kubernetes:system2'
            $r = Invoke-FixtureTasks AKSVersion
            $r.OverallStatus | Should Be Failed
            $rows = @(ConvertTo-SpunLogRows (ConvertTo-SpunStatusRecord $r) | Where-Object { $_.PoolName -eq 'system2' -and $_.Component -eq 'systemnodepool' })
            $rows.Count | Should Be 2
            $failed = $rows | Where-Object Status -eq Failed
            $recovery = $rows | Where-Object ScriptName -eq 'PoolRollback.ps1'
            ($failed.StartedAtUtc -lt $recovery.StartedAtUtc) | Should Be $true
            ($failed.FinishedAtUtc -ge $recovery.FinishedAtUtc) | Should Be $true
        }
        It 'runs individual tasks in order with one window and one final result' {
            Enable-FixtureMesh
            $r = Invoke-FixtureTasks
            $r.Error | Should BeNullOrEmpty
            $r.OverallStatus | Should Be Success
            ($script:stepsRun -join ',') | Should Be 'Window,Infrastructure,BeforeUrl,ControlPlane,SystemAKS,UserAKS,SystemImage,UserImage,Istio,FinalValidation,AfterUrl,Results'
            $script:httpCalls | Should Be 2
            Assert-MockCalled Initialize-SpunWindow -Times 1 -Exactly -Scope It
            $r.Components.Istio.Status | Should Be Success
            @($r.Activities | Where-Object Component -eq nodeos).Count | Should Be 4
            $r.AzureOperations.Count | Should BeGreaterThan 4
        }
        It 'shows only image assessment tasks during an image preview' {
            $r = Invoke-FixtureTasks NodeOSImage -Preview
            $r.OverallStatus | Should Be Planned
            ($script:stepsRun -join ',') | Should Be 'Window,Infrastructure,BeforeUrl,SystemImage,UserImage,Results'
            $script:httpCalls | Should Be 1
            $script:changes.Count | Should Be 0
            (ConvertTo-SpunPreviewReport $r).Activities.Count | Should BeGreaterThan 0
        }
        It 'retains a failed control plane task and permits later safe tasks' {
            Enable-FixtureMesh
            $script:planeFailure='retained'
            $script:cluster.currentKubernetesVersion='1.30.2'
            $script:meshOffers=@('asm-1-25')
            $r = Invoke-FixtureTasks
            $r.OverallStatus | Should Be Failed
            ($script:failedSteps -join ',') | Should Be ControlPlane
            $r.Components.NodeImage.Status | Should Be Success
            $r.Components.Istio.Status | Should Be Success
            ($r.Evidence | Where-Object Stage -eq IstioBaseline).Data | Should Be '1.30.2'
        }
        It 'stops both image groups on a failed system image and continues to Istio' {
            Enable-FixtureMesh
            $script:failImage='system1'
            $r = Invoke-FixtureTasks
            $r.OverallStatus | Should Be Failed
            ($script:failedSteps -join ',') | Should Be SystemImage
            ($script:stepsRun -contains 'UserImage') | Should Be $false
            $r.Components.Istio.Status | Should Be Success
        }
        It 'goes straight to reporting after a failed initial URL check' {
            $script:failHttp=$true
            $r = Invoke-FixtureTasks AKSVersion
            ($script:stepsRun -join ',') | Should Be 'Window,Infrastructure,BeforeUrl,Results'
            $r.OverallStatus | Should Be Failed
            $script:changes.Count | Should Be 0
        }
        It 'uses the same Test evidence in Production across separate tasks' {
            Enable-FixtureMesh
            $script:invoke.RunId = 'build-1'
            $test = Invoke-FixtureTasks
            $script:invoke.TestValidation = $test | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            $script:invoke.EnvironmentType = 'Production'
            $script:regionalLatest = 0
            $prod = Invoke-FixtureTasks
            $prod.Error | Should BeNullOrEmpty
            $prod.OverallStatus | Should Be Success
            $prod.Plan.KubernetesTarget | Should Be '1.31.2'
            $prod.Plan.IstioTarget | Should Be 'asm-1-25'
        }
        It 'preserves the original deadline even when the next task starts late' {
            $file = Join-Path $TestDrive 'late.xml'
            $null = Invoke-SpunPatchUpdater @script:invoke -TaskName Window -TaskFile $file
            $script:clock = $script:close.AddMinutes(1)
            $reply = Invoke-SpunPatchUpdater @script:invoke -TaskName Infrastructure -TaskFile $file
            $reply.Next | Should Be Results
            $r = Invoke-SpunPatchUpdater @script:invoke -TaskName Results -TaskFile $file
            $r.OverallStatus | Should Be Failed
            $r.Error | Should Match 'SPUN-TIMEOUT'
            $script:changes.Count | Should Be 0
        }
        It 'rejects repeated or out of order tasks without performing changes' {
            $file = Join-Path $TestDrive 'order.xml'
            $null = Invoke-SpunPatchUpdater @script:invoke -TaskName Window -TaskFile $file
            { Invoke-SpunPatchUpdater @script:invoke -TaskName Window -TaskFile $file } | Should Throw 'SPUN-TASK'
            { Invoke-SpunPatchUpdater @script:invoke -TaskName ControlPlane -TaskFile $file } | Should Throw 'SPUN-TASK'
            $script:changes.Count | Should Be 0
        }
        It 'assesses live versions and changes only pools needing updates' {
            $script:cluster.currentKubernetesVersion='1.30.2'
            $done=$script:pools | Where-Object name -eq 'system1'
            $done.currentOrchestratorVersion='1.30.2'
            $done.nodeImageVersion='node-image-2'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus | Should Be 'Success'
            ($script:changes -join ',') | Should Be 'kubernetes:system2,kubernetes:user1,kubernetes:user2,image:system2,image:user1,image:user2'
            $script:changes.Clear()
            $again=Invoke-SpunMaintenance @script:invoke
            $again.OverallStatus | Should Be 'Success'
            $script:changes.Count | Should Be 0
        }
        It 'a read-only plan makes no cluster changes and cannot be promoted as success' {
            $r=Invoke-SpunMaintenance @script:invoke -PlanOnly
            $r.Error|Should BeNullOrEmpty
            $r.OverallStatus|Should Be 'Planned'
            $script:httpCalls | Should Be 1
            $script:changes.Count|Should Be 0
        }
        It 'reads the Istio offer after every AKS and image update and stops on a malformed offer' {
            Enable-FixtureMesh
            $script:meshOffers=@('invalid')
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should Match 'Invalid offered Istio revision'
            $r.Components.Istio.Reason | Should Match 'availability could not be determined'
            ($r.Evidence | Where-Object Stage -eq IstioUpgradeOffer).Data.upgrades[0] | Should Be 'invalid'
            $r.Components.Istio.Status | Should Be 'Failed'
            ($r.Plan.Order -join ',') | Should Be 'AKS,NodeImage,Istio'
            $script:offerAt | Should Be 'image:user2'
            $script:changes.Count | Should Be 9
        }
        It 'detects a changed revision at the Istio step' {
            Enable-FixtureMesh
            $plan=Get-SpunMaintenancePlan $script:config $script:manifest 'build-1'
            $plan.Status | Should Be 'Ready'
            $context=New-SpunContext $script:config $script:clock.AddHours(1)
            $script:cluster.serviceMeshProfile.istio.revisions=@('asm-1-25')
            { Get-SpunMeshBaseline $context $plan } | Should Throw 'SPUN-ISTIO-DRIFT'
            $script:changes.Count | Should Be 0
        }
        It 'manual Test can omit the URL with one skip record and no HTTP calls' {
            $savedReason=$env:BUILD_REASON
            try {
                $env:BUILD_REASON='Manual'
                $script:config.applicationUrl=''
                $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
                $script:invoke.RunId='build-1'
                $preview=Invoke-SpunPatchUpdater @script:invoke -PlanOnly -UpgradeScope AKSVersion -SkipApplicationUrlValidation -TestWindowMinutes 45
                $preview.OverallStatus | Should Be 'Planned'
                $script:changes.Count | Should Be 0
                $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope AKSVersion -SkipApplicationUrlValidation -TestWindowMinutes 45
                $r.Error | Should BeNullOrEmpty
                $r.OverallStatus | Should Be 'Success'
                $script:httpCalls | Should Be 0
                $checks=@($r.Activities | Where-Object SPUNOperation -eq 'validator')
                $checks.Count | Should Be 1
                $checks[0].Status | Should Be 'Skipped'
                $checks[0].Component | Should Be 'appurlcheck'
                $checks[0].Reason | Should Match 'manual Test'
                $script:invoke.EnvironmentType='Production'
                $script:invoke.TestValidation=$r
                $script:config.applicationUrl='https://app.example'
                $env:BUILD_REASON='Schedule'
                $prod=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope AKSVersion
                $prod.Error | Should Match 'SPUN-TEST'
            } finally { $env:BUILD_REASON=$savedReason }
        }
        It 'URL skip never disables technical readiness checks' {
            $savedReason=$env:BUILD_REASON
            try {
                $env:BUILD_REASON='Manual'
                $script:pools[0].count=0
                $r=Invoke-SpunPatchUpdater @script:invoke -SkipApplicationUrlValidation
                $r.Error | Should Match 'SPUN-POOL'
                $script:changes.Count | Should Be 0
            } finally { $env:BUILD_REASON=$savedReason }
        }
        It 'rejects each manual exception in scheduled Test and in Production' {
            $savedReason=$env:BUILD_REASON
            try {
                foreach($case in @('Schedule/Test','Schedule/Production','Manual/Production','PullRequest/Test')) {
                    $env:BUILD_REASON,$script:invoke.EnvironmentType=$case.Split('/')
                    foreach($override in @(@{SkipApplicationUrlValidation=$true},@{TestWindowMinutes=45})) {
                        $r=Invoke-SpunPatchUpdater @script:invoke @override
                        $r.Error | Should Match 'manual Test run'
                    }
                }
                $script:changes.Count | Should Be 0
                Assert-MockCalled Invoke-SpunAz -Times 0 -Exactly -Scope It
            } finally { $env:BUILD_REASON=$savedReason }
        }
        It 'manual duration alone still requires the application URL' {
            $savedReason=$env:BUILD_REASON
            try {
                $env:BUILD_REASON='Manual'
                $script:config.applicationUrl=''
                $r=Invoke-SpunPatchUpdater @script:invoke -TestWindowMinutes 60
                $r.Error | Should Match 'application URL'
                ($r.Activities | Where-Object Status -eq Failed).Component | Should Be 'appurlcheck'
                $script:changes.Count | Should Be 0
            } finally { $env:BUILD_REASON=$savedReason }
        }
        It 'leaves AKS and image results intact when the Istio ingress read is unauthorized' {
            Enable-FixtureMesh
            $script:denyIngress=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Components.AKS.Status | Should Be 'Success'
            $r.Components.NodeImage.Status | Should Be 'Success'
            $r.Components.Istio.Status | Should Be 'Failed'
            $r.Components.Istio.Reason | Should Match 'Unauthorized'
            $r.OverallStatus | Should Be 'Failed'
            $script:httpCalls | Should Be 2
        }
        It 'AKSVersion changes only the control plane and pools even with older sidecars' {
            $script:denyIngress=$true
            Enable-FixtureMesh
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope AKSVersion
            $r.Error | Should BeNullOrEmpty
            ($script:changes -join ',') | Should Be 'control-plane,kubernetes:system1,kubernetes:system2,kubernetes:user1,kubernetes:user2'
            $r.Components.NodeImage.Status | Should Be 'Skipped'
            $r.Components.Istio.Reason | Should Match 'Excluded'
            $script:offerReads | Should Be 0
            $script:httpCalls | Should Be 2
            @($r.Activities | Where-Object { $_.SPUNOperation -eq 'validator' -and $_.Component -eq 'appurlcheck' -and $_.Status -eq 'Success' }).Count | Should Be 2
        }
        It 'NodeOSImage uses local offers without stable discovery and binds Production to the Test scope' {
            Enable-FixtureMesh
            $script:denyIngress=$true
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $script:invoke.RunId='build-1'
            $script:regionalLatest=0
            $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope NodeOSImage
            $r.Error | Should BeNullOrEmpty
            ($script:changes -join ',') | Should Be 'image:system1,image:system2,image:user1,image:user2'
            $r.Components.AKS.Reason | Should Match 'Excluded'
            $r.Components.NodeImage.Status | Should Be 'Success'
            $script:invoke.TestValidation=$r | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            $script:invoke.EnvironmentType='Production'
            $script:invoke.ExecutionStartedAtUtc=$script:clock
            $script:changes.Clear()
            $wrong=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope Full
            $wrong.Error | Should Match 'scope differs'
            $script:changes.Count | Should Be 0
            $prod=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope NodeOSImage
            $prod.Error | Should BeNullOrEmpty
            $prod.OverallStatus | Should Be 'Success'
            $script:changes.Count | Should Be 0
        }
        It 'Istio uses the running AKS version without updating pools or checking stable' {
            Enable-FixtureMesh
            $script:regionalLatest=0
            $script:meshOffers=@('asm-1-25')
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope Istio
            $r.Error | Should BeNullOrEmpty
            $script:changes.Contains('mesh:complete') | Should Be $true
            @($script:changes | Where-Object {$_ -match '^(image:|kubernetes:|control-plane)'}).Count | Should Be 0
            $r.Components.NodeImage.Reason | Should Match 'Excluded'
            $r.Components.AKS.Status | Should Be 'Skipped'
        }
        It 'previews each scope without changing the cluster or offering excluded work' {
            Enable-FixtureMesh
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            foreach ($scope in 'Full','AKSVersion','NodeOSImage','Istio') {
                $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope $scope -PlanOnly
                $r.Error | Should BeNullOrEmpty
                $r.OverallStatus | Should Be 'Planned'
                $r.UpgradeScope | Should Be $scope
                $selected=@{Full='AKS,NodeImage,Istio';AKSVersion='AKS';NodeOSImage='NodeImage';Istio='Istio'}
                ($r.Plan.Order -join ',') | Should Be $selected[$scope]
                foreach ($action in $r.Plan.Actions) {
                    if ($action.Component -replace 'Deployment$','' -notin ($selected[$scope] -split ',')) {
                        $action.Action | Should Be 'Skip'
                    }
                }
            }
            $script:changes.Count | Should Be 0
        }
        It 'automatically chooses stable, updates local images and migrates Istio when AKS makes it eligible' {
            Enable-FixtureMesh
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should BeNullOrEmpty
            $r.OverallStatus | Should Be 'Success'
            @($script:changes | Where-Object {$_ -like 'image:*'}).Count | Should Be 4
            $script:changes.Contains('mesh:complete') | Should Be $true
            $work = @($r.Activities | Where-Object SPUNOperation -ceq 'patchupdater')
            $work.Count | Should Be 10
            ($work.Component | Sort-Object -Unique) -join ',' | Should Be 'cluster,istio,nodeos,systemnodepool,usernodepool'
        }
        It 'uses the retained live version for both pool groups, images and Istio after control plane failure' {
            Enable-FixtureMesh
            $script:planeFailure='retained'
            $script:cluster.currentKubernetesVersion='1.30.2'
            $script:meshOffers=@('asm-1-25')
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            $r.Plan.KubernetesTarget | Should Be '1.31.2'
            $r.Components.AKS.Status | Should Be 'Failed'
            $r.Components.AKS.NewVersion | Should Be '1.30.2'
            $r.Components.NodeImage.Status | Should Be 'Success'
            $r.Components.Istio.Status | Should Be 'Success'
            ($r.Evidence | Where-Object Stage -eq IstioBaseline).Data | Should Be '1.30.2'
            @($r.PoolKubernetesVersions | Where-Object KubernetesVersion -eq '1.30.2').Count | Should Be 4
            ($r.Activities | Where-Object Component -eq cluster).Status | Should Be 'Failed'
            $script:httpCalls | Should Be 2
        }
        It 'retains a failed operation even if the new version is live and eligible' {
            $script:planeFailure='advanced'
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope AKSVersion
            $r.OverallStatus | Should Be 'Failed'
            $r.Components.AKS.NewVersion | Should Be '1.31.2'
            @($r.PoolKubernetesVersions | Where-Object KubernetesVersion -eq '1.31.2').Count | Should Be 4
            $script:changes.Count | Should Be 5
        }
        It 'reads live AKS but blocks unsafe changes while the cluster remains busy' {
            $script:planeFailure='busy'
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            ($script:changes -join ',') | Should Be 'control-plane'
            ($r.Evidence | Where-Object Stage -eq RunningAKS).Resource -join ',' | Should Be 'ControlPlane,PoolKubernetes system1,PoolKubernetes user1,NodeImage system1,Istio'
        }
        It 'checks AKS at each selected component on individual runs' {
            Enable-FixtureMesh
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope NodeOSImage
            $r.OverallStatus | Should Be 'Success'
            @($r.Evidence | Where-Object Stage -eq RunningAKS).Count | Should Be 4
            $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope Istio
            $r.OverallStatus | Should Be 'Success'
            ($r.Evidence | Where-Object Stage -eq RunningAKS).Resource | Should Be 'Istio'
        }
        It 'keeps separate failure reasons and assesses Istio after an image failure on healthy nodes' {
            Enable-FixtureMesh
            $script:failPool='system2'
            $script:failImage='user1'
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            $r.Error | Should Match 'InsufficientVCPUQuota'
            ($r.Activities | Where-Object { $_.Component -eq 'nodeos' -and $_.PoolName -eq 'user1' }).Reason | Should Match 'Image rejected'
            $r.Components.Istio.Status | Should Be 'Success'
            $script:changes.Contains('mesh:complete') | Should Be $true
        }
        It 'previews a control plane advance and incremental pool steps without applying them' {
            $script:pools[0].currentOrchestratorVersion='1.29.4'
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke -PlanOnly
            $r.OverallStatus | Should Be 'Planned'
            $r.Plan.KubernetesTarget | Should Be '1.31.2'
            ($r.Plan.Actions | Where-Object Resource -eq ControlPlane).Action | Should Be 'Upgrade'
            $report=ConvertTo-SpunPreviewReport $r
            ($report.Activities | Where-Object { $_.PoolName -eq 'user2' -and $_.Component -eq 'usernodepool' }).Reason | Should Match 'Multiple pool steps'
            $script:changes.Count | Should Be 0
        }
        It 'upgrades the control plane first then finishes each pool before images in Full' {
            $script:pools[3].currentOrchestratorVersion='1.29.4'
            $script:pools[0].currentOrchestratorVersion='1.29.5'
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should BeNullOrEmpty
            $r.OverallStatus | Should Be 'Success'
            ($script:changes -join ',') | Should Be 'control-plane,kubernetes:system1,kubernetes:system1,kubernetes:system2,kubernetes:user1,kubernetes:user2,kubernetes:user2,image:system1,image:system2,image:user1,image:user2'
            $steps=@($r.Evidence | Where-Object { $_.Stage -eq 'PoolKubernetesStep' -and $_.Resource -eq 'system1' })
            ($steps.Data -join ',') | Should Be '1.30.2,1.31.2'
            $ops=@($r.AzureOperations | Where-Object { $_.PoolName -eq 'system1' -and $_.Stage -eq 'PoolKubernetes' })
            $ops.Count | Should Be 2
            $row=@($r.Activities | Where-Object { $_.Component -eq 'systemnodepool' -and $_.PoolName -eq 'system1' })
            $row.Count | Should Be 1
            $row[0].OldVersion | Should Be '1.29.4'
            $row[0].NewVersion | Should Be '1.31.2'
            $row[0].AzureOperationId | Should Be $ops[-1].OperationId
            $script:httpCalls | Should Be 2
        }
        It 'uses the highest non-preview next minor and never skips to the final offer' {
            $profile=[pscustomobject]@{properties=[pscustomobject]@{upgrades=@(
                [pscustomobject]@{kubernetesVersion='1.36.6'},
                [pscustomobject]@{kubernetesVersion='1.35.11';isPreview=$true},
                [pscustomobject]@{orchestratorVersion='1.35.10'},
                [pscustomobject]@{kubernetesVersion='1.35.9'})}}
            Get-SpunPoolStep $profile system1 '1.34.0' '1.36.6' Auto | Should Be '1.35.10'
        }
        It 'upgrades a lagging pool incrementally even when the control plane is already current' {
            $script:cluster.currentKubernetesVersion='1.31.2'
            $script:pools[3].currentOrchestratorVersion='1.29.4'
            $script:pools[1].currentOrchestratorVersion='1.31.2'
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope AKSVersion
            $r.Error | Should BeNullOrEmpty
            ($script:changes -join ',') | Should Be 'kubernetes:system1,kubernetes:system1,kubernetes:user1,kubernetes:user2'
        }
        It 'stops only the System group if Azure offers no next minor for the first pool' {
            $script:pools[3].currentOrchestratorVersion='1.28.1'
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope AKSVersion
            $r.Error | Should Match 'system1 has no supported next minor'
            ($script:changes -join ',') | Should Be 'control-plane,kubernetes:user1,kubernetes:user2'
        }
        It 'rechecks the offer after the first step and reports an incomplete pool as failed' {
            $script:manifest.mode='Auto'
            $script:manifest.targets.kubernetes='1.31.2'
            $script:pools[3].currentOrchestratorVersion='1.29.4'
            $script:withdrawFinalOffer=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error | Should Match 'system1 cannot use the exact assessed target'
            ($script:changes -join ',') | Should Be 'control-plane,kubernetes:system1'
            $row=$r.Activities | Where-Object { $_.SPUNOperation -eq 'patchupdater' -and $_.PoolName -eq 'system1' -and $_.Component -eq 'systemnodepool' }
            $row.Status | Should Be 'Failed'
            $row.NewVersion | Should Be '1.30.2'
        }
        It 'stops at a failed intermediate validation before the next step or pool' {
            $script:pools[3].currentOrchestratorVersion='1.29.4'
            $script:invalidAfter='kubernetes:system1'
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            ($script:changes -join ',') | Should Be 'control-plane,kubernetes:system1'
        }
        It 'never downgrades a pool ahead of the target' {
            $script:pools[0].currentOrchestratorVersion='1.32.0'
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should Match 'SPUN-VERSION'
            $script:changes.Count | Should Be 0
        }
        It 'stays on the stable minor for a patch and skips absent Istio' {
            $script:regionalLatest=31
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $m=Invoke-SpunPatchUpdater @script:invoke -PlanOnly
            $m.Plan.KubernetesTarget | Should Be '1.30.2'
            $m.Plan.IstioTarget | Should BeNullOrEmpty
        }
        It 'keeps the existing mesh revision if no newer revision is available' {
            Enable-FixtureMesh
            $script:regionalLatest=31
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $m=Invoke-SpunPatchUpdater @script:invoke -PlanOnly
            $m.Plan.IstioTarget | Should Be 'asm-1-24'
        }
        It 'does not skip a minor or downgrade a cluster already ahead of stable' {
            $script:regionalLatest=33
            Get-SpunStableTarget $script:config region '1.30.1' | Should Be '1.31.2'
            Get-SpunStableTarget $script:config region '1.33.1' | Should Be '1.33.1'
        }
        It 'reports a failed AKS pool separately from successful image updates' {
            $script:failPool='system2'
            $r=Invoke-SpunMaintenance @script:invoke
            ($r.Activities | Where-Object { $_.PoolName -eq 'system1' -and $_.Component -eq 'systemnodepool' -and $_.SPUNOperation -eq 'patchupdater' }).Status | Should Be 'Success'
            @($r.NodeImageResults | Where-Object Status -eq 'Success').Count | Should Be 4
            ($r.Activities | Where-Object { $_.PoolName -eq 'system2' -and $_.SPUNOperation -eq 'patchupdater' -and $_.Component -eq 'systemnodepool' }).Status | Should Be 'Failed'
            ($r.NodeImageResults | Where-Object Pool -eq 'user1').Status | Should Be 'Success'
        }
        It 'keeps the original error and unknown version when preflight cannot observe a pool' {
            $script:pools[0].count=0
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error | Should Match 'SPUN-POOL'
            $r.NodeImageResults[0].NewVersion | Should BeNullOrEmpty
            $r.NodeImageResults[0].Status | Should Be 'Skipped'
        }
        It 'packages code without Azure access or environment targets' {
            Mock Invoke-SpunAz {throw 'Unexpected discovery'}
            $m=New-SpunBuildManifest 'build-1' 'abc'
            $m.moduleFiles.Count | Should BeGreaterThan 0
            ($m.PSObject.Properties.Name -contains 'targets') | Should Be $false
            Assert-SpunModuleFiles $m
        }
        It 'returns discovery failures through maintenance reporting before changes' {
            $script:regionalLatest=0
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            $r.Error | Should Match 'Cannot determine stable'
            $r.Location | Should Be 'region'
            $script:changes.Count | Should Be 0
        }
        It 'uses the validated Test result in Production without selecting a new stable target' {
            Enable-FixtureMesh
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $script:invoke.RunId='build-1'
            $testResult=Invoke-SpunPatchUpdater @script:invoke
            $testResult.Error | Should BeNullOrEmpty
            $testResult.OverallStatus | Should Be 'Success'
            $script:invoke.TestValidation=$testResult | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            $script:invoke.EnvironmentType='Production'
            $script:invoke.ExecutionStartedAtUtc=$script:clock
            $script:regionalLatest=0
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should BeNullOrEmpty
            $r.OverallStatus | Should Be 'Success'
            $r.Plan.KubernetesTarget | Should Be '1.31.2'
            $r.Plan.IstioTarget | Should Be 'asm-1-25'
            $script:invoke.TestValidation.PoolKubernetesVersions[0].KubernetesVersion='1.30.1'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should Match 'SPUN-TEST'
        }
        It 'blocks otherwise valid evidence from a different Test environment before accessing AKS' {
            Enable-FixtureMesh
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $script:invoke.RunId='build-1'
            $testResult=Invoke-SpunPatchUpdater @script:invoke
            $testResult.OverallStatus | Should Be 'Success'
            $script:invoke.TestValidation=$testResult | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            $script:invoke.TestValidation.Environment='other-test'
            $script:invoke.EnvironmentType='Production'
            $script:invoke.ExecutionStartedAtUtc=$script:clock
            $before=$script:changes.Count
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should Match 'configured Test environment'
            $r.Location | Should BeNullOrEmpty
            $script:changes.Count | Should Be $before
        }
        It 'blocks Production without Test evidence before accessing AKS' {
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $script:invoke.EnvironmentType='Production'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should Match 'SPUN-TEST'
            $r.Location | Should BeNullOrEmpty
            $script:changes.Count | Should Be 0
        }
        It 'promotes a successful Test with Istio disabled and records local skips' {
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $script:invoke.RunId='build-1'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.OverallStatus | Should Be 'Success'
            $script:invoke.TestValidation=$r | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            $script:invoke.EnvironmentType='Production'
            $script:invoke.ExecutionStartedAtUtc=$script:clock
            $script:regionalLatest=0
            $script:changes.Clear()
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should BeNullOrEmpty
            $r.OverallStatus | Should Be 'Success'
            $r.Components.Istio.Status | Should Be 'Skipped'
            $script:changes.Count | Should Be 0
        }
        It 'execution rejects a different build ID before any mutation' {
            $script:invoke.ExpectedBuildId='different-build'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'SPUN-BUILD'
            $script:changes.Count|Should Be 0
        }
        It 'rejects packaged code that does not match the build inventory' {
            $script:manifest.moduleFiles[0].sha256='wrong'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'differs from the build'
            $script:changes.Count|Should Be 0
        }
        It 'never falls back to another Kubernetes target' {
            $script:manifest.targets.kubernetes='1.30.3'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'not offered'
            $script:changes.Count|Should Be 0
        }
        It 'Patch rejects minor-version transitions' {
            $script:manifest.targets.kubernetes='1.31.2'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'wrong operation mode'
            $script:changes.Count|Should Be 0
        }
        It 'Upgrade rejects more than one minor hop' {
            $script:manifest.mode='Upgrade';$script:manifest.targets.kubernetes='1.32.1'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'more than one minor hop'
            $script:changes.Count|Should Be 0
        }
        It 'allows only the affected pool rollback after validation crosses the upgrade cutoff' {
            $script:config | Add-Member NoteProperty rollbackReserveMinutes 30
            $script:close = $script:clock.AddMinutes(50)
            $script:invalidAfter = 'kubernetes:system2'
            $r = Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            $r.Recovery | Should Match 'Pool rollback Success for system2'
            ($script:changes -join ',') | Should Be 'control-plane,kubernetes:system1,kubernetes:system2,rollback:system2'
        }
        It 'rolls back only the failed System Node Pool AKS Version and keeps the original failure' {
            $script:invalidAfter = 'kubernetes:system2'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            $r.Error | Should Match 'Timed out waiting for node readiness'
            $r.Recovery | Should Match 'Pool rollback Success for system2'
            ($script:changes -join ',') | Should Be 'control-plane,kubernetes:system1,kubernetes:system2,rollback:system2,kubernetes:user1,kubernetes:user2,image:system1,image:system2,image:user1,image:user2'
            ($script:pools | Where-Object name -eq 'system1').currentOrchestratorVersion | Should Be '1.30.2'
            ($script:pools | Where-Object name -eq 'system2').currentOrchestratorVersion | Should Be '1.30.1'
            $r.Components.AKS.Status | Should Be 'Failed'
            ($r.AzureOperations | Where-Object Stage -eq 'PoolRollback').OperationId | Should Match '/agentPools/system2/operations/'
            $script:httpCalls | Should Be 2
        }
        It 'keeps AKS rollback evidence out of a later image failure on the same pool' {
            $script:invalidAfter='kubernetes:system2'
            $script:failImage='system2'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Pool rollback Success for system2'
            $image=$r.Activities | Where-Object { $_.Component -eq 'nodeos' -and $_.PoolName -eq 'system2' }
            $image.Status | Should Be 'Failed'
            $image.Reason | Should Match 'Image rejected'
            $image.Reason | Should Not Match 'Pool rollback'
        }
        It 'restores only the failed User Node Pool image to its post-AKS baseline' {
            $script:invalidAfter = 'image:user1'
            $script:offer.orchestratorVersion='1.30.2'
            $script:offer.nodeImageVersion='incidental-image'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Pool rollback Success for user1'
            $r.OverallStatus | Should Be 'Failed'
            $r.Components.NodeImage.Status | Should Be 'Failed'
            ($script:changes -join ',') | Should Match 'image:system2,image:user1,rollback:user1$'
            $pool=$script:pools | Where-Object name -eq 'user1'
            $pool.currentOrchestratorVersion | Should Be '1.30.2'
            $pool.nodeImageVersion | Should Be 'incidental-image'
            $record=ConvertTo-SpunStatusRecord $r
            Mock Invoke-SpunCommand { [pscustomobject]@{accessToken='mock'} }
            Mock Invoke-WebRequest {
                $script:sentRows=ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($Body))
                [pscustomobject]@{StatusCode=204}
            }
            [void](Send-SpunStatus $record 'https://example.ingest.monitor.azure.com' ('dcr-'+('a'*32)) 'Custom-SPUN')
            $images=@($script:sentRows | Where-Object Component -eq 'nodeos')
            $images.Count | Should Be 4
            @($images.PoolName | Sort-Object -Unique).Count | Should Be 4
            $row=$images | Where-Object PoolName -eq 'user1'
            $row.SPUNOperation | Should Be 'patchupdater'
            $row.Status | Should Be 'Failed'
            $row.OldVersion | Should Be 'incidental-image'
            $row.NewVersion | Should Be 'incidental-image'
            $row.Reason | Should Match 'AKS Version upgrade changed.*Timed out.*Pool rollback Success'
            $row.AzureOperationId | Should Be ($r.AzureOperations | Where-Object { $_.Stage -eq 'NodeImage' -and $_.PoolName -eq 'user1' }).OperationId
            ($r.AzureOperations[-1].OperationId -in $images.AzureOperationId) | Should Be $false
            ($images | Where-Object PoolName -eq 'user2').Status | Should Be 'Skipped'
            ($r.Components.NodeImage.PreviousVersion | Where-Object Pool -eq 'user1').NodeImageVersion | Should Be 'node-image-1'
            ($r.NodeImageResults | Where-Object Pool -eq 'user1').PreviousVersion | Should Be 'incidental-image'
        }
        It 'reports the observed image when recovery fails without adding a rollback row' {
            $script:invalidAfter='image:system1'
            $script:offer.orchestratorVersion='1.30.2'
            $script:offer.nodeImageVersion='incidental-image'
            $script:badRestore=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $rows=@($r.Activities | Where-Object { $_.Component -eq 'nodeos' -and $_.PoolName -eq 'system1' })
            $rows.Count | Should Be 1
            $rows[0].Status | Should Be 'Failed'
            $rows[0].Reason | Should Match 'Pool rollback Failed'
            $rows[0].OldVersion | Should Be 'incidental-image'
            $rows[0].NewVersion | Should Be 'unexpected'
        }
        It 'refuses a rollback that would undo an earlier successful AKS Version upgrade' {
            $script:invalidAfter = 'image:system1'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Skipped.*does not match both versions'
            $rows=@($r.Activities | Where-Object { $_.Component -eq 'nodeos' -and $_.PoolName -eq 'system1' })
            $rows.Count | Should Be 1
            $rows[0].Status | Should Be 'Failed'
            $rows[0].Reason | Should Match 'Pool rollback Skipped'
            $rows[0].NewVersion | Should Be 'node-image-2'
            ($script:changes -join ',') | Should Be 'control-plane,kubernetes:system1,kubernetes:system2,kubernetes:user1,kubernetes:user2,image:system1'
            @($script:pools | Where-Object currentOrchestratorVersion -ne '1.30.2').Count | Should Be 0
        }
        It 'blocks rollback when the AKS Version has left the regional catalog' {
            $script:invalidAfter='kubernetes:system1'
            $script:unsupported=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Skipped.*regional AKS catalog'
            $script:changes.Count | Should Be 2
        }
        It 'skips rollback when the final pool ETag changes even if the operation ID is unchanged' {
            $script:invalidAfter='kubernetes:system1'
            $script:finalETag='POOL-TAG'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Skipped.*ETag changed'
            $script:checkedPool | Should Be 'system1'
            @($r.AzureOperations | Where-Object Stage -eq 'PoolRollback').Count | Should Be 0
            $script:changes.Count | Should Be 2
        }
        It 'skips node image rollback when Azure omits the final ETag' {
            $script:invalidAfter='image:user1'
            $script:offer.orchestratorVersion='1.30.2'
            $script:offer.nodeImageVersion='incidental-image'
            $script:finalETag=$null
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Skipped.*Missing current pool ETag'
            $script:checkedPool | Should Be 'user1'
            $script:changes.Contains('rollback:user1') | Should Be $false
        }
        It 'skips rollback without an original pool ETag' {
            $script:invalidAfter='kubernetes:system1'
            ($script:pools | Where-Object name -eq 'system1').eTag=' '
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Skipped.*Missing pool ETag'
            $script:checkedPool | Should BeNullOrEmpty
            $script:changes.Count | Should Be 2
        }
        It 'rejects newer activity on the affected pool between assessment and submission' {
            $script:invalidAfter='kubernetes:system1'
            $script:intervene=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Skipped.*latest pool operation'
            $script:changes.Count | Should Be 2
        }
        It 'marks rollback failed if Azure succeeds without restoring the previous image' {
            $script:invalidAfter='kubernetes:system1'
            $script:badRestore=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'rollback Failed.*restored node readiness'
            ($r.AzureOperations | Where-Object Stage -eq 'PoolRollback').Status | Should Be 'Succeeded'
            @($script:changes | Where-Object { $_ -like 'rollback:*' }).Count | Should Be 1
            $script:changes.Contains('kubernetes:system2') | Should Be $false
        }
        It 'rejects expired rollback history' {
            $script:invalidAfter = 'kubernetes:system1'
            $script:offer.timestamp=$script:clock.AddDays(-8).ToString('o')
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Skipped.*expired'
            $script:changes.Count | Should Be 2
        }
        It 'checks mesh drift only in Istio and permits compatible pool rollback' {
            Enable-FixtureUpgrade
            $script:invalidAfter = 'kubernetes:system1'
            $script:meshDrift=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Pool rollback Success'
            $r.Components.Istio.Status | Should Be 'Failed'
            $r.Components.Istio.Reason | Should Match 'revision changed'
        }
        It 'blocks rollback during the validation reserve' {
            $script:invalidAfter = 'kubernetes:system1'
            $script:close=$script:clock.AddMinutes(24)
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Skipped.*reserve'
            $script:changes.Count | Should Be 2
        }
        It 'blocks rollback if evictions become unsafe' {
            $script:invalidAfter = 'kubernetes:system1'
            $script:blockRecovery=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Recovery | Should Match 'Skipped.*PDB'
            $script:changes.Count | Should Be 2
        }
        It 'never retries a failed rollback or replaces the first technical failure' {
            $script:invalidAfter = 'kubernetes:system1'
            $script:failRollback=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error | Should Match 'Timed out waiting for node readiness'
            $r.Recovery | Should Match 'Pool rollback Failed'
            ($r.AzureOperations | Where-Object Stage -eq 'PoolRollback').Status | Should Be 'Failed'
            @($script:changes | Where-Object { $_ -like 'rollback:*' }).Count | Should Be 1
            $script:changes.Contains('kubernetes:system2') | Should Be $false
            $r.OverallStatus | Should Be 'Failed'
        }
        It 'stops the failed group and independently checks the next group and images' {
            $script:failPool='system1'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'InsufficientVCPUQuota'
            ($script:changes -join ',')|Should Be 'control-plane,kubernetes:user1,kubernetes:user2,image:system1,image:system2,image:user1,image:user2'
            $r.OverallStatus|Should Be 'Failed'
        }
        It 'retries the single URL three times after the first failure without redirects' {
            $script:failHttp=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $script:httpCalls|Should Be 4
            ($r.Activities | Where-Object Status -eq Failed).Component | Should Be 'appurlcheck'
            $script:changes.Count|Should Be 0
            Assert-MockCalled Invoke-WebRequest -Scope It -Times 4 -Exactly -ParameterFilter {$MaximumRedirection -eq 0 -and $TimeoutSec -eq 30}
        }
        It 'plans AKSVersion with one Ready System node and two Ready User nodes' {
            $script:pools=@($script:pools[0],$script:pools[1])
            $script:pools[0].count=2
            $script:secondReadyNodePool=$script:pools[0].name
            $script:pools=$script:pools | ConvertTo-Json -Depth 10 | ConvertFrom-Json
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke -PlanOnly -UpgradeScope AKSVersion
            $r.Error | Should BeNullOrEmpty
            $r.OverallStatus | Should Be 'Planned'
            ($r.Plan.PoolObservations.Mode -join ',') | Should Be 'System,User'
            ($r.Plan.PoolObservations.NodeCount -join ',') | Should Be '1,2'
            $r.Components.NodeImage.PreviousVersion[0].NodeCount | Should Be 2
            $script:changes.Count | Should Be 0
        }
        It 'distinguishes missing and invalid Azure counts from a confirmed zero' {
            foreach($case in @('absent','null','blank','negative','fraction','text','zero')) {
                $pool=$script:pools[0]
                $expected='invalid Azure node count'
                switch($case) {
                    'absent' { $pool.PSObject.Properties.Remove('count');$expected='missing its Azure node count' }
                    'null' { $pool | Add-Member NoteProperty count $null;$expected='missing its Azure node count' }
                    'blank' { $pool.count='';$expected='missing its Azure node count' }
                    'negative' { $pool.count=-1 }
                    'fraction' { $pool.count=1.5 }
                    'text' { $pool.count='unknown' }
                    'zero' { $pool.count=0;$expected='zero nodes in Azure' }
                }
                $r=Invoke-SpunPatchUpdater @script:invoke -PlanOnly
                $r.Error | Should Match $expected
                $r.Error | Should Match 'user2'
                $r.Plan.PoolObservations[-1].Name | Should Be 'user2'
                $r.Plan.PoolObservations[-1].ProvisioningState | Should Be 'Succeeded'
                $r.OverallStatus | Should Be 'Failed'
            }
            $script:changes.Count | Should Be 0
        }
        It 'identifies unknown and absent pool modes separately from node count errors' {
            $script:pools[0].mode='Unknown'
            $r=Invoke-SpunPatchUpdater @script:invoke -PlanOnly
            $r.Error | Should Match 'unsupported pool mode'
            $script:pools[0].PSObject.Properties.Remove('mode')
            $r=Invoke-SpunPatchUpdater @script:invoke -PlanOnly
            $r.Error | Should Match 'missing its pool mode'
            $script:changes.Count | Should Be 0
        }
        It 'fails pre-flight for a zero-node pool' {
            $script:pools[0].count=0
            $r=Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus|Should Be 'Failed'
            $script:changes.Count|Should Be 0
        }
        It 'waits ten minutes for node readiness before stopping without mutation' {
            $script:ready=$false
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'Ready nodes'
            $script:clock|Should Be ([datetime]::Parse('2026-12-07T10:10:00Z').ToUniversalTime())
            $script:changes.Count|Should Be 0
        }
        It 'waits ten minutes for a blocking PDB without changing settings' {
            $script:pdbBlocked=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'PDBs permitting'
            $script:changes.Count|Should Be 0
        }
        It 'starts no new mutation in the final fifteen minutes' {
            $script:close=$script:clock.AddMinutes(15)
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'reserve'
            $script:changes.Count|Should Be 0
        }
        It 'synchronizes allow-listed Patch sidecars only after all pools' {
            Enable-FixtureMesh
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should BeNullOrEmpty
            $r.Components.Istio.Status|Should Be 'Success'
            $script:httpCalls | Should Be 2
            $script:changes[$script:changes.Count-1]|Should Be 'restart:asm-1-24'
            $row = $r.Activities | Where-Object Component -eq 'istio'
            $row.OldVersion | Should Be 'asm-1-24 / 1.24.0'
            $row.NewVersion | Should Be 'asm-1-24 / 1.24.1'
            $row.AzureOperationId | Should BeNullOrEmpty
            ($r.Evidence | Where-Object Stage -eq 'BeforeIstioSidecar').Resource | Should Be 'app/api'
            @($script:changes|Where-Object {$_ -like 'label:*' -or $_ -like 'mesh:*'}).Count|Should Be 0
        }
        It 'reports no available Istio upgrade and preserves the empty Azure offer' {
            Enable-FixtureMesh
            $script:sidecar='mcr.example/proxyv2:1.24.1'
            $script:meshOffers=@()
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke -UpgradeScope Istio
            $r.OverallStatus | Should Be 'Success'
            $saved=$r | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            $offer=$saved.Evidence | Where-Object Stage -eq IstioUpgradeOffer
            ($offer.Data | ConvertTo-Json -Compress) | Should Be '{"upgrades":[]}'
            $rows=@((ConvertTo-SpunStatusRecord $r).Activities | Where-Object Component -eq 'istio')
            $rows.Count | Should Be 1
            $rows[0].Status | Should Be 'Skipped'
            $rows[0].Reason | Should Be 'Running AKS 1.30.1. Current Istio revision asm-1-24. No newer supported Istio revision is available.'
            $script:offerReads | Should Be 1
        }
        It 'records an unchanged mesh as one skip with the actual patch build' {
            Enable-FixtureMesh
            $script:sidecar='mcr.example/proxyv2:1.24.1'
            $r=Invoke-SpunMaintenance @script:invoke
            $rows=@($r.Activities | Where-Object Component -eq 'istio')
            $rows.Count | Should Be 1
            $rows[0].Status | Should Be 'Skipped'
            $rows[0].OldVersion | Should Be 'asm-1-24 / 1.24.1'
            $rows[0].NewVersion | Should Be $rows[0].OldVersion
            $rows[0].Reason | Should Match 'availability was not checked'
            $rows[0].AzureOperationId | Should BeNullOrEmpty
        }
        It 'keeps observed build suffixes and never invents unknown versions' {
            Format-SpunIstioVersion 'asm-1-24' @('registry:5000/proxy:1.24.2-az.4@sha256:abc') | Should Be 'asm-1-24 / 1.24.2-az.4'
            Format-SpunIstioVersion 'asm-1-24' @('proxy:1.24.1','proxy:1.24.0') | Should Be 'asm-1-24 / 1.24.0, 1.24.1'
            Format-SpunIstioVersion 'asm-1-24' @('proxy@sha256:abc') | Should Be 'asm-1-24'
            Format-SpunIstioVersion '' @() | Should BeNullOrEmpty
        }
        It 'blocks a missing sidecar in the Istio step' {
            Enable-FixtureMesh;$script:missingSidecar=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'without an Istio sidecar'
            $r.Components.AKS.Status | Should Be 'Success'
            $r.Components.Istio.Status | Should Be 'Failed'
            $script:changes.Contains('mesh:start') | Should Be $false
        }
        It 'blocks zero-replica deployments in the Istio step' {
            Enable-FixtureMesh;$script:replicas=0
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'scaled to zero'
            $r.Components.AKS.Status | Should Be 'Success'
            $r.Components.Istio.Status | Should Be 'Failed'
            $script:changes.Contains('mesh:start') | Should Be $false
        }
        It 'requires operator reconciliation of an already active canary' {
            Enable-FixtureMesh;$script:cluster.serviceMeshProfile.istio.revisions=@('asm-1-24','asm-1-25')
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'canary is already active'
            $r.Components.AKS.Status | Should Be 'Success'
            $r.Components.Istio.Status | Should Be 'Failed'
            $script:changes.Contains('mesh:start') | Should Be $false
        }
        It 'Upgrade performs AKS first when the installed mesh supports the Kubernetes target' {
            Enable-FixtureUpgrade
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should BeNullOrEmpty
            $r.OverallStatus|Should Be 'Success'
            ($r.Plan.Order -join ',')|Should Be 'AKS,Istio'
            $rows = @($r.Activities | Where-Object Component -eq 'istio')
            $rows.Count | Should Be 1
            $rows[0].Status | Should Be 'Success'
            $rows[0].OldVersion | Should Be 'asm-1-24 / 1.24.1'
            $rows[0].NewVersion | Should Be 'asm-1-25 / 1.25.1'
            $rows[0].AzureOperationId | Should Be ($r.AzureOperations | Where-Object Stage -eq 'IstioStart').OperationId
            ($r.AzureOperations | Where-Object Stage -eq 'IstioComplete').OperationId | Should Not Be $rows[0].AzureOperationId
            $script:changes[0]|Should Be 'control-plane'
            $script:changes[$script:changes.Count-1]|Should Be 'mesh:complete'
            @($script:changes|Where-Object {$_ -like 'image:*'}).Count|Should Be 0
            $r.Components.NodeImage.Status|Should Be 'Skipped'
        }
        It 'rejects an unavailable explicit revision without choosing another target' {
            Enable-FixtureUpgrade
            $script:meshOffers=@()
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error | Should Match 'not offered'
            $script:changes.Contains('mesh:start') | Should Be $false
        }
        It 'refuses a canary that would leave a meshed workload outside the allow-list' {
            Enable-FixtureUpgrade;$script:extraMeshedPod=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'outside the deployment allow-list'
            $r.Components.AKS.Status | Should Be 'Success'
            $r.Components.Istio.Status | Should Be 'Failed'
            $script:changes.Contains('mesh:start') | Should Be $false
        }
        It 'rolls applications back before removing the failed target plane and still reports failure' {
            Enable-FixtureUpgrade;$script:failNewRollout=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus|Should Be 'Failed'
            $r.Recovery|Should Match 'rollback completed'
            $script:httpCalls | Should Be 2
            ($script:changes -join ',')|Should Match 'label:asm-1-24,restart:asm-1-24,mesh:rollback$'
            $script:offerReads | Should Be 1
            ($r.Evidence | Where-Object Stage -eq 'IstioBaseline').Data | Should Be '1.31.2'
            $record=ConvertTo-SpunStatusRecord $r | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            Mock Invoke-SpunCommand { [pscustomobject]@{accessToken='mock'} }
            Mock Invoke-WebRequest {
                $script:sentRows=ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($Body))
                [pscustomobject]@{StatusCode=204}
            }
            [void](Send-SpunStatus $record 'https://example.ingest.monitor.azure.com' ('dcr-'+('a'*32)) 'Custom-SPUN')
            $rows = @($script:sentRows | Where-Object Component -eq 'istio')
            $rows.Count | Should Be 1
            $rows[0].SPUNOperation | Should Be 'patchupdater'
            $rows[0].Status | Should Be 'Failed'
            $rows[0].OldVersion | Should Be 'asm-1-24 / 1.24.1'
            $rows[0].NewVersion | Should Be $rows[0].OldVersion
            $rows[0].Reason | Should Match 'asm-1-25.*Target rollout failed.*rollback completed'
            $rows[0].AzureOperationId | Should Be ($r.AzureOperations | Where-Object Stage -eq 'IstioStart').OperationId
            $rollbackId=($r.AzureOperations | Where-Object Stage -eq 'IstioRollback').OperationId
            $rollbackId | Should Not BeNullOrEmpty
            ($rollbackId -in $script:sentRows.AzureOperationId) | Should Be $false
            @($script:changes|Where-Object {$_ -eq 'mesh:complete'}).Count|Should Be 0
        }
        It 'retains the canary when application rollback fails' {
            Enable-FixtureUpgrade;$script:failNewRollout=$true;$script:failRecovery=$true
            $r=Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus|Should Be 'Failed'
            $r.Recovery|Should Match 'incomplete or unsafe'
            $rows = @($r.Activities | Where-Object Component -eq 'istio')
            $rows.Count | Should Be 1
            $rows[0].Status | Should Be 'Failed'
            $rows[0].NewVersion | Should Be 'asm-1-24 / 1.24.1, asm-1-25 / 1.25.1'
            $rows[0].Reason | Should Match 'Target rollout failed.*rollback incomplete'
            ($r.Evidence | Where-Object Stage -eq 'IstioRollback').Data | Should Match 'Recovery rollout failed'
            @($script:changes|Where-Object {$_ -eq 'mesh:rollback' -or $_ -eq 'mesh:complete'}).Count|Should Be 0
        }
        It 'recovers a terminal failed canary start after the AKS upgrades' {
            Enable-FixtureUpgrade;$script:failMeshStart=$true

            $r=Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus|Should Be 'Failed'
            $r.Recovery|Should Match 'rollback completed'
            ($script:changes -join ',')|Should Match 'kubernetes:user2,mesh:start,mesh:rollback$'
        }
        It 'Production requires successful Test evidence attached to this same build' {
            $script:invoke.EnvironmentType='Production'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'same build'
            $script:changes.Count|Should Be 0
        }
        It 'a different managed Istio patch build is rejected before Production workload migration' {
            Enable-FixtureUpgrade
            $script:invoke.EnvironmentType='Production'
            $expected=[pscustomobject]@{Revisions=@('asm-1-25');IstiodImages=@('mcr.example/pilot:1.25.0')
                GatewayImages=@('mcr.example/proxyv2:1.25.0');IstiodImageIds=@('mcr.example/pilot:1.25.0')
                GatewayImageIds=@('mcr.example/proxyv2:1.25.0');SidecarImage='mcr.example/proxyv2:1.25.0';SidecarImageId='mcr.example/proxyv2:1.25.0'}
            $script:invoke.TestValidation=[pscustomobject]@{RunId='build-1';Environment='poc';SourceCommit='commit-1';BuildId='build-1';Mode='Upgrade';EnvironmentType='Test';OverallStatus='Success'
                FinishedAtUtc='2026-11-25T10:00:00Z';Workloads=@('app/api');Components=[pscustomobject]@{
                    AKS=[pscustomobject]@{Status='Success';NewVersion='1.31.2'};Istio=[pscustomobject]@{Status='Success';NewVersion=$expected}
                    NodeImage=[pscustomobject]@{Status='Skipped';NewVersion=@()}}}
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'SPUN-ISTIO-PARITY'
            $r.OverallStatus|Should Be 'Failed'
            @($script:changes|Where-Object {$_ -like 'restart:*' -or $_ -like 'label:*'}).Count|Should Be 0
            $script:changes[$script:changes.Count-1]|Should Be 'mesh:rollback'
        }
        It 'Production rejects evidence from another build without making changes' {
            $script:invoke.EnvironmentType='Production'
            $script:invoke.TestValidation=[pscustomobject]@{SourceCommit='commit-1';BuildId='other-build';Mode='Patch';EnvironmentType='Test';OverallStatus='Success'}
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should Match 'same build'
            $script:changes.Count|Should Be 0
        }
        It 'Production accepts immediate same-run evidence and discovers local node images' {
            $script:manifest.mode='Auto'
            $script:manifest.targets | Add-Member -NotePropertyName testNodeImages -NotePropertyValue @(
                [pscustomobject]@{Name='system1';PreviousNodeImage='ubuntu-test-old';TargetNodeImage='ubuntu-test-build'}
            )
            $script:invoke.EnvironmentType='Production'
            $script:invoke.TestValidation=[pscustomobject]@{RunId='build-1';Environment='poc';SourceCommit='commit-1';BuildId='build-1';Mode='Auto';EnvironmentType='Test';OverallStatus='Success'
                FinishedAtUtc=$script:clock.ToString('o');Workloads=@();Components=[pscustomobject]@{
                    AKS=[pscustomobject]@{Status='Success';NewVersion='1.30.2'};Istio=[pscustomobject]@{Status='Skipped';NewVersion=$null}
                    NodeImage=[pscustomobject]@{Status='Success';NewVersion=@([pscustomobject]@{Pool='system1';NodeImageVersion='ubuntu-test-build'})}}}
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error|Should BeNullOrEmpty
            $r.OverallStatus|Should Be 'Success'
            $r.Plan.Pools[0].TargetNodeImage|Should Be 'node-image-2'
            $productionImage=$r.NodeImageResults | Where-Object Pool -eq 'system1'
            $productionImage.PreviousVersion | Should Be 'incidental-image'
            $productionImage.NewVersion | Should Be 'node-image-2'
        }
        It 'reports each proposed Istio deployment restart in a read-only plan' {
            Enable-FixtureMesh
            $result=Invoke-SpunMaintenance @script:invoke -PlanOnly
            $result.OverallStatus | Should Be 'Planned'
            $action=@($result.Plan.Actions | Where-Object Component -eq 'IstioDeployment')
            $action.Count | Should Be 1
            $action[0].Resource | Should Be 'app/api'
            $action[0].Action | Should Be 'Restart'
            $script:changes.Count | Should Be 0
        }
        It 'blocks a partially registered node pool and preserves observed before versions on preflight failure' {
            $script:pools[0].count=2
            $result=Invoke-SpunMaintenance @script:invoke
            $result.OverallStatus | Should Be 'Failed'
            $script:changes.Count | Should Be 0
            $result.Components.AKS.PreviousVersion | Should Be '1.30.1'
            $result.Components.NodeImage.PreviousVersion.Count | Should Be 4
        }
        It 'detects managed image drift before a deployment restart is submitted' {
            Enable-FixtureMesh
            $context=New-SpunContext $script:config $script:clock.AddHours(1)
            $target=Get-SpunIstioState $context
            $context.IstioTarget=$target
            $context.IstioTarget.GatewayImages=@('mcr.example/proxyv2:1.24.0')
            {Restart-SpunDeployment $context $script:config.istioWorkloads[0] $target} | Should Throw
            $script:changes.Count | Should Be 0
        }
        It 'does not query Istio upgrade offers after an image validation failure' {
            Enable-FixtureMesh
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $script:invalidAfter='image:system1'
            $script:blockRecovery=$true
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            $script:changes[-1] | Should Be 'image:system1'
            $script:offerReads | Should Be 0
            $script:changes.Contains('mesh:start') | Should Be $false
        }
        It 'checks Istio on healthy AKS after a pool quota failure' {
            Enable-FixtureUpgrade
            $script:failPool='system2'
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Error | Should Match 'InsufficientVCPUQuota'
            $script:offerReads | Should Be 1
            $r.Components.Istio.Status | Should Be 'Success'
            $r.OverallStatus | Should Be 'Failed'
        }

        It 'keeps same-minor Kubernetes patch changes in Patch mode' {
            $script:manifest.mode='Upgrade'
            $plan=Get-SpunMaintenancePlan $script:config $script:manifest 'build-1'
            $plan.Status | Should Be 'Blocked'
            $plan.Reason | Should Match 'requires Patch mode'
        }

        It 'plans the next compatible live Istio offer regardless of order or duplicates' {
            Enable-FixtureMesh
            $script:meshOffers=@('asm-1-26','asm-1-25','asm-1-24','asm-1-25')
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $build=Invoke-SpunPatchUpdater @script:invoke -PlanOnly
            $build.Error | Should BeNullOrEmpty
            $build.Plan.IstioTarget | Should Be 'asm-1-25'
            $saved=$build | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            $offer=$saved.Evidence | Where-Object Stage -eq IstioUpgradeOffer
            ($offer.Data.upgrades -join ',') | Should Be 'asm-1-26,asm-1-25,asm-1-24,asm-1-25'
            $preview=ConvertTo-SpunPreviewReport $saved
            ($preview.Activities | Where-Object Component -eq istio).Reason | Should Match 'AKS 1.30.1.*asm-1-24.*Upgrade available to asm-1-25'
            $build.Plan.Actions.Count | Should Be 11
            $build.Plan.Actions[-2].DependsOn | Should Be 'Running AKS version'
            $script:changes.Count | Should Be 0
        }

        It 'keeps the installed revision when Azure offers no newer revision' {
            Enable-FixtureMesh
            $script:meshOffers=@()
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should BeNullOrEmpty
            $r.Plan.IstioTarget | Should Be 'asm-1-24'
            $script:changes.Contains('mesh:start') | Should Be $false
            $script:changes.Contains('restart:asm-1-24') | Should Be $true
        }
        It 'reads the live offer after AKS and chooses the lower newly available revision' {
            Enable-FixtureMesh
            $script:meshOffers=@('asm-1-26')
            $script:postAksOffers=@('asm-1-26','asm-1-25')
            $script:invoke.BuildManifest=New-SpunBuildManifest 'build-1' 'abc'
            $r=Invoke-SpunPatchUpdater @script:invoke
            $r.Error | Should BeNullOrEmpty
            $r.Plan.IstioTarget | Should Be 'asm-1-25'
            $r.Plan.Actions[-1].Target | Should Be 'asm-1-25'
            $r.Components.Istio.Reason | Should Match 'AKS 1.31.2.*asm-1-24.*Upgrade available to asm-1-25'
            (($r.Evidence | Where-Object Stage -eq IstioUpgradeOffer).Data.upgrades -join ',') | Should Be 'asm-1-26,asm-1-25'
            $script:httpCalls | Should Be 2
        }
        It 'checks the same URL only before changes and after Istio completion, with no rollback on HTTP failure' {
            Enable-FixtureUpgrade
            Mock Invoke-WebRequest {
                $script:httpCalls++
                if ($script:changes.Count -eq 0) { return [pscustomobject]@{StatusCode=200} }
                [pscustomobject]@{StatusCode=503}
            }
            $r=Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            $r.Error | Should Match 'HTTP 503 after 4'
            $script:changes[$script:changes.Count-1] | Should Be 'mesh:complete'
            $r.Components.Istio.Status | Should Be 'Success'
            $script:httpCalls | Should Be 5
            Assert-MockCalled Invoke-WebRequest -Scope It -Times 5 -Exactly -ParameterFilter {$Uri -eq 'https://app.example/health' -and $MaximumRedirection -eq 0}
        }

        It 'keeps every successful pool result when the final URL check fails' {
            Mock Invoke-WebRequest {
                if ($script:changes.Contains('image:system1')) { return [pscustomobject]@{StatusCode=503} }
                [pscustomobject]@{StatusCode=200}
            }
            $r=Invoke-SpunMaintenance @script:invoke
            $r.OverallStatus | Should Be 'Failed'
            $failure=$r.Activities | Where-Object Status -eq 'Failed'
            $failure.ScriptName | Should Be 'Runtime.ps1'
            $failure.SPUNOperation | Should Be 'validator'
            $failure.PoolName | Should BeNullOrEmpty
            $failure.Component | Should Be 'appurlcheck'
            $failure.Reason | Should Match 'FinalValidation'
            $failure.Reason | Should Match 'HTTP 503 after 4'
            $images=$r.Activities | Where-Object Component -eq 'nodeos'
            $done=$images | Where-Object PoolName -eq 'system1'
            $done.Status | Should Be 'Success'
            $done.AzureOperationId | Should Match '/operations/'
            $done.OldVersion | Should Be 'incidental-image'
            $done.NewVersion | Should Be 'node-image-2'
            @($images | Where-Object Status -eq 'Success').Count | Should Be 4
            $script:changes.Count | Should Be 9
        }

        It 'runs only eligible node image changes and sends rows matching the stream schema' {
            $script:cluster.currentKubernetesVersion='1.30.2'
            foreach($pool in $script:pools){$pool.currentOrchestratorVersion='1.30.2'}
            $r=Invoke-SpunMaintenance @script:invoke
            $r.Components.AKS.Status | Should Be 'Skipped'
            $r.Components.NodeImage.Status | Should Be 'Success'
            $script:changes.Count | Should Be 4
            $record=ConvertTo-SpunStatusRecord $r | ConvertTo-Json -Depth 50 | ConvertFrom-Json
            Mock Invoke-SpunCommand { [pscustomobject]@{accessToken='mock'} }
            Mock Invoke-WebRequest {
                $script:sentRows=ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($Body))
                [pscustomobject]@{StatusCode=204}
            }
            $receipt=Send-SpunStatus $record 'https://example.ingest.monitor.azure.com' ('dcr-'+('a'*32)) 'Custom-SPUN'
            $receipt.Rows | Should Be 12
            $checks = @($script:sentRows | Where-Object SPUNOperation -eq 'validator')
            $checks.Count | Should Be 2
            $checks[0].Reason | Should Match 'Preflight GET'
            $checks[1].Reason | Should Match 'FinalValidation GET'
            $schema=Get-Content (Join-Path $PSScriptRoot '../config/log-analytics-schema.json') -Raw | ConvertFrom-Json
            ($script:sentRows[0].PSObject.Properties.Name | Sort-Object) -join ',' | Should Be (($schema.columns.name | Sort-Object) -join ',')
            $script:sentRows[0].Location | Should Be 'region'
        }

        It 'validates an entirely up-to-date cluster as Success without submitting any mutation' {
            $script:cluster.currentKubernetesVersion='1.30.2'
            foreach($pool in $script:pools){$pool.currentOrchestratorVersion='1.30.2';$pool.nodeImageVersion='node-image-2'}
            $result=Invoke-SpunMaintenance @script:invoke
            $result.OverallStatus | Should Be 'Success'
            $result.Components.AKS.Status | Should Be 'Skipped'
            @($result.Activities | Where-Object SPUNOperation -eq 'validator').Count | Should Be 2
            @($result.Activities | Where-Object Status -eq 'Skipped').Count | Should Be 10
            $result.Components.NodeImage.Status | Should Be 'Skipped'
            $result.Components.Istio.Status | Should Be 'Skipped'
            $script:changes.Count | Should Be 0
            @($result.Evidence | Where-Object Stage -eq 'PoolComplete').Count | Should Be 4
        }

    }
}
