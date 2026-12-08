# Homelab monitoring acceptance (#147)

This document holds the evidence for issue #147 (I4). It is the strict homelab
acceptance of #144 (I1), #145 (I2) and #146 (I3), and it blocks #148 (I5).

## Status

**NOT ACCEPTED — NOT RUN.** No accepted run has been performed. H0 PASS: all
four blockers (B1–B4) are resolved.

- The read-only harness is implemented and validated offline. See
  [Harness validation](#harness-validation-not-acceptance-evidence).
- Read-only dry runs were made on 2026-12-08. They are diagnostic only and are
  not acceptance evidence. See
  [Read-only dry runs](#read-only-dry-runs-diagnostic-not-acceptance-evidence).
- B4 is resolved, in both ownership modes, by a maintainer-approved correction of
  criterion 9 on the issue.
- B2 is resolved by an explicit, maintainer-approved provenance waiver recorded
  on the issue (see [B2](#b2--the-jenkins-delivery-precondition-is-not-met-resolved-by-explicit-waiver)).
- B3 is resolved via #154: corrective PR #154 is merged at `d92ea5d`, and a
  diagnostic re-check passed (see [B3](#b3--the-144-uri-template-contract-omits-apidevices-diagnostically-resolved)).
  Criterion 5 is re-validated in the accepted run.
- B1 is RESOLVED via #153 / PR #155, merged at
  `3bdd06a1327b493c8f58d30035cddc6369edf96b` (see [B1](#b1--grafana-homelab-resource-sizing-and-cold-startruntime-stability-resolved-via-153)).
- The #147 live acceptance phases have not run yet: cold apply, functional run,
  footprint, teardowns and restoration.
  - They follow the #147 branch refresh onto the new integration HEAD and a
    preflight re-check.
  - The final run starts from a cold apply.
- Every criterion in the [acceptance matrix](#acceptance-matrix) is
  **NOT RUN**.

The final PASS is valid only if one uninterrupted full pass runs on the final
deployed artifacts (criterion 16).

## Active CRD ownership mode

**OWNED.** It was recorded by the #146/I3 ownership gate
(`docs/monitoring-homelab.md`, "Recorded gate result").

I3 gate snapshot, copied as recorded (gate steps G1–G3 read-only; G1
`NO_MATCH`, so `crds` is empty and G1 is the OWNED evidence):

```json
{
  "gate": "homelab-monitoring-crd-ownership",
  "recordedAt": "2026-12-05T21:37:26Z",
  "recordedBy": "maintainer",
  "context": "default",
  "serverVersion": "v1.36.3+k3s1",
  "pinned": { "operatorVersion": "0.95.2", "crdChart": "prometheus-operator-crds 33.0.2" },
  "mode": "OWNED",
  "crds": []
}
```

## Phase 0 preflight observations (read-only, 2026-12-08 ~08:20Z)

These are pre-acceptance observations. They are not accepted-run evidence.

| Item | Observed |
|---|---|
| Branch / HEAD | `test/147-homelab-acceptance` at `4f5349b288c90a3bc85e8257d55fa13ccffe8538`, equal to `origin/feat/observability-m1` (PR #152 merge) |
| `main` | `64f919f70b9ff514c5ca694dfa1e3eb9b638811e` (does not contain #144) |
| kube context / server | `default` / `v1.36.3+k3s1`, single node |
| CRDs | 10 `monitoring.coreos.com` CRDs, all annotated `meta.helm.sh/release-name=prometheus-operator-crds`, `meta.helm.sh/release-namespace=monitoring`, `operator.prometheus.io/version=0.95.2`, `generation=1` |
| Helm releases (monitoring) | `kube-prometheus-stack` rev 4 `deployed` (chart label `kube-prometheus-stack-93.9.0`); `prometheus-operator-crds` rev 1 `deployed` |
| Stack images | Grafana `13.3.1-distroless`, operator `v0.95.2`, Prometheus `v3.16.0-distroless`, kube-state-metrics `v2.20.0`, node-exporter `v1.13.1-distroless` |
| Backend image | `192.168.1.197:5000/omnivise-iot/backend:22bd9221db477c7edb7753f79d1451f079578613`, digest `sha256:00b4920946e9b2bbf423eb3258bbe8556cd9bb3eaef806d5eac66474d2e473a5` (manual #146 exception, see B2) |
| Frontend / simulator images | `…/frontend:64f919f…`, `…/simulator:64f919f…` |
| Platform objects | namespace `monitoring`, ResourceQuota `monitoring-budget`, LimitRange `monitoring-container-limits`, Secret `grafana-admin` present |
| Prometheus PVC | one, Bound (as recorded by #146) |
| Ingress | `kubectl get ingress -A`: no resources |

## Read-only dry runs (diagnostic, not acceptance evidence)

> These runs used the installed state and a dirty working tree
> (`--allow-dirty`). The harness marks them as not eligible as the accepted run.
> They prove nothing for any criterion. They only exercise the cluster-facing
> harness paths and show the current state. No cluster, Terraform, backend,
> Jenkins or monitoring state was changed.

### Dry run 1 (Phase 2, 2026-12-08 ~09:37–10:05Z, harness before the H1b corrections)

| Check | Result | Observation |
|---|---|---|
| `preflight` | PASS | Charts `kube-prometheus-stack-93.9.0` and `prometheus-operator-crds-33.0.2` match `versions.yaml`; dirty tree noted |
| `crd-state` | PASS | OWNED, PRESENT: 10 owned, 0 foreign |
| `pods` | PASS | All pods Ready; Grafana restarts (last `OOMKilled`) recorded |
| `targets` | PASS | 9 enabled jobs all `up`; the 5 disabled jobs have no ServiceMonitor and no target |
| `backend-metrics` | PASS | Every contract metric name/prefix has `job="backend"` series |
| `cardinality` | FAIL | Only `CONTRACT_MISMATCH: uri="/api/devices"` (B3). No token or real-ID leak. 160 requests; `NOT_FOUND` counter grew by 80 |
| `dashboards` | FAIL | 26/27 panel queries non-empty; only `omnivise-backend-red-jvm` / "5xx error ratio" / `A` empty |
| `rules` | PASS | 2 groups, 10 rules, `health=ok` |
| `grafana-exposure-auth` | PASS | ClusterIP, no Ingress/IngressRoute/HTTPRoute; anonymous 401 ×4 and 302 → `/login`; datasource OK |
| `footprint` | ERROR | Harness defect (jq scope in the headroom join), corrected under H1b |
| `app-operator-independence` | PASS | Static (a)/(b) clean; application healthy |
| `zero-operator-crs`, `normal-teardown-state`, `full-teardown-state`, `history-verify` | FAIL as expected | Negative controls in the installed state: 12 CRs, stack objects present, Prometheus pod UID unchanged |
| `history-capture` | PASS | 4 raw samples recorded |

### Dry run 2 (2026-12-08 ~14:20–15:20Z, harness after the H1b corrections)

| Check | Result | Observation |
|---|---|---|
| `preflight`, `crd-state`, `targets`, `backend-metrics`, `rules`, `grafana-exposure-auth` | PASS | As in dry run 1 |
| `pods` | PASS | Restarts and the last `OOMKilled` are now evidence warnings, not a verdict |
| `cardinality` | FAIL | Only `/api/devices` (B3); `statusCounts` `{"200":70,"400":10,"404":80}` |
| `dashboards` | ERROR (twice) | A Grafana API call timed out after 60 s (`curl: (28)`), so the check aborted fail-closed; see B1 |
| `footprint` | PASS | t0 `2026-12-08T13:28:27Z`, t1 `2026-12-08T14:28:27Z`; TSDB 516832042 → 575333663 bytes (blocks + WAL + head chunks), growth about 1.40 GB/day, labelled "short-window observation; not representative for long-term capacity forecasting"; Grafana max working set 0.91 of its limit and max CPU 0.97 of its limit |
| `app-operator-independence` | PASS | No `--plan-json` given; static (a)/(b) clean; application healthy |

### Dry run 3 (2026-12-08 15:41–16:00Z, harness after the H1c corrections)

`dashboards`: **FAIL**, with complete panel-level evidence and no abort.

- 27 panel queries in total:
  - 18 `NONEMPTY`;
  - 1 `EMPTY_EXCEPTED` (`omnivise-backend-red-jvm` / "5xx error ratio" / `A`);
  - 8 `ERROR:curl exit 28` (60 s timeout, HTTP 000, no bytes received).
- Every timeout was a single attempt with no retry:
  - `omnivise-backend-red-jvm`: "Request latency quantiles" (id 3) / `C`,
    "Requests by status" (id 4) / `A`, "JVM heap" (id 5) / `A`;
  - `omnivise-platform-health`: "Container restarts (1h)" (id 7),
    "Deployment replicas unavailable" (id 8), "Container CPU by pod" (id 9),
    "Container memory working set by pod" (id 10) and "Prometheus head series"
    (id 11), each `A`.
- The `omnivise-platform-health` dashboard fetch also timed out at 60 s. Its
  repository queries still ran.
- Successful calls took 1.9–56.4 s. `/api/datasources` took 5.9 s; the
  `omnivise-backend-red-jvm` dashboard fetch took 38.3 s.
- Grafana did not restart during the run: `grafana` restartCount 9, running since
  08:19:42Z.

`footprint`: **PASS**.

- Window: t0 `2026-12-08T14:59:28Z`, t1 `2026-12-08T15:59:28Z`.
- TSDB size went from 605515258 to 524644716 bytes. The negative growth reflects
  head compaction and WAL truncation within the 1 h window, and the
  short-window label applies.
- Grafana max working set was 0.92 of its limit; max CPU was 1.00 of its limit.

The kubelet volume stats for the Prometheus PVC (local-path, PV backing
`local`) reported 139005038592 bytes used of 999665881088. That is the host
filesystem. It is recorded only as an environment observation and is not
Prometheus storage evidence.

The evidence password scan found 0 matches in both runs. No port-forward or
harness temp directory was left behind.

## Blockers

None of these is fixed inside #147: the affected files are outside the #147
allowed paths, and #147 is a proof boundary. After a fix that changes a deployed
artifact (backend image, `monitoring/` content, Terraform), the final run starts
again from the cold apply.

### B1 — Grafana homelab resource sizing and cold-start/runtime stability (resolved via #153)

Status: **RESOLVED via #153 / PR #155, merged at
`3bdd06a1327b493c8f58d30035cddc6369edf96b`** (2026-12-08T21:02:21Z; #153 was
closed as completed). It was not fixed in #147.

- At Phase 0 (about 08:20Z) the Grafana pod
  `kube-prometheus-stack-grafana-846667b4b5-cbs5v` was 1/2 Ready with 10 restarts.
  - Last termination: `OOMKilled`, exit code 137.
  - The startup probe failed with "connection refused".
  - Prometheus reported `up{job="grafana"} == 0`.
- Timeline, from Prometheus (`kube_pod_container_status_restarts_total`,
  `kube_pod_container_status_last_terminated_reason`):
  - The first restarts came at about 2026-12-07T22:20Z, roughly 1 h after the #146
    live acceptance. Their reason was `Error`.
  - After the node restart at about 2026-12-08T07:57Z, the restarts became a loop
    with reason `OOMKilled`.
- The Grafana working set stayed at 235–267 MB, measured with
  `max_over_time(container_memory_working_set_bytes{container="grafana"}[30m])`.
  The container limit is 256Mi.
  - That limit comes from `monitoring/values/homelab.yaml`
    (`grafana.resources.limits.memory: 256Mi`, #145 contract).
  - #146 recorded this margin as a residual risk.
- Affected criteria: 2 (every pod Ready), 3 (`up==0` row), 6 (dashboards
  through the Grafana API), 8 (Grafana auth checks), 15.
- Update from the dry runs on 2026-12-08:
  - The OOM loop stopped at about 08:21Z (the last restart was at 08:19:42Z). The
    container has been Ready since then. The cold-start / node-restart OOM loop is
    unresolved and would recur in the cold apply.
  - The working set stays at about 240 MB, 0.91 of the 256Mi limit.
  - CPU reaches the 250m limit (`max_over_time` over 6 h: 0.2499 cores). CFS
    throttling covers 28–30 % of periods over the last 30 min and 6 h
    (`container_cpu_cfs_throttled_periods_total` / `container_cpu_cfs_periods_total`).
  - Authenticated Grafana API calls took 5–27 s, while `/api/health` took 0.3 s.
    In dry run 2 the `dashboards` check aborted twice on a 60 s timeout. In dry
    run 3, 8 of the 27 panel queries and 1 dashboard fetch timed out at 60 s,
    and successful queries took up to 56 s. So criterion 6 also depends on the
    Grafana CPU sizing.
- Corrective workstream (maintainer decisions H1c/H1d): **#153**, "Grafana homelab
  resource sizing and cold-start/runtime stability". It is linked to #145
  (contract and resource baseline), #146 (homelab deployment) and #147 (this
  blocker). #145 and #146 are not reopened.
  - The issue does not prescribe new CPU or memory values. A sizing and
    quota/headroom analysis comes first, then the change, then a cold-start
    proof.
  - Its acceptance applies to a controlled cold-start and node-restart proof, and
    includes:
    - Grafana starts and the pod is Ready, with no OOMKilled termination in the
      proof window;
    - API and dashboard queries complete stably;
    - CPU throttling and memory headroom are documented;
    - the ResourceQuota stays valid;
    - `docs/monitoring-resource-budget.md` is updated.
  - It is a deployed-artifact change, so the #147 final run restarts from cold
    apply.
- #153 result: the Phase A/B/C corrective verification PASSED on 2026-12-08.
  The three phases were an in-place rollout, a fresh-DB cold start of the
  monitoring root only, and a maintainer node restart.
  - Grafana was Ready 10–19 s after container start, with no `OOMKilled` and no
    crash loop.
  - `dashboards` passed 27/27, with 0 timeouts and 0 API errors.
  - Both Terraform roots were zero-diff.
  - The evidence is in `docs/monitoring-resource-budget.md`, section "Homelab
    Grafana sizing (#153)", merged at `3bdd06a`.
  - Residual risk carried into #147:
    - the Grafana container reaches `memory.max` during bursts (cgroup v2
      `memory.events:max`, with `oom 0`);
    - the peak quota request headroom is 10m / 64Mi.
  - This is #153 corrective evidence, **not #147 acceptance evidence**. The
    final uninterrupted #147 accepted run restarts from a cold apply.

### B2 — The Jenkins delivery precondition is not met (resolved by explicit waiver)

**Status: RESOLVED BY EXPLICIT WAIVER** (maintainer decision, 2026-12-08). The
#147 issue, "Human gates / manual approvals", now records the provenance waiver:

- Image: `192.168.1.197:5000/omnivise-iot/backend:22bd9221db477c7edb7753f79d1451f079578613`.
- Digest: `sha256:00b4920946e9b2bbf423eb3258bbe8556cd9bb3eaef806d5eac66474d2e473a5`.
- Source commit: `22bd9221db477c7edb7753f79d1451f079578613` (merge of PR #150
  for #144). Integration HEAD at waiver time:
  `4f5349b288c90a3bc85e8257d55fa13ccffe8538`.
- The waiver covers I1 provenance for #147 only. It does not change the Jenkins
  delivery model, and it does not apply to any other image. A later
  backend-image change still invalidates an accepted run.
- The accepted run must verify that the live backend runs exactly this digest
  (`preflight` run identity).

Original finding (kept for traceability):


- #147, Human gates: "The Jenkins delivery of the I1 backend image to the homelab
  happens before I4."
- #144, Human gates: "Jenkins delivery runs through the normal process, which the
  I4 precondition executes against the homelab."
- The normal process is the trusted multibranch pipeline on `main` only
  (`docs/architecture/delivery-architecture.md` §9; `Jenkinsfile`, single-writer
  model).
- #144 (`22bd922`) is not on `main`. The live backend is the documented manual,
  backend-only exception from #146 (`docs/monitoring-homelab.md`, "Backend
  metrics prerequisite"): image `…/backend:22bd9221…`, digest
  `sha256:00b4920946e9…`, built and pushed by hand. It is not a Jenkins artifact.
- #147, Rollback/failure: a later backend-image change invalidates an accepted
  run. So an accepted run on the manual image would be void once the Jenkins
  delivery happens.
- What is required instead: a backend image delivered by Jenkins from `main`
  (`${HOMELAB_REGISTRY}/omnivise-iot/backend:<main git sha>`, exact-SHA
  write-once, digest-verified, applied through the Jenkins saved-plan stage).
  Then the release set (backend, frontend, simulator at that SHA) becomes the
  accepted-run artifacts.
- Corrective path (maintainer decision; no rebuild, push or deploy in #147):
  - (a) bring #144 onto `main` and run the Jenkins homelab delivery; or
  - (b) formally amend the #147 precondition on the issue to accept the
    documented manual exception as I1 provenance. The waiver is then recorded
    here.

### B3 — The #144 `uri` template contract omits `/api/devices` (diagnostically resolved)

- The backend declares `GET /api/devices`
  (`backend/src/main/java/com/omnivise/Main.java`). It is live as the `uri` label
  value `/api/devices`, seen in `/api/v1/label/uri/values` on 2026-12-08:
  `["/api/devices","/health","/metrics"]`.
- The declared route-template table in `docs/backend-metrics.md` (section "URI
  label") does not list `/api/devices`.
- Criterion 5 measures `uri` values against the declared template + fallback set.
  It therefore fails on a documentation gap, not on unbounded cardinality.
- The harness does not hardcode `/api/devices`. It reads the declared set only
  from `docs/backend-metrics.md` and reports the value as `CONTRACT_MISMATCH`, a
  FAIL that names the #144 contract defect.
- Corrective workstream: a #144-owned corrective commit to
  `docs/backend-metrics.md` on the observability line. Docs only, so no deployed
  artifact changes.
- **Status: diagnostically RESOLVED.**
  - Corrective PR #154 (`docs/144-backend-metrics-uri-devices` →
    `feat/observability-m1`, commit `221d318`, one added table row) is merged
    at `d92ea5d`.
  - The offline scratch suite passes 160/160 against the merged contract.
  - Diagnostic live `cardinality` re-check: **PASS**.
    - 10 observed `uri` values, all ALLOWED, including `/api/devices`.
    - No `CONTRACT_MISMATCH`, no `TOKEN_LEAK`, no `UNBOUNDED_LEAK`.
    - Run `20261208T185141Z-c931e4`, 2026-12-08T18:51Z.
    - Run from an independent scratch clone at `d92ea5d` with a byte-identical
      copy of this harness, `--allow-dirty`.
  - **This re-check is diagnostic, not acceptance evidence.** Criterion 5 must
    still be re-validated in the final uninterrupted accepted run.

Non-blocking observation (not part of B3): `/ws/sensors` is a registered
WebSocket route and is not in the declared template table. No `uri="/ws/sensors"`
value has been observed. The harness generates no WebSocket load. This becomes a
blocker only if live evidence shows the value under the documented harness load.

### B4 — The `infra/homelab` plan cannot be zero-diff (resolved by contract correction)

Status: **RESOLVED by contract correction, in both ownership modes.** The
maintainer confirmed and approved it on 2026-12-08:

- H1b: criterion 9 (OWNED) and the Verification were updated on the issue.
- H1c: criterion 9(c) (EXTERNAL) was made consistent with OWNED, because the Jobs
  are deleted after 600 s whatever the monitoring ownership mode.

The application Terraform is not changed.

Found while preparing the harness.

- `infra/modules/application/mongodb.tf` defines the one-shot Jobs
  `mongodb_bootstrap` and `mongodb_application_bootstrap` with
  `ttl_seconds_after_finished = 600`.
- Kubernetes deletes them 10 minutes after completion. Every later
  `infra/homelab` plan then shows them as `create`. #146 recorded this
  (`docs/monitoring-homelab.md`: "a later plan will again show them as absent;
  that drift is expected").
- The original criterion 9 required a **zero-diff** `infra/homelab` plan in both
  modes:
  - OWNED: with the CRDs absent;
  - EXTERNAL 9(c): with monitoring installed and after the normal teardown.

  The Verification block required
  `terraform -chdir=infra/homelab plan -detailed-exitcode` to exit 0.
- With this standing drift, that plan exits 2, independent of monitoring.
- It was identified from repository evidence and the #146 record. It is not
  re-proven with a new plan in #147, because Terraform runs only through the
  maintainer.
- The corrected criterion 9 applies to every `infra/homelab` plan in the proof:
  - OWNED: with the CRDs absent;
  - EXTERNAL 9(c): both with monitoring installed and after the normal teardown.

  In each of these plans:
  - The plan is error-free and the application is healthy.
  - Exit 0 is accepted.
  - Exit 2 is accepted only if the fail-closed scan of the exact saved-plan JSON
    (`--check app-operator-independence --plan-json <file>`) shows that every
    non-`no-op` resource change is exactly `["create"]` on
    `module.application.kubernetes_job_v1.mongodb_bootstrap` or
    `module.application.kubernetes_job_v1.mongodb_application_bootstrap`.
  - Any other create, update, delete or replace fails. So does any output or
    deferred change, and an errored plan.
  - Any `monitoring.coreos.com` resource or change, any monitoring/CRD state
    dependency, and any monitoring-namespace or CRD data source always fail.
  - The static proofs (a)/(b) remain required.

## Acceptance matrix

| # | Criterion | Harness check / proof | Status |
|---|---|---|---|
| 1 | Ownership mode + I3 snapshot | this document; `preflight`, `crd-state` | Mode and snapshot recorded above; accepted-run confirmation **NOT RUN** |
| 2 | Cold apply (OWNED: CRD root, then monitoring root), all pods Ready, saved plans | maintainer saved plans + `pods` | **NOT RUN** |
| 3 | Expected targets `up==1`, no `up==0`, disabled k3s jobs not false failures | `targets` | **NOT RUN** |
| 4 | Backend JVM/process + HTTP RED names | `backend-metrics` | **NOT RUN** |
| 5 | `uri` cardinality | `cardinality` | **NOT RUN** (B3 resolved via #154; re-validate in the accepted run) |
| 6 | Dashboards via Grafana API, every panel non-empty after load (documented exception list) | `dashboards` | **NOT RUN** |
| 7 | Rules loaded, error-free | `rules` | **NOT RUN** |
| 8 | Grafana ClusterIP, no Ingress/public path, anonymous 401/302 | `grafana-exposure-auth` | **NOT RUN** |
| 9 | Application Prometheus Operator independence (corrected for B4 in both modes) | `app-operator-independence` + maintainer `infra/homelab` plan: exit 0, or exit 2 with a passing `--plan-json` scan | **NOT RUN** |
| 10 | Monitoring roots zero-diff | maintainer `plan -detailed-exitcode` | **NOT RUN** |
| 11 | 11a observed / 11b declared footprint | `footprint` | **NOT RUN** |
| 12 | Normal teardown + historical sample after reinstall | `history-capture`, `normal-teardown-state`, `history-verify` | **NOT RUN** |
| 13 | Full OWNED teardown | `zero-operator-crs`, `full-teardown-state`, `crd-state` | **NOT RUN** |
| 14 | Full EXTERNAL teardown | not applicable: the active mode is OWNED (harness support exists, unexercised) | N/A |
| 15 | Restoration | `restoration` + zero-diff | **NOT RUN** |
| 16 | One uninterrupted pass on final artifacts | run identity from `preflight` | **NOT RUN** |

## Acceptance harness

`scripts/monitoring-acceptance.sh --env homelab [--crd-ownership owned|external] --check <check>`

### Safety properties

- **Read-only.**
  - Every `kubectl` call goes through a guard that allows only `get`, `version`,
    `api-resources` and `auth can-i`, including after `-n`/`--namespace` flags.
    Any other verb is refused before kubectl runs.
  - The only other kubectl use is a port-forward bound to `127.0.0.1`.
  - HTTP traffic is `GET`, except Grafana's read-only `/api/ds/query`; the
    helper refuses `POST` to any other path.
  - The cardinality and dashboard load uses only `GET` on the backend's
    documented endpoints and random unmatched paths.
- **No Terraform.** The script contains no Terraform invocation. A static
  self-check, run as part of `preflight`, enforces this and the kubectl
  restriction. Saved-plan JSON from the maintainer can be passed with
  `--plan-json`; it is only read.
- **Grafana credentials.**
  - They are read from the Secret named in `monitoring/values/base.yaml`
    (`grafana.admin`) at runtime, into 0600 files in a private `mktemp -d`
    directory.
  - curl receives them through a `-K` config file, never through argv.
  - They are never printed, and the files are shredded on exit.
  - After every run the evidence directory is scanned for the password. The scan
    reports only a count and fails if the count is non-zero.
- **Fail-closed.**
  - Each check runs in its own subshell with `errexit`, `nounset`, `pipefail`
    and `inherit_errexit`.
  - An unexpected error is reported as `ERROR: check aborted` and counts as FAIL.
  - Any FAIL makes the exit status non-zero.
  - Contract parsers fail on empty results, and a missing exception file fails.
- **Output.**
  - stdout carries deterministic `RUN …`, `CHECK <name> PASS|FAIL` and
    `RESULT …` lines.
  - Each check writes one JSON evidence file
    (`<evidence-dir>/<check>.json`): the run identity (run id, git SHA, dirty
    flag, mode, context), failures, warnings, notes and data.
  - Warnings (for example container restarts or a last `OOMKilled`) are
    recorded observations. They never change a verdict and add no criterion.
  - A dirty working tree fails `preflight` unless `--allow-dirty` is given. Even
    then the run is recorded as not eligible as the accepted run.

### Repository contracts consumed (no private copies)

| Contract | Used by |
|---|---|
| `monitoring/versions.yaml` (release name/namespace, chart and CRD chart versions) | `preflight`, `crd-state`, all checks |
| `monitoring/values/base.yaml` (backend scrape target, scrape interval, Grafana Secret name/keys, Grafana Service type) | `cardinality`, `dashboards`, `grafana-exposure-auth`, app health |
| `monitoring/expected-targets.yaml` (`environments.homelab.enabled/disabled`) | `targets` |
| `monitoring/rules/*.rules.yaml` | `rules` |
| `monitoring/dashboards/*.json` | `dashboards` (served queries must equal the repository) |
| `docs/backend-metrics.md` (metric prefixes/names, HTTP labels, route templates, fallback) | `backend-metrics`, `cardinality` |
| `monitoring/acceptance/empty-panel-exceptions.yaml` | `dashboards` |

`backend/src/main` route registrations are read only to diagnose an undeclared
`uri` value as `CONTRACT_MISMATCH` versus `UNBOUNDED_LEAK`. They are never used as
an allow-list.

### Checks

| Check | What it proves |
|---|---|
| `preflight` | Tools, harness self-check, context/server version, run identity, release chart versions vs `versions.yaml`, image refs + digests (monitoring and application), mode vs observable CRD state |
| `crd-state` | OWNED: all 10 CRDs present, owned by `prometheus-operator-crds/monitoring`, at version `0.95.2` and Established; or none OmniVise-owned. A partial set, or foreign CRDs in OWNED mode, fails. EXTERNAL: name, uid, generation, labels, annotations and spec hash equal `--crd-snapshot`, with no CRD release. Standalone it accepts either consistent OWNED state; inside `all`/`restoration` it requires PRESENT |
| `pods` | Release `deployed`, every monitoring pod Ready, controllers at desired replicas, exactly one Prometheus PVC Bound. Restarts and the last termination reason (including `OOMKilled`) are evidence warnings, not a verdict: the criterion is Ready pods, not zero restarts |
| `targets` | Every enabled job has active targets, all `up`; no `up==0`; no unexpected job; the ServiceMonitor set equals the contract; disabled jobs have no ServiceMonitor and no target |
| `backend-metrics` | Every metric prefix/name in `docs/backend-metrics.md` has `job="backend"` series; the HTTP labels exist |
| `cardinality` | Uses the real device IDs from `/api/devices`. Sends 30 real-ID and 30 random-ID `/api/devices/<id>` calls, 50 random unmatched paths, and 50 query-string variations with a run token. Waits 2 scrape intervals. `/api/v1/label/uri/values` must be within declared templates ∪ fallback. Token or real-ID values fail as `TOKEN_LEAK`. The fallback counter must grow by at least the number of unmatched 404s, which proves the load was observed |
| `dashboards` | Finds each repository dashboard by uid through the Grafana API; served queries must equal the repository. After 3 scrape intervals of light load, every target runs through `/api/ds/query` over the last 15 minutes. Non-empty is required unless the panel is listed as an exception; Grafana errors always fail; stale exceptions fail. Each Grafana call is one attempt with a 60 s timeout and no retry. A timeout, transport error, non-200 response or query error is recorded per panel: dashboard uid, panel title and id, refId, query id (`<uid>/<panelId>/<refId>`), expression and its sha256, elapsed ms, curl exit, HTTP code, error text, outcome and verdict FAIL. The loop then continues, so the evidence is complete, and any such record makes the check FAIL. A dashboard fetch that fails is recorded the same way, and that dashboard's repository queries still run |
| `rules` | Loaded groups equal the repository groups and rule names; `health=ok`, empty `lastError`, evaluated; firing/pending alerts are recorded as notes |
| `grafana-exposure-auth` | Grafana Service is ClusterIP per contract; no NodePort/LoadBalancer/externalIPs in `monitoring`; no Ingress in or routing to monitoring (also Traefik IngressRoute and Gateway HTTPRoute when installed); no host networking; anonymous `GET` to `/api/search`, a dashboard, `/api/org`, `/api/datasources` and `/` returns 401 or 302→`/login`; authenticated `/api/health` and datasource health OK |
| `app-operator-independence` | Static (a)/(b) scan of `infra/homelab` and `infra/modules/application`: no `monitoring.coreos.com` resource (comments ignored); no `terraform_remote_state`/`tfe_outputs`; no data source for the monitoring namespace or CRDs. There is no blanket `kubernetes_manifest` ban. Optional `--plan-json` scan of the maintainer's saved plan, fail-closed. In both modes it accepts only `ZERO_DIFF` or `ALLOWED_BOOTSTRAP_JOB_CREATES` (every non-`no-op` change exactly `["create"]` on one of the two bootstrap-Job addresses). It rejects any other resource action (including `read`, replace and indexed addresses), output changes, deferred changes, an errored or non-plan document, any `monitoring.coreos.com` reference, and state, CRD or monitoring-namespace data sources. Also recorded: the plan sha256, the action summary and the verdict, the CRD state, application pods Ready and backend `/health` 200 |
| `footprint` | Two separate sections. **11a**: Prometheus queries only, over one fixed window [t0, t1] recorded as epoch and UTC. Per-container CPU (avg/max) and working set (avg/max). Prometheus storage is the TSDB blocks + WAL + head-chunks size at t0 and t1, with growth in bytes, bytes/s and bytes/day; a window under 24 h is labelled "short-window observation; not representative for long-term capacity forecasting". Also: headroom (memory and CPU max vs limit), restarts and `OOMKilled` (as warnings), and the quota metric. Kubelet volume stats are a separate environment observation and never storage evidence, because on local-path (hostPath/local PVs) they report the host filesystem. **11b**: deployed controller specs (per-container requests/limits including init containers, pod-effective requests, totals × replicas), Prometheus PVC request/capacity, Prometheus `retention`/`retentionSize`, ResourceQuota, LimitRange. It emits the I5/I6 statement |
| `zero-operator-crs` | Zero CRs across all 10 kinds, all namespaces, any owner (gate before the CRD-root destroy) |
| `history-capture` / `history-verify` | Raw samples of `prometheus_tsdb_head_series{job="prometheus"}[2m]` at a fixed time T are stored in `--marker`. After reinstall, the same query at T must return identical samples, and the Prometheus pod UID must have changed |
| `normal-teardown-state` | No stack release/workloads/cluster RBAC/chart kube-system Service; zero OmniVise CRs; CRDs remain; PVC remains; Grafana Secret remains; namespace, quota and LimitRange present; application healthy |
| `full-teardown-state` | OWNED: the above stack checks, no OmniVise-owned CRD, no CRD release, PVC gone, Grafana Secret gone, platform objects present, application healthy. EXTERNAL: CRDs equal the snapshot and foreign CR counts equal `--cr-baseline` |
| `all` | `preflight crd-state pods targets backend-metrics cardinality dashboards rules grafana-exposure-auth footprint` |
| `restoration` | `crd-state pods targets dashboards grafana-exposure-auth` (criteria 3, 6, 8 + CRDs present; criterion 10 is the maintainer's zero-diff) |

`kube-system/kube-prometheus-stack-kubelet` (created by the operator, with no
owner reference) is only **recorded** by the teardown checks. Its cleanup is a
conditional safeguard from the #146 runbook. It is proposed under a separate
human gate only if all three hold:

- the #146 ownership rules require it;
- the live state proves an OmniVise-owned remnant;
- removing it is needed to meet a #147 teardown criterion exactly.

It is not part of the mandatory teardown sequence.

### Empty-panel exceptions

`monitoring/acceptance/empty-panel-exceptions.yaml` holds one maintainer-approved
entry (H1b, 2026-12-08):

- **Entry:** `omnivise-backend-red-jvm` / "5xx error ratio" / `A`.
- **Why it is empty:** the documented application interface offers no safe,
  deterministic stimulus that produces HTTP 5xx responses. The numerator series
  `jetty_server_requests_seconds_count{job="backend",status=~"5.."}` therefore
  does not exist under the harness load.
- **Evidence:** dry run 1 showed 26/27 panel queries non-empty, with only this
  one empty.
- **Scope:** this panel query only. It is not a general dashboard exemption, and
  Grafana errors are never excepted.
- **Re-validation:** the accepted run must re-validate it. The harness reports
  `EMPTY_EXCEPTED`, or a note if the exception was not needed.

Every entry needs `dashboardUid`, `panelTitle`, `refId`, `rationale` and
`evidence`. Exceptions are added only from live evidence.

## Harness validation (not acceptance evidence)

> This section validates the **harness itself**, offline. These results do not
> prove, and do not change the status of, any #147 acceptance criterion. Every
> criterion remains **NOT RUN** until the final accepted run.

Run on 2026-12-08 against the working tree based on `4f5349b` (uncommitted
harness).

| Validation | Result |
|---|---|
| `bash -n scripts/monitoring-acceptance.sh` | exit 0 |
| `shellcheck -x scripts/monitoring-acceptance.sh` (ShellCheck 0.11.0, `koalaman/shellcheck:stable`, no network) | exit 0, no findings |
| Offline unit tests (local scratch suite, not committed) | **160 passed, 0 failed** (95 at H1, 140 after the H1b corrections, 159 after H1c, 160 after the B3 merge) |

The offline tests source the script with `MON_ACCEPT_SOURCE_ONLY=1`. They use
the real repository contracts plus synthetic fixtures, and make no cluster
contact. Cases covered:

- **Contract parsing.**
  - 10 route templates plus the `NOT_FOUND` fallback, including `/api/devices`
    (merged contract at `d92ea5d`; before the merge 9 templates, with the B3 gap
    kept visible). `CONTRACT_MISMATCH` stays covered by a synthetic
    registered-but-undeclared route.
  - The metric-prefix/name and HTTP-label tables.
  - 9 enabled and 5 disabled homelab jobs.
  - 2 rule groups with 10 rules.
  - 2 dashboards with 27 targets, including row-nested panels.
  - Versions, the backend scrape contract, Grafana Secret names (no values),
    and the scrape interval.
  - Fail-closed on an empty or malformed document and on an unknown environment.
- **`uri` classification.** `ALLOWED`, `CONTRACT_MISMATCH` for an undeclared
  backend route (still a FAIL), `TOKEN_LEAK` for a run token or real ID, and
  `UNBOUNDED_LEAK`.
- **Empty-panel exceptions.**
  - The repository file holds exactly the approved 5xx entry, and it matches a
    real repository panel.
  - A missing file, an entry without a rationale, or an entry without evidence
    fails.
  - Matching is exact.
- **CRD classification.**
  - 10 owned → PRESENT; none → ABSENT.
  - 5 owned, a wrong operator version, or not Established → PARTIAL.
  - Foreign CRDs are reported.
  - The spec hash is identical to the runbook G5 method (`jq -cS .spec | sha256sum`).
- **Credentials.** The curl config escaping handles quotes, backslashes and
  tabs. The round trip was tested against a local HTTP listener: the Basic
  header decodes to exactly `user:password`.
- **Arguments.** An unsupported `--env`, a missing `--env`, an unknown check, a
  missing ownership mode where required, a bad mode, a bad window and an option
  without a value are all rejected with exit code 2. `footprint` runs without a
  mode.
- **Read-only guarantees.**
  - The shipped script passes the self-check. An injected `terraform apply` or a
    `kubectl delete` outside the guard is detected.
  - 14 mutating verbs and `auth reconcile` are refused, including after
    `-n`/`--namespace`, and never reach kubectl (checked against a stub binary).
  - `get` passes through with `--context`.
- **Fail-closed runner.** A failing command substitution inside a check aborts
  the check as `ERROR` and FAIL, and the code after the failure does not run. A
  clean check passes, and `fail()` produces FAIL.
- **Main loop**, with an empty kubeconfig so there is no cluster contact:
  - all 5 `restoration` checks run even though each fails;
  - `RESULT … FAIL (5 failed of 5)` is printed and the exit status is 1;
  - one evidence file is written per check;
  - the private temp directory is removed.
- **11b arithmetic.** The pod-effective request is max(sum(containers),
  max(init)), multiplied by the DaemonSet's desired pods. Unset limits are
  reported.
- **Static independence scan.**
  - The repository's `infra/homelab` and `infra/modules/application` produce no
    finding.
  - A fixture is flagged for: a `kubernetes_manifest` with
    `monitoring.coreos.com`, `terraform_remote_state`, a monitoring-namespace
    data source, and a CRD data source.
  - A comment-only mention, an unrelated data source and an unrelated
    `kubernetes_manifest` are not flagged.
  - The plan-JSON scan and the action summary are covered.
- **B4 saved-plan allowlist.**
  - Accepted: an all-`no-op` plan (`ZERO_DIFF`); both, or one, of the bootstrap
    Jobs as `create` (`ALLOWED_BOOTSTRAP_JOB_CREATES`).
  - Rejected (every case is a finding):
    - on the Job addresses: update, delete, `delete,create`, `create,delete`,
      `read`;
    - the indexed address `…mongodb_bootstrap[0]`;
    - the root-level address `kubernetes_job_v1.mongodb_bootstrap`;
    - another Job create, a Deployment update, a Secret delete;
    - an errored plan, an output change, a deferred change, a non-plan document;
    - a `monitoring.coreos.com` resource even as `no-op`;
    - monitoring-namespace, CRD and remote-state data sources.
  - Not flagged: an unrelated data source.
  - The allowlist holds exactly the two addresses.
  - With the check run on stubbed cluster helpers:
    - OWNED + Job creates → PASS;
    - EXTERNAL + Job creates → PASS (the B4 correction applies to both modes);
    - a disallowed change → FAIL (OWNED and EXTERNAL);
    - a `monitoring.coreos.com` resource in EXTERNAL mode → FAIL;
    - a missing plan file → FAIL.
- **Footprint 11a helpers.**
  - Headroom regression for the H1b jq defect.
  - The longest workload-name prefix wins.
  - Memory and CPU max/limit ratios; init-container limits are not used.
  - A StatefulSet pod is matched; an unknown pod gives null limits.
  - Storage window: exact t0/t1, growth delta, per second and per day. A 1 h
    window carries the exact short-window statement; a 24 h window does not; a
    missing sample gives null growth.
  - Kubelet volume stats:
    - hostPath → `reportsHostFilesystem`;
    - CSI → not host;
    - a missing PV → `unknown`;
    - never Prometheus storage evidence.
- **Dashboards timeout/error handling**, with a stubbed Grafana and no cluster
  contact:
  - `panel_outcome` maps data → `NONEMPTY`, no data → `EMPTY`, and each of these
    to `ERROR`: curl exit 28, HTTP 500, a query error, a non-JSON body.
  - Every repository panel target carries a numeric panel id.
  - A clean stubbed run PASSes, with the 5xx panel `EMPTY_EXCEPTED`.
  - In the run with injected timeouts and HTTP 500s:
    - every panel query is still recorded;
    - the check is FAIL, not an aborted `ERROR`;
    - there is one failure per failing panel query;
    - the timeout record carries the uid, panel title and id, refId, query id,
      expression sha256, elapsed ms, curl error text, outcome and verdict FAIL;
    - exactly one `/api/ds/query` call is made per panel query, so there is no
      retry.
  - A timed-out dashboard fetch is recorded, the check is FAIL, and all the
    repository queries still run.
- **Cardinality status counts.** A JSON object with no empty-line key.
- **Warnings channel.** A check with only warnings passes. The warning is printed
  and stored in the evidence `warnings`. `pods` with a Ready pod that has 9
  restarts and a last `OOMKilled` (stubbed cluster) PASSes and records the
  warning.

Two defects in the harness's own error handling were found and fixed while
building it, before any live use:

1. bash does not propagate `errexit` into `$(...)` by default. The script now
   sets `inherit_errexit`.
2. Calling a check as `run_check … || …` disabled `errexit` inside the check.
   The runner now captures the status explicitly.

Both had made a check PASS when kubectl failed. Both are regression-tested
above.

The cluster-facing paths (port-forwards, Prometheus and Grafana API calls, the
load generation) were exercised only in the read-only dry runs. Those runs are
diagnostic. See
[Read-only dry runs](#read-only-dry-runs-diagnostic-not-acceptance-evidence).

### Branch refresh (2026-12-08, diagnostic)

`test/147-homelab-acceptance` was fast-forwarded from `4f5349b` to the
integration HEAD `3bdd06a1327b493c8f58d30035cddc6369edf96b`, the PR #155 merge.
The branch had no commits of its own, so there is no merge commit.

- **Files changed by the refresh:**
  - `docs/backend-metrics.md` (#154);
  - `docs/monitoring-architecture.md`, `docs/monitoring-homelab.md`,
    `docs/monitoring-resource-budget.md` and `monitoring/values/homelab.yaml`
    (#153).
- **Harness inputs:** the harness reads none of the #153 files.
- **Artifacts:** the three #147 artifacts (this document, the harness and the
  exceptions file) were carried over byte-identical (sha256) before this entry
  was added. They are still uncommitted.

| Re-check on the refreshed tree | Result |
|---|---|
| `bash -n` and `shellcheck -x` (ShellCheck 0.11.0, no network) | exit 0, no findings |
| Offline unit tests (local scratch suite) | **160 passed, 0 failed** |
| `monitoring/scripts/validate.sh` | PASSED (34 self-tests) |
| H0 blockers B1–B4, re-confirmed read-only | all resolved |
| `--check preflight --crd-ownership owned --allow-dirty`, run `20261208T213717Z-ceb709` | PASS. `git=3bdd06a`, `dirty=true` (uncommitted artifacts), so this run is NOT eligible as the accepted run. OWNED CRD state PRESENT (owned 10, foreign 0). |

This re-check is diagnostic, not acceptance evidence. The accepted run needs:

- committed artifacts on a clean tree (H2);
- a start from a cold apply.

## Procedure for the accepted run (not yet executed)

Neither the harness nor any agent runs Terraform. Every apply and destroy is a maintainer-run saved
plan that is fingerprinted and approved (`docs/monitoring-homelab.md`, "Saved-plan
apply" and "Teardown").

1. **H0: PASS** (2026-12-08). All four blockers are resolved:
   - B1 RESOLVED via #153 / PR #155, merged at
     `3bdd06a1327b493c8f58d30035cddc6369edf96b`;
   - B2 RESOLVED BY EXPLICIT WAIVER;
   - B3 RESOLVED via #154, merged at `d92ea5d`;
   - B4 RESOLVED by the criterion 9 correction.

   After the #147 branch refresh onto the new integration HEAD, a read-only
   preflight re-check confirms H0 before H1.
2. **H1.** The harness diff is approved, then the read-only dry run runs.
3. **H2.** The artifacts are frozen. Record the git SHA(s), chart versions,
   image refs and digests, and the mode.
4. Cold apply, starting from the OWNED full-teardown state:
   1. **H3.** CRD root saved plan: fingerprint (sha256), review, apply.
   2. **H4.** Monitoring root saved plan: fingerprint, review, apply.
   3. Both roots `plan -detailed-exitcode` = 0 (maintainer).
5. Functional run: `--check all` and `history-capture`.
6. Normal teardown:
   1. **H5.** Monitoring-root destroy plan.
   2. `normal-teardown-state`.
   3. **H6.** Reinstall plan.
   4. `history-verify`, `restoration`, zero-diff.
7. Full OWNED teardown:
   1. **H7.** Monitoring-root destroy.
   2. `zero-operator-crs` must PASS.
   3. **H8.** CRD-root destroy.
   4. `crd-state` must show no OmniVise-owned CRD.
   5. **H9.** Delete the PVC (maintainer).
   6. **H10.** Delete the Grafana Secret (maintainer).
   7. `full-teardown-state`, then the `infra/homelab` plan (maintainer, saved
      plan). It must exit 0, or exit 2 with
      `app-operator-independence --plan-json <saved-plan.json>` passing
      (criterion 9 as corrected for B4).
8. Restoration:
   1. **H11.** Recreate `grafana-admin` out of band (`docs/monitoring-homelab.md`,
      Prerequisites step 2; the value is never exposed).
   2. **H12.** CRD root apply.
   3. **H13.** Monitoring root apply.
   4. `restoration`, zero-diff.
9. Evidence is completed here.
10. **H14.** Commit, push and PR to `feat/observability-m1`. No merge, and #147
    is not closed automatically.

## Harness and configuration corrections

All of these are within the #147 allowed paths. The maintainer approved them at
the H1b gate on 2026-12-08. No backend, monitoring-contract, dashboard, rule,
Terraform or Helm-values file was changed.

1. **Footprint headroom join (defect).** Inside `select`, `.name` was evaluated
   on the pod-name string, so the check aborted. The join now binds the workload
   name, picks the longest matching workload name, and adds the CPU max/limit
   ratio.
2. **Prometheus storage evidence (accuracy).**
   - Before: `kubelet_volume_stats_used_bytes` sat inside the storage section. On
     local-path PVs (hostPath/local) it reports the host filesystem.
   - Now: storage is taken only from the TSDB blocks + WAL + head-chunks metrics,
     per component, at exact t0 and t1, with growth.
   - Kubelet volume stats are a separate environment observation, with the PV
     backing and `usedAsPrometheusStorageEvidence: false`.
3. **Cardinality `statusCounts` (cosmetic).** It was a raw `uniq -c` text with an
   empty-line entry. It is now a JSON object `{code: count}`.
4. **Short-window label (maintainer decision 2).** There is no minimum soak
   requirement. A window under 24 h is labelled "short-window observation; not
   representative for long-term capacity forecasting". #148 may use 11a as
   supporting sizing evidence. The declared requests (11b) remain the basis for
   the AWS schedulability/budget calculation.
5. **5xx empty-panel exception (maintainer decision 3).** See
   [Empty-panel exceptions](#empty-panel-exceptions). The exception parser now
   also enforces the `evidence` field that the file header already declared as
   required.
6. **Restarts and OOM as warnings (maintainer decision 4).** `pods` and
   `footprint` record them in a new evidence `warnings` field. There is no new
   criterion; `pods` still judges Ready only.
7. **B4 saved-plan allowlist (H1b decision 5, extended at H1c).** The
   fail-closed `--plan-json` scan implements the corrected criterion 9. At H1c the
   allowance was extended to EXTERNAL 9(c) for contract consistency. It is not a
   new feature.
8. **Dashboards: panel-level timeout/error evidence (H1c decision 1).**
   - Previously, a single Grafana API timeout (`curl: (28)`) aborted the whole
     check as `ERROR` and left no record of which call failed.
   - Every Grafana call now runs once, with no retry or fallback, and is timed.
   - A failure is recorded per panel (or per dashboard fetch) with full context
     and verdict FAIL. The remaining panels still run, and the check is FAIL if
     any panel failed.
   - Panel targets now carry the panel id. The served-vs-repository comparison
     still compares title, refId and expression only.
