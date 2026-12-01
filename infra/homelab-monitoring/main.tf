# kube-prometheus-stack from the #145 monitoring contract, installed into the
# platform-owned monitoring namespace.
#
# Chart integrity limitation: Helm fetches the chart from the pinned repository
# URL at the pinned version. Terraform does NOT verify the chart artifact
# sha256 recorded in monitoring/versions.yaml; only the #145 validation pipeline
# (fetch-chart.sh / validate.sh) verifies it. See docs/monitoring-homelab.md.
resource "helm_release" "kube_prometheus_stack" {
  name      = local.release.name
  namespace = local.release.namespace

  repository = local.stack_chart.repositoryUrl
  chart      = local.stack_chart.chart
  version    = local.stack_chart.version

  # The namespace is platform-owned and must already exist.
  create_namespace = false

  # Prometheus Operator CRDs are never owned by this release
  # (crds.enabled=false in base.yaml; skip_crds is defence in depth).
  skip_crds = true

  # Never adopt objects that this release did not create.
  take_ownership  = false
  upgrade_install = false

  wait        = true
  timeout     = 600
  atomic      = false
  max_history = 5

  values = concat(local.contract_values, [local.prometheus_storage_values])
}
