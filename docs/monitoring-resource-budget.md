# Homelab monitoring resource budget

This is the resource and storage budget of the homelab monitoring installation
(`infra/homelab-monitoring`, #146). It is the basis for the platform request for
the `monitoring` namespace ResourceQuota and LimitRange.

**These are initial sizing values, not accepted capacity.** Requests and limits
come from the #145 contract (`monitoring/values/homelab.yaml`). The exception is
the `grafana` container, which #153 resized from measured homelab evidence (see
[Homelab Grafana sizing (#153)](#homelab-grafana-sizing-153)). The Prometheus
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
| `kube-prometheus-stack-grafana` (1, Deployment, `Recreate`) | `grafana` | app | 100m / 500m | 256Mi / 512Mi |
| | `grafana-sc-datasources` | app | 10m / 100m | 64Mi / 128Mi |
| | `download-dashboards` | init | 10m / 50m | 32Mi / 64Mi |
| `kube-prometheus-stack-operator` (1, Deployment) | `kube-prometheus-stack` | app | 50m / 200m | 64Mi / 128Mi |
| `kube-prometheus-stack-kube-state-metrics` (1, Deployment) | `kube-state-metrics` | app | 20m / 100m | 64Mi / 128Mi |
| `kube-prometheus-stack-prometheus-node-exporter` (N, DaemonSet) | `node-exporter` | app | 20m / 100m per node | 32Mi / 64Mi per node |

Effective per-pod charge:

| Pod | Sum of app containers (req; lim) | Largest init container (req; lim) | Effective charge (req; lim) |
|---|---|---|---|
| prometheus-0 | 110m, 537Mi; 550m, 1074Mi | 10m, 25Mi; 50m, 50Mi | 110m, 537Mi; 550m, 1074Mi |
| grafana | 110m, 320Mi; 600m, 640Mi | 10m, 32Mi; 50m, 64Mi | 110m, 320Mi; 600m, 640Mi |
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
| Requests | `290m + 20m × N` | `985Mi + 32Mi × N` |
| Limits | `1450m + 100m × N` | `1970Mi + 64Mi × N` |

| N | CPU req / limit | Memory req / limit |
|---|---|---|
| 1 | 310m / 1550m | 1017Mi / 2034Mi |
| 2 | 330m / 1650m | 1049Mi / 2098Mi |
| 3 | 350m / 1750m | 1081Mi / 2162Mi |

N = 1 matches the single-node total in `docs/monitoring-architecture.md`.
Record the real N in the pre-apply gate P12 (`docs/monitoring-homelab.md`).

## Rollout surge

During a `helm upgrade`, extra pods exist temporarily, and quota must leave room
for them.

- The operator and kube-state-metrics Deployments use the default
  `RollingUpdate` strategy. The default `maxSurge` is 25%, which rounds up to one
  extra pod at one replica. In the worst case both surge at the same time:
  **+70m / +128Mi requests, +300m / +256Mi limits**.
- The Grafana Deployment uses `Recreate` on the homelab (#153). The old pod is
  removed before the new one is created, so it has no surge pod. Grafana is
  unavailable during that replacement.
- The Prometheus StatefulSet replaces its pod in place and has no surge pod.
- The node-exporter DaemonSet uses `maxUnavailable: 1` without `maxSurge`, so it
  has no surge pod.

| N | Peak CPU req / limit (steady + surge) | Peak memory req / limit |
|---|---|---|
| general | `360m + 20m × N` / `1750m + 100m × N` | `1113Mi + 32Mi × N` / `2226Mi + 64Mi × N` |
| 1 | 380m / 1850m | 1145Mi / 2290Mi |
| 3 | 420m / 2050m | 1209Mi / 2418Mi |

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

- `requests.cpu` ≥ `360m + 20m × N`
- `requests.memory` ≥ `1113Mi + 32Mi × N`
- `limits.cpu` ≥ `1750m + 100m × N`
- `limits.memory` ≥ `2226Mi + 64Mi × N`

These are steady state plus worst-case rollout surge. On top of that it needs:

- `requests.storage` ≥ `5Gi`, and the same for any
  `local-path.storageclass.storage.k8s.io/requests.storage` key.
- `persistentvolumeclaims` ≥ `1`.
- If object-count quotas are used:
  - `pods` ≥ `4 + N`, plus up to 2 during a rollout surge.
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

- Per-container maximum of at least 500m CPU (the `prometheus` and `grafana`
  limits) and 1Gi memory (the `prometheus` limit).
- Per-container minimum of no more than 10m CPU and 25Mi memory (the
  config-reloader and init containers request this little).
- `maxLimitRequestRatio`, if set, of at least 10 for CPU
  (`grafana-sc-datasources`: 100m / 10m) and at least 2 for memory
  (`grafana`: 512Mi / 256Mi, among others).
- Defaults are irrelevant: every container sets explicit requests and limits,
  which the #145 validation enforces.

What is not counted against the `monitoring` quota:

- The CoreDNS metrics Service in `kube-system`, created by the chart.
- The kubelet Service and Endpoints in `kube-system`, created by the operator.
- The cluster-scoped ClusterRoles and ClusterRoleBindings (4 of each).

They still need the deployer permissions listed in `docs/monitoring-homelab.md`.

## Homelab Grafana sizing (#153)

The #145 baseline for the `grafana` container (50m / 250m CPU, 128Mi / 256Mi
memory, default `RollingUpdate`) was unstable on the homelab. Measured on
2026-12-08 through Prometheus (cAdvisor, kube-state-metrics and Grafana's own
metrics), single node with 12 cores and 15.5GiB:

- **Cold start after a node restart (~07:57Z).**
  - The container restarted 5 times between 08:00Z and 08:20Z. The last
    termination was `OOMKilled` (exit 137).
  - The working set reached 248–255MiB of the 256Mi limit within 2–3 minutes of
    each start.
  - CPU usage stayed at the 250m limit. 99% of CFS periods were throttled in the
    cold-start hours.
  - The HTTP server bound about 4 minutes after the container started.
  - The node was not CPU-bound: 7% average and 17% maximum utilisation.
- **Steady state.**
  - Working set 240–245MiB, 0.94–0.96 of the limit.
  - CPU 72–77m average when idle, 120–130m average under the #147 harness load,
    peaking at the 250m limit.
  - Throttled CFS periods: 23–25% when idle and 33–50% under harness load.
- **API behaviour under harness load.**
  - Grafana-side p95 of 25s or more on `/api/ds/query` and
    `/api/dashboards/uid/:uid`.
  - Repeated `Handler timeout` errors from the embedded apiserver.
  - 60s timeouts in the #147 `dashboards` check.
  - Over the same windows, Prometheus answered queries with a p99 of about 0.1s.
- **Go runtime.** The chart sets `GOMEMLIMIT` to 0.9 × the memory limit (then
  230MiB). Garbage collection used about 0.25% of Grafana's CPU at steady state.

The #153 change, homelab only (`aws.yaml` is unchanged):

- **CPU.** Request 100m (the measured idle average), limit 500m (the LimitRange
  per-container maximum).
- **Memory.** Limit 512Mi; request 256Mi, because the LimitRange allows at most a
  2× memory limit/request ratio. The chart derives `GOMEMLIMIT` = 460MiB.
- **Rollout.** `deploymentStrategy: Recreate`. It removes the Grafana surge pod,
  so the larger pod fits the existing quota without a platform change.

Headroom for N = 1 against the live `monitoring-budget` hard values
(390m / 1209Mi requests, 1950m / 2418Mi limits, 2026-12-08):

| | Steady | Peak (steady + surge) | Remaining at peak |
|---|---|---|---|
| Requests (CPU / memory) | 310m / 1017Mi | 380m / 1145Mi | 10m / 64Mi |
| Limits (CPU / memory) | 1550m / 2034Mi | 1850m / 2290Mi | 100m / 128Mi |

**Residual risk: thin request headroom.**

- After this change, the peak request headroom is only 10m CPU / 64Mi memory,
  and the peak limit headroom is 100m CPU / 128Mi memory.
- The installation fits the current quota, but the request headroom is
  deliberately thin. It is not spare capacity: any further request increase in
  `monitoring`, or a return of Grafana to `RollingUpdate`, exceeds the peak
  budget.
- #153 includes no quota increase. If evidence requires one, it is a separate
  change by the platform owner.

**Verification (2026-12-08).** The values above were proven in three controlled
phases on the homelab node. Every figure is for the `grafana` container over the
window given for its phase. All times are UTC.

- **Phase A, in-place rollout.** The `helm_release` update was applied from a
  saved plan, and Grafana was replaced through the `Recreate` strategy.
- **Phase B, fresh-DB cold start.** The monitoring root was destroyed and then
  created again, each from a saved plan. A new pod started with an empty SQLite
  DB.
  - Kept throughout: the CRDs, the Prometheus PVC, `grafana-admin`, the
    namespace, the quota and the LimitRange.
  - Only the monitoring root was cycled. A full OWNED CRD teardown is #147 scope
    and is not part of this proof.
- **Phase C, node restart.** The maintainer rebooted `cachy-zeus`.
  - The boot ID changed from `5c611854-e906-4d28-818d-cd36dcb8da49` to
    `ea5f45da-f817-4721-988e-1d98b3e53a42`.
  - Timeline: `System is rebooting` at 20:27:38; kernel boot at 20:28:13; k3s
    `up and running` at 20:28:42.
  - The pod object survived the reboot, and with it its `emptyDir`, so Grafana
    restarted on a warm DB: the migration log shows `performed=0`.
  - All monitoring and application pods recovered, each with one restart.

| | Phase A | Phase B | Phase C |
|---|---|---|---|
| Pod (`kube-prometheus-stack-grafana-…`) | `dc5f45ddb-sdn82` | `dc5f45ddb-hdzt5` | `dc5f45ddb-hdzt5` (new container) |
| Window | 18:35:45–18:51:30 | 20:06:38–20:19:36 | 20:28:48–20:44:33 |
| Container start → `HTTP Server Listen` → Ready | 18:35:54 → 18:36:06 → 18:36:13 (19s) | 20:06:38 → 20:06:50 → 20:06:56 (18s) | 20:28:48 → 20:28:57 → 20:28:58 (10s) |
| Restarts / `OOMKilled` | 0 / none | 0 / none | 1, from the reboot (last state `Unknown`) / none |
| Working set avg / max | 312 / 365MiB | 303 / 353MiB | 337 / 378MiB |
| RSS max / page cache max | 259 / 259MiB | 309 / 214MiB | 259 / 339MiB |
| cgroup peak | 512Mi (the limit) | 512Mi (the limit) | 512Mi (the limit) |
| CPU avg / peak | 9.1m / 111m | 3.6m / 12m ¹ | 5.7m / 41m ¹ |
| Throttled CFS periods | 0.77% | 0.04% | 0.23% |
| Failed Grafana scrapes | 0 of 31 | 0 of 26 | 0 of 31 |
| `Handler timeout` / `DeadlineExceeded` / `level=error` log lines | 0 / 0 / 0 | 0 / 0 / 0 | 0 / 0 / 0 |
| #147 `dashboards` | 27/27, 0 timeouts, 0 API errors | 27/27, 0 timeouts, 0 API errors | 27/27, 0 timeouts, 0 API errors |
| Datasource list / dashboard fetches / slowest panel | 33 / 53, 20 / 116ms | 43 / 39, 17 / 68ms | 77 / 144, 23 / 65ms |
| #147 `footprint` (10m window) | PASS, 18:41:13–18:51:13 | PASS, 20:09:11–20:19:11 | PASS, 20:34:08–20:44:08 |
| #147 `pods` | PASS | PASS | PASS (warnings for the reboot restarts) |

¹ Prometheus restarted together with Grafana in Phases B and C. The first
cAdvisor sample of the new container is at 20:06:52 (B) and 20:28:53 (C), so the
CPU and working-set series miss the first seconds of start-up. The cgroup peak is
a cumulative counter and does include them.

- **Panel queries.** The median query took 15ms in every phase.
- **Zero-diff.** After Phase B and after Phase C, `plan -detailed-exitcode`
  returned 0 for both `infra/homelab-monitoring` and
  `infra/homelab-monitoring-crds`.
- **Quota.** Hard values unchanged. Steady-state usage was 310m / 1017Mi
  requests and 1550m / 2034Mi limits, matching the steady column above.

**Memory limit and reclaim (Phase C, host cgroup).** The container's cgroup v2
files on the node were read directly.

- At 20:46:16: `memory.events`, `memory.peak`, `memory.stat` and `cpu.stat`.
- From 20:46:55 to 20:48:55: four samples, 40s apart, of `memory.events`,
  `memory.stat` and `memory.pressure`.
- The counters run from the container start at 20:28:48.

- **`memory.events`.** `max 8602`, `oom 0`, `oom_kill 0`. The cgroup repeatedly
  reached `memory.max` and triggered reclaim, and the reclaim completed every
  time without an OOM.
- **Composition.** `memory.current` was 507MiB: anon 258MiB, file 232MiB (175MiB
  inactive). The burst was dominated by reclaimable file pages: since the
  container started, there were 242813 `workingset_refault_file`, 597056 `pgscan`
  and 500116 `pgsteal` events, and 1090 `pgmajfault` events.
- **Steady state.** No counter moved across the four samples: `max`, `pgscan`,
  `pgsteal`, the refaults and the PSI totals. Memory PSI `some` and `full` were
  0.00 for avg10, avg60 and avg300. The total memory stall since container start
  was 0.15s.
- **CPU.** `cpu.stat` shows 49 of 10472 periods throttled (4.4s in total) since
  container start.
- **The cAdvisor metric did not show these events.** `container_memory_failcnt`
  reported 0 in all three phases. On this host it does not expose the cgroup v2
  `memory.events` `max` counter, so it is not evidence that the limit was never
  reached.
- **Phases A and B are not directly measured.** Their containers no longer
  exist, so their `memory.events` cannot be reconstructed. Their cgroup peaks
  also reached the limit, so similar reclaim is plausible. That is an inference,
  not a measurement.

**Sources.** Prometheus queries are evaluated at the end of each phase window
`W`, with `S` = `namespace="monitoring",pod="<pod>",container="grafana"`.

| Measurement | Source |
|---|---|
| Working set | `max_over_time` / `avg_over_time(container_memory_working_set_bytes{S}[W])` |
| RSS, page cache | `max_over_time(container_memory_rss{S}[W])`, `max_over_time(container_memory_cache{S}[W])` |
| cgroup peak | `max_over_time(container_memory_max_usage_bytes{S}[W])` |
| OOM and restarts | `container_oom_events_total{S}`, `container_memory_failcnt{S}`, `kube_pod_container_status_restarts_total`, `kube_pod_container_status_last_terminated_reason{reason="OOMKilled"}` |
| CPU | `max_over_time` / `avg_over_time(rate(container_cpu_usage_seconds_total{S}[1m])[W:15s])` |
| Throttling | `increase(container_cpu_cfs_throttled_periods_total{S}[W]) / increase(container_cpu_cfs_periods_total{S}[W])` |
| Scrapes | `count_over_time(up{job="grafana",pod="<pod>"}[W])` minus `sum_over_time(...)`; `max_over_time(scrape_duration_seconds{...}[W])` (at most 27ms) |
| Timeline | `kube_pod_container_state_started`, `kube_pod_status_ready_time`, and the `HTTP Server Listen` line of the Grafana log |
| Log counts | `kubectl logs` of the `grafana` container, from container start to the window end |
| API latency | The per-call times recorded by the #147 `dashboards` check: one attempt per call, covering 27 panel queries, the datasource listing and two dashboard fetches |

**Residual risk: memory limit reached during bursts.**

- `memory.max` is reached during burst activity. In Phase C this happened 8602
  times, dominated by page cache.
- The 512Mi limit is accepted for #153. Reclaim completed without an OOM, a crash
  loop or any observable service degradation: 0 dashboard timeouts or API errors,
  0 failed scrapes, 0 `Handler timeout`, and no continuing PSI pressure.
- Anon memory (258MiB) stayed well below both the limit and `GOMEMLIMIT`
  (460MiB).
- The memory headroom is thin. A further increase needs a separate quota or
  platform decision: the LimitRange ties the memory request to at least half the
  limit, and the peak request headroom is 64Mi.

The final footprint is measured in the #147 accepted run, which restarts from a
cold apply.
