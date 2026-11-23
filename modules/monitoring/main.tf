###
# Alerting on the Coder control plane.
#
# The metrics come from Google Managed Prometheus: coderd exposes /metrics on
# 2112 (CODER_PROMETHEUS_ENABLE in modules/k8s/templates/coder_values.tftpl)
# and the PodMonitoring in charts/coder-prereqs scrapes it. Nothing here talks
# to the cluster -- these are Cloud Monitoring policies evaluating PromQL
# server-side against series that GMP has already ingested, which is why this
# module needs only the google provider and never forces the kubernetes or helm
# providers to configure.
#
# The alternative was a GMP Rules CRD in charts/coder-prereqs. It is the more
# idiomatic Prometheus shape, but its alerts go to an Alertmanager, which would
# mean deploying one and holding its config in a Secret in gmp-public. Cloud
# Monitoring policies reach a native notification channel with none of that.
#
# Scope is deliberately coderd itself. Node, load balancer and certificate
# health are GKE and GCLB concerns with their own console surfaces; the alerts
# worth mail are the ones that mean Coder is broken in a way no dashboard is
# being watched for.
###

locals {
  ###
  # One condition per policy is not a style choice: Cloud Monitoring rejects a
  # policy holding several conditions when any of them is PromQL. Multiple
  # signals have to be combined inside the query instead.
  ###
  alert_policies = {
    coderd_down = {
      display_name = "Coder control plane down"
      alert_rule   = "CoderdDown"
      severity     = "critical"
      condition    = "coderd is not being scraped"
      duration     = "300s"

      # The absent_over_time half is load bearing. If the pod is deleted rather
      # than failing, the up series stops existing instead of going to zero, and
      # up == 0 alone goes quiet at precisely the moment the control plane is
      # most gone.
      query = "min_over_time(up{job=\"coder\"}[5m]) == 0 or absent_over_time(up{job=\"coder\"}[10m])"

      documentation = <<-EOT
        No successful scrape of coderd for five minutes: the deployment is down,
        crash looping, or its metrics endpoint has stopped serving.

        Start with `task coder:logs`, then `task coder:events` for scheduling
        and image pull failures.
      EOT
    }

    coderd_pubsub_disconnected = {
      display_name = "Coder disconnected from PostgreSQL"
      alert_rule   = "CoderdPubsubDisconnected"
      severity     = "critical"
      condition    = "coder_pubsub_connected is 0"
      duration     = "300s"
      query        = "coder_pubsub_connected == 0"

      documentation = <<-EOT
        coderd has lost its PostgreSQL pub/sub connection. It degrades rather
        than exits when this happens, so the pod stays Ready and no other alert
        catches it -- workspace state and agent connections go stale while the
        UI keeps serving.

        Check the database pod in the coder namespace and the coder-db-url
        secret (see the Cloud SQL seam in docs/ARCHITECTURE.md).
      EOT
    }

    coderd_no_provisioners = {
      display_name = "Coder has no provisioner daemons"
      alert_rule   = "CoderdNoProvisioners"
      severity     = "critical"
      condition    = "coderd_provisionerd_num_daemons is 0"
      duration     = "600s"
      query        = "coderd_provisionerd_num_daemons == 0"

      documentation = <<-EOT
        coderd reports zero provisioner daemons. Every workspace build queues
        indefinitely and users see a build that never starts rather than an
        error.

        The deployment runs in-process provisioners
        (CODER_PROVISIONER_DAEMONS); external provisionerd needs a Premium
        licence. Check `task coder:logs`.
      EOT
    }

    coderd_api_error_rate = {
      display_name = "Coder API error rate above 5%"
      alert_rule   = "CoderdApiErrorRate"
      severity     = "warning"
      condition    = "5xx responses exceed 5% of requests"

      # A ratio needs a duration of at least twice the evaluation interval;
      # Google documents shorter windows producing false incidents as the
      # numerator and denominator land in different sample periods.
      duration = "900s"

      # `or vector(0)` is required rather than tidy. With no 5xx at all the
      # numerator is an empty vector, the division returns no series, and the
      # condition reads as healthy by accident instead of by evaluation.
      query = "(sum(rate(coderd_api_requests_processed_total{code=~\"5..\"}[5m])) or vector(0)) / sum(rate(coderd_api_requests_processed_total[5m])) > 0.05"

      documentation = <<-EOT
        More than 5% of coderd API responses were 5xx over fifteen minutes.

        If the load balancer is also implicated, `task gateway:check` proves
        DNS, TLS and the Cloud Armor allowlist from outside; `task internal:check`
        proves the internal Gateway from inside the VPC.
      EOT
    }

    coder_workspace_builds_failing = {
      display_name = "Coder workspace builds failing"
      alert_rule   = "CoderWorkspaceBuildsFailing"
      severity     = "warning"
      condition    = "a workspace is in a failed build state"
      duration     = "900s"

      # A gauge labelled by status, so a failed build leaves a series behind
      # until the next build succeeds. Owner and template are kept so the
      # incident names the workspace rather than just counting.
      query = "sum by (workspace_owner, template_name) (coderd_workspace_latest_build_status{status=\"failed\"}) > 0"

      documentation = <<-EOT
        At least one workspace has been sitting in a failed build for fifteen
        minutes.

        Usually the template rather than the platform: check the build log in
        the Coder UI, then `task coder:events` for quota, image pull or
        scheduling failures in the coder-workspaces namespace.
      EOT
    }
  }
}

resource "google_monitoring_notification_channel" "email" {
  count = var.create && var.notification_enabled ? 1 : 0

  project      = var.project
  display_name = "Coder alerts (${var.unique_id})"
  type         = "email"

  labels = {
    email_address = var.alert_email
  }
}

resource "google_monitoring_alert_policy" "default" {
  for_each = var.create ? {
    for k, v in local.alert_policies : k => v
    if !(var.premium && k == "coderd_no_provisioners")
  } : {}

  project      = var.project
  display_name = "${each.value.display_name} (${var.unique_id})"
  combiner     = "OR"
  enabled      = true

  notification_channels = google_monitoring_notification_channel.email[*].id

  documentation {
    content   = each.value.documentation
    mime_type = "text/markdown"
    subject   = each.value.display_name
  }

  conditions {
    display_name = each.value.condition

    condition_prometheus_query_language {
      query               = each.value.query
      duration            = each.value.duration
      evaluation_interval = "60s"
      alert_rule          = each.value.alert_rule

      # Cloud Monitoring refuses to create a PromQL policy whose metric does not
      # already have a descriptor, and coderd_* descriptors only appear once the
      # deployment has been scraped. Without this the module cannot be applied
      # before Coder is running -- an ordering constraint, not a real dependency,
      # since a condition on a missing metric simply evaluates empty.
      disable_metric_validation = true

      labels = {
        severity = each.value.severity
      }
    }
  }

  user_labels = {
    component = "coder"
    managed   = "terraform"
  }
}
