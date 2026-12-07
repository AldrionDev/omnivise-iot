terraform {
  required_version = ">= 1.9.0"

  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.3.0"
    }
  }

  # HCP Terraform workspace (Local execution; HCP stores state and locks only).
  # The organization is supplied through TF_CLOUD_ORGANIZATION, as in
  # infra/homelab and infra/homelab-monitoring. The workspace is created manually
  # before the first backend init, and only after the CRD ownership gate is
  # recorded as OWNED (see docs/monitoring-homelab.md).
  cloud {
    workspaces {
      name = "omnivise-iot-homelab-monitoring-crds"
    }
  }
}
