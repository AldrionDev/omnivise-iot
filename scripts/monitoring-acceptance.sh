#!/usr/bin/env bash
#
# monitoring-acceptance.sh — read-only acceptance harness for the monitoring
# milestone on the homelab (issue #147).
#
# Usage:
#   scripts/monitoring-acceptance.sh --env homelab --crd-ownership owned|external --check <check> [options]
#   scripts/monitoring-acceptance.sh --env homelab --check footprint
#
# Guarantees (enforced, not just documented):
# - Read-only towards the cluster: every kubectl call goes through kc(), which
#   allows only `get`, `version`, `api-resources` and `auth can-i`; the only
#   other kubectl use is a localhost port-forward. HTTP traffic is GET, except
#   the Grafana read-only query endpoint (/api/ds/query).
# - Never invokes Terraform. Saved-plan JSON produced by the maintainer can be
#   passed in with --plan-json and is only read.
# - Grafana credentials are read from the Secret at runtime into 0600 files in a
#   private temp directory, handed to curl through a config file (never argv),
#   never printed, and shredded on exit. Evidence is scanned for the password.
# - Fail-closed: any FAIL or unexpected error makes the exit status non-zero.
#
# Contracts are consumed from the repository, never copied:
#   monitoring/versions.yaml, monitoring/values/base.yaml,
#   monitoring/expected-targets.yaml, monitoring/rules/*.rules.yaml,
#   monitoring/dashboards/*.json, docs/backend-metrics.md,
#   monitoring/acceptance/empty-panel-exceptions.yaml.

set -euo pipefail
# Command substitutions must fail closed too (bash does not propagate -e into
# $(...) by default).
shopt -s inherit_errexit
umask 077

ACC_SCRIPT_PATH="$(realpath "${BASH_SOURCE[0]}")"
ACC_REPO_ROOT="$(cd "$(dirname "$ACC_SCRIPT_PATH")/.." && pwd)"

# Shared monitoring helpers: tool() resolves the pinned yq from monitoring/.tools.
# shellcheck source-path=SCRIPTDIR source=../monitoring/scripts/lib.sh
. "$ACC_REPO_ROOT/monitoring/scripts/lib.sh"

ACC_VERSIONS_FILE="$ACC_REPO_ROOT/monitoring/versions.yaml"
ACC_BASE_VALUES="$ACC_REPO_ROOT/monitoring/values/base.yaml"
ACC_TARGETS_FILE="$ACC_REPO_ROOT/monitoring/expected-targets.yaml"
ACC_RULES_DIR="$ACC_REPO_ROOT/monitoring/rules"
ACC_DASHBOARDS_DIR="$ACC_REPO_ROOT/monitoring/dashboards"
ACC_BACKEND_METRICS_DOC="$ACC_REPO_ROOT/docs/backend-metrics.md"
ACC_BACKEND_SRC="$ACC_REPO_ROOT/backend/src/main"
ACC_EXCEPTIONS_FILE="$ACC_REPO_ROOT/monitoring/acceptance/empty-panel-exceptions.yaml"
ACC_APP_TF_DIRS=("$ACC_REPO_ROOT/infra/homelab" "$ACC_REPO_ROOT/infra/modules/application")
# #147 criterion 9, both ownership modes (B4 contract correction): the only
# resource changes an `infra/homelab` saved plan may contain. Both are the
# TTL-cleaned one-shot MongoDB bootstrap Jobs (ttl_seconds_after_finished = 600
# in infra/modules/application/mongodb.tf), planned as `create` again after
# their cleanup, whatever the monitoring state. Exact address, exact
# ["create"]; anything else fails.
ACC_APP_PLAN_ALLOWED_CREATES=(module.application.kubernetes_job_v1.mongodb_bootstrap
                              module.application.kubernetes_job_v1.mongodb_application_bootstrap)
# Footprint windows shorter than this are labelled as short-window observations.
# This is an evidence label, not an acceptance requirement.
ACC_SHORT_WINDOW_SECONDS=86400
# Per-request Grafana API timeout (seconds). One attempt, no retry.
ACC_GF_TIMEOUT=60
ACC_SHORT_WINDOW_STATEMENT="short-window observation; not representative for long-term capacity forecasting"

# The 10 Prometheus Operator CRD plurals of the pinned CRD chart
# (prometheus-operator-crds 33.0.2 / operator 0.95.2; docs/monitoring-homelab.md).
ACC_OPERATOR_KINDS=(alertmanagerconfigs alertmanagers podmonitors probes prometheusagents
                    prometheuses prometheusrules scrapeconfigs servicemonitors thanosrulers)
ACC_CRD_GROUP="monitoring.coreos.com"

ACC_SINGLE_CHECKS=(preflight crd-state pods targets backend-metrics cardinality dashboards rules
                   grafana-exposure-auth app-operator-independence footprint zero-operator-crs
                   history-capture history-verify normal-teardown-state full-teardown-state)
ACC_COMPOSITE_CHECKS=(all restoration)
ACC_ALL_SET=(preflight crd-state pods targets backend-metrics cardinality dashboards rules
             grafana-exposure-auth footprint)
ACC_RESTORATION_SET=(crd-state pods targets dashboards grafana-exposure-auth)
# Checks that need an explicit ownership mode.
ACC_MODE_CHECKS=(preflight crd-state app-operator-independence normal-teardown-state
                 full-teardown-state all restoration)

# --------------------------------------------------------------------------
# Generic helpers
# --------------------------------------------------------------------------

acc_err() { printf '[acceptance] ERROR: %s\n' "$*" >&2; }
acc_info() { printf '[acceptance] %s\n' "$*" >&2; }

in_list() {
  local needle="$1"; shift
  local x
  for x in "$@"; do [[ "$x" == "$needle" ]] && return 0; done
  return 1
}

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Duration like 30s/5m/1h/2d -> seconds. Fails on anything else.
duration_seconds() {
  local d="$1" n unit
  [[ "$d" =~ ^([0-9]+)([smhd])$ ]] || return 1
  n="${BASH_REMATCH[1]}"; unit="${BASH_REMATCH[2]}"
  case "$unit" in
    s) printf '%s\n' "$n" ;;
    m) printf '%s\n' "$((n * 60))" ;;
    h) printf '%s\n' "$((n * 3600))" ;;
    d) printf '%s\n' "$((n * 86400))" ;;
  esac
}

# Escape a value for a double-quoted curl config string (pure bash: the value
# never reaches an external process's argv). Reads the value from a file.
curl_cfg_escape_file() {
  local v=""
  IFS= read -r -d '' v <"$1" || true
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  v="${v//$'\n'/\\n}"
  v="${v//$'\r'/\\r}"
  v="${v//$'\t'/\\t}"
  printf '%s' "$v"
}

# Static harness self-check: no Terraform invocation, and kubectl only through
# the read-only guard or the port-forward line (both marked ro-guard:allowed).
harness_self_check() {
  local file="$1" bad=0 hits
  hits="$(grep -nE '^[^#]*(^|[[:space:];&|(`$])terraform[[:space:]]+-?[a-z]' "$file" || true)"
  if [[ -n "$hits" ]]; then
    printf 'terraform invocation found:\n%s\n' "$hits"; bad=1
  fi
  hits="$(grep -nE '^[^#]*(^|[[:space:];&|(`$])kubectl[[:space:]]' "$file" | grep -v 'ro-guard:allowed' || true)"
  if [[ -n "$hits" ]]; then
    printf 'kubectl outside the read-only guard:\n%s\n' "$hits"; bad=1
  fi
  return "$bad"
}

# --------------------------------------------------------------------------
# Contract readers (pure: file in, data out; fail closed on empty results)
# --------------------------------------------------------------------------

yq_json() { "$(tool yq)" -o=json -I=0 "$@"; }

contract_release_name() { yq_json '.helmRelease.name' "$ACC_VERSIONS_FILE" | jq -er '.'; }
contract_release_ns() { yq_json '.helmRelease.namespace' "$ACC_VERSIONS_FILE" | jq -er '.'; }

# {stack:{chart,version,appVersion}, crds:{chart,version,appVersion}}
contract_versions() {
  yq_json '{"stack": {"chart": .kubePrometheusStack.chart, "version": .kubePrometheusStack.version, "appVersion": .kubePrometheusStack.appVersion},
            "crds": {"chart": .prometheusOperatorCrds.chart, "version": .prometheusOperatorCrds.version, "appVersion": .prometheusOperatorCrds.appVersion}}' \
    "$ACC_VERSIONS_FILE" | jq -ce 'select(.stack.version != null and .crds.version != null)'
}

# Backend scrape contract: {namespace, selector, port, path}
contract_backend_scrape() {
  yq_json '.prometheus.additionalServiceMonitors.backend' "$1" | jq -ce '
    select(. != null)
    | {namespace: .namespaceSelector.matchNames[0], selector: .selector.matchLabels,
       port: .endpoints[0].port, path: .endpoints[0].path}
    | select(.namespace != null and .selector != null and .port != null)'
}

contract_scrape_interval() { yq_json '.prometheus.prometheusSpec.scrapeInterval' "$1" | jq -er '.'; }

# {secret, userKey, passwordKey}
contract_grafana_secret() {
  yq_json '.grafana.admin' "$1" | jq -ce '
    select(.existingSecret != null)
    | {secret: .existingSecret, userKey: (.userKey // "admin-user"), passwordKey: (.passwordKey // "admin-password")}'
}

contract_enabled_jobs() {
  local file="$1" env="$2"
  yq_json ".environments.${env}.enabled" "$file" | jq -ce 'select(type == "array" and length > 0) | [.[] | {job, serviceMonitor}]'
}

contract_disabled_jobs() {
  local file="$1" env="$2"
  yq_json ".environments.${env}.disabled" "$file" | jq -ce 'select(type == "array") | [.[] | {job, serviceMonitorPattern}]'
}

# [{group, rules:[names]}] from every *.rules.yaml (tests excluded).
contract_rule_groups() {
  local dir="$1" f out="[]" one
  shopt -s nullglob
  local files=("$dir"/*.rules.yaml)
  shopt -u nullglob
  [[ "${#files[@]}" -gt 0 ]] || return 1
  for f in "${files[@]}"; do
    one="$(yq_json '[.groups[] | {"group": .name, "rules": [.rules[] | (.alert // .record)]}]' "$f")"
    out="$(jq -c --argjson a "$out" --argjson b "$one" -n '$a + $b')"
  done
  jq -ce 'select(length > 0) | sort_by(.group)' <<<"$out"
}

# [{uid, title, targets:[{panel, refId, expr}]}]
contract_dashboards() {
  local dir="$1" f out="[]" one
  shopt -s nullglob
  local files=("$dir"/*.json)
  shopt -u nullglob
  [[ "${#files[@]}" -gt 0 ]] || return 1
  for f in "${files[@]}"; do
    one="$(dashboard_targets <"$f")"
    out="$(jq -c --argjson a "$out" --argjson b "$one" -n '$a + [$b]')"
  done
  jq -ce 'select(length > 0) | sort_by(.uid)' <<<"$out"
}

# Dashboard JSON on stdin -> {uid, title, targets:[{panel, refId, expr}]}
dashboard_targets() {
  jq -ce '{uid, title,
           targets: [ (.panels // [])[] | (., (.panels // [])[]) | select(.targets != null)
                      | .title as $p | (.id // null) as $id | .targets | to_entries[]
                      | {panel: $p, panelId: $id, refId: (.value.refId // ("#" + (.key | tostring))), expr: .value.expr}
                      | select(.expr != null) ]}
          | select(.uid != null and (.targets | length) > 0)'
}

# Route templates declared in the "## URI label" section of backend-metrics.md
# (first backticked cell of its first table). Fails closed on zero rows.
contract_uri_templates() {
  local out
  out="$(awk '
    /^## / { insec = ($0 ~ /^## URI label/) ; next }
    insec && /^### / { insec = 0 }
    insec && /^\|[[:space:]]*`/ {
      line = $0; sub(/^\|[[:space:]]*`/, "", line); sub(/`.*/, "", line); print line
    }' "$1")"
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

# Fallback uri values (uri="X") from the fallback subsection. Fails closed.
contract_uri_fallbacks() {
  local out
  out="$(awk '
    /^### / { insec = ($0 ~ /[Ff]allback/) ; next }
    /^## / { insec = 0 }
    insec { while (match($0, /uri="[^"]+"/)) { print substr($0, RSTART + 5, RLENGTH - 6); $0 = substr($0, RSTART + RLENGTH) } }
  ' "$1" | sort -u)"
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

# Metric specs from backend-metrics.md: lines "prefix <p>" or "exact <name>".
contract_backend_metric_specs() {
  local out
  out="$(awk '
    /^### JVM and process metrics/ { jvm = 1; http = 0; next }
    /^### HTTP request metrics/ { jvm = 0; http = 1; next }
    /^## / || /^---/ { jvm = 0; http = 0 }
    /^### / { jvm = 0 }
    jvm && /^\|[[:space:]]*`/ {
      n = $0; sub(/^\|[[:space:]]*`/, "", n); sub(/`.*/, "", n)
      if (n ~ /\*$/) { sub(/\*$/, "", n); print "prefix " n } else print "exact " n
    }
    http && /\*\*Metric name:\*\*/ {
      b = $0; sub(/.*\*\*Metric name:\*\*[[:space:]]*`/, "", b); sub(/`.*/, "", b); sub(/_?\*$/, "", b); base = b
    }
    http && base != "" && /^\|[[:space:]]*`_/ {
      s = $0; sub(/^\|[[:space:]]*`/, "", s); sub(/`.*/, "", s); print "exact " base s
    }' "$1")"
  grep -qE '^exact .+_count$' <<<"$out" || return 1
  grep -q '^prefix ' <<<"$out" || return 1
  printf '%s\n' "$out"
}

# HTTP label names from the "## HTTP label contract" table. Fails closed.
contract_backend_http_labels() {
  local out
  out="$(awk '
    /^## / { insec = ($0 ~ /^## HTTP label contract/); next }
    insec && /^\|[[:space:]]*`/ { n = $0; sub(/^\|[[:space:]]*`/, "", n); sub(/`.*/, "", n); print n }' "$1")"
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

# Route paths registered in backend source (diagnostic only, never an allow-list).
backend_registered_routes() {
  grep -rEho '\.(get|post|put|patch|delete|head|options)\("[^"]+"' "$1" 2>/dev/null \
    | sed -E 's/^[^"]*"//; s/"$//' | sort -u
}

# Empty-panel exceptions -> JSON array. A missing or malformed file fails.
contract_panel_exceptions() {
  local file="$1"
  [[ -f "$file" ]] || return 1
  yq_json '.exceptions' "$file" | jq -ce '
    select(type == "array")
    | if all(.[]; (.dashboardUid | type) == "string" and (.panelTitle | type) == "string"
                  and (.refId | type) == "string" and ((.rationale // "") | length) > 0
                  and ((.evidence // "") | length) > 0)
      then . else error("exception entries need dashboardUid, panelTitle, refId, rationale, evidence") end'
}

# exception_match <exceptions-json> <uid> <panel> <refId> -> exit 0 if excepted
exception_match() {
  jq -e --arg u "$2" --arg p "$3" --arg r "$4" \
    'any(.[]; .dashboardUid == $u and .panelTitle == $p and .refId == $r)' <<<"$1" >/dev/null
}

# classify_uri_values <allowed-file> <observed-json-array> <token> <real-ids-file> <routes-file>
# -> JSON [{value, class}] with class ALLOWED | TOKEN_LEAK | CONTRACT_MISMATCH | UNBOUNDED_LEAK
classify_uri_values() {
  local allowed="$1" observed="$2" token="$3" ids="$4" routes="$5"
  jq -c --rawfile allowed "$allowed" --rawfile ids "$ids" --rawfile routes "$routes" --arg token "$token" '
    ($allowed | split("\n") | map(select(length > 0))) as $a
    | ($ids | split("\n") | map(select(length > 0))) as $i
    | ($routes | split("\n") | map(select(length > 0))) as $r
    | [ .[] | . as $v
        | {value: $v,
           class: (if ($a | index($v)) != null then "ALLOWED"
                   elif ($token != "" and ($v | contains($token))) or any($i[]; . as $id | $v | contains($id)) then "TOKEN_LEAK"
                   elif ($r | index($v)) != null then "CONTRACT_MISMATCH"
                   else "UNBOUNDED_LEAK" end)} ]' <<<"$observed"
}

# classify_crds <crds-json> <crd-release> <release-ns> <operator-version>
# Input: [{name, annotations, established}] of monitoring.coreos.com CRDs.
# Output: {state: PRESENT|ABSENT|PARTIAL, owned:[...], foreign:[...], problems:[...]}
classify_crds() {
  local kinds_json
  kinds_json="$(printf '%s\n' "${ACC_OPERATOR_KINDS[@]}" | jq -R . | jq -cs --arg g "$ACC_CRD_GROUP" 'map(. + "." + $g) | sort')"
  jq -c --arg rel "$2" --arg ns "$3" --arg ver "$4" --argjson expected "$kinds_json" '
    def owned: (.annotations["meta.helm.sh/release-name"] // "") == $rel
               and (.annotations["meta.helm.sh/release-namespace"] // "") == $ns;
    ([.[] | select(owned)]) as $o
    | ([.[] | select(owned | not)]) as $f
    | ($o | map(.name) | sort) as $on
    | ([ $o[] | select((.annotations["operator.prometheus.io/version"] // "MISSING") != $ver)
               | "\(.name): operator.prometheus.io/version=\(.annotations["operator.prometheus.io/version"] // "MISSING") != \($ver)" ]
       + [ $o[] | select(.established != true) | "\(.name): not Established" ]
       + [ ($expected - $on)[] as $m | select(($on | length) > 0) | "missing owned CRD \($m)" ]) as $problems
    | {owned: $on, foreign: ($f | map(.name) | sort), problems: $problems,
       state: (if ($on | length) == 0 then "ABSENT"
               elif $on == $expected and ($problems | length) == 0 then "PRESENT"
               else "PARTIAL" end)}' <<<"$1"
}

# K8s quantity helpers for jq (cpu -> millicores, memory -> bytes).
# shellcheck disable=SC2016 # a jq program: $-names are jq variables
ACC_JQ_QTY='
def qty_cpu: if . == null then null else (tostring) as $s
  | if ($s | endswith("m")) then ($s[:-1] | tonumber) else (($s | tonumber) * 1000) end end;
def qty_mem: if . == null then null else (tostring) as $s
  | ([["Ki",1024],["Mi",1048576],["Gi",1073741824],["Ti",1099511627776],["k",1000],["M",1000000],["G",1000000000],["T",1000000000000]]) as $u
  | (first($u[] | select(. as $x | $s | endswith($x[0]))) // null) as $m
  | if $m then (($s[:-($m[0] | length)] | tonumber) * $m[1]) else ($s | tonumber) end end;
'

# Controller list JSON (deploy/sts/ds items) -> declared footprint rows + totals.
declared_footprint() {
  jq -c "$ACC_JQ_QTY"'
    def res($c): {cpuRequest: ($c.resources.requests.cpu // null), memoryRequest: ($c.resources.requests.memory // null),
                  cpuLimit: ($c.resources.limits.cpu // null), memoryLimit: ($c.resources.limits.memory // null)};
    def sumf(f): (map(f // 0) | add) // 0;
    [ .items[]
      | (if .kind == "DaemonSet" then (.status.desiredNumberScheduled // 0) else (.spec.replicas // 1) end) as $rep
      | .spec.template.spec as $ps
      | [($ps.containers // [])[] | {name, init: false} + res(.)] as $cs
      | [($ps.initContainers // [])[] | {name, init: true} + res(.)] as $is
      | {kind, name: .metadata.name, replicas: $rep, containers: ($cs + $is),
         podEffective: {
           cpuRequestMillicores: ([($cs | sumf(.cpuRequest | qty_cpu)), ($is | map(.cpuRequest | qty_cpu // 0) | max // 0)] | max),
           memoryRequestBytes: ([($cs | sumf(.memoryRequest | qty_mem)), ($is | map(.memoryRequest | qty_mem // 0) | max // 0)] | max),
           cpuLimitMillicores: ([($cs | sumf(.cpuLimit | qty_cpu)), ($is | map(.cpuLimit | qty_cpu // 0) | max // 0)] | max),
           memoryLimitBytes: ([($cs | sumf(.memoryLimit | qty_mem)), ($is | map(.memoryLimit | qty_mem // 0) | max // 0)] | max)},
         unsetResources: [($cs + $is)[] | select(.cpuRequest == null or .memoryRequest == null or .cpuLimit == null or .memoryLimit == null) | .name]} ]
    | {workloads: ., totals: {
        cpuRequestMillicores: (map(.podEffective.cpuRequestMillicores * .replicas) | add // 0),
        memoryRequestBytes: (map(.podEffective.memoryRequestBytes * .replicas) | add // 0),
        cpuLimitMillicores: (map(.podEffective.cpuLimitMillicores * .replicas) | add // 0),
        memoryLimitBytes: (map(.podEffective.memoryLimitBytes * .replicas) | add // 0)}}'
}

# Static application-independence scan over the app Terraform directories.
# Prints one finding per line; empty output means clean.
app_static_independence_findings() {
  local dir f
  for dir in "$@"; do
    [[ -d "$dir" ]] || { printf 'missing application config directory %s\n' "$dir"; continue; }
    while IFS= read -r -d '' f; do
      # (a) no monitoring.coreos.com resource of any kind (typed or kubernetes_manifest).
      grep -nH -F "$ACC_CRD_GROUP" "$f" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|//)' \
        | sed 's/^/(a) monitoring.coreos.com reference: /' || true
      # (b) data sources: remote state / tfe_outputs, monitoring namespace, CRDs.
      awk -v file="$f" '
        function flush() {
          if (blk == "") return
          low = tolower(blk)
          if (dtype ~ /^(terraform_remote_state|tfe_outputs)$/)
            printf "(b) %s:%d: data \"%s\" (state dependency) is forbidden\n", file, start, dtype
          else if (low ~ /customresourcedefinition|apiextensions\.k8s\.io|monitoring\.coreos\.com/)
            printf "(b) %s:%d: data \"%s\" reads CRDs\n", file, start, dtype
          else if (blk ~ /"monitoring"/)
            printf "(b) %s:%d: data \"%s\" references the monitoring namespace\n", file, start, dtype
          blk = ""
        }
        /^[[:space:]]*data[[:space:]]+"[^"]+"/ && depth == 0 {
          dtype = $0; sub(/^[[:space:]]*data[[:space:]]+"/, "", dtype); sub(/".*/, "", dtype)
          start = NR; inblk = 1; blk = ""
        }
        {
          if (inblk) blk = blk $0 "\n"
          line = $0; gsub(/"[^"]*"/, "", line)
          o = gsub(/\{/, "{", line); c = gsub(/\}/, "}", line); depth += o - c
          if (inblk && depth == 0 && (o + c) > 0) { inblk = 0; flush() }
        }' "$f"
    done < <(find "$dir" -type d \( -name .terraform -o -name tests \) -prune -o -type f -print0 | sort -z)
  done
}

# Saved-plan JSON scan (maintainer-produced `show -json` output, read only).
# Fail-closed: prints one line per violation. No output means the plan is either
# zero-diff or its only resource changes are the allowed bootstrap-Job creates.
plan_json_findings() {
  local allowed
  allowed="$(printf '%s\n' "${ACC_APP_PLAN_ALLOWED_CREATES[@]}" | jq -R . | jq -cs .)"
  jq -r --arg g "$ACC_CRD_GROUP" --arg ns "$ACC_NS" --argjson allowed "$allowed" '
    def strs: [.. | strings];
    def acts: (.change.actions // []);
    if type != "object" or (.format_version | type) != "string"
       or (has("resource_changes") and (.resource_changes | type) != "array")
    then "plan JSON is not a saved-plan document (show -json output with format_version)"
    else
      (if .errored == true then "plan is errored" else empty end),
      (.resource_changes[]? | select(acts != ["no-op"])
        | select((.address | IN($allowed[])) == false or acts != ["create"])
        | "resource change not allowed: \(.address) [\(acts | join(","))]"),
      (.resource_changes[]? | select(strs | any(contains($g))) | "(a) plan resource \(.address) references \($g)"),
      (.output_changes // {} | to_entries[] | select((.value.actions // []) != ["no-op"])
        | "output change not allowed: \(.key) [\(.value.actions // [] | join(","))]"),
      (.deferred_changes[]? | "deferred change: \(.resource_change.address // "unknown")"),
      (.configuration.root_module | .. | objects | select(.mode? == "data")
        | if ((.type // "") | test("^(terraform_remote_state|tfe_outputs)$")) then "(b) plan data source \(.address) is a state dependency"
          elif (strs | any(contains($g) or test("customresourcedefinition"; "i"))) then "(b) plan data source \(.address) reads CRDs"
          elif (strs | any(. == $ns)) then "(b) plan data source \(.address) references the monitoring namespace"
          else empty end)
    end' "$1"
}

# Verdict of a finding-free saved plan: ZERO_DIFF or ALLOWED_BOOTSTRAP_JOB_CREATES.
plan_json_class() {
  jq -r 'if all(.resource_changes[]?; .change.actions == ["no-op"]) then "ZERO_DIFF" else "ALLOWED_BOOTSTRAP_JOB_CREATES" end' "$1"
}

# Action summary of a saved plan: counts per action set.
plan_json_actions() {
  jq -c '[.resource_changes[]? | .change.actions | join(",")] | group_by(.) | map({(.[0]): length}) | add // {}' "$1"
}

# HTTP status codes (one per line, blank lines ignored) -> {"<code>": count}.
status_counts() {
  jq -Rnc '[inputs | select(length > 0)] | group_by(.) | map({key: .[0], value: length}) | from_entries'
}

# footprint_headroom <working-set-max vector> <cpu-max vector> <declared footprint>
# -> per-container observed max vs declared limit. A pod belongs to the
# workload with the longest name that equals it or prefixes it with "-".
footprint_headroom() {
  jq -cn --argjson mm "$1" --argjson cm "$2" --argjson d "$3" "$ACC_JQ_QTY"'
    [ $mm[] | .metric as $m | (.value[1] | tonumber) as $ws
      | ([$d.workloads[] | select(.name as $n | ($m.pod | startswith($n + "-")) or $m.pod == $n)]
         | sort_by(.name | length) | last) as $w
      | (if $w then first($w.containers[] | select(.name == $m.container and (.init | not))) // null else null end) as $c
      | ([$cm[] | select(.metric.pod == $m.pod and .metric.container == $m.container) | .value[1] | tonumber][0] // null) as $cpu
      | (if $c and $c.cpuLimit then (($c.cpuLimit | qty_cpu) / 1000) else null end) as $cl
      | {pod: $m.pod, container: $m.container, workload: ($w.name // null), workingSetMaxBytes: $ws,
         memoryLimitBytes: (if $c and $c.memoryLimit then ($c.memoryLimit | qty_mem) else null end),
         memoryMaxToLimit: (if $c and $c.memoryLimit then ($ws / ($c.memoryLimit | qty_mem)) else null end),
         cpuMaxCores: $cpu, cpuLimitCores: $cl,
         cpuMaxToLimit: (if $cl and $cpu != null then ($cpu / $cl) else null end)} ]'
}

# storage_window <t0> <t1> <sample at t0> <sample at t1> -> Prometheus storage
# size and growth over the exact window. A sample is
# {blocksBytes, walBytes, headChunksBytes, totalBytes} (numbers or null).
storage_window() {
  jq -cn --argjson t0 "$1" --argjson t1 "$2" --argjson s0 "$3" --argjson s1 "$4" \
         --argjson short "$ACC_SHORT_WINDOW_SECONDS" --arg stmt "$ACC_SHORT_WINDOW_STATEMENT" '
    ($t1 - $t0) as $d
    | {t0: {epoch: $t0, utc: ($t0 | todate)}, t1: {epoch: $t1, utc: ($t1 | todate)}, durationSeconds: $d,
       atT0: $s0, atT1: $s1,
       growth: (if $s0.totalBytes == null or $s1.totalBytes == null or $d <= 0 then null
                else (($s1.totalBytes - $s0.totalBytes) as $g
                      | {deltaBytes: $g, bytesPerSecond: ($g / $d), bytesPerDay: ($g * 86400 / $d)}) end),
       shortWindow: ($d < $short),
       statement: (if $d < $short then $stmt else null end)}'
}

# volume_stats_observation <used vector> <capacity vector> <pv list> <namespace>
# kubelet volume stats of a hostPath- or local-backed PV (local-path) measure the
# host filesystem, not the claim. They are therefore an environment observation
# only and never Prometheus storage evidence (that comes from the TSDB metrics).
volume_stats_observation() {
  jq -cn --argjson u "$1" --argjson c "$2" --argjson pv "$3" --arg ns "$4" '
    [ $u[] | .metric.persistentvolumeclaim as $claim
      | (first($pv[] | select(.claim == ($ns + "/" + $claim))) // {pv: null, backing: "unknown"}) as $p
      | {pvc: $claim, pv: $p.pv, backing: $p.backing, usedBytes: (.value[1] | tonumber),
         capacityBytes: ([$c[] | select(.metric.persistentvolumeclaim == $claim) | .value[1] | tonumber][0] // null),
         reportsHostFilesystem: ($p.backing == "hostPath" or $p.backing == "local"),
         usedAsPrometheusStorageEvidence: false,
         interpretation: (if $p.backing == "hostPath" or $p.backing == "local"
                          then "host filesystem usage of the node path backing the PV; not the PVC or Prometheus size"
                          else "volume usage as reported by kubelet; environment observation only" end)} ]'
}

# --------------------------------------------------------------------------
# Cluster access (read-only guard) and port-forward
# --------------------------------------------------------------------------

kc() {
  # The verb is the first argument that is neither a flag nor a namespace value.
  local words=() skip=false a
  for a in "$@"; do
    if [[ "$skip" == true ]]; then skip=false; continue; fi
    case "$a" in
      -n|--namespace) skip=true ;;
      -*) ;;
      *) words+=("$a") ;;
    esac
  done
  case "${words[0]:-}" in
    get|version|api-resources) ;;
    auth) [[ "${words[1]:-}" == "can-i" ]] || { acc_err "read-only guard: refusing 'auth ${words[1]:-}'"; return 97; } ;;
    *) acc_err "read-only guard: refusing verb '${words[0]:-}'"; return 97 ;;
  esac
  kubectl --context "$ACC_KUBE_CONTEXT" "$@" # ro-guard:allowed
}

# pf_start <namespace> <svc/name> <remote-port> -> prints the local port.
pf_start() {
  local ns="$1" target="$2" rport="$3" log pid port i
  log="$(mktemp "$ACC_TMP/pf.XXXXXX")"
  kubectl --context "$ACC_KUBE_CONTEXT" -n "$ns" port-forward --address 127.0.0.1 "$target" ":$rport" >"$log" 2>&1 & # ro-guard:allowed
  pid=$!
  printf '%s\n' "$pid" >>"$ACC_TMP/pf.pids"
  for i in $(seq 1 150); do
    port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9][0-9]*\) .*/\1/p' "$log" | head -n1)"
    if [[ -n "$port" ]]; then printf '%s\n' "$port"; return 0; fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.2
  done
  acc_err "port-forward to $ns/$target:$rport failed: $(head -c 300 "$log")"
  return 1
}

pf_stop_all() {
  local pid
  [[ -f "$ACC_TMP/pf.pids" ]] || return 0
  while IFS= read -r pid; do kill "$pid" 2>/dev/null || true; done <"$ACC_TMP/pf.pids"
  : >"$ACC_TMP/pf.pids"
}

# Service port number by service name and port name.
svc_port() {
  kc -n "$1" get svc "$2" -o json | jq -er --arg p "$3" '.spec.ports[] | select(.name == $p) | .port'
}

prom_ensure() {
  [[ -n "${ACC_PROM_PORT:-}" ]] && return 0
  local svc="${ACC_RELEASE}-prometheus" port
  port="$(svc_port "$ACC_NS" "$svc" http-web)"
  ACC_PROM_PORT="$(pf_start "$ACC_NS" "svc/$svc" "$port")"
}

# prom_api <path> [curl --data-urlencode args...] -> JSON .data (fails unless status=success)
prom_api() {
  local path="$1"; shift
  prom_ensure
  curl -fsS --max-time 60 -G "http://127.0.0.1:${ACC_PROM_PORT}${path}" "$@" | jq -ce 'select(.status == "success") | .data'
}

# prom_query <expr> [unix-time] -> .data.result
prom_query() {
  local args=(--data-urlencode "query=$1")
  [[ -n "${2:-}" ]] && args+=(--data-urlencode "time=$2")
  prom_api /api/v1/query "${args[@]}" | jq -c '.result'
}

grafana_ensure() {
  [[ -n "${ACC_GF_PORT:-}" ]] && return 0
  local svc="${ACC_RELEASE}-grafana" port
  port="$(svc_port "$ACC_NS" "$svc" http-web)"
  ACC_GF_PORT="$(pf_start "$ACC_NS" "svc/$svc" "$port")"
}

# Load Grafana credentials from the Secret into 0600 files and build a curl
# config file. Values never appear on argv or stdout.
grafana_load_credentials() {
  [[ -s "$ACC_TMP/gf.curlrc" ]] && return 0
  local sec secret ukey pkey
  sec="$(contract_grafana_secret "$ACC_BASE_VALUES")"
  secret="$(jq -r .secret <<<"$sec")"; ukey="$(jq -r .userKey <<<"$sec")"; pkey="$(jq -r .passwordKey <<<"$sec")"
  kc -n "$ACC_NS" get secret "$secret" -o "go-template={{index .data \"$ukey\"}}" | base64 -d >"$ACC_TMP/gf.user"
  kc -n "$ACC_NS" get secret "$secret" -o "go-template={{index .data \"$pkey\"}}" | base64 -d >"$ACC_TMP/gf.pass"
  [[ -s "$ACC_TMP/gf.user" && -s "$ACC_TMP/gf.pass" ]] || { acc_err "Grafana Secret $secret has an empty key"; return 1; }
  {
    printf 'user = "'; curl_cfg_escape_file "$ACC_TMP/gf.user"; printf ':'; curl_cfg_escape_file "$ACC_TMP/gf.pass"; printf '"\n'
  } >"$ACC_TMP/gf.curlrc"
}

# grafana_get <path> [auth|noauth] -> writes body to stdout, http code to $ACC_TMP/gf.code
grafana_http() {
  local method="$1" path="$2" mode="$3" body="${4:-}" args=()
  grafana_ensure
  [[ "$mode" == auth ]] && { grafana_load_credentials; args+=(-K "$ACC_TMP/gf.curlrc"); }
  if [[ "$method" == POST ]]; then
    [[ "$path" == /api/ds/query* ]] || { acc_err "POST allowed only to /api/ds/query"; return 97; }
    args+=(-X POST -H 'Content-Type: application/json' --data-binary "@$body")
  fi
  curl -sS --max-time "$ACC_GF_TIMEOUT" "${args[@]}" -o "$ACC_TMP/gf.body" -w '%{http_code} %{redirect_url}' \
    "http://127.0.0.1:${ACC_GF_PORT}${path}" >"$ACC_TMP/gf.code"
  cat "$ACC_TMP/gf.body"
}

gf_code() { cut -d' ' -f1 <"$ACC_TMP/gf.code"; }
gf_redirect() { cut -d' ' -f2- <"$ACC_TMP/gf.code"; }

# Helm release record from the release Secret: only chart metadata and status
# are extracted; nothing else of the release is kept or printed.
helm_release_info() {
  local rel="$1" items latest
  items="$(kc -n "$ACC_NS" get secret -l "owner=helm,name=$rel" -o json)"
  latest="$(jq -r '[.items[] | {n: .metadata.name, v: (.metadata.labels.version | tonumber), s: .metadata.labels.status}] | max_by(.v) // empty | .n' <<<"$items")"
  if [[ -z "$latest" ]]; then
    jq -cn --arg r "$rel" '{release: $r, present: false}'
    return 0
  fi
  kc -n "$ACC_NS" get secret "$latest" -o jsonpath='{.data.release}' | base64 -d | base64 -d | gzip -dc \
    | jq -c --arg r "$rel" '{release: $r, present: true, revision: .version, status: .info.status,
                             chart: .chart.metadata.name, version: .chart.metadata.version, appVersion: .chart.metadata.appVersion}'
}

crd_list_json() {
  kc get crd -o json | jq -c --arg g "$ACC_CRD_GROUP" '[.items[] | select(.spec.group == $g)
    | {name: .metadata.name, uid: .metadata.uid, generation: .metadata.generation,
       labels: (.metadata.labels // {}),
       annotations: ((.metadata.annotations // {}) | del(.["kubectl.kubernetes.io/last-applied-configuration"])),
       established: ([.status.conditions[]? | select(.type == "Established") | .status == "True"] | any),
       spec: .spec}] | sort_by(.name)'
}

# Add specSha256 (sha256 of the canonical .spec) and drop the spec body.
# CRD specs are large: data moves through files/pipes, never through argv.
crd_with_hashes() {
  local list="$1" hashes
  hashes="$(jq -c '.[] | .spec' <<<"$list" | while IFS= read -r spec; do
    jq -cS . <<<"$spec" | sha256sum | cut -d' ' -f1
  done)"
  jq -c --rawfile h <(printf '%s\n' "$hashes") '($h | split("\n")) as $hs
    | [to_entries[] | (.value | del(.spec)) + {specSha256: $hs[.key]}]' <<<"$list"
}

# count_named <kind> <namespace|""> <name> -> 0/1, errors propagate.
count_named() {
  local nsargs=()
  [[ -n "$2" ]] && nsargs=(-n "$2")
  kc get "$1" "${nsargs[@]}" --field-selector "metadata.name=$3" -o json | jq '.items | length'
}

# CR counts per kind: {kind: {omnivise: n, foreign: n}}. OmniVise = in the
# monitoring namespace or labelled with the stack release.
operator_cr_counts() {
  local out="{}" kind items
  for kind in "${ACC_OPERATOR_KINDS[@]}"; do
    items="$(kc get "$kind.$ACC_CRD_GROUP" -A -o json)"
    out="$(jq -c --argjson a "$out" --arg k "$kind" --arg ns "$ACC_NS" --arg rel "$ACC_RELEASE" '
      ([.items[] | select(.metadata.namespace == $ns or (.metadata.labels.release // "") == $rel)] | length) as $o
      | $a + {($k): {omnivise: $o, foreign: ((.items | length) - $o),
                     objects: [.items[] | "\(.metadata.namespace)/\(.metadata.name)"]}}' <<<"$items")"
  done
  printf '%s\n' "$out"
}

# --------------------------------------------------------------------------
# Check bookkeeping
# --------------------------------------------------------------------------

fail() { printf '%s\n' "$*" >>"$ACC_CHECK_DIR/failures"; }
note() { printf '%s\n' "$*" >>"$ACC_CHECK_DIR/notes"; }
# warn: an observation recorded in the evidence that does not change the verdict.
warn() { printf '%s\n' "$*" >>"$ACC_CHECK_DIR/warnings"; }
# ev <key> <json> — store evidence data under .data.<key>
ev() {
  [[ -n "$2" ]] || { acc_err "empty evidence value for '$1'"; return 1; }
  printf '%s' "$2" >"$ACC_CHECK_DIR/data.$1.json"
  jq empty "$ACC_CHECK_DIR/data.$1.json"
}
ev_str() { jq -cn --arg v "$2" '$v' >"$ACC_CHECK_DIR/data.$1.json"; }

# run_check <name> — runs check_<name> in an isolated subshell with errexit on.
# The caller must not invoke this in a conditional context (`run_check || ...`
# would disable errexit inside the check); main captures $? with -e off.
# Returns 0 on PASS, 1 on FAIL. Leaves errexit off; the caller restores it.
run_check() {
  set +e
  local name="$1" fn status rc started
  fn="check_${name//-/_}"
  ACC_CHECK_DIR="$ACC_TMP/check.$name"
  rm -rf "$ACC_CHECK_DIR" && mkdir -p "$ACC_CHECK_DIR" || return 1
  : >"$ACC_CHECK_DIR/failures"; : >"$ACC_CHECK_DIR/notes"; : >"$ACC_CHECK_DIR/warnings"
  started="$(now_utc)"
  ( set -euo pipefail; "$fn" ) 2>"$ACC_CHECK_DIR/stderr"
  rc=$?
  pf_stop_all
  if [[ "$rc" -ne 0 ]]; then
    fail "ERROR: check aborted (exit $rc): $(tail -n 3 "$ACC_CHECK_DIR/stderr" | tr '\n' ' ' | cut -c1-400)"
  fi
  if [[ -s "$ACC_CHECK_DIR/failures" ]]; then status=FAIL; else status=PASS; fi
  if ! write_check_evidence "$name" "$status" "$started"; then
    status=FAIL
    fail "ERROR: evidence for $name could not be written"
  fi
  printf 'CHECK %-26s %s\n' "$name" "$status"
  if [[ "$status" == FAIL ]]; then sed 's/^/  - /' "$ACC_CHECK_DIR/failures"; fi
  if [[ -s "$ACC_CHECK_DIR/warnings" ]]; then sed 's/^/  ! WARNING: /' "$ACC_CHECK_DIR/warnings"; fi
  if [[ -s "$ACC_CHECK_DIR/notes" ]]; then sed 's/^/  · /' "$ACC_CHECK_DIR/notes"; fi
  if [[ "$status" == PASS ]]; then return 0; fi
  return 1
}

write_check_evidence() {
  local name="$1" status="$2" started="$3" f key
  for f in "$ACC_CHECK_DIR"/data.*.json; do
    [[ -e "$f" ]] || continue
    key="${f##*/data.}"; key="${key%.json}"
    jq -c --arg k "$key" '{($k): .}' "$f"
  done | jq -cs 'add // {}' >"$ACC_CHECK_DIR/merged.json" || return 1
  jq -n --arg check "$name" --arg status "$status" --arg started "$started" --arg finished "$(now_utc)" \
        --argjson identity "$ACC_IDENTITY" --slurpfile d "$ACC_CHECK_DIR/merged.json" \
        --rawfile failures "$ACC_CHECK_DIR/failures" --rawfile notes "$ACC_CHECK_DIR/notes" \
        --rawfile warnings "$ACC_CHECK_DIR/warnings" '
    {check: $check, status: $status, startedAt: $started, finishedAt: $finished, identity: $identity,
     failures: ($failures | split("\n") | map(select(length > 0))),
     warnings: ($warnings | split("\n") | map(select(length > 0))),
     notes: ($notes | split("\n") | map(select(length > 0))), data: $d[0]}' \
    >"$ACC_EVIDENCE_DIR/$name.json"
}

# --------------------------------------------------------------------------
# Shared live assertions
# --------------------------------------------------------------------------

# crd_eval <expect: any|present|absent>
crd_eval() {
  local expect="$1" list hashed cls ver
  ver="$(contract_versions | jq -r '.crds.appVersion | ltrimstr("v")')"
  list="$(crd_list_json)"
  hashed="$(crd_with_hashes "$list")"
  ev crds "$hashed"
  if [[ "$ACC_MODE" == owned ]]; then
    cls="$(classify_crds "$hashed" "$ACC_CRD_RELEASE" "$ACC_NS" "$ver")"
    ev crdClassification "$cls"
    local state; state="$(jq -r .state <<<"$cls")"
    note "OWNED CRD state: $state (owned $(jq '.owned | length' <<<"$cls"), foreign $(jq '.foreign | length' <<<"$cls"))"
    jq -r '.problems[]' <<<"$cls" | while IFS= read -r p; do fail "CRD: $p"; done
    [[ "$state" == PARTIAL ]] && fail "CRD: partial OmniVise-owned CRD set (neither all 10 nor none)"
    [[ "$(jq '.foreign | length' <<<"$cls")" -eq 0 ]] \
      || fail "CRD: foreign $ACC_CRD_GROUP CRDs present ($(jq -r '.foreign | join(",")' <<<"$cls")); OWNED mode no longer matches the observable state, re-run the ownership gate"
    case "$expect" in
      present) [[ "$state" == PRESENT ]] || fail "CRD: expected all 10 OmniVise-owned CRDs, state is $state" ;;
      absent) [[ "$state" == ABSENT ]] || fail "CRD: expected no OmniVise-owned CRD, state is $state" ;;
    esac
  else
    [[ -n "$ACC_CRD_SNAPSHOT" && -f "$ACC_CRD_SNAPSHOT" ]] || { fail "EXTERNAL mode requires --crd-snapshot <I3 gate snapshot JSON>"; return 0; }
    local diff
    diff="$(jq -c --slurpfile s "$ACC_CRD_SNAPSHOT" --arg rel "$ACC_CRD_RELEASE" '
      def key: {name, uid, generation, labels, annotations, specSha256};
      (map(key) | sort_by(.name)) as $live
      | ($s[0].crds | map(key) | sort_by(.name)) as $snap
      | {equal: ($live == $snap), liveNames: ($live | map(.name)), snapshotNames: ($snap | map(.name)),
         changed: [ $snap[] as $x | ($live[] | select(.name == $x.name)) as $y | select($x != $y) | $x.name ],
         ownedByOmnivise: [ .[] | select((.annotations["meta.helm.sh/release-name"] // "") == $rel) | .name ]}' <<<"$hashed")"
    ev externalCrdComparison "$diff"
    [[ "$(jq '.snapshotNames | length' <<<"$diff")" -gt 0 ]] || fail "CRD: snapshot lists no CRDs; EXTERNAL needs the I3 snapshot"
    [[ "$(jq '.equal' <<<"$diff")" == true ]] || fail "CRD: external CRDs differ from the I3 snapshot: $(jq -c '{changed, liveNames, snapshotNames}' <<<"$diff")"
    [[ "$(jq '.ownedByOmnivise | length' <<<"$diff")" -eq 0 ]] || fail "CRD: CRDs annotated as OmniVise-owned in EXTERNAL mode"
    local crdrel; crdrel="$(helm_release_info "$ACC_CRD_RELEASE")"
    [[ "$(jq .present <<<"$crdrel")" == false ]] || fail "CRD: a CRD release exists in EXTERNAL mode"
    local fcc; fcc="$(operator_cr_counts)"
    ev foreignCrCounts "$fcc"
  fi
}

# Stack (monitoring root) fully absent; platform objects present.
assert_stack_absent() {
  local rel obj n
  rel="$(helm_release_info "$ACC_RELEASE")"
  ev stackRelease "$rel"
  [[ "$(jq .present <<<"$rel")" == false ]] || fail "stack release $ACC_RELEASE still has release records"
  for obj in deployments statefulsets daemonsets pods services configmaps; do
    n="$(kc -n "$ACC_NS" get "$obj" -o json | jq --arg rel "$ACC_RELEASE" \
      '[.items[] | select((.metadata.labels["app.kubernetes.io/instance"] // "" | startswith($rel)) or (.metadata.labels.release // "") == $rel)] | length')"
    [[ "$n" -eq 0 ]] || fail "$n stack-owned $obj remain in $ACC_NS"
  done
  n="$(kc -n "$ACC_NS" get pods -o json | jq '.items | length')"
  [[ "$n" -eq 0 ]] || fail "$n pods remain in $ACC_NS"
  n="$(kc get clusterroles,clusterrolebindings -o json | jq --arg rel "$ACC_RELEASE" '[.items[] | select(.metadata.name | startswith($rel + "-"))] | length')"
  [[ "$n" -eq 0 ]] || fail "$n stack ClusterRoles/ClusterRoleBindings remain"
  n="$(count_named services kube-system "${ACC_RELEASE}-coredns")"
  [[ "$n" -eq 0 ]] || fail "chart-rendered kube-system/${ACC_RELEASE}-coredns Service remains"
  # Operator-created, no owner reference: recorded only. Its cleanup is a
  # conditional, separately gated safeguard (docs/monitoring-homelab.md), not
  # part of the mandatory teardown proof.
  n="$(count_named services kube-system "${ACC_RELEASE}-kubelet")"
  ev kubeletServiceRemains "$( [[ "$n" -eq 1 ]] && echo true || echo false)"
  note "kube-system/${ACC_RELEASE}-kubelet Service present: $n (recorded only; conditional safeguard)"
}

assert_platform_objects() {
  local nsn rq lr
  nsn="$(count_named namespaces "" "$ACC_NS")"
  rq="$(kc -n "$ACC_NS" get resourcequota -o json | jq -c '[.items[].metadata.name]')"
  lr="$(kc -n "$ACC_NS" get limitrange -o json | jq -c '[.items[].metadata.name]')"
  ev platformObjects "$(jq -cn --argjson ns "$nsn" --argjson rq "$rq" --argjson lr "$lr" '{namespace: ($ns == 1), resourceQuotas: $rq, limitRanges: $lr}')"
  [[ "$nsn" -eq 1 ]] || fail "platform namespace $ACC_NS is missing"
  [[ "$(jq length <<<"$rq")" -gt 0 ]] || fail "platform ResourceQuota missing in $ACC_NS"
  [[ "$(jq length <<<"$lr")" -gt 0 ]] || fail "platform LimitRange missing in $ACC_NS"
}

prometheus_pvcs() {
  kc -n "$ACC_NS" get pvc -l "operator.prometheus.io/name=${ACC_RELEASE}-prometheus" -o json \
    | jq -c '[.items[] | {name: .metadata.name, phase: .status.phase, request: .spec.resources.requests.storage,
                          capacity: .status.capacity.storage, storageClass: .spec.storageClassName, accessModes: .spec.accessModes}]'
}

# Grafana Secret presence and key non-emptiness, without values.
grafana_secret_state() {
  local sec secret n
  sec="$(contract_grafana_secret "$ACC_BASE_VALUES")"; secret="$(jq -r .secret <<<"$sec")"
  n="$(count_named secrets "$ACC_NS" "$secret")"
  if [[ "$n" -eq 0 ]]; then jq -cn --arg s "$secret" '{secret: $s, present: false}'; return 0; fi
  kc -n "$ACC_NS" get secret "$secret" -o json \
    | jq -c --arg s "$secret" --argjson c "$sec" '{secret: $s, present: true,
        keys: (.data // {} | with_entries(.value = ((.value // "") | length > 0))),
        requiredKeysNonEmpty: (((.data // {})[$c.userKey] // "") != "" and ((.data // {})[$c.passwordKey] // "") != "")}'
}

# Application health: pods Ready, controllers available, backend /health 200.
assert_app_healthy() {
  local scrape ns pods ctrl svc port lport code
  scrape="$(contract_backend_scrape "$ACC_BASE_VALUES")"
  ns="$(jq -r .namespace <<<"$scrape")"
  pods="$(kc -n "$ns" get pods -o json | jq -c '[.items[] | select(.status.phase != "Succeeded")
      | {name: .metadata.name, phase: .status.phase,
         ready: ([.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any)}]')"
  ctrl="$(kc -n "$ns" get deployments,statefulsets -o json | jq -c '[.items[]
      | {kind, name: .metadata.name, desired: (.spec.replicas // 1),
         ready: (.status.readyReplicas // 0), available: (.status.availableReplicas // .status.readyReplicas // 0)}]')"
  ev appWorkloads "$(jq -cn --arg ns "$ns" --argjson p "$pods" --argjson c "$ctrl" '{namespace: $ns, pods: $p, controllers: $c}')"
  [[ "$(jq length <<<"$pods")" -gt 0 ]] || fail "application namespace $ns has no running pods"
  jq -r '.[] | select(.ready | not) | "application pod \(.name) not Ready (\(.phase))"' <<<"$pods" | while IFS= read -r l; do fail "$l"; done
  jq -r '.[] | select(.ready < .desired or .available < .desired) | "application \(.kind) \(.name) ready \(.ready)/\(.desired)"' <<<"$ctrl" | while IFS= read -r l; do fail "$l"; done
  svc="$(backend_service "$scrape")" || { fail "backend Service matching the scrape selector not found (exactly one required)"; return 0; }
  port="$(svc_port "$ns" "$svc" "$(jq -r .port <<<"$scrape")")"
  lport="$(pf_start "$ns" "svc/$svc" "$port")"
  code="$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' "http://127.0.0.1:$lport/health")"
  ev backendHealth "$(jq -cn --arg c "$code" '{path: "/health", httpCode: $c}')"
  [[ "$code" == 200 ]] || fail "backend /health returned HTTP $code"
}

backend_service() {
  local scrape="$1" ns sel
  ns="$(jq -r .namespace <<<"$scrape")"
  sel="$(jq -r '.selector | to_entries | map("\(.key)=\(.value)") | join(",")' <<<"$scrape")"
  kc -n "$ns" get svc -l "$sel" -o json | jq -er --arg p "$(jq -r .port <<<"$scrape")" \
    '[.items[] | select(any(.spec.ports[]; .name == $p))] | select(length == 1) | .[0].metadata.name'
}

# --------------------------------------------------------------------------
# Checks
# --------------------------------------------------------------------------

check_preflight() {
  local t missing=() ctxver rel crdrel cv
  for t in 'kubectl' 'jq' 'curl' 'base64' 'gzip' 'sha256sum' 'git' 'awk' 'sed' 'find' 'realpath' 'od' 'shred'; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  [[ -x "$(tool yq)" ]] || missing+=("yq (run monitoring/scripts/install-tools.sh)")
  [[ "${#missing[@]}" -eq 0 ]] || fail "missing tools: ${missing[*]}"

  local selfcheck
  if selfcheck="$(harness_self_check "$ACC_SCRIPT_PATH")"; then
    note "harness self-check: no Terraform invocation; cluster access only through the read-only guard"
  else
    fail "harness self-check failed: $selfcheck"
  fi

  ctxver="$(kc version -o json | jq -c '{server: .serverVersion.gitVersion, client: .clientVersion.gitVersion}')"
  ev cluster "$(jq -c --arg ctx "$ACC_KUBE_CONTEXT" '. + {context: $ctx}' <<<"$ctxver")"
  [[ "$ACC_DIRTY" == false || "$ACC_ALLOW_DIRTY" == true ]] \
    || fail "working tree is dirty; an accepted run needs a clean, recorded SHA (use --allow-dirty only for dry runs)"
  [[ "$ACC_DIRTY" == false ]] || note "dirty working tree: this run is NOT eligible as the accepted run"

  cv="$(contract_versions)"
  ev contractVersions "$cv"
  rel="$(helm_release_info "$ACC_RELEASE")"
  crdrel="$(helm_release_info "$ACC_CRD_RELEASE")"
  ev releases "$(jq -cn --argjson a "$rel" --argjson b "$crdrel" '[$a, $b]')"
  if [[ "$(jq .present <<<"$rel")" == true ]]; then
    [[ "$(jq -r .status <<<"$rel")" == deployed ]] || fail "release $ACC_RELEASE status $(jq -r .status <<<"$rel")"
    [[ "$(jq -r .chart <<<"$rel")" == "$(jq -r .stack.chart <<<"$cv")" && "$(jq -r .version <<<"$rel")" == "$(jq -r .stack.version <<<"$cv")" ]] \
      || fail "release $ACC_RELEASE chart $(jq -r '"\(.chart)-\(.version)"' <<<"$rel") != contract $(jq -r '"\(.stack.chart)-\(.stack.version)"' <<<"$cv")"
  fi
  if [[ "$(jq .present <<<"$crdrel")" == true ]]; then
    [[ "$ACC_MODE" == owned ]] || fail "CRD release $ACC_CRD_RELEASE exists in EXTERNAL mode"
    [[ "$(jq -r .status <<<"$crdrel")" == deployed ]] || fail "release $ACC_CRD_RELEASE status $(jq -r .status <<<"$crdrel")"
    [[ "$(jq -r .version <<<"$crdrel")" == "$(jq -r .crds.version <<<"$cv")" ]] \
      || fail "release $ACC_CRD_RELEASE version $(jq -r .version <<<"$crdrel") != contract $(jq -r .crds.version <<<"$cv")"
  fi

  local scrape appns
  scrape="$(contract_backend_scrape "$ACC_BASE_VALUES")"; appns="$(jq -r .namespace <<<"$scrape")"
  local monpods apppods images
  monpods="$(kc -n "$ACC_NS" get pods -o json)"; apppods="$(kc -n "$appns" get pods -o json)"
  images="$(printf '%s\n%s\n' "$monpods" "$apppods" | jq -cs '[.[].items[]
      | .metadata.namespace as $ns | .metadata.name as $p
      | (.status.containerStatuses // [])[] | {namespace: $ns, pod: $p, container: .name, image, imageID}] | sort_by(.namespace, .pod, .container)')"
  ev images "$images"

  # Mode vs observable state (CRDs). Any consistent state passes here.
  crd_eval any
}

check_crd_state() { crd_eval "${ACC_CRD_EXPECT:-any}"; }

check_pods() {
  local rel pods ctrl pvc
  rel="$(helm_release_info "$ACC_RELEASE")"
  ev stackRelease "$rel"
  [[ "$(jq -r '.status // "absent"' <<<"$rel")" == deployed ]] || fail "release $ACC_RELEASE is not deployed ($(jq -r '.status // "absent"' <<<"$rel"))"
  pods="$(kc -n "$ACC_NS" get pods -o json | jq -c '[.items[] | {name: .metadata.name, phase: .status.phase,
      ready: ([.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any),
      containers: [(.status.containerStatuses // [])[] | {name, ready, restartCount,
                    lastTerminated: (.lastState.terminated.reason // null)}]}]')"
  ev pods "$pods"
  [[ "$(jq length <<<"$pods")" -gt 0 ]] || fail "no pods in $ACC_NS"
  jq -r '.[] | select(.ready | not) | "pod \(.name) not Ready (phase \(.phase); \([.containers[] | select(.ready | not) | "\(.name) restarts=\(.restartCount) last=\(.lastTerminated)"] | join("; ")))"' <<<"$pods" \
    | while IFS= read -r l; do fail "$l"; done
  # Restarts and OOM kills are recorded, not judged: the criterion is Ready pods.
  jq -r '.[] | .name as $p | .containers[] | select(.restartCount > 0) | "pod \($p) container \(.name): restartCount=\(.restartCount) lastTerminated=\(.lastTerminated)"' <<<"$pods" \
    | while IFS= read -r l; do warn "$l"; done
  ctrl="$(kc -n "$ACC_NS" get deployments,statefulsets,daemonsets -o json | jq -c '[.items[] | {kind, name: .metadata.name,
      desired: (if .kind == "DaemonSet" then .status.desiredNumberScheduled else (.spec.replicas // 1) end),
      ready: (if .kind == "DaemonSet" then .status.numberReady else (.status.readyReplicas // 0) end)}]')"
  ev controllers "$ctrl"
  jq -r '.[] | select(.ready < .desired) | "\(.kind) \(.name) ready \(.ready)/\(.desired)"' <<<"$ctrl" | while IFS= read -r l; do fail "$l"; done
  pvc="$(prometheus_pvcs)"
  ev prometheusPvc "$pvc"
  [[ "$(jq length <<<"$pvc")" -eq 1 ]] || fail "expected exactly 1 Prometheus PVC, found $(jq length <<<"$pvc")"
  [[ "$(jq -r '.[0].phase // "none"' <<<"$pvc")" == Bound ]] || fail "Prometheus PVC not Bound"
}

check_targets() {
  prom_ensure
  local enabled disabled targets jobs_up down sms
  enabled="$(contract_enabled_jobs "$ACC_TARGETS_FILE" "$ACC_ENV")"
  disabled="$(contract_disabled_jobs "$ACC_TARGETS_FILE" "$ACC_ENV")"
  targets="$(prom_api /api/v1/targets --data-urlencode state=active | jq -c '[.activeTargets[] | {job: .labels.job, instance: .labels.instance, health, lastError, scrapePool}]')"
  ev activeTargets "$targets"
  jq -r --argjson e "$enabled" '$e[].job' <<<'null' | while IFS= read -r job; do
    local n bad
    n="$(jq --arg j "$job" '[.[] | select(.job == $j)] | length' <<<"$targets")"
    bad="$(jq -r --arg j "$job" '[.[] | select(.job == $j and .health != "up") | "\(.instance) health=\(.health) \(.lastError)"] | join("; ")' <<<"$targets")"
    [[ "$n" -gt 0 ]] || fail "expected job $job has no active target"
    [[ -z "$bad" ]] || fail "job $job not up: $bad"
  done
  jq -r --argjson e "$enabled" '[.[] | .job] | unique | map(select(. as $j | ($e | map(.job) | index($j)) == null)) | .[]' <<<"$targets" \
    | while IFS= read -r j; do fail "unexpected scrape job '$j' (not in expected-targets.yaml)"; done
  down="$(prom_query 'up == 0')"
  ev upEqualsZero "$down"
  [[ "$(jq length <<<"$down")" -eq 0 ]] || fail "up==0 rows: $(jq -c '[.[] | .metric | "\(.job)/\(.instance)"]' <<<"$down")"
  jobs_up="$(prom_query 'count by (job) (up == 1)' | jq -c '[.[] | {job: .metric.job, up: (.value[1] | tonumber)}] | sort_by(.job)')"
  ev upByJob "$jobs_up"
  jq -r --argjson e "$enabled" '$e[].job' <<<'null' | while IFS= read -r job; do
    [[ "$(jq --arg j "$job" 'any(.[]; .job == $j)' <<<"$jobs_up")" == true ]] || fail "no up==1 sample for job $job"
  done
  sms="$(kc get servicemonitors."$ACC_CRD_GROUP" -A -o json | jq -c '[.items[] | "\(.metadata.namespace)/\(.metadata.name)"] | sort')"
  ev serviceMonitors "$sms"
  jq -r --argjson e "$enabled" --arg ns "$ACC_NS" '($e | map("\($ns)/\(.serviceMonitor)") | sort) as $want
      | if . == $want then empty else "ServiceMonitor set differs from contract: live \(.) vs expected \($want)" end' <<<"$sms" \
    | while IFS= read -r l; do fail "$l"; done
  jq -r '.[] | "\(.job)\t\(.serviceMonitorPattern // "")"' <<<"$disabled" | while IFS=$'\t' read -r job pat; do
    if jq -e --arg j "$job" 'any(.[]; .job == $j)' <<<"$targets" >/dev/null; then fail "disabled job $job has active targets"; fi
    if [[ -n "$pat" ]] && jq -e --arg p "$pat" 'any(.[]; test($p))' <<<"$sms" >/dev/null; then fail "disabled job $job has a ServiceMonitor matching $pat"; fi
    note "disabled job $job: no ServiceMonitor, no active target"
  done
}

check_backend_metrics() {
  prom_ensure
  local specs labels results="[]" kind name q n
  specs="$(contract_backend_metric_specs "$ACC_BACKEND_METRICS_DOC")" || { fail "cannot parse the metric contract in docs/backend-metrics.md"; return 0; }
  while read -r kind name; do
    if [[ "$kind" == prefix ]]; then q="count({__name__=~\"${name}.+\",job=\"backend\"})"; else q="count({__name__=\"${name}\",job=\"backend\"})"; fi
    n="$(prom_query "$q" | jq -r '.[0].value[1] // "0"')"
    results="$(jq -c --arg k "$kind" --arg m "$name" --arg n "$n" '. + [{kind: $k, metric: $m, series: ($n | tonumber)}]' <<<"$results")"
    [[ "$n" != 0 ]] || fail "contract metric ${kind} ${name} has no series for job=backend"
  done <<<"$specs"
  ev metricSeries "$results"
  labels="$(contract_backend_http_labels "$ACC_BACKEND_METRICS_DOC")" || { fail "cannot parse the HTTP label contract"; return 0; }
  local base; base="$(awk '$1 == "exact" && $2 ~ /_count$/ {print $2; exit}' <<<"$specs")"
  while IFS= read -r l; do
    n="$(prom_query "count(${base}{job=\"backend\",${l}!=\"\"})" | jq -r '.[0].value[1] // "0"')"
    [[ "$n" != 0 ]] || fail "label $l missing on ${base}"
  done <<<"$labels"
  ev httpLabels "$(jq -R . <<<"$labels" | jq -cs .)"
}

# Light GET traffic to the backend for rate()-based panels.
backend_light_load() {
  local base="$1" seconds="$2" end i=0
  end=$(( $(date +%s) + seconds ))
  while [[ "$(date +%s)" -lt "$end" ]]; do
    i=$((i + 1))
    curl -s -o /dev/null --max-time 5 "$base/api/devices" || true
    curl -s -o /dev/null --max-time 5 "$base/health" || true
    curl -s -o /dev/null --max-time 5 "$base/acceptance-light-load-$i" || true
    sleep 1
  done
}

check_cardinality() {
  prom_ensure
  local scrape ns svc port lport base token templates allowed ids routes before after codes="" i id
  templates="$(contract_uri_templates "$ACC_BACKEND_METRICS_DOC")" || { fail "no route templates parsed from docs/backend-metrics.md (fail-closed)"; return 0; }
  allowed="$ACC_CHECK_DIR/allowed"
  { printf '%s\n' "$templates"; contract_uri_fallbacks "$ACC_BACKEND_METRICS_DOC" || { fail "no fallback uri value parsed (fail-closed)"; return 0; }; } >"$allowed"
  ev declaredUriSet "$(jq -R . <"$allowed" | jq -cs .)"
  scrape="$(contract_backend_scrape "$ACC_BASE_VALUES")"; ns="$(jq -r .namespace <<<"$scrape")"
  svc="$(backend_service "$scrape")"; port="$(svc_port "$ns" "$svc" "$(jq -r .port <<<"$scrape")")"
  lport="$(pf_start "$ns" "svc/$svc" "$port")"; base="http://127.0.0.1:$lport"
  token="acc147$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')"
  ids="$ACC_CHECK_DIR/ids"
  curl -fsS --max-time 15 "$base/api/devices" | jq -r '.[].deviceId' >"$ids"
  [[ -s "$ids" ]] || { fail "no real device IDs from /api/devices"; return 0; }
  mapfile -t real <"$ids"
  before="$(prom_api /api/v1/label/uri/values | jq -c 'sort')"
  local nf_q nf_before fallback
  fallback="$(contract_uri_fallbacks "$ACC_BACKEND_METRICS_DOC" | head -n1)"
  nf_q="sum(jetty_server_requests_seconds_count{job=\"backend\",uri=\"${fallback}\"})"
  nf_before="$(prom_query "$nf_q" | jq -r '.[0].value[1] // "0"')"
  # unmatched counts 404s for paths that match no route (they must land on the fallback).
  local sent=0 unmatched=0 code
  req() { code="$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' "$base$1" || echo 000)"; codes+="$code"$'\n'; sent=$((sent + 1)); }
  for i in $(seq 1 30); do
    id="${real[$(( (i - 1) % ${#real[@]} ))]}"
    req "/api/devices/$id?${token}q$i=$RANDOM"
    req "/api/devices/${token}d$i$RANDOM"
  done
  for i in $(seq 1 50); do
    case $((i % 3)) in
      0) req "/${token}p$i/$RANDOM" ;;
      1) req "/api/${token}x$i" ;;
      2) req "/api/devices/${token}n$i/extra$RANDOM" ;;
    esac
    [[ "$code" != 404 ]] || unmatched=$((unmatched + 1))
  done
  for i in $(seq 1 10); do
    id="${real[$(( (i - 1) % ${#real[@]} ))]}"
    req "/api/sensors/latest?deviceId=$id&${token}k$i=$RANDOM"
    req "/api/alerts?state=${token}s$i"
    req "/api/alerts/active?${token}a$i=1"
    req "/api/alerts/rules?${token}r$i=1"
    req "/health?${token}h$i=1"
  done
  [[ "$(grep -c '^000$' <<<"$codes" || true)" -eq 0 ]] || fail "backend connection failures during load"
  local interval wait
  interval="$(duration_seconds "$(contract_scrape_interval "$ACC_BASE_VALUES")")"; wait=$((interval * 2 + 10))
  acc_info "cardinality: $sent requests sent; waiting ${wait}s (2 scrape intervals) for Prometheus"
  sleep "$wait"
  after="$(prom_api /api/v1/label/uri/values | jq -c 'sort')"
  local nf_after; nf_after="$(prom_query "$nf_q" | jq -r '.[0].value[1] // "0"')"
  routes="$ACC_CHECK_DIR/routes"; backend_registered_routes "$ACC_BACKEND_SRC" >"$routes"
  local cls; cls="$(classify_uri_values "$allowed" "$after" "$token" "$ids" "$routes")"
  ev load "$(jq -cn --arg t "$token" --argjson s "$sent" --argjson nf "$unmatched" --argjson c "$(status_counts <<<"$codes")" \
      --argjson b "$before" --argjson a "$after" --arg nb "$nf_before" --arg na "$nf_after" \
      '{token: $t, requests: $s, unmatchedPath404s: $nf, statusCounts: $c, uriValuesBefore: $b, uriValuesAfter: $a,
        fallbackCounterBefore: ($nb | tonumber), fallbackCounterAfter: ($na | tonumber)}')"
  ev uriClassification "$cls"
  [[ "$unmatched" -gt 0 ]] || fail "no unmatched-path request returned 404; the load did not exercise the fallback"
  [[ "$(awk -v a="$nf_after" -v b="$nf_before" -v n="$unmatched" 'BEGIN { print ((a - b) >= n) ? 1 : 0 }')" == 1 ]] \
    || fail "fallback uri=\"$fallback\" counter grew by less than the $unmatched unmatched-path 404s sent ($nf_before -> $nf_after): the load was not observed"
  jq -r '.[] | select(.class != "ALLOWED") | "\(.class): uri=\"\(.value)\"" +
      (if .class == "CONTRACT_MISMATCH" then " is a backend route missing from the declared template set in docs/backend-metrics.md (contract defect, owner #144)" else "" end)' <<<"$cls" \
    | while IFS= read -r l; do fail "$l"; done
}

# grafana_timed <GET|POST> <path> [body-file] -> prints "<curl-exit> <elapsed-ms>".
# Authenticated, single attempt (no retry). Response body in $ACC_TMP/gf.body,
# "<http-code> <redirect>" in $ACC_TMP/gf.code, curl's error text in
# $ACC_TMP/gf.err. A curl failure (timeout, connection error) is returned to the
# caller as data instead of aborting the check, so the caller records it as a
# FAIL with its context and carries on.
grafana_timed() {
  local method="$1" path="$2" body="${3:-}" args=() start end rc=0
  grafana_ensure
  grafana_load_credentials
  args+=(-K "$ACC_TMP/gf.curlrc")
  if [[ "$method" == POST ]]; then
    [[ "$path" == /api/ds/query* ]] || { acc_err "POST allowed only to /api/ds/query"; return 97; }
    args+=(-X POST -H 'Content-Type: application/json' --data-binary "@$body")
  fi
  : >"$ACC_TMP/gf.body"; : >"$ACC_TMP/gf.err"
  start="$(date +%s%3N)"
  curl -sS --max-time "$ACC_GF_TIMEOUT" "${args[@]}" -o "$ACC_TMP/gf.body" -w '%{http_code} %{redirect_url}' \
    "http://127.0.0.1:${ACC_GF_PORT}${path}" >"$ACC_TMP/gf.code" 2>"$ACC_TMP/gf.err" || rc=$?
  end="$(date +%s%3N)"
  printf '%s %s\n' "$rc" "$((end - start))"
}

# Last curl error line of grafana_timed (empty when curl succeeded).
gf_err() { tail -n 1 "$ACC_TMP/gf.err" | tr -d '\r' | cut -c1-300; }

# panel_outcome <refId> <curl-exit> <http-code> <response-file> -> outcome
# NONEMPTY | EMPTY | ERROR:<reason>. A transport error or non-200 is an ERROR.
panel_outcome() {
  local refid="$1" rc="$2" code="$3" resp="$4"
  if [[ "$rc" -ne 0 ]]; then printf 'ERROR:curl exit %s\n' "$rc"; return 0; fi
  if ! jq empty "$resp" 2>/dev/null; then printf 'ERROR:HTTP %s, non-JSON response\n' "$code"; return 0; fi
  jq -r --arg r "$refid" --arg c "$code" '
    if $c != "200" then "ERROR:HTTP " + $c
    elif .results[$r].error then "ERROR:" + .results[$r].error
    elif ([.results[$r].frames[]?.data.values[1:][]? | length] | any(. > 0)) then "NONEMPTY"
    else "EMPTY" end' "$resp"
}

check_dashboards() {
  grafana_ensure
  grafana_load_credentials
  local repo exc dsuid scrape ns svc port lport
  repo="$(contract_dashboards "$ACC_DASHBOARDS_DIR")"
  exc="$(contract_panel_exceptions "$ACC_EXCEPTIONS_FILE")" || { fail "empty-panel exception file missing or malformed: ${ACC_EXCEPTIONS_FILE#"$ACC_REPO_ROOT"/}"; return 0; }
  ev exceptions "$exc"
  jq -r --argjson r "$repo" '.[] | . as $x | select(([$r[] | select(.uid == $x.dashboardUid) | .targets[] | select(.panel == $x.panelTitle and .refId == $x.refId)] | length) == 0)
      | "stale exception: \(.dashboardUid) / \(.panelTitle) / \(.refId) matches no repository panel"' <<<"$exc" | while IFS= read -r l; do fail "$l"; done

  local timed rc ms code
  timed="$(grafana_timed GET /api/datasources)"; rc="${timed%% *}"; ms="${timed##* }"; code="$(gf_code)"
  ev datasourceListing "$(jq -cn --argjson rc "$rc" --argjson ms "$ms" --arg c "$code" --arg e "$(gf_err)" \
      '{path: "/api/datasources", elapsedMs: $ms, curlExit: $rc, httpCode: $c, error: (if $e == "" then null else $e end)}')"
  if [[ "$rc" -ne 0 || "$code" != 200 ]]; then
    fail "Grafana /api/datasources failed (curl exit $rc, HTTP $code, ${ms} ms)$( [[ -z "$(gf_err)" ]] || printf ': %s' "$(gf_err)"); no panel query can run"
    return 0
  fi
  dsuid="$(jq -r '[.[] | select(.type == "prometheus")] | (map(select(.isDefault)) + .)[0].uid // empty' "$ACC_TMP/gf.body")"
  [[ -n "$dsuid" ]] || { fail "no Prometheus datasource in Grafana"; return 0; }

  # Harness load so rate()-based backend panels have data.
  scrape="$(contract_backend_scrape "$ACC_BASE_VALUES")"; ns="$(jq -r .namespace <<<"$scrape")"
  svc="$(backend_service "$scrape")"; port="$(svc_port "$ns" "$svc" "$(jq -r .port <<<"$scrape")")"
  lport="$(pf_start "$ns" "svc/$svc" "$port")"
  local interval; interval="$(duration_seconds "$(contract_scrape_interval "$ACC_BASE_VALUES")")"
  acc_info "dashboards: generating light backend load for $((interval * 3))s"
  backend_light_load "http://127.0.0.1:$lport" "$((interval * 3))"

  # Every dashboard and every panel query is attempted once. A timeout or API
  # error is recorded with its context and the loop continues; any such record
  # makes the check FAIL. There is no retry, so an error is never masked.
  local fetches="[]" results="[]" uid st repo_t
  while IFS= read -r uid; do
    repo_t="$(jq -c --arg u "$uid" '.[] | select(.uid == $u)' <<<"$repo")"
    timed="$(grafana_timed GET "/api/dashboards/uid/$uid")"; rc="${timed%% *}"; ms="${timed##* }"; code="$(gf_code)"
    fetches="$(jq -c --arg u "$uid" --argjson rc "$rc" --argjson ms "$ms" --arg c "$code" --arg e "$(gf_err)" \
      '. + [{dashboardUid: $u, elapsedMs: $ms, curlExit: $rc, httpCode: $c, error: (if $e == "" then null else $e end)}]' <<<"$fetches")"
    if [[ "$rc" -ne 0 || "$code" != 200 ]]; then
      fail "dashboard $uid: fetch through the Grafana API failed (curl exit $rc, HTTP $code, ${ms} ms): $(gf_err); its repository queries are still run below"
      st="$repo_t"
    else
      st="$(jq -c '.dashboard' "$ACC_TMP/gf.body" | dashboard_targets)"
      if [[ "$(jq -c '[.targets[] | {panel, refId, expr}]' <<<"$st")" != "$(jq -c '[.targets[] | {panel, refId, expr}]' <<<"$repo_t")" ]]; then
        fail "dashboard $uid served panel queries differ from monitoring/dashboards"
      fi
    fi
    while IFS= read -r t; do
      local panel pid refid expr esha body outcome verdict err
      panel="$(jq -r .panel <<<"$t")"; pid="$(jq -c '.panelId // null' <<<"$t")"
      refid="$(jq -r .refId <<<"$t")"; expr="$(jq -r .expr <<<"$t")"
      esha="$(printf '%s' "$expr" | sha256sum | cut -d' ' -f1)"
      body="$ACC_CHECK_DIR/query.json"
      jq -n --arg uid "$dsuid" --arg e "$expr" --arg r "$refid" \
        '{from: "now-15m", to: "now", queries: [{refId: $r, datasource: {type: "prometheus", uid: $uid}, expr: $e,
          range: true, instant: false, intervalMs: 15000, maxDataPoints: 100}]}' >"$body"
      timed="$(grafana_timed POST /api/ds/query "$body")"; rc="${timed%% *}"; ms="${timed##* }"; code="$(gf_code)"
      err="$(gf_err)"
      outcome="$(panel_outcome "$refid" "$rc" "$code" "$ACC_TMP/gf.body")"
      if [[ "$outcome" == EMPTY ]] && exception_match "$exc" "$uid" "$panel" "$refid"; then outcome="EMPTY_EXCEPTED"; fi
      if [[ "$outcome" == NONEMPTY ]] && exception_match "$exc" "$uid" "$panel" "$refid"; then
        note "exception not needed: $uid / $panel / $refid returned data"
      fi
      case "$outcome" in NONEMPTY|EMPTY_EXCEPTED) verdict=PASS ;; *) verdict=FAIL ;; esac
      results="$(jq -c --arg u "$uid" --arg p "$panel" --argjson pid "$pid" --arg r "$refid" --arg e "$expr" \
          --arg o "$outcome" --arg v "$verdict" --argjson ms "$ms" --argjson rc "$rc" --arg c "$code" --arg er "$err" --arg h "$esha" \
        '. + [{dashboardUid: $u, panel: $p, panelId: $pid, refId: $r,
               queryId: "\($u)/\($pid)/\($r)", expr: $e, exprSha256: $h, elapsedMs: $ms, curlExit: $rc, httpCode: $c,
               error: (if $er == "" then null else $er end), outcome: $o, verdict: $v}]' <<<"$results")"
      [[ "$verdict" == PASS ]] || fail "panel $uid / $panel (id $pid) / $refid: $outcome (HTTP $code, ${ms} ms)${err:+: $err}"
    done < <(jq -c '.targets[]' <<<"$st")
  done < <(jq -r '.[].uid' <<<"$repo")
  ev dashboardFetches "$fetches"
  ev panels "$results"
  ev panelSummary "$(jq -c '{total: length, byOutcome: (group_by(.outcome | sub(":.*"; "")) | map({key: (.[0].outcome | sub(":.*"; "")), value: length}) | from_entries),
      failed: [.[] | select(.verdict == "FAIL")] | length, maxElapsedMs: (map(.elapsedMs) | max)}' <<<"$results")"
  ev datasourceUid "$(jq -cn --arg u "$dsuid" '$u')"
}

check_rules() {
  prom_ensure
  local repo live
  repo="$(contract_rule_groups "$ACC_RULES_DIR")"
  ev contractGroups "$repo"
  live="$(prom_api /api/v1/rules | jq -c '[.groups[] | {group: .name, file, lastEvaluation,
      rules: [.rules[] | {name, health, lastError: (.lastError // ""), type, state: (.state // null)}]}] | sort_by(.group)')"
  ev liveGroups "$live"
  jq -r --argjson r "$repo" '[.[].group] - [$r[].group] | .[] | "unexpected rule group \(.) (not repository-owned)"' <<<"$live" | while IFS= read -r l; do fail "$l"; done
  jq -r --argjson l "$live" '.[] | . as $g | ([$l[] | select(.group == $g.group)]) as $m
      | if ($m | length) != 1 then "rule group \($g.group): expected exactly one loaded group, found \($m | length)"
        elif ($m[0].rules | map(.name) | sort) != ($g.rules | sort) then "rule group \($g.group): loaded rules \($m[0].rules | map(.name) | sort) != contract \($g.rules | sort)"
        else empty end' <<<"$repo" | while IFS= read -r l; do fail "$l"; done
  jq -r '.[] | .group as $g | .rules[] | select(.health != "ok" or .lastError != "") | "rule \($g)/\(.name): health=\(.health) lastError=\(.lastError)"' <<<"$live" \
    | while IFS= read -r l; do fail "$l"; done
  jq -r '.[] | select(.lastEvaluation == null or (.lastEvaluation | startswith("0001-"))) | "rule group \(.group) never evaluated"' <<<"$live" \
    | while IFS= read -r l; do fail "$l"; done
  jq -r '.[] | .group as $g | .rules[] | select(.state == "firing" or .state == "pending") | "alert \($g)/\(.name) is \(.state) (recorded; firing semantics are covered by promtool tests)"' <<<"$live" \
    | while IFS= read -r l; do note "$l"; done
}

check_grafana_exposure_auth() {
  grafana_ensure
  grafana_load_credentials
  local svcs ing gsvc expected_type n first_uid gpod
  expected_type="$(yq_json '.grafana.service.type' "$ACC_BASE_VALUES" | jq -r .)"
  gsvc="${ACC_RELEASE}-grafana"
  svcs="$(kc -n "$ACC_NS" get svc -o json | jq -c '[.items[] | {name: .metadata.name, type: .spec.type,
      externalIPs: (.spec.externalIPs // []), nodePorts: [.spec.ports[] | .nodePort // empty]}]')"
  ev services "$svcs"
  [[ "$(jq -r --arg s "$gsvc" '.[] | select(.name == $s) | .type' <<<"$svcs")" == "$expected_type" && "$expected_type" == ClusterIP ]] \
    || fail "Grafana Service $gsvc is not ClusterIP (contract: $expected_type)"
  jq -r '.[] | select(.type != "ClusterIP" or (.externalIPs | length) > 0 or (.nodePorts | length) > 0) | "Service \(.name) is externally exposed (\(.type))"' <<<"$svcs" \
    | while IFS= read -r l; do fail "$l"; done
  ing="$(kc get ingress -A -o json | jq -c '[.items[] | {namespace: .metadata.namespace, name: .metadata.name,
      backends: [.. | objects | .service?.name? // empty]}]')"
  ev ingresses "$ing"
  jq -r --arg ns "$ACC_NS" --arg rel "$ACC_RELEASE" '.[] | select(.namespace == $ns or any(.backends[]; startswith($rel) or . == "prometheus-operated"))
      | "monitoring Ingress \(.namespace)/\(.name)"' <<<"$ing" | while IFS= read -r l; do fail "$l"; done
  local res apires
  apires="$(kc api-resources -o name)"
  for res in ingressroutes.traefik.io httproutes.gateway.networking.k8s.io; do
    if grep -qx "$res" <<<"$apires"; then
      n="$(kc get "$res" -A -o json | jq --arg ns "$ACC_NS" --arg rel "$ACC_RELEASE" \
        '[.items[] | select(.metadata.namespace == $ns or ([.. | strings | select(startswith($rel))] | length) > 0)] | length')"
      [[ "$n" -eq 0 ]] || fail "$n $res objects route to monitoring"
      note "$res: $n routing to monitoring"
    fi
  done
  gpod="$(kc -n "$ACC_NS" get pods -l "app.kubernetes.io/name=grafana" -o json | jq -c '[.items[] | {name: .metadata.name,
      hostNetwork: (.spec.hostNetwork // false), hostPorts: [.spec.containers[].ports[]? | .hostPort // empty]}]')"
  ev grafanaPods "$gpod"
  jq -r '.[] | select(.hostNetwork or (.hostPorts | length) > 0) | "Grafana pod \(.name) uses host networking/ports"' <<<"$gpod" | while IFS= read -r l; do fail "$l"; done

  first_uid="$(contract_dashboards "$ACC_DASHBOARDS_DIR" | jq -r '.[0].uid')"
  local probes="[]" path code redir
  for path in /api/search "/api/dashboards/uid/$first_uid" /api/org /api/datasources /; do
    grafana_http GET "$path" noauth >/dev/null
    code="$(gf_code)"; redir="$(gf_redirect)"
    probes="$(jq -c --arg p "$path" --arg c "$code" --arg r "$redir" '. + [{path: $p, httpCode: $c, redirect: $r}]' <<<"$probes")"
    if [[ "$code" == 401 ]]; then :
    elif [[ "$code" == 302 && "$redir" == */login* ]]; then :
    else fail "anonymous GET $path returned HTTP $code (expected 401, or 302 to /login)"; fi
  done
  ev anonymousProbes "$probes"
  local health dsh dsuid
  health="$(grafana_http GET /api/health auth)"
  [[ "$(gf_code)" == 200 && "$(jq -r '.database // ""' <<<"$health")" == ok ]] || fail "Grafana /api/health not ok (HTTP $(gf_code))"
  dsuid="$(grafana_http GET /api/datasources auth | jq -r '[.[] | select(.type == "prometheus")] | (map(select(.isDefault)) + .)[0].uid // empty')"
  dsh="$(grafana_http GET "/api/datasources/uid/$dsuid/health" auth)"
  ev datasourceHealth "$(jq -c '{status, message}' <<<"$dsh")"
  [[ "$(jq -r '.status // ""' <<<"$dsh")" == OK ]] || fail "Grafana datasource health not OK"
}

check_app_operator_independence() {
  local findings
  findings="$(app_static_independence_findings "${ACC_APP_TF_DIRS[@]}")"
  ev staticScanDirs "$(printf '%s\n' "${ACC_APP_TF_DIRS[@]#"$ACC_REPO_ROOT"/}" | jq -R . | jq -cs .)"
  ev staticFindings "$(jq -R . <<<"$findings" | jq -cs 'map(select(length > 0))')"
  if [[ -n "$findings" ]]; then while IFS= read -r l; do fail "$l"; done <<<"$findings"; else
    note "static (a)/(b): no monitoring.coreos.com resource, no monitoring/CRD state or data-source dependency"; fi
  if [[ -z "$ACC_PLAN_JSON" ]]; then
    note "no --plan-json: the infra/homelab plan evidence is the maintainer's -detailed-exitcode 0; exit 2 is acceptable only with a passing --plan-json scan"
  elif [[ ! -f "$ACC_PLAN_JSON" ]] || ! jq empty "$ACC_PLAN_JSON" 2>/dev/null; then
    fail "--plan-json is missing or not valid JSON"
  else
    local pf actions verdict allowed
    pf="$(plan_json_findings "$ACC_PLAN_JSON")"
    actions="$(plan_json_actions "$ACC_PLAN_JSON")"
    if [[ -n "$pf" ]]; then verdict=FAIL; else verdict="$(plan_json_class "$ACC_PLAN_JSON")"; fi
    allowed="$(printf '%s\n' "${ACC_APP_PLAN_ALLOWED_CREATES[@]}" | jq -R . | jq -cs .)"
    ev planJson "$(jq -cn --arg f "$(sha256sum "$ACC_PLAN_JSON" | cut -d' ' -f1)" --argjson a "$actions" --arg v "$verdict" \
        --argjson al "$allowed" --arg fs "$pf" \
        '{sha256: $f, actions: $a, verdict: $v, allowedCreates: $al, findings: ($fs | split("\n") | map(select(length > 0)))}')"
    [[ -z "$pf" ]] || while IFS= read -r l; do fail "plan: $l"; done <<<"$pf"
    note "infra/homelab saved plan: $verdict (actions $actions); maintainer -detailed-exitcode 0, or 2 with this scan passing"
  fi
  local crds cls
  crds="$(crd_list_json)"
  cls="$(classify_crds "$crds" "$ACC_CRD_RELEASE" "$ACC_NS" "$(contract_versions | jq -r '.crds.appVersion | ltrimstr("v")')")"
  ev crdState "$(jq -c '{state, owned: (.owned | length), foreign: (.foreign | length)}' <<<"$cls")"
  if [[ "$ACC_MODE" == owned ]]; then
    note "OWNED live proof applies only when CRDs are absent (state now: $(jq -r .state <<<"$cls"); total $(jq length <<<"$crds"))"
  fi
  assert_app_healthy
}

# storage_sample <epoch> -> Prometheus TSDB on-disk size components at that instant.
storage_sample() {
  local t="$1" b wal hc
  b="$(prom_query 'max(prometheus_tsdb_storage_blocks_bytes{job="prometheus"})' "$t" | jq -c '.[0].value[1] // null | if . then tonumber else null end')"
  wal="$(prom_query 'max(prometheus_tsdb_wal_storage_size_bytes{job="prometheus"})' "$t" | jq -c '.[0].value[1] // null | if . then tonumber else null end')"
  hc="$(prom_query 'max(prometheus_tsdb_head_chunks_storage_size_bytes{job="prometheus"})' "$t" | jq -c '.[0].value[1] // null | if . then tonumber else null end')"
  jq -cn --argjson b "$b" --argjson w "$wal" --argjson h "$hc" \
    '{blocksBytes: $b, walBytes: $w, headChunksBytes: $h,
      totalBytes: (if $b == null or $w == null or $h == null then null else $b + $w + $h end)}'
}

check_footprint() {
  prom_ensure
  local w ws t1 t0 sel cpu_avg cpu_max mem_avg mem_max s0 s1 storage decl pvc promcr rq lr restarts quota
  w="$ACC_WINDOW"; ws="$(duration_seconds "$w")"
  # The measurement window is fixed once: every 11a query is evaluated at t1
  # (range [t0, t1]) or at t0 exactly.
  t1="$(date +%s)"; t0=$((t1 - ws))
  sel="namespace=\"$ACC_NS\",container!=\"\",container!=\"POD\""
  # ---- 11a observed runtime footprint (Prometheus queries only) ----
  cpu_avg="$(prom_query "avg_over_time(sum by (pod, container) (rate(container_cpu_usage_seconds_total{$sel}[5m]))[$w:1m])" "$t1")"
  cpu_max="$(prom_query "max_over_time(sum by (pod, container) (rate(container_cpu_usage_seconds_total{$sel}[5m]))[$w:1m])" "$t1")"
  mem_avg="$(prom_query "avg_over_time(sum by (pod, container) (container_memory_working_set_bytes{$sel})[$w:1m])" "$t1")"
  mem_max="$(prom_query "max_over_time(sum by (pod, container) (container_memory_working_set_bytes{$sel})[$w:1m])" "$t1")"
  # Prometheus storage = TSDB blocks + WAL + head chunks (the on-disk TSDB).
  s0="$(storage_sample "$t0")"; s1="$(storage_sample "$t1")"
  storage="$(storage_window "$t0" "$t1" "$s0" "$s1")"
  restarts="$(prom_query "increase(kube_pod_container_status_restarts_total{namespace=\"$ACC_NS\"}[$w]) > 0" "$t1")"
  local oom; oom="$(prom_query "kube_pod_container_status_last_terminated_reason{namespace=\"$ACC_NS\",reason=\"OOMKilled\"} == 1" "$t1")"
  quota="$(prom_query "kube_resourcequota{namespace=\"$ACC_NS\"}" "$t1")"
  local series; series="$(prom_query 'max(prometheus_tsdb_head_series{job="prometheus"})' "$t1" | jq -r '.[0].value[1] // empty')"
  local v
  for v in cpu_avg cpu_max mem_avg mem_max; do
    [[ "$(jq length <<<"${!v}")" -gt 0 ]] || fail "11a: query $v returned no data for window $w"
  done
  [[ "$(jq '.atT0.totalBytes != null and .atT1.totalBytes != null' <<<"$storage")" == true ]] \
    || fail "11a: Prometheus TSDB size unavailable at t0 or t1 (window $w; does Prometheus have data at t0?)"

  # Environment observation only: kubelet volume stats (see volume_stats_observation).
  local vused vcap pvs volobs
  vused="$(prom_query "kubelet_volume_stats_used_bytes{namespace=\"$ACC_NS\"}" "$t1")"
  vcap="$(prom_query "kubelet_volume_stats_capacity_bytes{namespace=\"$ACC_NS\"}" "$t1")"
  pvs="$(kc get pv -o json | jq -c '[.items[] | {pv: .metadata.name,
      claim: ((.spec.claimRef.namespace // "") + "/" + (.spec.claimRef.name // "")),
      backing: (if .spec.hostPath then "hostPath" elif .spec.local then "local"
                elif .spec.csi then "csi:" + .spec.csi.driver else "other" end)}]')"
  volobs="$(volume_stats_observation "$vused" "$vcap" "$pvs" "$ACC_NS")"

  # ---- 11b declared scheduling footprint (deployed specs) ----
  decl="$(kc -n "$ACC_NS" get deployments,statefulsets,daemonsets -o json | declared_footprint)"
  pvc="$(prometheus_pvcs)"
  promcr="$(kc -n "$ACC_NS" get "prometheuses.$ACC_CRD_GROUP" -o json | jq -c '[.items[] | {name: .metadata.name, retention: .spec.retention,
      retentionSize: .spec.retentionSize, storageRequest: .spec.storage.volumeClaimTemplate.spec.resources.requests.storage}]')"
  rq="$(kc -n "$ACC_NS" get resourcequota -o json | jq -c '[.items[] | {name: .metadata.name, hard: .status.hard, used: .status.used}]')"
  lr="$(kc -n "$ACC_NS" get limitrange -o json | jq -c '[.items[] | {name: .metadata.name, limits: .spec.limits}]')"
  [[ "$(jq '.workloads | length' <<<"$decl")" -gt 0 ]] || fail "11b: no monitoring workloads found"
  jq -r '.workloads[] | select(.unsetResources | length > 0) | "11b: \(.kind) \(.name): containers without explicit requests/limits: \(.unsetResources | join(","))"' <<<"$decl" \
    | while IFS= read -r l; do note "$l"; done

  # Headroom: observed max vs declared limits, per container.
  local headroom; headroom="$(footprint_headroom "$mem_max" "$cpu_max" "$decl")"

  ev observedRuntimeFootprint "$(jq -cn --arg w "$w" --argjson t0 "$t0" --argjson t1 "$t1" \
      --argjson ca "$cpu_avg" --argjson cx "$cpu_max" --argjson ma "$mem_avg" --argjson mx "$mem_max" \
      --argjson st "$storage" --argjson rs "$restarts" --argjson oom "$oom" \
      --argjson q "$quota" --argjson h "$headroom" --arg hs "$series" '
    def rows($x): [$x[] | {pod: .metric.pod, container: .metric.container, value: (.value[1] | tonumber)}] | sort_by(.pod, .container);
    {section: "11a Observed runtime footprint", method: "Prometheus queries (not kubectl-top sampling)",
     window: {duration: $w, t0: {epoch: $t0, utc: ($t0 | todate)}, t1: {epoch: $t1, utc: ($t1 | todate)}},
     cpuCoresAvg: rows($ca), cpuCoresMax: rows($cx), workingSetBytesAvg: rows($ma), workingSetBytesMax: rows($mx),
     prometheusStorage: ($st + {source: "Prometheus TSDB metrics (blocks + WAL + head chunks)",
                                headSeries: (if $hs == "" then null else ($hs | tonumber) end)}),
     headroom: $h, restartsInWindow: [$rs[] | {pod: .metric.pod, container: .metric.container, increase: (.value[1] | tonumber)}],
     lastTerminatedOOMKilled: [$oom[] | {pod: .metric.pod, container: .metric.container}],
     resourceQuotaMetric: [$q[] | {resource: .metric.resource, type: .metric.type, value: (.value[1] | tonumber)}],
     queries: {cpu: "avg_over_time/max_over_time(sum by (pod, container) (rate(container_cpu_usage_seconds_total{...}[5m]))[W:1m]) @ t1",
               workingSet: "avg_over_time/max_over_time(sum by (pod, container) (container_memory_working_set_bytes{...})[W:1m]) @ t1",
               storage: "max(prometheus_tsdb_storage_blocks_bytes), max(prometheus_tsdb_wal_storage_size_bytes), max(prometheus_tsdb_head_chunks_storage_size_bytes) {job=\"prometheus\"} @ t0 and @ t1"}}')"
  ev environmentObservations "$(jq -cn --argjson v "$volobs" '{kubeletVolumeStats: $v,
      note: "kubelet_volume_stats_* is not used as Prometheus storage evidence; on hostPath/local (local-path) volumes it reports the host filesystem"}')"
  ev declaredSchedulingFootprint "$(jq -cn --argjson d "$decl" --argjson p "$pvc" --argjson c "$promcr" --argjson rq "$rq" --argjson lr "$lr" '
    {section: "11b Declared scheduling footprint", method: "deployed controller specs (requests/limits; pod effective = max(sum(containers), max(init)))",
     workloads: $d.workloads, totals: $d.totals, prometheusPvc: $p, prometheusSpec: $c, resourceQuota: $rq, limitRange: $lr}')"
  ev statement "$(jq -cn '"I5 (#148) uses the DECLARED REQUESTS (11b) for the AWS schedulability/budget calculation. The observed homelab usage (11a) is supporting sizing evidence only and does not replace the requests. The final AWS runtime and capacity proof belongs to I6 (#149)."')"
  if [[ "$(jq .shortWindow <<<"$storage")" == true ]]; then
    note "11a storage growth over $w: $ACC_SHORT_WINDOW_STATEMENT"
  fi
  jq -r '.[] | select(.reportsHostFilesystem) | "environment: kubelet volume stats for PVC \(.pvc) (\(.backing)) report the host filesystem; not used as Prometheus storage evidence"' <<<"$volobs" \
    | while IFS= read -r l; do note "$l"; done
  jq -r '.[] | "11a: \(.metric.pod)/\(.metric.container) restarted in the window (+\(.value[1]))"' <<<"$restarts" | while IFS= read -r l; do warn "$l"; done
  jq -r '.[] | "11a: \(.metric.pod)/\(.metric.container) last termination was OOMKilled"' <<<"$oom" | while IFS= read -r l; do warn "$l"; done
  note "11a and 11b are separate; observed usage does not replace declared requests"
}

check_zero_operator_crs() {
  local counts total
  counts="$(operator_cr_counts)"
  ev crCounts "$counts"
  total="$(jq '[.[] | .omnivise + .foreign] | add' <<<"$counts")"
  [[ "$total" -eq 0 ]] || fail "zero-CR proof failed: $total Prometheus Operator CRs remain: $(jq -c 'with_entries(select(.value.objects | length > 0) | .value = .value.objects)' <<<"$counts")"
  note "kinds checked: ${#ACC_OPERATOR_KINDS[@]}; total CRs: $total"
}

ACC_HISTORY_QUERY='prometheus_tsdb_head_series{job="prometheus"}[2m]'

prometheus_pod_uid() {
  kc -n "$ACC_NS" get pods -l "operator.prometheus.io/name=${ACC_RELEASE}-prometheus" -o json | jq -r '[.items[].metadata.uid] | sort | join(",")'
}

check_history_capture() {
  prom_ensure
  [[ -n "$ACC_MARKER" ]] || { fail "--marker <file> is required"; return 0; }
  [[ ! -e "$ACC_MARKER" ]] || { fail "marker $ACC_MARKER already exists; refusing to overwrite"; return 0; }
  local t res uid
  t=$(( $(date +%s) - 120 ))
  res="$(prom_api /api/v1/query --data-urlencode "query=$ACC_HISTORY_QUERY" --data-urlencode "time=$t" | jq -c '.result | sort_by(.metric | tostring)')"
  [[ "$(jq '[.[].values[]] | length' <<<"$res")" -gt 0 ]] || { fail "no raw samples for $ACC_HISTORY_QUERY at $t"; return 0; }
  uid="$(prometheus_pod_uid)"
  jq -n --arg q "$ACC_HISTORY_QUERY" --argjson t "$t" --argjson r "$res" --arg uid "$uid" --arg at "$(now_utc)" \
    '{query: $q, time: $t, timeUtc: ($t | todate), capturedAt: $at, prometheusPodUids: $uid, result: $r}' >"$ACC_MARKER"
  ev marker "$(cat "$ACC_MARKER")"
  note "captured $(jq '[.[].values[]] | length' <<<"$res") raw samples at $(jq -rn --argjson t "$t" '$t | todate'); marker $ACC_MARKER"
}

check_history_verify() {
  prom_ensure
  [[ -n "$ACC_MARKER" && -f "$ACC_MARKER" ]] || { fail "--marker <file> from history-capture is required"; return 0; }
  local q t want got uid olduid
  q="$(jq -r .query "$ACC_MARKER")"; t="$(jq -r .time "$ACC_MARKER")"; olduid="$(jq -r .prometheusPodUids "$ACC_MARKER")"
  want="$(jq -c .result "$ACC_MARKER")"
  got="$(prom_api /api/v1/query --data-urlencode "query=$q" --data-urlencode "time=$t" | jq -c '.result | sort_by(.metric | tostring)')"
  uid="$(prometheus_pod_uid)"
  ev comparison "$(jq -cn --argjson w "$want" --argjson g "$got" --arg o "$olduid" --arg n "$uid" '{captured: $w, now: $g, podUidAtCapture: $o, podUidNow: $n, equal: ($w == $g)}')"
  [[ "$want" == "$got" ]] || fail "historical samples at $(jq -r .timeUtc "$ACC_MARKER") differ from the captured marker (data from before the teardown not preserved)"
  [[ -n "$uid" && "$uid" != "$olduid" ]] || fail "Prometheus pod was not recreated since the capture; this does not prove persistence across reinstall"
}

check_normal_teardown_state() {
  local pvc sec
  assert_stack_absent
  local counts; counts="$(operator_cr_counts)"
  ev crCounts "$counts"
  [[ "$(jq '[.[] | .omnivise] | add' <<<"$counts")" -eq 0 ]] || fail "OmniVise Prometheus Operator CRs remain after the monitoring-root destroy"
  # Both modes: the CRDs must remain (OWNED: all 10 owned; EXTERNAL: equal to the I3 snapshot).
  crd_eval present
  pvc="$(prometheus_pvcs)"; ev prometheusPvc "$pvc"
  [[ "$(jq length <<<"$pvc")" -eq 1 ]] || fail "Prometheus PVC must remain after normal teardown (found $(jq length <<<"$pvc"))"
  sec="$(grafana_secret_state)"; ev grafanaSecret "$sec"
  [[ "$(jq .present <<<"$sec")" == true ]] || fail "Grafana Secret must remain after normal teardown"
  assert_platform_objects
  assert_app_healthy
}

check_full_teardown_state() {
  local pvc sec crdrel
  assert_stack_absent
  pvc="$(prometheus_pvcs)"; ev prometheusPvc "$pvc"
  [[ "$(jq length <<<"$pvc")" -eq 0 ]] || fail "Prometheus PVC still exists after full teardown"
  sec="$(grafana_secret_state)"; ev grafanaSecret "$sec"
  [[ "$(jq .present <<<"$sec")" == false ]] || fail "Grafana Secret still exists after full teardown"
  if [[ "$ACC_MODE" == owned ]]; then
    crd_eval absent
    crdrel="$(helm_release_info "$ACC_CRD_RELEASE")"; ev crdRelease "$crdrel"
    [[ "$(jq .present <<<"$crdrel")" == false ]] || fail "CRD release $ACC_CRD_RELEASE still has release records"
  else
    crd_eval present
    [[ -n "$ACC_CR_BASELINE" && -f "$ACC_CR_BASELINE" ]] || { fail "EXTERNAL full teardown requires --cr-baseline <crd-state evidence JSON captured before teardown>"; return 0; }
    local now base
    now="$(jq -c 'map_values(.foreign)' "$ACC_CHECK_DIR/data.foreignCrCounts.json")"
    base="$(jq -c '.data.foreignCrCounts | map_values(.foreign)' "$ACC_CR_BASELINE")"
    ev foreignCrComparison "$(jq -cn --argjson n "$now" --argjson b "$base" '{baseline: $b, now: $n, equal: ($n == $b)}')"
    [[ "$now" == "$base" ]] || fail "non-OmniVise CR counts changed: baseline $base, now $now"
    [[ "$(jq '[.[] | .omnivise] | add' "$ACC_CHECK_DIR/data.foreignCrCounts.json")" -eq 0 ]] || fail "OmniVise CRs remain"
  fi
  assert_platform_objects
  assert_app_healthy
}

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

usage() {
  cat <<EOF
Usage: ${0##*/} --env homelab [--crd-ownership owned|external] --check <check> [options]

Checks: ${ACC_SINGLE_CHECKS[*]} ${ACC_COMPOSITE_CHECKS[*]}
  all          = ${ACC_ALL_SET[*]}
  restoration  = ${ACC_RESTORATION_SET[*]}
--crd-ownership is required for: ${ACC_MODE_CHECKS[*]}

Options:
  --kube-context <ctx>    kubeconfig context (default: \$MON_ACCEPT_KUBE_CONTEXT or "default")
  --evidence-dir <dir>    evidence output directory (default: new temp dir)
  --window <dur>          footprint window [t0, t1 = now], e.g. 30m, 1h, 1d (default 1h);
                          windows under 24h are labelled short-window observations
  --marker <file>         history-capture output / history-verify input
  --crd-snapshot <file>   EXTERNAL mode: I3 gate snapshot JSON (crds[] with specSha256)
  --cr-baseline <file>    EXTERNAL full teardown: crd-state evidence captured before teardown
  --plan-json <file>      app-operator-independence: maintainer-produced saved-plan JSON (read only);
                          fail-closed: zero-diff or only the allowed bootstrap-Job creates
  --allow-dirty           permit a dirty working tree (dry runs only; recorded as not accepted-run eligible)
EOF
}

parse_args() {
  ACC_ENV="" ACC_MODE="" ACC_CHECK="" ACC_EVIDENCE_DIR="" ACC_WINDOW="1h" ACC_MARKER="" ACC_CRD_SNAPSHOT=""
  ACC_CR_BASELINE="" ACC_PLAN_JSON="" ACC_ALLOW_DIRTY=false
  ACC_KUBE_CONTEXT="${MON_ACCEPT_KUBE_CONTEXT:-default}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --env|--crd-ownership|--check|--kube-context|--evidence-dir|--window|--marker|--crd-snapshot|--cr-baseline|--plan-json)
        [[ $# -ge 2 ]] || { acc_err "$1 needs a value"; return 2; } ;;
    esac
    case "$1" in
      --env) ACC_ENV="${2:-}"; shift 2 ;;
      --crd-ownership) ACC_MODE="${2:-}"; shift 2 ;;
      --check) ACC_CHECK="${2:-}"; shift 2 ;;
      --kube-context) ACC_KUBE_CONTEXT="${2:-}"; shift 2 ;;
      --evidence-dir) ACC_EVIDENCE_DIR="${2:-}"; shift 2 ;;
      --window) ACC_WINDOW="${2:-}"; shift 2 ;;
      --marker) ACC_MARKER="${2:-}"; shift 2 ;;
      --crd-snapshot) ACC_CRD_SNAPSHOT="${2:-}"; shift 2 ;;
      --cr-baseline) ACC_CR_BASELINE="${2:-}"; shift 2 ;;
      --plan-json) ACC_PLAN_JSON="${2:-}"; shift 2 ;;
      --allow-dirty) ACC_ALLOW_DIRTY=true; shift ;;
      -h|--help) usage; exit 0 ;;
      *) acc_err "unknown argument: $1"; usage >&2; return 2 ;;
    esac
  done
  [[ "$ACC_ENV" == homelab ]] || { acc_err "--env must be 'homelab' (got '${ACC_ENV}'); other environments are not supported by this harness"; return 2; }
  [[ -n "$ACC_CHECK" ]] || { acc_err "--check is required"; return 2; }
  in_list "$ACC_CHECK" "${ACC_SINGLE_CHECKS[@]}" "${ACC_COMPOSITE_CHECKS[@]}" || { acc_err "unknown check '$ACC_CHECK'"; return 2; }
  if [[ -n "$ACC_MODE" ]]; then
    [[ "$ACC_MODE" == owned || "$ACC_MODE" == external ]] || { acc_err "--crd-ownership must be owned or external"; return 2; }
  elif in_list "$ACC_CHECK" "${ACC_MODE_CHECKS[@]}"; then
    acc_err "--crd-ownership owned|external is required for --check $ACC_CHECK"; return 2
  fi
  duration_seconds "$ACC_WINDOW" >/dev/null || { acc_err "--window must look like 30m, 1h or 1d"; return 2; }
  [[ -n "$ACC_KUBE_CONTEXT" ]] || { acc_err "--kube-context must not be empty"; return 2; }
}

cleanup() {
  [[ -n "${ACC_TMP:-}" && -d "$ACC_TMP" ]] || return 0
  pf_stop_all
  local f
  for f in "$ACC_TMP"/gf.*; do [[ -e "$f" ]] && { shred -u "$f" 2>/dev/null || rm -f "$f"; }; done
  rm -rf "$ACC_TMP"
}

main() {
  parse_args "$@"
  ACC_TMP="$(mktemp -d "${TMPDIR:-/tmp}/monitoring-acceptance.XXXXXX")"
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  if [[ -z "$ACC_EVIDENCE_DIR" ]]; then
    ACC_EVIDENCE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/monitoring-acceptance-evidence.XXXXXX")"
  else
    mkdir -p "$ACC_EVIDENCE_DIR"
  fi
  ACC_RELEASE="$(contract_release_name)"
  ACC_NS="$(contract_release_ns)"
  ACC_CRD_RELEASE="$(contract_versions | jq -r .crds.chart)"
  local sha dirty
  sha="$(git -C "$ACC_REPO_ROOT" rev-parse HEAD)"
  if [[ -n "$(git -C "$ACC_REPO_ROOT" status --porcelain)" ]]; then dirty=true; else dirty=false; fi
  ACC_DIRTY="$dirty"
  ACC_RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
  ACC_IDENTITY="$(jq -cn --arg run "$ACC_RUN_ID" --arg sha "$sha" --argjson dirty "$dirty" --arg env "$ACC_ENV" \
      --arg mode "${ACC_MODE:-unspecified}" --arg ctx "$ACC_KUBE_CONTEXT" --arg check "$ACC_CHECK" \
      '{runId: $run, gitSha: $sha, dirty: $dirty, env: $env, crdOwnership: $mode, kubeContext: $ctx, requestedCheck: $check}')"
  printf 'RUN %s env=%s mode=%s context=%s git=%s dirty=%s evidence=%s\n' \
    "$ACC_RUN_ID" "$ACC_ENV" "${ACC_MODE:-unspecified}" "$ACC_KUBE_CONTEXT" "$sha" "$dirty" "$ACC_EVIDENCE_DIR"

  local checks=() c failed=0
  case "$ACC_CHECK" in
    all) checks=("${ACC_ALL_SET[@]}"); ACC_CRD_EXPECT=present ;;
    restoration) checks=("${ACC_RESTORATION_SET[@]}"); ACC_CRD_EXPECT=present ;;
    *) checks=("$ACC_CHECK"); ACC_CRD_EXPECT=any ;;
  esac
  export ACC_CRD_EXPECT
  # Not `run_check || ...`: a conditional context would disable errexit inside
  # every check (fail-open). Capture the status explicitly instead.
  local rc
  for c in "${checks[@]}"; do
    set +e
    run_check "$c"
    rc=$?
    set -e
    [[ "$rc" -eq 0 ]] || failed=$((failed + 1))
  done

  # Credential leak scan over the evidence (prints only a count).
  if [[ -s "$ACC_TMP/gf.pass" ]]; then
    local leaks
    leaks="$(grep -rlF -f "$ACC_TMP/gf.pass" "$ACC_EVIDENCE_DIR" | wc -l || true)"
    if [[ "$leaks" -ne 0 ]]; then
      printf 'CHECK %-26s FAIL\n  - Grafana password found in %s evidence file(s)\n' credential-leak-scan "$leaks"; failed=$((failed + 1))
    else
      printf 'CHECK %-26s PASS\n' credential-leak-scan
    fi
  fi
  printf 'RESULT %s %s (%d failed of %d) evidence=%s\n' "$ACC_RUN_ID" "$( [[ "$failed" -eq 0 ]] && echo PASS || echo FAIL)" \
    "$failed" "${#checks[@]}" "$ACC_EVIDENCE_DIR"
  [[ "$failed" -eq 0 ]]
}

if [[ "${MON_ACCEPT_SOURCE_ONLY:-0}" != 1 ]]; then
  main "$@"
fi
