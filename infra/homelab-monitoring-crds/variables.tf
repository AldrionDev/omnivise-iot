variable "kubeconfig_path" {
  type        = string
  description = "Filesystem path to the kubeconfig used for local Terraform execution against the homelab cluster. Required; no default; not committed."

  validation {
    condition     = length(trimspace(var.kubeconfig_path)) > 0
    error_message = "kubeconfig_path must not be empty."
  }
}

variable "kubernetes_context" {
  type        = string
  description = "Kubeconfig context name selecting the homelab cluster and the monitoring deployer identity. Required; no default; not committed."

  validation {
    condition     = length(trimspace(var.kubernetes_context)) > 0
    error_message = "kubernetes_context must not be empty."
  }
}
