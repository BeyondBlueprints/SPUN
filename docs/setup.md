# Run SPUN in Azure DevOps

1. Create a private copy and add an Azure Resource Manager service connection and a Test environment in Azure DevOps. Authorise the pipeline for those resources.
2. Configure [poc.yaml](../config/poc.yaml) with the subscription, resource group, AKS cluster, service connection, ADO environment, application URL, change reference and ingestion settings. The sample uses a Microsoft-hosted agent and a 120-minute window for manual Test runs. For private AKS, configure a reachable self-hosted pool with Azure CLI, kubectl and kubelogin, set `useHostedTestAgent` to `false` and set `testWindowMinutes` to `0` to use ADO Business Hours for manual Test.
3. Configure the 20-column [Log Analytics schema](../config/log-analytics-schema.json) on the DCR input stream and destination table. Supply the ingestion endpoint, immutable DCR ID and stream name in the environment YAML.
4. For managed Istio, populate the [workload allow-list](../config/workloads.json) with approved application deployments. For example, `[{"namespace":"demo","deployment":"web"}]`. Use a dedicated test namespace and verify the sidecars first.
5. Create a pipeline using [azure-pipelines.yml](../azure-pipelines.yml). Start manually with **Plan only - Preview changes**. The preview queries Azure and Kubernetes and sends records to Log Analytics. Check the pipeline results and `maintenance-plan.json` before considering execution.
6. The public sample includes only the manual Test configuration. Keep scheduling disabled. Scheduled runs on main apply changes and require `config/prod.yaml` in your private copy. Set all five [calendar variables](../README.md#scheduled-maintenance-windows) in both files. Use separate environments, approvals and self-hosted pools. The manual path does not use scheduled waits. The scheduled Production stage performs real maintenance. Verify the target, service connection, approvals and window in your own environment before enabling it.

## Rollback reserve

Set `rollbackReserveMinutes` to a non-negative whole number in the environment YAML. Zero or an omitted value leaves only the final 15 minutes for validation and reporting. If Business Hours closes earlier than the manual Test window, the earlier deadline applies.

SPUN stops starting upgrades and routine workload changes when the reserve plus 15 minutes remain. Recovery steps can still start until the final 15 minutes. If both reserves consume the available window, execution stops before any changes. At closing time SPUN stops polling and retrying. An Azure operation already submitted can continue.

For pool recovery, SPUN compares the saved ETag with a fresh `az aks nodepool show` result before calling `az aks nodepool rollback --no-wait`. Avoid concurrent changes to the pool during recovery.

## Permissions required for SPUN

Build needs no Azure service connection or cluster access. Use separate Test and Production service principals with the following permissions.

| Scope | Required access |
|---|---|
| AKS maintenance | Read regional Kubernetes versions, cluster and node pool state, and cluster-specific Istio upgrade offers. Allow control plane, node pool and node image upgrades. For pool recovery, allow upgrade profile reads and pool writes (`Microsoft.ContainerService/managedClusters/agentPools/upgradeProfiles/read` and `Microsoft.ContainerService/managedClusters/agentPools/write`). For managed Istio, allow canary start, completion and rollback. |
| Kubernetes API | Grant [Azure Kubernetes Service Cluster User Role](https://learn.microsoft.com/en-us/azure/aks/control-kubeconfig-access) or equivalent on the target cluster to retrieve user credentials. Use Kubernetes RBAC or Azure RBAC for Kubernetes to list nodes, pods and PodDisruptionBudgets cluster-wide. |
| Managed Istio | Read namespaces, deployments, replica sets, mesh ConfigMaps and relevant webhook configurations. Limit patch permissions to approved namespaces for label changes and approved deployments for restarts. |
| Azure operation tracking | Read operation status on the AKS cluster and its node pools. SPUN does not query Azure Activity Log. |
| Log Analytics ingestion | Set up SPUNOperation_CL and the DCR once per environment. Grant each participating service connection identity [Monitoring Metrics Publisher](https://learn.microsoft.com/en-us/azure/azure-monitor/logs/logs-ingestion-api-overview) on the destination data collection rule (DCR). Direct workspace write and query permissions are unnecessary. |

The ADO deployment job uses its own `System.AccessToken` to [read environment checks](https://learn.microsoft.com/en-us/rest/api/azure/devops/approvalsandchecks/check-configurations/list?view=azure-devops-rest-7.1). Check this access in both environments. The Azure service connections still handle AKS and logging.
