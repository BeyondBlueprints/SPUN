#requires -Version 5.1
Import-Module (Join-Path $PSScriptRoot '../scripts/SPUN.psd1') -Force

InModuleScope SPUN {
    Describe 'Cluster-specific Istio upgrades' {
        It 'selects asm-1-31 when the cluster offers it for asm-1-30 on AKS 1.34.0' {
            Mock Get-SpunCluster { [pscustomobject]@{
                location='test';kubernetesVersion='1.34.0'
                serviceMeshProfile=@{istio=@{revisions=@('asm-1-30')}}
            } }
            Mock Invoke-SpunAz {
                if ($Arguments[2] -eq 'get-upgrades') {return [pscustomobject]@{upgrades=@('asm-1-31')}}
                throw 'Unexpected command'
            }
            $context=@{IstioTarget=$null;ResourceGroup='test';ClusterName='test'}
            $plan=@{Mode='Auto';InstalledIstio='asm-1-30';IstioTarget='asm-1-30';Actions=@(@{Component='Istio'})}
            Set-SpunMeshTarget $context $plan @{Evidence=[Collections.ArrayList]::new()} -Discover -Preview
            $plan.IstioTarget | Should Be 'asm-1-31'
        }
        It 'reads an ARM-wrapped offer and orders revisions numerically' {
            Mock Invoke-SpunAz { [pscustomobject]@{properties=[pscustomobject]@{upgrades=@('asm-1-10','asm-1-9','asm-1-8','asm-1-9',' ')}} }
            $offers=@(Get-SpunOfferedMeshTargets @{ResourceGroup='test';ClusterName='test'})
            $newer=@(Get-SpunNewerMeshRevisions 'asm-1-8' $offers | Sort-Object Version)
            ($newer.Revision -join ',') | Should Be 'asm-1-9,asm-1-10'
        }
        It 'distinguishes a missing upgrades field from an empty upgrade list' {
            Mock Invoke-SpunAz { [pscustomobject]@{revision='asm-1-30'} }
            { Get-SpunOfferedMeshTargets @{ResourceGroup='test';ClusterName='test'} } | Should Throw 'no upgrades field'
        }
    }
}
