# Prometheus Operator CRDs from the #145 monitoring contract, installed by the
# pinned prometheus-operator-crds chart. This is #146 Part B. OmniVise owns these
# cluster-scoped CRDs only because the CRD ownership gate is recorded as OWNED
# (see docs/monitoring-homelab.md); never apply this root in any other mode.
#
# The release name is the chart name, so the CRDs carry
# meta.helm.sh/release-name=prometheus-operator-crds and
# meta.helm.sh/release-namespace=monitoring. The OWNED full-teardown re-verify
# step asserts exactly those labels before destroying this root.
#
# This chart ships the 10 monitoring.coreos.com CRDs as ordinary templated
# resources (not Helm crds/ special files), so Helm installs them and, on
# uninstall, deletes them normally. skip_crds is therefore intentionally not set:
# it governs only the crds/ directory and would not change this chart's behaviour.
# No Helm retention/keep annotation is added or injected (no values, no set*),
# so an OWNED full teardown can delete the CRDs.
#
# Chart integrity limitation: Helm fetches the chart from the pinned repository
# URL at the pinned version. Terraform does NOT verify the chart artifact sha256
# recorded in monitoring/versions.yaml; only the #145 validation pipeline
# (fetch-chart.sh / validate.sh) verifies it. The live Terraform release always
# resolves the chart from the repository at the exact version, never from the
# local monitoring/.cache artifact. See docs/monitoring-homelab.md.
resource "helm_release" "prometheus_operator_crds" {
  name      = local.crd_chart.chart
  namespace = local.release_namespace

  repository = local.crd_chart.repositoryUrl
  chart      = local.crd_chart.chart
  version    = local.crd_chart.version

  # The namespace is platform-owned and must already exist.
  create_namespace = false

  # Never adopt CRDs that this release did not create. If any monitoring.coreos.com
  # CRD already exists at apply time, Helm fails rather than taking ownership, and
  # the ownership gate must be re-run (docs/monitoring-homelab.md).
  take_ownership  = false
  upgrade_install = false

  wait        = true
  timeout     = 600
  atomic      = false
  max_history = 5
}
