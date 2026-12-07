locals {
  # Repository-owned monitoring contract (#145). Read from committed files only;
  # the git-ignored monitoring/.cache is never referenced. Terraform runs with
  # HCP Local execution in a repository checkout, so the relative path resolves
  # on the local filesystem (same pattern as infra/homelab -> ../../mongo-init.js).
  monitoring_dir = "${path.module}/../../monitoring"

  monitoring_versions = yamldecode(file("${local.monitoring_dir}/versions.yaml"))
  release             = local.monitoring_versions.helmRelease
  stack_chart         = local.monitoring_versions.kubePrometheusStack

  # Contract values in the #145 merge order: base -> homelab -> generated content.
  contract_values = [
    file("${local.monitoring_dir}/values/base.yaml"),
    file("${local.monitoring_dir}/values/homelab.yaml"),
    file("${local.monitoring_dir}/values/generated/content.yaml"),
  ]

  # Homelab Prometheus storage, owned by this root and layered after the contract.
  # INITIAL sizing target, not proven capacity: #147 measures the real
  # WAL/head/compaction and disk footprint and may adjust these values.
  # local-path does not enforce the PVC size as a filesystem limit, so
  # retentionSize is the only configured bound (and it is soft for WAL/head).
  prometheus_storage_class      = "local-path"
  prometheus_pvc_size_gib       = 5
  prometheus_retention_size_gib = 4

  # Prometheus parses size units base-2 (KB and KiB both mean 1024 bytes).
  prometheus_pvc_size       = "${local.prometheus_pvc_size_gib}Gi"
  prometheus_retention_size = "${local.prometheus_retention_size_gib}GiB"

  # The StatefulSet default already retains PVCs; stated explicitly so normal
  # teardown keeps the Prometheus data (same intent as the homelab MongoDB PVC).
  prometheus_pvc_retention_policy = {
    whenDeleted = "Retain"
    whenScaled  = "Retain"
  }

  homelab_runtime_values = yamlencode({
    prometheus = {
      prometheusSpec = {
        retentionSize = local.prometheus_retention_size
        storageSpec = {
          volumeClaimTemplate = {
            spec = {
              storageClassName = local.prometheus_storage_class
              accessModes      = ["ReadWriteOnce"]
              resources = {
                requests = {
                  storage = local.prometheus_pvc_size
                }
              }
            }
          }
        }
        persistentVolumeClaimRetentionPolicy = local.prometheus_pvc_retention_policy
      }
    }
    grafana = {
      # Disable the chart's background plugin preinstall: the homelab cluster has
      # no reliable egress to grafana.com, so the preinstall loops on context
      # deadline exceeded and the pod never passes its startupProbe.
      "grafana.ini" = {
        plugins = {
          preinstall_disabled = true
        }
      }
      # Grafana 13.3.1 runs the app-platform apiserver, unified storage and
      # in-memory bleve search indexing during cold start. Under the fixed
      # homelab limits (250m CPU / 256Mi memory, owned by
      # monitoring/values/homelab.yaml and out of scope here) the HTTP server
      # binds only after ~90-120s and /api/health is briefly starved while the
      # search indexes build. A warm /api/health answers in single-digit ms, but
      # the default per-probe timeouts (startup 3s, readiness 1s) expire during
      # that cold-start window, so the startup probe repeatedly killed and
      # restarted the container in a loop that never converged inside Helm's 600s
      # wait. Only the per-probe timeoutSeconds is widened so a CPU-contended
      # health check still completes; the 300s startup budget
      # (periodSeconds * failureThreshold) and the readiness failure count are
      # unchanged, so a genuinely unhealthy Grafana is still caught.
      startupProbe = {
        httpGet = {
          path = "/api/health"
          port = "grafana"
        }
        periodSeconds    = 10
        timeoutSeconds   = 10
        failureThreshold = 30
      }
      readinessProbe = {
        httpGet = {
          path = "/api/health"
          port = "grafana"
        }
        periodSeconds    = 10
        timeoutSeconds   = 10
        failureThreshold = 3
      }
    }
  })
}
