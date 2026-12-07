# Plan-level invariants of the homelab monitoring root (#146). No live cluster,
# no HCP credentials and no chart download: the helm provider is mocked.
#
# The "*_source" runs scan this root's own *.tf files. They are
# repository-structure invariants, not a semantic proof of the Terraform graph.
# The authoritative evidence for the resource types actually planned is the
# maintainer's saved-plan JSON inspection (docs/monitoring-homelab.md).

mock_provider "helm" {}

variables {
  kubeconfig_path    = "/dev/null"
  kubernetes_context = "test"
}

run "release_identity" {
  command = plan

  assert {
    condition = (
      helm_release.kube_prometheus_stack.name == "kube-prometheus-stack" &&
      helm_release.kube_prometheus_stack.name == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).helmRelease.name
    )
    error_message = "The Helm release name must be kube-prometheus-stack, as recorded in monitoring/versions.yaml."
  }

  assert {
    condition = (
      helm_release.kube_prometheus_stack.namespace == "monitoring" &&
      helm_release.kube_prometheus_stack.namespace == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).helmRelease.namespace
    )
    error_message = "The release must be installed into the platform-owned monitoring namespace."
  }

  assert {
    condition = (
      helm_release.kube_prometheus_stack.repository == "https://prometheus-community.github.io/helm-charts" &&
      helm_release.kube_prometheus_stack.repository == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).kubePrometheusStack.repositoryUrl
    )
    error_message = "The chart repository must be the pinned prometheus-community repository URL from monitoring/versions.yaml."
  }

  assert {
    condition = (
      helm_release.kube_prometheus_stack.chart == "kube-prometheus-stack" &&
      helm_release.kube_prometheus_stack.chart == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).kubePrometheusStack.chart
    )
    error_message = "The chart must be kube-prometheus-stack, as recorded in monitoring/versions.yaml."
  }

  assert {
    condition = (
      helm_release.kube_prometheus_stack.version == "93.9.0" &&
      helm_release.kube_prometheus_stack.version == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).kubePrometheusStack.version
    )
    error_message = "The chart version must be exactly the #145 pin 93.9.0 from monitoring/versions.yaml."
  }

  assert {
    condition     = helm_release.kube_prometheus_stack.create_namespace == false
    error_message = "The monitoring namespace is platform-owned; the release must not create it."
  }

  assert {
    condition     = helm_release.kube_prometheus_stack.skip_crds == true
    error_message = "The release must never install Prometheus Operator CRDs."
  }

  assert {
    condition = (
      helm_release.kube_prometheus_stack.take_ownership == false &&
      helm_release.kube_prometheus_stack.upgrade_install == false
    )
    error_message = "The release must never adopt objects it did not create."
  }

  assert {
    condition = (
      helm_release.kube_prometheus_stack.set == null &&
      helm_release.kube_prometheus_stack.set_list == null &&
      helm_release.kube_prometheus_stack.set_sensitive == null
    )
    error_message = "Values must come only from the values list; no set, set_list or set_sensitive."
  }
}

run "values_layering" {
  command = plan

  assert {
    condition     = length(helm_release.kube_prometheus_stack.values) == 4
    error_message = "Exactly four values layers are expected: base, homelab, generated content, homelab runtime overlay."
  }

  assert {
    condition     = helm_release.kube_prometheus_stack.values[0] == file("${path.module}/../../monitoring/values/base.yaml")
    error_message = "Layer 1 must be monitoring/values/base.yaml, passed verbatim."
  }

  assert {
    condition     = helm_release.kube_prometheus_stack.values[1] == file("${path.module}/../../monitoring/values/homelab.yaml")
    error_message = "Layer 2 must be monitoring/values/homelab.yaml, passed verbatim."
  }

  assert {
    condition     = helm_release.kube_prometheus_stack.values[2] == file("${path.module}/../../monitoring/values/generated/content.yaml")
    error_message = "Layer 3 must be monitoring/values/generated/content.yaml, passed verbatim (single rules/dashboards injection mechanism)."
  }

  assert {
    condition     = helm_release.kube_prometheus_stack.values[3] == local.homelab_runtime_values
    error_message = "Layer 4 must be the Terraform-generated homelab runtime overlay."
  }


  # The homelab runtime overlay may only contain Prometheus storage settings
  # plus the Grafana plugin-preinstall disable and the startup/readiness probes
  # retuned for slow, egress-constrained, CPU-limited homelab startup.
  assert {
    condition = (
      toset(keys(yamldecode(helm_release.kube_prometheus_stack.values[3]))) == toset(["grafana", "prometheus"]) &&
      keys(yamldecode(helm_release.kube_prometheus_stack.values[3]).prometheus) == ["prometheusSpec"] &&
      toset(keys(yamldecode(helm_release.kube_prometheus_stack.values[3]).prometheus.prometheusSpec)) == toset(["retentionSize", "storageSpec", "persistentVolumeClaimRetentionPolicy"]) &&
      toset(keys(yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana)) == toset(["grafana.ini", "readinessProbe", "startupProbe"]) &&
      keys(yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana["grafana.ini"]) == ["plugins"] &&
      keys(yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana["grafana.ini"].plugins) == ["preinstall_disabled"] &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana["grafana.ini"].plugins.preinstall_disabled == true &&
      toset(keys(yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.startupProbe)) == toset(["httpGet", "periodSeconds", "timeoutSeconds", "failureThreshold"]) &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.startupProbe.httpGet.path == "/api/health" &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.startupProbe.httpGet.port == "grafana" &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.startupProbe.periodSeconds == 10 &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.startupProbe.timeoutSeconds == 10 &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.startupProbe.failureThreshold == 30 &&
      toset(keys(yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.readinessProbe)) == toset(["httpGet", "periodSeconds", "timeoutSeconds", "failureThreshold"]) &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.readinessProbe.httpGet.path == "/api/health" &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.readinessProbe.httpGet.port == "grafana" &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.readinessProbe.periodSeconds == 10 &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.readinessProbe.timeoutSeconds == 10 &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).grafana.readinessProbe.failureThreshold == 3
    )
    error_message = "The homelab runtime overlay may contain only Prometheus storage settings, grafana.ini.plugins.preinstall_disabled=true, and the exact Grafana startupProbe and readinessProbe contracts."
  }
}

# Each contract value is asserted in the layer that defines it, and every later
# layer must leave it unset, so the asserted value is the effective one.
run "contract_values_not_overridden" {
  command = plan

  assert {
    condition = (
      yamldecode(helm_release.kube_prometheus_stack.values[0]).crds.enabled == false &&
      alltrue([for i in [1, 2, 3] : try(yamldecode(helm_release.kube_prometheus_stack.values[i]).crds.enabled, null) == null])
    )
    error_message = "crds.enabled must be false (base.yaml) and not overridden by a later layer."
  }

  assert {
    condition = (
      yamldecode(helm_release.kube_prometheus_stack.values[0]).alertmanager.enabled == false &&
      alltrue([for i in [1, 2, 3] : try(yamldecode(helm_release.kube_prometheus_stack.values[i]).alertmanager.enabled, null) == null])
    )
    error_message = "Alertmanager must be disabled (base.yaml) and not overridden by a later layer."
  }

  assert {
    condition = (
      yamldecode(helm_release.kube_prometheus_stack.values[0]).grafana.service.type == "ClusterIP" &&
      alltrue([for i in [1, 2, 3] : try(yamldecode(helm_release.kube_prometheus_stack.values[i]).grafana.service.type, null) == null])
    )
    error_message = "The Grafana Service must be ClusterIP (base.yaml) and not overridden by a later layer."
  }

  assert {
    condition = (
      yamldecode(helm_release.kube_prometheus_stack.values[0]).grafana.ingress.enabled == false &&
      alltrue([for i in [1, 2, 3] : try(yamldecode(helm_release.kube_prometheus_stack.values[i]).grafana.ingress, null) == null])
    )
    error_message = "The Grafana Ingress must be disabled (base.yaml) and not overridden by a later layer."
  }

  assert {
    condition = (
      yamldecode(helm_release.kube_prometheus_stack.values[0]).grafana["grafana.ini"]["auth.anonymous"].enabled == false &&
      alltrue([for i in [1, 2, 3] : try(yamldecode(helm_release.kube_prometheus_stack.values[i]).grafana["grafana.ini"]["auth.anonymous"], null) == null])
    )
    error_message = "Grafana anonymous access must be disabled (base.yaml) and auth.anonymous not overridden by a later layer (the homelab runtime overlay's grafana.ini carries only plugins.preinstall_disabled)."
  }

  assert {
    condition = (
      yamldecode(helm_release.kube_prometheus_stack.values[0]).grafana.admin.existingSecret == "grafana-admin" &&
      yamldecode(helm_release.kube_prometheus_stack.values[0]).grafana.admin.userKey == "admin-user" &&
      yamldecode(helm_release.kube_prometheus_stack.values[0]).grafana.admin.passwordKey == "admin-password" &&
      alltrue([for i in [1, 2, 3] : try(yamldecode(helm_release.kube_prometheus_stack.values[i]).grafana.admin, null) == null])
    )
    error_message = "Grafana must use the external Secret grafana-admin (keys admin-user, admin-password), not overridden by a later layer."
  }

  assert {
    condition = (
      yamldecode(helm_release.kube_prometheus_stack.values[1]).prometheus.prometheusSpec.retention == "7d" &&
      alltrue([for i in [2, 3] : try(yamldecode(helm_release.kube_prometheus_stack.values[i]).prometheus.prometheusSpec.retention, null) == null])
    )
    error_message = "Prometheus retention must be 7d (homelab.yaml) and not overridden by a later layer."
  }
}

run "prometheus_storage" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[3]).prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.resources.requests.storage == "5Gi"
    error_message = "The Prometheus PVC must request 5Gi."
  }

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[3]).prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.storageClassName == "local-path"
    error_message = "The Prometheus PVC must use the local-path StorageClass."
  }

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[3]).prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.accessModes == ["ReadWriteOnce"]
    error_message = "The Prometheus PVC must be ReadWriteOnce."
  }

  assert {
    condition     = yamldecode(helm_release.kube_prometheus_stack.values[3]).prometheus.prometheusSpec.retentionSize == "4GiB"
    error_message = "Prometheus retentionSize must be 4GiB."
  }

  assert {
    condition = (
      local.prometheus_retention_size_gib < local.prometheus_pvc_size_gib &&
      local.prometheus_retention_size_gib <= local.prometheus_pvc_size_gib * 0.8
    )
    error_message = "retentionSize must stay numerically below the PVC target (at most 80%), leaving room for WAL/head/compaction."
  }

  assert {
    condition = (
      yamldecode(helm_release.kube_prometheus_stack.values[3]).prometheus.prometheusSpec.persistentVolumeClaimRetentionPolicy.whenDeleted == "Retain" &&
      yamldecode(helm_release.kube_prometheus_stack.values[3]).prometheus.prometheusSpec.persistentVolumeClaimRetentionPolicy.whenScaled == "Retain"
    )
    error_message = "The Prometheus PVC must be retained on StatefulSet deletion and scale-down."
  }
}

run "no_grafana_plaintext" {
  command = plan

  assert {
    condition = alltrue([
      for i in [0, 1, 2, 3] :
      try(yamldecode(helm_release.kube_prometheus_stack.values[i]).grafana.adminPassword, null) == null &&
      try(yamldecode(helm_release.kube_prometheus_stack.values[i]).grafana.adminUser, null) == null
    ])
    error_message = "No values layer may carry Grafana admin credentials; only the external Secret is referenced."
  }

  # Repository-structure invariant over this root's *.tf files.
  assert {
    condition = alltrue([
      for f in fileset(path.module, "*.tf") :
      length(regexall("(?m)^\\s*(set|set_list|set_sensitive|set_wo|set_wo_revision)\\s*=|experiments|adminPassword|admin-password", file("${path.module}/${f}"))) == 0
    ])
    error_message = "The root must not pass values through set*/write-only arguments, enable the manifest experiment, or mention Grafana credentials."
  }
}

run "forbidden_constructs_source" {
  command = plan

  # Repository-structure invariants over this root's *.tf files (not a semantic
  # proof of the graph; see the saved-plan JSON check in the runbook).
  assert {
    condition = alltrue([
      for f in fileset(path.module, "*.tf") :
      length(regexall("(?m)^\\s*(resource|data)\\s+\"kubernetes_", file("${path.module}/${f}"))) == 0
    ])
    error_message = "No kubernetes_* resource or data source is allowed (namespace, ResourceQuota, LimitRange, manifest, Secret, ...)."
  }

  assert {
    condition = alltrue([
      for f in fileset(path.module, "*.tf") :
      length(regexall("(?m)^\\s*data\\s+\"", file("${path.module}/${f}"))) == 0
    ])
    error_message = "No Terraform data source is allowed in this root."
  }

  assert {
    condition = alltrue([
      for f in fileset(path.module, "*.tf") :
      length(regexall("(?m)^\\s*module\\s+\"", file("${path.module}/${f}"))) == 0
    ])
    error_message = "No module calls are allowed, so the root-only scan covers the whole configuration."
  }

  assert {
    condition = alltrue([
      for f in fileset(path.module, "*.tf") :
      length(regexall("terraform_remote_state", file("${path.module}/${f}"))) == 0
    ])
    error_message = "No terraform_remote_state is allowed (no cross-workspace coupling)."
  }

  assert {
    condition = (
      sum([for f in fileset(path.module, "*.tf") : length(regexall("(?m)^\\s*resource\\s+\"", file("${path.module}/${f}")))]) == 1 &&
      sum([for f in fileset(path.module, "*.tf") : length(regexall("(?m)^\\s*resource\\s+\"helm_release\"\\s+\"kube_prometheus_stack\"", file("${path.module}/${f}")))]) == 1
    )
    error_message = "Exactly one Terraform resource is allowed, and it must be helm_release.kube_prometheus_stack."
  }
}

run "kubeconfig_path_required" {
  command = plan

  variables {
    kubeconfig_path = "  "
  }

  expect_failures = [var.kubeconfig_path]
}

run "kubernetes_context_required" {
  command = plan

  variables {
    kubernetes_context = ""
  }

  expect_failures = [var.kubernetes_context]
}
