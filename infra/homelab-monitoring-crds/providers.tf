# Helm is the only provider. The platform-owned monitoring namespace is the
# release storage namespace and must already exist; it is consumed, never
# managed, so no kubernetes provider is needed. This root manages only the
# Prometheus Operator CRDs, through the single helm_release below.
provider "helm" {
  kubernetes = {
    config_path    = var.kubeconfig_path
    config_context = var.kubernetes_context
  }
}
