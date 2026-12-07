# Homelab monitoring resource budget

This is the resource and storage budget of the homelab monitoring installation
(`infra/homelab-monitoring`, #146). It is the basis for the platform request for
the `monitoring` namespace ResourceQuota and LimitRange.

**These are initial sizing values, not accepted capacity.** Requests and limits
come from the #145 contract (`monitoring/values/homelab.yaml`). The Prometheus
storage values (`5Gi` PVC, `4GiB` `retentionSize`) are an initial target set by
#146. #147 must measure the real CPU, memory, WAL/head/compaction and disk
footprint on the homelab cluster, and these numbers may change as a result.

The platform's actual ResourceQuota and LimitRange values are owned by the
platform and are not recorded here. This document states only what the
installation needs.

## Derivation

All numbers come from rendering the pinned chart with the exact values layers
the Terraform root passes to Helm:

```bash
monitoring/scripts/install-tools.sh                  # pinned Helm CLI 3.22.1, yq
chart="$(monitoring/scripts/fetch-chart.sh stack)"   # sha256-verified kube-prometheus-stack 93.9.0
# Runtime overlay = local.homelab_runtime_values in infra/homelab-monitoring/locals.tf
# (Prometheus storage + Grafana probe/preinstall tuning; only the storage keys
#  affect this budget — probes and grafana.ini carry no requests/limits)
monitoring/.tools/bin/helm template kube-prometheus-stack "$chart" --namespace monitoring \
  -f monitoring/values/base.yaml \
  -f monitoring/values/homelab.yaml \
  -f monitoring/values/generated/content.yaml \
  -f storage-overlay.yaml
```

Things the render does not contain:

- The Prometheus StatefulSet. The operator creates it from the `Prometheus`
  custom resource.
  - The `prometheus` container takes its requests and limits from the
    `Prometheus` resource's `spec.resources`.
  - The `config-reloader` sidecar and the `init-config-reloader` init container
    take theirs from the operator flags `--config-reloader-{cpu,memory}-{request,limit}`.
  - Both appear in the render.
- The live install uses the Helm library embedded in the Terraform Helm
  provider 3.3.0, which is Helm 3.20.2. This derivation uses the #145 validation
  CLI, Helm 3.22.1.
  - Both render the same pinned chart and values.
  - The equivalence is not assumed. It is confirmed live in #147.

With the storage overlay layered, the render also passes the #145 render
contract (`check-render.sh --env homelab`, 39 objects).

## Per-pod requests and limits

Kubernetes charges a pod `max(sum(app containers), max(init containers))` per
resource, both in scheduling and in ResourceQuota.

| Pod (replicas) | Container | Kind | CPU req / limit | Memory req / limit |
|---|---|---|---|---|
| `prometheus-kube-prometheus-stack-prometheus-0` (1, StatefulSet) | `prometheus` | app | 100m / 500m | 512Mi / 1Gi |
| | `config-reloader` | app | 10m / 50m | 25Mi / 50Mi |
| | `init-config-reloader` | init | 10m / 50m | 25Mi / 50Mi |
| `kube-prometheus-stack-grafana` (1, Deployment) | `grafana` | app | 50m / 250m | 128Mi / 256Mi |
| | `grafana-sc-datasources` | app | 10m / 100m | 64Mi / 128Mi |
| | `download-dashboards` | init | 10m / 50m | 32Mi / 64Mi |
| `kube-prometheus-stack-operator` (1, Deployment) | `kube-prometheus-stack` | app | 50m / 200m | 64Mi / 128Mi |
| `kube-prometheus-stack-kube-state-metrics` (1, Deployment) | `kube-state-metrics` | app | 20m / 100m | 64Mi / 128Mi |
| `kube-prometheus-stack-prometheus-node-exporter` (N, DaemonSet) | `node-exporter` | app | 20m / 100m per node | 32Mi / 64Mi per node |

Effective per-pod charge:

| Pod | Sum of app containers (req; lim) | Largest init container (req; lim) | Effective charge (req; lim) |
|---|---|---|---|
| prometheus-0 | 110m, 537Mi; 550m, 1074Mi | 10m, 25Mi; 50m, 50Mi | 110m, 537Mi; 550m, 1074Mi |
| grafana | 60m, 192Mi; 350m, 384Mi | 10m, 32Mi; 50m, 64Mi | 60m, 192Mi; 350m, 384Mi |
| operator | 50m, 64Mi; 200m, 128Mi | none | 50m, 64Mi; 200m, 128Mi |
| kube-state-metrics | 20m, 64Mi; 100m, 128Mi | none | 20m, 64Mi; 100m, 128Mi |
| node-exporter (each) | 20m, 32Mi; 100m, 64Mi | none | 20m, 32Mi; 100m, 64Mi |

**Init containers.** Every init container is smaller than the sum of its pod's
app containers. So the init containers raise neither the scheduling footprint
nor the quota charge of any pod. They still count for LimitRange, which checks
each container individually, init containers included (see below).

## Steady-state totals

N is the number of nodes the node-exporter DaemonSet runs on. Its tolerations
accept every `NoSchedule` taint, so in practice N is every node in the cluster.

| | CPU | Memory |
|---|---|---|
| Requests | `240m + 20m × N` | `857Mi + 32Mi × N` |
| Limits | `1200m + 100m × N` | `1714Mi + 64Mi × N` |

| N | CPU req / limit | Memory req / limit |
|---|---|---|
| 1 | 260m / 1300m | 889Mi / 1778Mi |
| 2 | 280m / 1400m | 921Mi / 1842Mi |
| 3 | 300m / 1500m | 953Mi / 1906Mi |

N = 1 matches the single-node total in `docs/monitoring-architecture.md`.
Record the real N in the pre-apply gate P12 (`docs/monitoring-homelab.md`).

## Rollout surge

During a `helm upgrade`, extra pods exist temporarily, and quota must leave room
for them.

- The three Deployments (grafana, operator, kube-state-metrics) use the default
  `RollingUpdate` strategy. The default `maxSurge` is 25%, which rounds up to one
  extra pod at one replica. In the worst case all three surge at the same time:
  **+130m / +320Mi requests, +650m / +640Mi limits**.
- The Prometheus StatefulSet replaces its pod in place and has no surge pod.
- The node-exporter DaemonSet uses `maxUnavailable: 1` without `maxSurge`, so it
  has no surge pod.

| N | Peak CPU req / limit (steady + surge) | Peak memory req / limit |
|---|---|---|
| general | `370m + 20m × N` / `1850m + 100m × N` | `1177Mi + 32Mi × N` / `2354Mi + 64Mi × N` |
| 1 | 390m / 1950m | 1209Mi / 2418Mi |
| 3 | 430m / 2150m | 1273Mi / 2546Mi |

## Storage

| Item | Value |
|---|---|
| PVCs | 1, from the Prometheus `volumeClaimTemplate` |
| StorageClass | `local-path` |
| Access mode | `ReadWriteOnce` |
| Requested size | `5Gi` (initial target) |
| Prometheus `retentionSize` | `4GiB` (initial target, 80% of the PVC) |
| Prometheus `retention` | `7d` (#145 `homelab.yaml`) |
| PVC retention policy | `whenDeleted: Retain`, `whenScaled: Retain` |

- **Effective retention.** Time and size retention both apply, and whichever
  limit is reached first removes the oldest blocks.
- **What size retention does not cover.** WAL and head chunks count toward the
  size but are never deleted by it. The 1GiB gap to the PVC size is meant for
  WAL, head and compaction. It is a conservative starting point, not a proven
  margin.
- **local-path is not a hard limit.** local-path does not enforce the PVC size
  as a filesystem limit; the volume is a hostPath directory on one node.
  - The node that holds the volume needs at least 5Gi of free disk.
  - The PV is pinned to that node, so the Prometheus pod is too.
- **#147 must measure** the real on-disk footprint and adjust the PVC size
  and/or `retentionSize` if needed.

## Basis for the quota request

To cover this installation, the platform-owned `monitoring` ResourceQuota needs
at least:

- `requests.cpu` ≥ `370m + 20m × N`
- `requests.memory` ≥ `1177Mi + 32Mi × N`
- `limits.cpu` ≥ `1850m + 100m × N`
- `limits.memory` ≥ `2354Mi + 64Mi × N`

These are steady state plus worst-case rollout surge. On top of that it needs:

- `requests.storage` ≥ `5Gi`, and the same for any
  `local-path.storageclass.storage.k8s.io/requests.storage` key.
- `persistentvolumeclaims` ≥ `1`.
- If object-count quotas are used:
  - `pods` ≥ `4 + N`, plus up to 3 during a rollout surge.
  - Services: 5 rendered, plus `prometheus-operated`, which the operator creates.
  - ConfigMaps: 3 rendered, plus the operator's rule-file ConfigMap(s).
  - Secrets: 1 rendered ServiceAccount token, plus the operator's
    config/TLS/web-config Secrets, plus up to 5 Helm release Secrets
    (`max_history = 5`), plus the external `grafana-admin` Secret.
  - #147 records the live object counts.
  - The rendered and operator-created object counts above are planning
    estimates for sizing the quota; the authoritative live counts are the ones
    #147 records.

What a LimitRange in `monitoring` must allow, init containers included:

- Per-container maximum of at least 500m CPU and 1Gi memory (the `prometheus`
  limit).
- Per-container minimum of no more than 10m CPU and 25Mi memory (the
  config-reloader and init containers request this little).
- `maxLimitRequestRatio`, if set, of at least 10 for CPU
  (`grafana-sc-datasources`: 100m / 10m) and at least 2 for memory.
- Defaults are irrelevant: every container sets explicit requests and limits,
  which the #145 validation enforces.

What is not counted against the `monitoring` quota:

- The CoreDNS metrics Service in `kube-system`, created by the chart.
- The kubelet Service and Endpoints in `kube-system`, created by the operator.
- The cluster-scoped ClusterRoles and ClusterRoleBindings (4 of each).

They still need the deployer permissions listed in `docs/monitoring-homelab.md`.
