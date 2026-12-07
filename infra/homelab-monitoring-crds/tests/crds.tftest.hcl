# Plan-level invariants of the homelab monitoring CRD root (#146 Part B). No live
# cluster, no HCP credentials and no chart download: the helm provider is mocked.
#
# The "*_source" runs scan this root's own *.tf files. They are
# repository-structure invariants, not a semantic proof of the Terraform graph,
# and they do NOT replace the live ownership/zero-CR checks in the runbook. The
# authoritative evidence for the resource types actually planned is the
# maintainer's saved-plan JSON inspection (docs/monitoring-homelab.md).

mock_provider "helm" {}

variables {
  kubeconfig_path    = "/dev/null"
  kubernetes_context = "test"
}

run "release_identity" {
  command = plan

  # Release name is the chart name, so the CRDs carry
  # meta.helm.sh/release-name=prometheus-operator-crds (OWNED teardown re-verify).
  assert {
    condition = (
      helm_release.prometheus_operator_crds.name == "prometheus-operator-crds" &&
      helm_release.prometheus_operator_crds.name == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).prometheusOperatorCrds.chart
    )
    error_message = "The Helm release name must be prometheus-operator-crds, matching the chart name in monitoring/versions.yaml."
  }

  assert {
    condition = (
      helm_release.prometheus_operator_crds.namespace == "monitoring" &&
      helm_release.prometheus_operator_crds.namespace == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).helmRelease.namespace
    )
    error_message = "The release must store its metadata in the platform-owned monitoring namespace."
  }

  assert {
    condition = (
      helm_release.prometheus_operator_crds.repository == "https://prometheus-community.github.io/helm-charts" &&
      helm_release.prometheus_operator_crds.repository == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).prometheusOperatorCrds.repositoryUrl
    )
    error_message = "The chart repository must be the pinned prometheus-community repository URL from monitoring/versions.yaml."
  }

  assert {
    condition = (
      helm_release.prometheus_operator_crds.chart == "prometheus-operator-crds" &&
      helm_release.prometheus_operator_crds.chart == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).prometheusOperatorCrds.chart
    )
    error_message = "The chart must be prometheus-operator-crds, as recorded in monitoring/versions.yaml."
  }

  assert {
    condition = (
      helm_release.prometheus_operator_crds.version == "33.0.2" &&
      helm_release.prometheus_operator_crds.version == yamldecode(file("${path.module}/../../monitoring/versions.yaml")).prometheusOperatorCrds.version
    )
    error_message = "The chart version must be exactly the #145 pin 33.0.2 from monitoring/versions.yaml."
  }
}

run "lifecycle_safety" {
  command = plan

  assert {
    condition     = helm_release.prometheus_operator_crds.create_namespace == false
    error_message = "The monitoring namespace is platform-owned; the release must not create it."
  }

  assert {
    condition = (
      helm_release.prometheus_operator_crds.take_ownership == false &&
      helm_release.prometheus_operator_crds.upgrade_install == false
    )
    error_message = "The release must never adopt CRDs it did not create (take_ownership and upgrade_install both false)."
  }

  # No value overrides of any kind: the pinned chart installs all 10 CRDs with
  # its defaults, and no override may alter CRD selection or lifecycle.
  assert {
    condition     = try(length(helm_release.prometheus_operator_crds.values), 0) == 0
    error_message = "The release must pass no values overrides."
  }

  assert {
    condition = (
      helm_release.prometheus_operator_crds.set == null &&
      helm_release.prometheus_operator_crds.set_list == null &&
      helm_release.prometheus_operator_crds.set_sensitive == null
    )
    error_message = "No set, set_list or set_sensitive overrides are allowed."
  }
}

run "no_overrides_and_no_keep_source" {
  command = plan

  # Repository-structure invariant over this root's *.tf files: no values are
  # injected through set*/write-only arguments, and the manifest experiment is
  # not enabled.
  assert {
    condition = alltrue([
      for f in fileset(path.module, "*.tf") :
      length(regexall("(?m)^\\s*(set|set_list|set_sensitive|set_wo|set_wo_revision)\\s*=|experiments", file("${path.module}/${f}"))) == 0
    ])
    error_message = "The root must not pass values through set*/write-only arguments or enable the manifest experiment."
  }

  # No keep semantics: the source must never introduce a resource-policy keep
  # annotation, which would leave the CRDs behind on an OWNED full teardown.
  assert {
    condition = alltrue([
      for f in fileset(path.module, "*.tf") :
      length(regexall("resource-policy", file("${path.module}/${f}"))) == 0
    ])
    error_message = "The root must not add a helm.sh/resource-policy annotation; CRDs must stay deletable on an OWNED full teardown."
  }
}

run "structure_source" {
  command = plan

  # Repository-structure invariants over this root's *.tf files (not a semantic
  # proof of the graph; see the saved-plan JSON check in the runbook).
  assert {
    condition = alltrue([
      for f in fileset(path.module, "*.tf") :
      length(regexall("(?m)^\\s*(resource|data)\\s+\"kubernetes_", file("${path.module}/${f}"))) == 0
    ])
    error_message = "No kubernetes_* resource or data source is allowed in the CRD root."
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
      sum([for f in fileset(path.module, "*.tf") : length(regexall("(?m)^\\s*resource\\s+\"helm_release\"\\s+\"prometheus_operator_crds\"", file("${path.module}/${f}")))]) == 1
    )
    error_message = "Exactly one Terraform resource is allowed, and it must be helm_release.prometheus_operator_crds."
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
