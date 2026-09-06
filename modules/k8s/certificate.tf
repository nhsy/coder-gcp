###
# TLS comes from Certificate Manager, issued by Google and validated by DNS.
#
# Certificate Manager rather than a classic managed certificate because the
# latter cannot issue wildcards, and Coder's per-workspace applications are
# served from *.<fqdn>. A single DNS authorization on the apex covers both the
# apex and its wildcard.
#
# Issuance blocks until the zone's nameservers are delegated at the registrar.
# Until then the certificate sits in PROVISIONING with no useful error.
###
resource "google_certificate_manager_dns_authorization" "default" {
  count = var.create ? 1 : 0

  project  = var.project
  name     = "coder-dnsauth-${var.unique_id}"
  location = "global"
  domain   = var.coder_fqdn
  type     = "FIXED_RECORD"
}

resource "google_dns_record_set" "authorization" {
  count = var.create ? 1 : 0

  project      = var.project
  managed_zone = var.dns_zone_name
  name         = google_certificate_manager_dns_authorization.default[0].dns_resource_record[0].name
  type         = google_certificate_manager_dns_authorization.default[0].dns_resource_record[0].type
  ttl          = 300
  rrdatas      = [google_certificate_manager_dns_authorization.default[0].dns_resource_record[0].data]
}

resource "google_certificate_manager_certificate" "default" {
  count = var.create ? 1 : 0

  project  = var.project
  name     = "coder-cert-${var.unique_id}"
  location = "global"

  managed {
    domains            = [var.coder_fqdn, var.coder_wildcard_fqdn]
    dns_authorizations = [google_certificate_manager_dns_authorization.default[0].id]
  }
}

resource "google_certificate_manager_certificate_map" "default" {
  count = var.create ? 1 : 0

  project = var.project
  name    = "coder-cert-map-${var.unique_id}"
}

resource "google_certificate_manager_certificate_map_entry" "default" {
  count = var.create ? 1 : 0

  project      = var.project
  name         = "coder-cert-map-entry-${var.unique_id}"
  map          = google_certificate_manager_certificate_map.default[0].name
  certificates = [google_certificate_manager_certificate.default[0].id]
  matcher      = "PRIMARY"
}
