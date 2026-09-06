locals {
  security_policy_name = "coder-policy-${var.unique_id}"
}

###
# Cloud Armor.
#
# The allowlist deliberately includes the Cloud NAT egress addresses as well as
# the operator IP. coderd and every workspace agent dial the public
# CODER_ACCESS_URL, so that traffic leaves the VPC through NAT and re-enters
# through the load balancer -- it is not a loopback, and Cloud Armor sees the
# NAT address as the source. Omitting it produces a deployment that looks
# healthy in a browser while agents silently fail to register.
###
resource "google_compute_security_policy" "default" {
  count = var.create && var.cloud_armour_enabled ? 1 : 0

  project = var.project
  name    = local.security_policy_name

  # Cloud Armor stops at the first rule whose match succeeds, in priority order,
  # so this rule is the allowlist and the one below is the default deny.
  #
  # It deliberately does not throttle. enforce_on_key = "IP" counts against the
  # source address Cloud Armor sees, and everything inside the cluster arrives
  # from the same handful of Cloud NAT addresses -- coderd, every workspace
  # agent and every in-cluster call to the public URL share one key. A per-IP
  # threshold is therefore a whole-cluster threshold, and modest use crosses it:
  # a dashboard load with its websockets, or a template push, is enough to start
  # returning 429 to traffic that is already allowlisted.
  #
  # Restoring it means keying on something that distinguishes callers, not
  # raising the number. Ingress is already restricted to the allowlist above,
  # which is what actually bounds exposure here.
  rule {
    action      = "allow"
    priority    = "1000"
    description = "Allow operator and cluster egress addresses"

    match {
      versioned_expr = "SRC_IPS_V1"

      config {
        src_ip_ranges = var.cloud_armour_whitelist_cidrs
      }
    }
  }

  rule {
    action      = "deny(403)"
    priority    = "2147483647"
    description = "Default deny"

    match {
      versioned_expr = "SRC_IPS_V1"

      config {
        src_ip_ranges = ["*"]
      }
    }
  }

  timeouts {
    delete = "30m"
  }
}

###
# Gateway API objects live in a local chart: the Gateway, HTTPRoute,
# GCPBackendPolicy and HealthCheckPolicy are GKE-specific CRDs that Terraform
# cannot manage without a live cluster at plan time.
###
resource "helm_release" "coder_prereqs" {
  count = var.create ? 1 : 0

  name      = "coder-prereqs"
  chart     = "${path.root}/charts/coder-prereqs"
  namespace = kubernetes_namespace_v1.coder[0].metadata[0].name

  timeout = 600

  set = [
    {
      name  = "namespace"
      value = kubernetes_namespace_v1.coder[0].metadata[0].name
    },
    {
      name  = "gatewayName"
      value = var.gateway_name
    },
    {
      name  = "fqdn"
      value = var.coder_fqdn
    },
    {
      name  = "wildcardFqdn"
      value = var.coder_wildcard_fqdn
    },
    {
      name  = "certificateMapName"
      value = google_certificate_manager_certificate_map.default[0].name
    },
    {
      name  = "lbIpAddressName"
      value = var.lb_ip_address_name
    },
    {
      name  = "securityPolicyName"
      value = var.cloud_armour_enabled ? google_compute_security_policy.default[0].name : ""
    },
    {
      name  = "serviceName"
      value = "coder"
    },
  ]
}
