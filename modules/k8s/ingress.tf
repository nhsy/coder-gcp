locals {
  security_policy_name = "coder-policy-${var.unique_id}"
}

###
# Cloud Armor.
#
# Fronts the external Gateway only. In-VPC callers of CODER_ACCESS_URL --
# coderd's own checks, workspace VMs, anything inside a pod workspace -- resolve
# it through the private zone (internal-dns.tf) to the internal Gateway, which
# has no Cloud Armor, and pod agents dial the in-cluster Service directly. So
# no agent traffic reaches this policy from the Cloud NAT addresses any more.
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
    {
      name  = "internal.gatewayName"
      value = var.internal_gateway_name
    },
    {
      name  = "internal.addressName"
      value = var.internal_lb_ip_address_name
    },
    {
      name  = "internal.certificateName"
      value = google_certificate_manager_certificate.internal[0].name
    },
  ]
}
