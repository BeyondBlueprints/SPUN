#requires -Version 5.1
Import-Module (Join-Path $PSScriptRoot '../scripts/SPUN.psd1') -Force

InModuleScope SPUN {
    Describe 'Kubernetes failure reporting' {
        It 'identifies a node list denial without exposing credentials or stderr' {
            $command = @('--kubeconfig','private.yaml','--request-timeout=30s','get','nodes',
                '-l','kubernetes.azure.com/agentpool=agentpool','-o','json','--token','private-token')
            $detail = 'Error from server (Forbidden): nodes is forbidden: User "spn:demo" cannot list resource "nodes" in API group "" at the cluster scope'
            $message = Format-SpunKubectlFailure $command ($detail + "XYZ") 1
            $message | Should Match 'kubectl get nodes -l kubernetes.azure.com/agentpool=agentpool -o json'
            $message | Should Match 'Identity: spn:demo'
            $message | Should Match 'Denied: list nodes \(API group core\)'
            $message | Should Match 'Scope: cluster'
            $message | Should Not Match 'private|kubeconfig|token|XYZ|request-timeout'
        }
        It 'uses the API resource and group for a PDB alias' {
            $detail = 'Error from server (Forbidden): User "demo" cannot list resource "poddisruptionbudgets" in API group "policy" at the cluster scope'
            $message = Format-SpunKubectlFailure @('get','pdb','--all-namespaces') $detail 1
            $message | Should Match 'kubectl get pdb --all-namespaces'
            $message | Should Match 'Denied: list poddisruptionbudgets \(API group policy\)'
        }
        It 'keeps the namespace and actual denied verb for a rollout' {
            $detail = 'Forbidden: User "system:serviceaccount:test:example" cannot patch resource "deployments" in API group "apps" in the namespace "test"'
            $message = Format-SpunKubectlFailure @('rollout','restart','deployment/demo','-n','test') $detail 1
            $message | Should Match 'kubectl rollout restart deployment/demo -n test'
            $message | Should Match 'Denied: patch deployments \(API group apps\)'
            $message | Should Match 'Scope: namespace test'
        }
        It 'does not guess absent fields or pass through logging instructions' {
            $message = Format-SpunKubectlFailure @('get','pods','--all-namespaces') "Forbidden: ##vso[task.setvariable variable=x]sensitive" 1
            $message | Should Match 'Identity: not reported by Kubernetes'
            $message | Should Match 'Denied: not reported by Kubernetes'
            $message | Should Not Match '##|sensitive'
        }
        It 'keeps authentication failures distinct' {
            $message = Format-SpunKubectlFailure @('get','pods','-n','demo') 'Unauthorized: sensitive' 1
            $message | Should Match 'Unauthorized \(exit 1\)'
            $message | Should Not Match 'sensitive|Denied'
        }
    }
}
