# SPUN | Scheduler, Patch Updater and Notifier

## Why SPUN?

Azure Kubernetes Service (AKS) supports [automatic cluster upgrades](https://learn.microsoft.com/en-us/azure/aks/auto-upgrade-cluster) and [planned maintenance windows](https://learn.microsoft.com/en-us/azure/aks/planned-maintenance). Scheduling Test before Production still leaves four gaps.

- **Release timing.** Kubernetes, node OS images and managed Istio do not share a single monthly release date like Windows Patch Tuesday. The [NodeImage channel](https://learn.microsoft.com/en-us/azure/aks/auto-upgrade-node-os-image) has a weekly cadence. What a cluster can install depends on what Azure offers when the window opens.
- **Version consistency.** A newer version can become available between the two windows. Independent schedules cannot guarantee that Production gets the AKS version and Istio revision validated in Test. Operations also needs to be able to withhold Production approval if application testing uncovers a problem.
- **Application readiness.** AKS [patches the managed Istio control plane and ingress](https://learn.microsoft.com/en-us/azure/aks/istio-upgrade#patch-version-upgrade) automatically. Existing application pods need a restart to pick up updated sidecars. A successful cluster upgrade alone does not confirm that the application URL responds.
- **Overnight failure alerts.** Azure Activity Log alone cannot tell the on-call team which application checks failed or why. Teams can configure alerts on SPUN’s component results in Log Analytics and separate Azure DevOps alerts if the pipeline fails before reporting.

## What SPUN does

SPUN is a PowerShell and Azure DevOps proof of concept for managing these activities in one maintenance run. The POC cluster used the managed Istio add-on, so the workflow includes Istio. It is optional.

**Manual Test** supports preview or execution. Choose **AKS Version only**, **Node OS Image Version only**, **Istio Version only** or **Full**. Scheduled runs use **Full**. SPUN skips Istio when the add-on is disabled.

[![SPUN architecture. Manual runs end after Test. After each scheduled approval, SPUN Scheduler calculates the environment’s YAML window and Azure DevOps waits for it to open. Production uses the same build and successful Test evidence. Each environment patches each pool with its latest eligible Node OS Image and reports to Log Analytics.](docs/architecture.svg)](docs/architecture.svg)

## How it works

1. **Build** runs the offline Pester suite and packages the scripts and configuration.
2. **SPUN Scheduler** calculates each scheduled maintenance window from the environment YAML after approval. Azure DevOps triggers the pipeline, manages approvals and waits for each window to open. SPUN protects time for rollback and reserves the final 15 minutes for validation and reporting.
3. **Patch Updater** checks the running AKS version, processes the control plane, System and User pools, node OS images and managed Istio in order, and records the outcome of each activity.
4. **Notifier** sends component results to Log Analytics through a Data Collection Rule (DCR). Query `SPUNOperation_CL` by `ADORunNumber` and environment.

**Scheduled runs** require successful Test evidence from the same pipeline run and separate Production approval. Production uses the validated AKS version and Istio revision. Node OS images are the exception. Each pool uses its own latest eligible image. SPUN records the Test image for audit only.

## Scheduled maintenance windows

The pipeline YAML contains a commented cron example. Enable one schedule on `main` only after both environments are ready. Remove competing UI triggers at cutover. Use `always: true` so maintenance runs without code changes. Example UTC triggers at 08:00 on the first day of the cycle month are `0 8 1 * *` (monthly), `0 8 1 1,3,5,7,9,11 *` (every two months) and `0 8 1 1,4,7,10 *` (quarterly). Queue early enough for Build and Test approval.

Set these five variables independently in each environment file. Example only.

```yaml
variables:
  maintenanceWeek: 'Second'
  maintenanceDay: 'Saturday'
  maintenanceStartTime: '21:30'
  maintenanceEndTime: '23:30'
  maintenanceTimeZone: 'GMT Standard Time'
```

Configure the five values separately for Test and Production in the environment YAML. Each deployment stage passes them to `calendar.yml` as `windowSettings`. Change the environment values to suit your schedule.

- Choose `First`, `Second`, `Third`, `Fourth` or `Last` and a full weekday name. Last means the fourth or fifth occurrence. Fixed calendar dates are unsupported.
- Test uses the month the run was queued in its local time zone. Production uses the Test opening month. If its opening date is on or before Test, SPUN recalculates the occurrence in the next month, even across a year boundary. Both stages use the same build and successful Test evidence.
- For example, Test on the last Saturday of January 2027 opens on 30 January. Production on the first Saturday opens on 6 February. Approval can happen earlier. Application teams can withhold Production approval while testing.
- London uses `GMT Standard Time` for both GMT and BST. Enter local 24-hour times. Earlier end times close the next day. Equal times and missing or repeated clock-change boundaries fail. Deadlines use UTC, so elapsed time across a clock change can vary.
- ADO requests Test approval after Build and Production approval after successful Test. After approval, Calendar reads the run date or Test output and calculates the window. Two server jobs split any long delay into parts of at most 28 days. No deployment agent waits. Stage locks can remain held. Allow enough time for approvals and retain the run and artifacts through Production.
- A late start gets only the remaining time. An expired window fails without rolling forward. The deployment checks the window again before AKS access and keeps the existing reserves.

Keep approvals and exclusive locks in ADO. Grant the Test job token read access to its build. Any existing Business Hours check still gates the entire stage before Calendar. Review shared environments before replacing that check. Manual Test keeps its existing duration and Business Hours controls. A manual Test with zero minutes still needs Business Hours.

Set the Test fields in [poc.yaml](config/poc.yaml). Provide the private Production file separately as described in [setup](docs/setup.md). Scheduling stays disabled in the sample.

## Rollback

<table>
  <thead><tr><th>Component</th><th>When SPUN attempts automatic rollback</th></tr></thead>
  <tbody><tr><td>AKS Control Plane</td><td>Never. AKS does not support control plane downgrades.</td></tr></tbody>
  <tbody><tr><td>AKS version on a System or User node pool</td><td>After Azure reports success, if node readiness or version validation times out. Only the affected pool is eligible.</td></tr></tbody>
  <tbody><tr><td>Node OS Image on a System or User node pool</td><td>On the same validation timeout, only if restoring the previous image preserves the pool's AKS version.</td></tr></tbody>
  <tbody><tr><td>Managed Istio minor revision</td><td>If the canary fails before SPUN requests completion. SPUN restores affected workloads to the original revision before removing the canary.</td></tr></tbody>
  <tbody><tr><td>Managed Istio patch or sidecar restart</td><td>No automatic rollback.</td></tr></tbody>
</table>

SPUN checks that [Azure's rollback target](https://learn.microsoft.com/en-us/azure/aks/roll-back-node-pool-version) matches both versions recorded immediately before the pool upgrade and is compatible with the running control plane. An application URL failure alone never triggers rollback.

Before submitting a pool rollback, SPUN confirms the upgrade is still the latest operation and rereads the pool's ETag. If the ETag is missing or has changed, SPUN skips rollback and records why. This local check cannot prevent another change after the final read.

**Maintenance window.** The [sample configuration](config/poc.yaml) sets a 120-minute manual Test window and a 30-minute rollback reserve. New upgrades stop at minute 75. Eligible recovery can start as soon as validation fails. From minute 105, only validation and reporting continue. The [window settings](docs/setup.md#rollback-reserve) are configurable per environment.

**What the lab verified.** A real User node pool upgrade followed by a simulated readiness failure triggered an automatic rollback. SPUN restored the previous AKS version, left the control plane and System pool unchanged, and recorded the original upgrade as **Failed** and the rollback as **Success**. Node OS Image and Istio rollback still need live validation.

## What needs to exist

- An AKS cluster with running node pools.
- An Azure DevOps project, deployment environment, authorised Azure service connection and an agent that can reach the cluster.
- A Log Analytics workspace with the [`SPUNOperation_CL` custom table schema](config/log-analytics-schema.json) and a Data Collection Rule (DCR) that routes the input stream to that table. The service connection identity needs ingestion permission on the DCR.
- **For URL validation**, an application URL that returns HTTP 200 without authentication or redirects. SPUN checks it before and after maintenance.
- **For managed Istio**, the enabled add-on, workloads with injected sidecars and an [allow-list of namespaces and deployments](config/workloads.json) approved for restart.

## Try it in a lab

Configure [poc.yaml](config/poc.yaml) in a private copy. Start with **Plan only - Preview changes**. Execution can replace nodes and restart approved workloads.

- [Pipeline setup and permissions](docs/setup.md)
- [Azure DevOps pipeline](azure-pipelines.yml)
- [PowerShell modules](scripts)
- [Offline tests](tests)

To run the tests from the repository root in Windows PowerShell 5.1 with Pester 3.4.0 installed, use

```powershell
Import-Module Pester -RequiredVersion 3.4.0
Invoke-Pester -Script .\tests
```

## Scope and limitations

The lab used a public Test cluster with Microsoft-hosted agents. Production promotion, private agent connectivity, scheduled approval gates and a complete Istio canary rollout require separate validation. The pool assessment expects Azure to return a numeric top-level node count. A missing count blocks the assessment even if Kubernetes reports Ready nodes.

## Licence

SPUN is released under the [MIT Licence](LICENSE).

Copyright © 2026 BeyondBlueprints.
