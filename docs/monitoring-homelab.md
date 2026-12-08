# Homelab monitoring runbook

This runbook covers how the #145 monitoring contract (`kube-prometheus-stack`)
is installed on, operated on, and removed from the homelab k3s cluster through
the Terraform root `infra/homelab-monitoring` (#146).

Related documents:

- `docs/monitoring-architecture.md`: the monitoring contract.
- `docs/monitoring-versions.md`: version pins.
- `docs/monitoring-resource-budget.md`: requests, limits and storage for the
  platform quota request.

Every apply and destroy goes through a saved plan and needs explicit human
approval. Agents never run `terraform apply` or any destroy.

## Ownership

| Object | Owner | This root |
|---|---|---|
| `monitoring` namespace, ResourceQuota, LimitRange | homelab platform | consumes them only; never creates, reads through Terraform, or changes them |
| Secret `monitoring/grafana-admin` | human, provisioned outside Git and Terraform (an explicit secret-provisioning exception) | referenced by name through Helm values only; no Terraform resource or data source |
| Prometheus Operator CRDs (`monitoring.coreos.com`, 10 CRDs) | decided by the [CRD ownership gate](#crd-ownership-gate) | never; the stack release runs with `crds.enabled=false` and `skip_crds=true` |
| Helm release `monitoring/kube-prometheus-stack` | `infra/homelab-monitoring` | the only Terraform resource (`helm_release`) |
| Prometheus PVC | created by the StatefulSet from the `Prometheus` resource's `volumeClaimTemplate` | not owned; it survives the destroy of this root and is deleted only by hand in a full teardown |
| `kube-system/kube-prometheus-stack-kubelet` Service/Endpoints | created by the operator at runtime, with no owner reference | not owned; it survives the destroy and is deleted only by hand, ownership-guarded, in a full teardown |

**Invariant:** a monitoring CRD root may destroy only CRDs that it unambiguously
owns.

## Recorded gate result

This section records the current state. It is separate from the
[procedure](#crd-ownership-gate).

| Field | Value |
|---|---|
| CRD ownership mode | **OWNED** |
| Recorded at (UTC) | 2026-12-05T21:37:26Z |
| Recorded by (role) | maintainer |
| kubeconfig context | `default` |
| Homelab k3s server version (`serverVersion.gitVersion`) | `v1.36.3+k3s1` |
| Q10 OWNED confirmation (OWNED only) | recorded (see below) |
| Evidence snapshot | recorded below; `crds` empty because G1 returned `NO_MATCH` |

Gate evidence. All gate steps were read-only; **no cluster mutation occurred**.

- **G1** — `kubectl --context default get crd -o name | grep monitoring.coreos.com`
  returned `NO_MATCH`. No `monitoring.coreos.com` CRDs existed on the cluster
  before OmniVise.
- **G2** — `kubectl --context default auth can-i create customresourcedefinitions.apiextensions.k8s.io`
  returned `yes`. The deployer context may create CRDs.
- **G3** — server version `v1.36.3+k3s1`.
- **Q10** — the maintainer confirmed in writing that the OmniVise project may own
  the `monitoring.coreos.com` CRDs on this homelab cluster (see
  [OWNED confirmation (Q10)](#owned-confirmation-q10)).
- **G4 and G5 are not applicable.** They run only when G1 matches. Because G1
  returned `NO_MATCH` there were no live CRDs to snapshot (G4) or hash (G5). The
  snapshot `crds` array is therefore empty, and G1 `NO_MATCH` is the OWNED
  evidence.

The pinned reference is unchanged: operator `0.95.2`, CRD chart
`prometheus-operator-crds 33.0.2`.

Snapshot (also posted to issue #146):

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

Consequences of the recorded OWNED mode:

- The OWNED precondition for Part B is satisfied: the CRD workspace
  `omnivise-iot-homelab-monitoring-crds` and `infra/homelab-monitoring-crds` may
  now be created. They do not exist yet; Part B is implemented in a later task.
- Pre-apply gate P9 no longer fails on a PENDING mode. For the OWNED path the
  stack still must not be applied until the CRD root has been applied and P8
  confirms the 10 CRDs (see [P9](#pre-apply-gates-p1p13)).

The k3s version recorded here is the gate evidence for
`kubernetesCompatibility.homelabTarget` in `monitoring/versions.yaml`. Updating
that field is a follow-up in the monitoring-contract scope. It is not part of
#146, which may not change `monitoring/**`.

## Versions and integrity

| Item | Value | Source |
|---|---|---|
| Chart | `kube-prometheus-stack` `93.9.0` (operator `v0.95.2`) | `monitoring/versions.yaml` `kubePrometheusStack` |
| Repository | `https://prometheus-community.github.io/helm-charts` | `kubePrometheusStack.repositoryUrl` |
| Release / namespace | `kube-prometheus-stack` / `monitoring` | `helmRelease` |
| CRD chart (OWNED mode only) | `prometheus-operator-crds` `33.0.2` | `prometheusOperatorCrds` |
| Terraform Helm provider | `hashicorp/helm` `~> 3.3.0` (lock 3.3.0), which embeds the Helm library **3.20.2** | provider `go.mod` |
| #145 validation CLI | Helm **3.22.1** | `versions.yaml` `tooling.helmVersion` |

**Chart integrity limitation.**

- At plan and apply time, Helm downloads the chart from the repository URL at the
  pinned version.
- Terraform does **not** verify the chart artifact sha256 recorded in
  `monitoring/versions.yaml`. Only the #145 pipeline (`fetch-chart.sh`,
  `validate.sh`) verifies it.
- Optional step before a plan: `monitoring/scripts/fetch-chart.sh stack` shows
  that the upstream artifact for this version still matches the pin. It is a
  separate download, so it does not bind the copy that Helm fetches.

**Helm version skew.**

- The provider's embedded Helm 3.20.2 and the #145 CLI Helm 3.22.1 are both
  Helm v3, but they are not the same build.
- Chart compatibility comes from the pinned chart contract and the #145 render
  validation, not from identical Helm binaries.
- #147 confirms the live result.

The root reads only committed contract files:

- `versions.yaml`
- `values/base.yaml`, `values/homelab.yaml`, `values/generated/content.yaml`

It passes them in this order and adds its own Prometheus storage overlay last
(see [Storage](#prometheus-storage)). It never reads the git-ignored
`monitoring/.cache`.

## Prerequisites and human gates

Each of these is a human or platform action. None of them is a Terraform
resource.

1. **Platform.** The `monitoring` namespace, ResourceQuota and LimitRange exist.
   - They are provided by the homelab-platform issue/PR.
   - Size them from `docs/monitoring-resource-budget.md`.
2. **Grafana Secret.** Create `monitoring/grafana-admin` out of band.
   - Use the keys `admin-user` and `admin-password`.
   - Never commit the values, pass them as Terraform variables, or store them in
     HCP.
   - Example, run by a human, with the values read from a local password
     manager and kept out of shell history:
     `kubectl -n monitoring create secret generic grafana-admin --from-file=admin-user=<file> --from-file=admin-password=<file>`.
3. **Deployer identity.** The kubeconfig context used for plan and apply must be
   allowed to create:
   - namespaced objects in `monitoring`;
   - a Service in `kube-system`;
   - ClusterRoles and ClusterRoleBindings;
   - CRDs, in OWNED mode only.

   The namespace-scoped `omnivise-iot-deployer` of the application root is
   **not** sufficient. Providing this identity is a platform decision.
4. **HCP workspace `omnivise-iot-homelab-monitoring`.** Create it manually
   **before** the first backend `terraform init`.
   - Execution mode: **Local**. HCP holds state and locking only. Terraform runs
     on the operator host, because the k3s API is LAN-only, and the relative
     `../../monitoring` paths resolve in the local checkout.
   - No VCS connection.
   - Terraform Working Directory: `infra/homelab-monitoring`. Local mode ignores
     this setting, but if remote execution were ever enabled, it makes the CLI
     upload the repository root together with `monitoring/`.
   - The organization comes from `TF_CLOUD_ORGANIZATION`. It is not hard-coded.
   - Warning: `terraform init` with a `cloud` block **creates a missing workspace
     automatically**, using the organization's default execution mode. Never run
     the backend init before the workspace exists and is verified.
   - Read-only verification (expect `local`):

     ```bash
     curl -fsS -H "Authorization: Bearer $TF_TOKEN_app_terraform_io" \
       "https://app.terraform.io/api/v2/organizations/$TF_CLOUD_ORGANIZATION/workspaces/omnivise-iot-homelab-monitoring" \
       | jq -r '.data.attributes."execution-mode"'
     ```
5. **CRD ownership gate.** Run it and record the result (see below).
6. **CRD workspace `omnivise-iot-homelab-monitoring-crds`.** Create it **only**
   after OWNED is recorded, with the same settings and Working Directory
   `infra/homelab-monitoring-crds`. Never create it in any other mode.
7. **Saved-plan approval.** Required before every apply and every destroy.

## CRD ownership gate

All gate steps are read-only. `CTX` is the deployer kubeconfig context. Nothing
in the gate creates, patches, labels, annotates, adopts, imports or deletes a
CRD.

```bash
export CTX=<deployer context>

# G1 — issue basis: existing Prometheus Operator CRDs
kubectl --context "$CTX" get crd -o name | grep monitoring.coreos.com || echo "NO_MATCH"

# G2 — permission to own CRDs (relevant for OWNED only)
kubectl --context "$CTX" auth can-i create customresourcedefinitions.apiextensions.k8s.io

# G3 — cluster version (recorded as the homelab k3s version)
kubectl --context "$CTX" version -o json | jq -r .serverVersion.gitVersion

# G4 — metadata snapshot (only if G1 matched)
kubectl --context "$CTX" get crd -o json | jq -S '[.items[]
  | select(.spec.group == "monitoring.coreos.com")
  | {name: .metadata.name, uid: .metadata.uid, generation: .metadata.generation,
     labels: (.metadata.labels // {}),
     annotations: ((.metadata.annotations // {}) | del(.["kubectl.kubernetes.io/last-applied-configuration"])),
     hasLastApplied: ((.metadata.annotations // {}) | has("kubectl.kubernetes.io/last-applied-configuration")),
     operatorVersion: (.metadata.annotations["operator.prometheus.io/version"] // null),
     managers: ([.metadata.managedFields[]?.manager] | unique),
     storedVersions: (.status.storedVersions // [])}]
  | sort_by(.name)' > crd-snapshot.json

# G5 — live spec hashes: whole spec (immutability proof) and spec.versions (schema)
for n in $(jq -r '.[].name' crd-snapshot.json); do
  j="$(kubectl --context "$CTX" get crd "$n" -o json)"
  printf '%s specSha256=%s versionsSha256=%s\n' "$n" \
    "$(jq -cS .spec <<<"$j" | sha256sum | cut -d' ' -f1)" \
    "$(jq -cS .spec.versions <<<"$j" | sha256sum | cut -d' ' -f1)"
done | sort > crd-live-hashes.txt

# G6 — pinned reference schema hashes, from the sha256-verified local CRD chart
monitoring/scripts/install-tools.sh
chart="$(monitoring/scripts/fetch-chart.sh crds)"
monitoring/.tools/bin/helm template prometheus-operator-crds "$chart" \
  | monitoring/.tools/bin/yq -o=json -I=0 'select(.kind == "CustomResourceDefinition") | {"name": .metadata.name, "versions": .spec.versions}' \
  | while read -r o; do
      printf '%s versionsSha256=%s\n' "$(jq -r .name <<<"$o")" "$(jq -cS .versions <<<"$o" | sha256sum | cut -d' ' -f1)"
    done | sort > crd-pinned-hashes.txt

# Schema comparison: no output means every live spec.versions hash equals the pin
diff <(awk '{print $1, $3}' crd-live-hashes.txt) crd-pinned-hashes.txt
```

G6 writes the pinned toolchain and the chart cache into the git-ignored
`monitoring/.tools` and `monitoring/.cache`. The pinned chart contains the 10
CRDs below, each annotated `operator.prometheus.io/version: 0.95.2`:

`alertmanagerconfigs`, `alertmanagers`, `podmonitors`, `probes`,
`prometheusagents`, `prometheuses`, `prometheusrules`, `scrapeconfigs`,
`servicemonitors`, `thanosrulers` (each `.monitoring.coreos.com`).

### Ownership identification (G1 matched)

Use the G4 metadata to identify who owns the existing CRDs:

- Helm: `meta.helm.sh/release-name`, `meta.helm.sh/release-namespace`, and the
  label `app.kubernetes.io/managed-by=Helm`.
- GitOps and k3s tooling labels or annotations, such as Argo CD, Flux, or the
  k3s HelmChart controller.
- `managedFields` managers.
- A written statement from the platform owner.

Compatibility is judged on two separate dimensions:

- **Schema compatibility:** all 10 CRDs exist, and every live `.spec.versions`
  hash equals the pinned G6 hash.
- **Provenance / version record:** every CRD carries
  `operator.prometheus.io/version: 0.95.2`.

### Decision table

| Observation | Mode | Consequence |
|---|---|---|
| G1 `NO_MATCH`, G2 `yes`, and the Q10 confirmation (below) is recorded | **OWNED** | Create the CRD workspace and implement `infra/homelab-monitoring-crds` |
| G1 `NO_MATCH`, but G2 is not `yes` or the confirmation is missing | **BLOCKED** | No CRD root; stop |
| All 10 present; owner clearly platform or another consumer; schema hashes equal the pin; annotation `0.95.2` on all 10 | **EXTERNAL** | No CRD root or workspace; consume the CRDs as an external contract |
| As above, but ownership is unclear (no Helm/GitOps metadata, unknown managers) | **EXTERNAL** | Treat as external until proven otherwise; never adopt |
| Annotations point at `prometheus-operator-crds` / `monitoring` (looks like OmniVise) | **BLOCKED/AMBIGUOUS** | STOP. No OmniVise CRD root has ever been applied, so ownership is ambiguous; never adopt; escalate to the maintainer |
| All 10 present, schema hashes equal the pin, but `operator.prometheus.io/version` missing on any CRD | **BLOCKED/AMBIGUOUS** | Provenance gap: the schema is compatible, but the required version record is missing. No stack apply; #146 cannot close until a platform-owner record and a maintainer decision exist |
| Annotation `0.95.2`, but a `.spec.versions` hash differs from the pin and the cause is not established | **BLOCKED/AMBIGUOUS** | STOP. Diff the normalized live and pinned `.spec.versions` by hand; the maintainer decides |
| A subset of the 10, an annotation other than `0.95.2`, or a hash difference confirmed as a real schema difference | **INCOMPATIBLE** | #146 cannot close; coordinate with the platform owner; no stack apply |

Every row fails closed. A hash mismatch is never explained away without
recorded evidence.

### OWNED confirmation (Q10)

OWNED requires all three of the following, recorded in issue #146 **before**
the CRD workspace or `infra/homelab-monitoring-crds` is created:

1. G1 returned `NO_MATCH`.
2. G2 returned `yes` for the deployer context.
3. The maintainer's written statement that the homelab platform policy allows
   OmniVise to own the cluster-scoped `monitoring.coreos.com` CRDs.
   - It must accept that CRs created later by other tenants block the OWNED full
     teardown.

The CRD root release runs with `take_ownership = false`. If CRDs appear between
the gate and the CRD apply, Helm refuses to adopt them, and the gate must be
re-run.

### Snapshot record format

The snapshot is recorded in the [Recorded gate result](#recorded-gate-result)
section and in issue #146:

```json
{
  "gate": "homelab-monitoring-crd-ownership",
  "recordedAt": "<UTC timestamp>",
  "recordedBy": "<role>",
  "context": "<kubeconfig context name>",
  "serverVersion": "<G3>",
  "pinned": { "operatorVersion": "0.95.2", "crdChart": "prometheus-operator-crds 33.0.2" },
  "mode": "OWNED | EXTERNAL | BLOCKED | BLOCKED/AMBIGUOUS | INCOMPATIBLE",
  "crds": [
    { "...": "G4 object", "specSha256": "<G5>", "versionsSha256": "<G5>", "pinnedVersionsSha256": "<G6>" }
  ]
}
```

In OWNED mode `crds` is empty, and G1 `NO_MATCH` is the evidence.

## Pre-apply gates (P1–P13)

All of these are read-only. Run them before **every** stack plan or apply that
changes the cluster. Every gate must pass.

| Gate | Check | Pass condition |
|---|---|---|
| P1 | `kubectl --context "$CTX" get ns monitoring` | exists |
| P2 | `kubectl --context "$CTX" get ns monitoring -o jsonpath='{.metadata.labels}'` | Fail closed. node-exporter needs `hostNetwork`, `hostPID` and hostPath `/`, `/proc`, `/sys`. **PASS** only if `pod-security.kubernetes.io/enforce=privileged` is set explicitly. An **absent** label is not evidence of permissive Pod Security, because a cluster-level or default Pod Security admission configuration may still apply. In that case P2 passes only with explicit platform evidence that no effective Pod Security policy rejects the rendered node-exporter DaemonSet; otherwise **STOP and escalate**. The namespace is platform-owned and is never labelled or changed here |
| P3 | `kubectl --context "$CTX" -n monitoring get resourcequota,limitrange -o yaml` | quota and LimitRange exist and cover `docs/monitoring-resource-budget.md`, including the surge headroom, `requests.storage` ≥ 5Gi, and LimitRange max, min and ratio |
| P4 | see below | Secret `grafana-admin` has non-empty `admin-user` and `admin-password` |
| P5 | see below | nothing else uses port 9100 on the nodes |
| P6 | `kubectl --context "$CTX" auth can-i create services -n kube-system`, then `kubectl --context "$CTX" -n kube-system get svc kube-prometheus-stack-coredns kube-prometheus-stack-kubelet` | `yes`, and both are `NotFound` before the first install. **Record this result**: the kubelet cleanup guard depends on it |
| P7 | `kubectl --context "$CTX" auth can-i create clusterroles` and `... clusterrolebindings`, then `kubectl --context "$CTX" get clusterrole,clusterrolebinding -o name \| grep kube-prometheus-stack` | `yes`/`yes`; no pre-existing objects before the first install |
| P8 | `kubectl --context "$CTX" get crd -o json \| jq -r '.items[] \| select(.spec.group=="monitoring.coreos.com") \| "\(.metadata.name) \(.metadata.annotations["operator.prometheus.io/version"] // "MISSING")"'` | all 10 CRDs listed with `0.95.2`. In EXTERNAL mode this is the mandatory precondition; in OWNED mode it confirms the CRD root was applied |
| P9 | [Recorded gate result](#recorded-gate-result) | mode is OWNED (CRD root applied) or EXTERNAL; **PENDING, BLOCKED, BLOCKED/AMBIGUOUS and INCOMPATIBLE fail** |
| P10 | the HCP API check under [Prerequisites](#prerequisites-and-human-gates) | workspace exists, execution mode `local` |
| P11 | `kubectl --context "$CTX" get storageclass local-path`, plus free disk on schedulable nodes (human, on the node) | StorageClass exists; ≥ 5Gi free where the PV can land |
| P12 | `kubectl --context "$CTX" get nodes -o name \| wc -l` | record N for the budget; quota covers N node-exporter pods |
| P13 | the G3 version | ≥ `1.25` (chart `kubeVersion: >=1.25.0-0`); recorded |

P4 lists the key names and whether each is empty, without printing any value:

```bash
kubectl --context "$CTX" -n monitoring get secret grafana-admin \
  -o go-template='{{range $k, $v := .data}}{{$k}}{{if $v}} non-empty{{else}} EMPTY{{end}}{{"\n"}}{{end}}'
```

P5 checks for other users of port 9100:

```bash
# Pods with hostNetwork that use port 9100 (expect no output)
kubectl --context "$CTX" get pods -A -o json | jq -r '.items[]
  | select(.spec.hostNetwork == true)
  | select([.spec.containers[].ports[]? | .containerPort, .hostPort] | index(9100))
  | "\(.metadata.namespace)/\(.metadata.name)"'
# Other node-exporter DaemonSets (expect none)
kubectl --context "$CTX" get ds -A | grep -i node-exporter || true
# On each node, by a human with node access (expect no listener)
ss -ltn 'sport = :9100'
```

If P2 or P5 fails, the stack cannot be applied as designed. Escalate; there is
no speculative port or privilege change.

## Saved-plan apply

Environment (never committed):

```bash
export TF_CLOUD_ORGANIZATION=<organization>
export TF_TOKEN_app_terraform_io=<HCP token>
export TF_VAR_kubeconfig_path=<path to kubeconfig>
export TF_VAR_kubernetes_context="$CTX"
```

Ordering:

- OWNED: apply `infra/homelab-monitoring-crds` first, the same way, and confirm
  P8. Then apply the stack.
- EXTERNAL: P8 is the precondition. The CRDs are never touched.

```bash
D=infra/homelab-monitoring
terraform -chdir=$D init -input=false
terraform -chdir=$D validate
terraform -chdir=$D plan -input=false -lock-timeout=120s -out=tfplan
chmod 600 $D/tfplan
terraform -chdir=$D show -no-color tfplan

# Evidence for review: the planned resource types (expect ["helm_release"])
terraform -chdir=$D show -json tfplan | jq '[.resource_changes[].type] | unique'
# Expect 0: no data sources in the configuration
terraform -chdir=$D show -json tfplan | jq '[.configuration.root_module.resources[]? | select(.mode == "data")] | length'
```

**Plaintext check.** The Grafana password must not appear in the plan.

- The check greps for the decoded password and prints only a count; the
  password itself is never displayed.
- Expect `0`.
- Run the same check on the state after apply, with
  `terraform -chdir=$D state pull` in place of `show -json tfplan`.

```bash
pw="$(mktemp)"; chmod 600 "$pw"
kubectl --context "$CTX" -n monitoring get secret grafana-admin \
  -o go-template='{{index .data "admin-password"}}' | base64 -d > "$pw"
terraform -chdir=$D show -json tfplan | grep -c -F -f "$pw" || true
shred -u "$pw" 2>/dev/null || rm -f "$pw"
```

Approval and apply:

1. A human reviews the plan and approves it explicitly: this plan, this Git SHA,
   this workspace.
2. Apply the saved plan:

   ```bash
   terraform -chdir=$D apply -input=false -lock-timeout=120s tfplan
   rm -f $D/tfplan
   ```

The `tfplan*` files are git-ignored. The saved plan is applied exactly as
reviewed. There is no re-plan after approval.

These are the saved-plan checks for acceptance criterion 3. The
`terraform test` source scans in `infra/homelab-monitoring/tests` are
repository-structure invariants. They do not prove the Terraform graph; the
saved-plan JSON is the authoritative evidence for the planned resource types.

**Failed apply.**

- The release uses `atomic = false` and `wait = true` with a 600 s timeout, so a
  failed apply leaves a diagnosable `failed` release.
- Inspect it read-only with `helm --kube-context "$CTX" -n monitoring status kube-prometheus-stack`
  and with the pod events.
- Fix the cause, then plan and apply again through the saved-plan path, or run a
  [normal teardown](#normal-teardown).
- Never delete CRDs ad hoc.

## Prometheus storage

Terraform layers this overlay after the #145 values
(`local.homelab_runtime_values` in `infra/homelab-monitoring/locals.tf`; the
same overlay also carries the Grafana runtime tuning documented in
[Grafana cold-start and probe tuning](#grafana-cold-start-and-probe-tuning)):

| Setting | Value |
|---|---|
| `prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec` | `storageClassName: local-path`, `accessModes: [ReadWriteOnce]`, `resources.requests.storage: 5Gi` |
| `prometheus.prometheusSpec.retentionSize` | `4GiB` (Prometheus parses size units base-2) |
| `prometheus.prometheusSpec.persistentVolumeClaimRetentionPolicy` | `whenDeleted: Retain`, `whenScaled: Retain` |
| `retention` (from `homelab.yaml`, not overridden) | `7d` |

- 5Gi and 4GiB are an **initial conservative target**. The 1GiB gap for
  WAL/head/compaction is not a proven margin.
- #147 measures the real footprint, and the values may change as a result.
- local-path does not enforce the PVC size as a hard filesystem limit. The PV is
  a hostPath directory pinned to one node.

**Why the PVC survives a destroy.**

1. Destroying the root uninstalls the Helm release, which deletes the
   `Prometheus` resource.
2. The garbage collector removes the StatefulSet and the config objects the
   operator created; they carry owner references to that resource.
3. The PVC has no owner reference and the policy is Retain, so it **remains**.

Resolve the PVC by label; never assume its name:

```bash
kubectl --context "$CTX" -n monitoring get pvc \
  -l operator.prometheus.io/name=kube-prometheus-stack-prometheus -o name
```

Expect exactly one PVC, normally
`prometheus-kube-prometheus-stack-prometheus-db-prometheus-kube-prometheus-stack-prometheus-0`.
If the command returns zero or several, stop and inspect
`kubectl -n monitoring get pvc` before doing anything else.

## Teardown

Every destroy uses a saved destroy plan and explicit approval. Every manual
`kubectl delete` below also needs explicit approval and runs only after its
preconditions are met.

**CRDs that this installation does not own are never deleted, patched,
re-applied, adopted or imported, in any mode.**

### Normal teardown

Applies to both modes. Only the stack root is destroyed.

```bash
D=infra/homelab-monitoring
terraform -chdir=$D plan -destroy -input=false -lock-timeout=120s -out=tfplan-destroy
chmod 600 $D/tfplan-destroy
terraform -chdir=$D show -no-color tfplan-destroy                       # expect exactly 1 to destroy: helm_release.kube_prometheus_stack
terraform -chdir=$D show -json tfplan-destroy | jq '[.resource_changes[] | select(.change.actions == ["delete"]) | .address]'
# human approval
terraform -chdir=$D apply -input=false -lock-timeout=120s tfplan-destroy
rm -f $D/tfplan-destroy
```

Post-checks, all read-only:

- The StatefulSet `prometheus-kube-prometheus-stack-prometheus` is gone
  (garbage-collected).
- The Prometheus PVC still exists; resolve it by label.
- The CRDs are unchanged. Re-run G4/G5 and diff against the snapshot taken
  just before teardown.
- `monitoring/grafana-admin` still exists.
- `kube-system/kube-prometheus-stack-kubelet` Service/Endpoints **may remain**.
  The operator creates them, they have no owner reference, and Helm does not
  remove them. Normal teardown leaves them; a reinstall reuses them.

### Full teardown — OWNED mode only

This applies only when the recorded mode is OWNED and
`infra/homelab-monitoring-crds` exists.

1. Run a [normal teardown](#normal-teardown) of `infra/homelab-monitoring`.
2. **Zero-CR proof.** No custom resource of the 10 CRDs may exist in any
   namespace, from any owner. The script fails closed: any error or any non-zero
   count stops it.

   ```bash
   CTX="$CTX" bash -euo pipefail <<'EOF'
   for p in alertmanagerconfigs alertmanagers podmonitors probes prometheusagents \
            prometheuses prometheusrules scrapeconfigs servicemonitors thanosrulers; do
     n="$(kubectl --context "$CTX" get "$p.monitoring.coreos.com" -A -o json | jq '.items | length')"
     printf '%s %s\n' "$p" "$n"
     [ "$n" -eq 0 ] || { echo "STOP: $p has $n objects; do not destroy the CRD root" >&2; exit 1; }
   done
   echo "ZERO-CR PROOF PASSED"
   EOF
   ```

   If any CR exists, **stop**. Deleting the CRDs would cascade-delete those
   objects. Do not delete another owner's CRs; escalate instead.
3. **Re-verify ownership**, read-only. Every one of the 10 CRDs must carry
   `meta.helm.sh/release-name=prometheus-operator-crds` and
   `meta.helm.sh/release-namespace=monitoring`. Any deviation means STOP.

   ```bash
   kubectl --context "$CTX" get crd -o json | jq -r '.items[] | select(.spec.group=="monitoring.coreos.com")
     | "\(.metadata.name) \(.metadata.annotations["meta.helm.sh/release-name"] // "-") \(.metadata.annotations["meta.helm.sh/release-namespace"] // "-")"'
   ```
4. **Destroy the CRD root.** Use the same saved-plan procedure with
   `D=infra/homelab-monitoring-crds`.
   - Expect exactly one destroy: its single `helm_release`.
   - After approval, apply, then confirm that `kubectl get crd -o name | grep monitoring.coreos.com`
     returns nothing.
5. **kube-system kubelet Service/Endpoints.** Run the
   [ownership-guarded cleanup](#ownership-guarded-kubelet-serviceendpoints-cleanup).
6. **PVC.** Resolve it by label (exactly one). Then, after approval:
   `kubectl --context "$CTX" -n monitoring delete pvc <name>`.
   The local-path PV reclaim policy is `Delete`, so the Prometheus data is
   removed.
7. **Grafana Secret.** After approval:
   `kubectl --context "$CTX" -n monitoring delete secret grafana-admin`.

If the CRD root destroy fails midway, the CRDs stay as they are. The maintainer
decides on ownership. Nothing is deleted ad hoc.

### Full teardown — EXTERNAL mode

1. **Pre-snapshot.** Run G4 and G5 and keep the output as `crd-pre.*`.
2. Run a [normal teardown](#normal-teardown) of `infra/homelab-monitoring`.
3. **kube-system kubelet Service/Endpoints.** Run the
   [ownership-guarded cleanup](#ownership-guarded-kubelet-serviceendpoints-cleanup).
4. **PVC.** Resolve it by label and delete it after approval, as in OWNED step 6.
5. **Grafana Secret.** Delete it after approval, as in OWNED step 7.
6. **Post-snapshot.** Re-run G4 and G5. The diff against the pre-snapshot must
   be empty for `uid`, `generation`, labels, annotations and `specSha256`. A
   difference against the original gate snapshot is reported as information
   only; the external owner may have changed the CRDs legitimately.
7. **Never** delete, patch, re-apply, adopt or import the CRDs. No
   `infra/homelab-monitoring-crds` root exists in this mode.

### Ownership-guarded kubelet Service/Endpoints cleanup

The operator flag `--kubelet-service=kube-system/kube-prometheus-stack-kubelet`
makes the operator create this Service and its Endpoints at runtime. The
operator runs in `monitoring` and the objects live in `kube-system`, so they
cannot carry a valid owner reference, and they survive the Helm uninstall.

This cleanup is an implementation-discovered extension of the #146 teardown
procedure. It is not Terraform-owned lifecycle. Run it only in a full teardown,
after the stack root has been destroyed.

Delete only if **all** of the following hold. Otherwise **stop and escalate**;
the objects may be shared or external.

1. The name is exactly `kube-system/kube-prometheus-stack-kubelet`.
2. The labels on both objects are `app.kubernetes.io/managed-by=prometheus-operator`,
   `app.kubernetes.io/name=kubelet` and `k8s-app=kubelet`.
3. The recorded P6 result shows the Service was `NotFound` before the first
   OmniVise install.
4. After the stack destroy, no live Pod in any namespace still has a container
   with the exact argument
   `--kubelet-service=kube-system/kube-prometheus-stack-kubelet`, whatever
   controller owns the Pod. The Pod-level check below covers containers, init
   containers and ephemeral containers. The expected result is **no output and
   exit status 0**. Any printed `namespace/pod/container`, or a non-zero exit
   (for example a failed `kubectl`), means **STOP**: do not delete the
   Service/Endpoints.

```bash
# Read-only: identity and labels (checks 1-2)
kubectl --context "$CTX" -n kube-system get service/kube-prometheus-stack-kubelet endpoints/kube-prometheus-stack-kubelet \
  -o jsonpath='{range .items[*]}{.kind} {.metadata.name} {.metadata.labels}{"\n"}{end}'

# Read-only: Pod-level check across all namespaces (check 4); fails closed on any error
CTX="$CTX" bash -euo pipefail <<'EOF'
kubectl --context "$CTX" get pods -A -o json | jq -r '.items[]
  | . as $pod
  | ((.spec.containers // []) + (.spec.initContainers // []) + (.spec.ephemeralContainers // []))[]
  | select((.args // []) | index("--kubelet-service=kube-system/kube-prometheus-stack-kubelet"))
  | "\($pod.metadata.namespace)/\($pod.metadata.name)/\(.name)"'
EOF

# Only if checks 1-4 pass, and after explicit approval:
kubectl --context "$CTX" -n kube-system delete service/kube-prometheus-stack-kubelet endpoints/kube-prometheus-stack-kubelet
```

## Grafana cold-start and probe tuning

The homelab runtime overlay (`local.homelab_runtime_values`) carries, besides
the Prometheus storage settings, three Grafana runtime values:

| Key | Value | Why |
|---|---|---|
| `grafana."grafana.ini".plugins.preinstall_disabled` | `true` | The cluster has no reliable egress to grafana.com; the chart's background plugin preinstall otherwise loops on `context deadline exceeded`. |
| `grafana.startupProbe` | `/api/health` on port `grafana`, `periodSeconds=10`, `timeoutSeconds=10`, `failureThreshold=30` | See finding below. |
| `grafana.readinessProbe` | `/api/health` on port `grafana`, `periodSeconds=10`, `timeoutSeconds=10`, `failureThreshold=3` | See finding below. |

**Finding.** Grafana 13.3.1 runs the app-platform apiserver, unified storage and
in-memory bleve search indexing at cold start. Under the homelab limits of that
time (250m CPU / 256Mi memory, owned by `monitoring/values/homelab.yaml` and out
of scope for #146) the HTTP server binds only after ~90–120s and `/api/health` is
briefly starved while the indexes build. A warm `/api/health` answers in
single-digit ms, but the chart-default per-probe timeouts (startup 3s,
readiness 1s) expired during that window, so the startup probe repeatedly killed
and restarted the container in a loop that never converged inside Helm's 600s
`wait`. Only the per-probe `timeoutSeconds` is widened; the 300s startup budget
(`periodSeconds × failureThreshold`) and the readiness failure count are
unchanged, so a genuinely unhealthy Grafana is still caught. The fail-closed
Terraform test pins the overlay to exactly these keys, so the overlay can carry
only Prometheus storage plus these three Grafana values.

**Sizing follow-up (#153).** The 250m / 256Mi limits also proved to be a CPU
ceiling, and the container was `OOMKilled` during a cold start after a node
restart. #153 resized the homelab `grafana` container in
`monitoring/values/homelab.yaml` to 100m / 500m CPU and 256Mi / 512Mi memory, and
set the Grafana Deployment to `Recreate` so it fits the unchanged quota. The
measurements and quota headroom are in `docs/monitoring-resource-budget.md`. The
probe values above are unchanged. The same document records the controlled
proof, run on 2026-12-08: an in-place rollout, a fresh-DB cold start and a node
restart. It also records the accepted residual risk that the memory limit is
reached during bursts.

## Backend metrics prerequisite (deliberate image exception)

The `job="backend"` Prometheus target scrapes the OmniVise backend `/metrics`
endpoint (Javalin `GET /metrics`, PrometheusMeterRegistry), added in #144
(merge `22bd922`). The homelab was running `…/omnivise-iot/backend:64f919f…`
(PR #143, main), which predates #144, so the target returned HTTP 404. The
ServiceMonitor contract (`port: http`, `path: /metrics`) was already correct and
was not changed.

Because #144 is not on `main` and the homelab image pipeline is a `main`-only
single writer, the backend image was rebuilt and pushed as a **deliberate,
documented backend-only exception** to that model:

- image `192.168.1.197:5000/omnivise-iot/backend:22bd9221db477c7edb7753f79d1451f079578613`
  (full #144 merge SHA; `backend/` tree is byte-identical from `22bd922` to the
  branch HEAD), manifest digest `sha256:00b4920946e9…`;
- frontend and simulator were left at `64f919f…` — only the backend changed;
- the tag was verified absent before the push, so nothing was overwritten; it is
  not a `main`-pipeline artifact.

`infra/homelab` then updated its immutable `backend_image_ref` to that tag. The
saved plan was **2 add / 1 change / 0 destroy**: the backend Deployment image
(`64f919f…` → `22bd9221…`), plus the two one-shot MongoDB bootstrap Jobs
(`mongodb-bootstrap`, `mongodb-application-bootstrap`), which are TTL-cleaned
from the cluster after completion and which the backend Deployment `depends_on`.
Recreating them is idempotent and non-destructive: the replica-set bootstrap
no-ops on an already-initialised set, and the application bootstrap validates the
existing database and exits without reseeding — confirmed live (*"existing state
is complete and consistent — nothing to do"*, 5 devices / 15.5M readings / 5
alert rules preserved). Both Jobs have `ttl_seconds_after_finished = 600`, so a
later plan will again show them as absent; that drift is expected.

## Shared registry recovery (prerequisite)

Pushing the backend image required the shared `homelab-registry` (registry:2.8.3,
defined by `homelab-platform/registry/docker-compose.yml`, also used by homeops
and homestreamlab). It had lost its bridge network endpoint — the process was
healthy on its own loopback, but host `192.168.1.197:5000` was not listening and
the container was not attached to `homelab-registry_default`. A plain
`docker restart` did not reattach the user-defined network. The recovery that
worked, from the `homelab-platform` repo root:

```sh
docker compose -f registry/docker-compose.yml --env-file .env up -d --force-recreate
```

`HOST_LAN_IP=192.168.1.197` comes from `homelab-platform/.env` (repo root);
`--env-file .env` is mandatory because Compose resolves a bare `.env` relative to
`registry/`, not the repo root (omitting it caused the earlier
`HOST_LAN_IP is missing` failure). The named volume `homelab-registry-data` is
preserved; never use `down -v`. After recovery `/v2/` returned `{}` and the
catalog was intact.

## Live acceptance (recorded)

Recorded 2026-12-07 on `feat/146-homelab-monitoring`, context `default`, after
the backend prerequisite above was applied.

| Check | Result |
|---|---|
| Helm releases | `kube-prometheus-stack` rev 4 **deployed**; `prometheus-operator-crds` **deployed** |
| Monitoring pods | grafana 2/2 (0 restarts), kube-state-metrics 1/1, operator 1/1, node-exporter 1/1, prometheus 2/2 |
| Prometheus Operator CRDs | exactly **10**, all `Established=True`, all owned by `prometheus-operator-crds` (0 by the stack) |
| Prometheus PVC | **Bound**, 5Gi, RWO, local-path |
| ServiceMonitors | 9 (apiserver, coredns, grafana, kubelet, kube-state-metrics, operator, prometheus, node-exporter, backend) |
| Prometheus targets | **all UP**: apiserver, backend, coredns, grafana, kubelet (×3), kube-state-metrics, prometheus-operator, node-exporter, prometheus (×2) |
| PrometheusRules | `omnivise-backend` (1) + `omnivise-platform` (9), all `health=ok` — exactly the repository-owned alert contract |
| Grafana | `/api/health` ok; datasource health *"Successfully queried the Prometheus API."*; dashboards `omnivise-backend-red-jvm` and `omnivise-platform-health` provisioned |
| backend `/metrics` | HTTP 200, `text/plain; version=0.0.4`, JVM/process/Jetty metrics present |
| Cluster-scoped ownership | only the expected 4 stack ClusterRole/ClusterRoleBinding pairs; no stack-owned CRDs or webhooks |
| ResourceQuota | `monitoring-budget` within limits; storage 5Gi/5Gi and pvc 1/1 (exactly provisioned — no headroom for a second/larger PVC without a platform quota change) |

## Known risks handed over from #145

- node-exporter uses `hostNetwork` and binds port `9100` on the host IP (P5),
  and it needs privileged Pod Security (P2).
- The chart writes a CoreDNS metrics Service into `kube-system`, and the operator
  writes the kubelet Service there (P6).
- kube-state-metrics and the operator use cluster-wide RBAC (P7).
  kube-state-metrics collects all namespaces by deliberate design.

## Follow-ups (not part of #146)

- Update `monitoring/versions.yaml` `kubernetesCompatibility.homelabTarget` from
  the recorded k3s version. This belongs to the monitoring-contract scope.
- #147: live acceptance and footprint measurement, including storage, which may
  adjust the storage target.
- Part B (`infra/homelab-monitoring-crds`) is implemented only after an OWNED
  gate result and the Q10 confirmation are recorded. Both are now recorded (see
  [Recorded gate result](#recorded-gate-result)), so Part B is unblocked and is
  the next implementation task; it has not been implemented yet.
