# Helm is the only provider. The platform-owned monitoring namespace, its quota
# and LimitRange, the Grafana admin Secret and (in EXTERNAL mode) the Prometheus
# Operator CRDs are consumed, never managed, so no kubernetes provider is needed.
provider "helm" {
  kubernetes = {
    config_path    = var.kubeconfig_path
    config_context = var.kubernetes_context
  }
}
