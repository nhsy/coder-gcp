locals {
  coder_fqdn = trimsuffix(var.dns_domain, ".")
}

###
# Public zone for Coder. The zone is authoritative only once its nameservers
# are delegated at the registrar -- Certificate Manager cannot validate the
# DNS authorization until that delegation resolves.
###
resource "google_dns_managed_zone" "default" {
  project     = var.project
  name        = "coder-${random_string.suffix.result}"
  dns_name    = "${local.coder_fqdn}."
  visibility  = "public"
  description = "Public zone for Coder on GKE"

  depends_on = [google_project_service.default]
}

###
# The static global address the load balancer fronts Coder on.
#
# It lives here rather than with the Gateway in modules/k8s so that the A
# records below can point at it. Those records belong with the zone, and the
# zone is created here -- putting the address in modules/k8s would mean passing
# it back into a module that already consumes this one's outputs, which is a
# cycle. Reserving it in phase 1 also means the address is known before the
# cluster exists, so DNS can propagate while the rest of the stack is built.
###
resource "google_compute_global_address" "default" {
  project = var.project
  name    = "lb-coder-${random_string.suffix.result}"

  depends_on = [google_project_service.default]
}

###
# Apex and wildcard records for the Coder load balancer. The wildcard serves
# per-workspace applications; without it workspace apps fall back to path-based
# routing, which breaks some IDE integrations.
###
resource "google_dns_record_set" "coder" {
  project      = var.project
  managed_zone = google_dns_managed_zone.default.name
  name         = "${local.coder_fqdn}."
  type         = "A"
  ttl          = 60
  rrdatas      = [google_compute_global_address.default.address]
}

resource "google_dns_record_set" "coder_wildcard" {
  project      = var.project
  managed_zone = google_dns_managed_zone.default.name
  name         = "*.${local.coder_fqdn}."
  type         = "A"
  ttl          = 60
  rrdatas      = [google_compute_global_address.default.address]
}
