locals {
  # Repository-owned monitoring contract (#145). Read from committed files only;
  # the git-ignored monitoring/.cache is never referenced. Terraform runs with
  # HCP Local execution in a repository checkout, so the relative path resolves
  # on the local filesystem (same pattern as infra/homelab-monitoring).
  monitoring_dir = "${path.module}/../../monitoring"

  monitoring_versions = yamldecode(file("${local.monitoring_dir}/versions.yaml"))

  # The CRD release stores its release metadata in the same platform-owned
  # namespace as the stack; the CRDs themselves are cluster-scoped.
  release_namespace = local.monitoring_versions.helmRelease.namespace

  # Pinned prometheus-operator-crds chart coordinates (#145 contract).
  crd_chart = local.monitoring_versions.prometheusOperatorCrds
}
