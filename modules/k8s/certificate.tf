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

###
# Regional certificate for the internal Gateway.
#
# Same two names, issued separately because a regional load balancer can only
# use a regional certificate. Regional Google-managed certificates accept only
# a PER_PROJECT_RECORD DNS authorization in the same region; its CNAME is an
# _acme-challenge_<hash> name, so it sits beside the global FIXED_RECORD one in
# the public zone without colliding. The record goes in the public zone, not the
# private one, because the CA validates over public DNS.
#
# No certificate map: gke-l7-rilb takes the certificate by name per listener
# (networking.gke.io/cert-manager-certs); the certmap annotation is global-only.
###
resource "google_certificate_manager_dns_authorization" "internal" {
  count = var.create ? 1 : 0

  project  = var.project
  name     = "coder-dnsauth-int-${var.unique_id}"
  location = var.region
  domain   = var.coder_fqdn
  type     = "PER_PROJECT_RECORD"
}

resource "google_dns_record_set" "authorization_internal" {
  count = var.create ? 1 : 0

  project      = var.project
  managed_zone = var.dns_zone_name
  name         = google_certificate_manager_dns_authorization.internal[0].dns_resource_record[0].name
  type         = google_certificate_manager_dns_authorization.internal[0].dns_resource_record[0].type
  ttl          = 300
  rrdatas      = [google_certificate_manager_dns_authorization.internal[0].dns_resource_record[0].data]
}

resource "google_certificate_manager_certificate" "internal" {
  count = var.create ? 1 : 0

  project  = var.project
  name     = "coder-cert-int-${var.unique_id}"
  location = var.region

  managed {
    domains            = [var.coder_fqdn, var.coder_wildcard_fqdn]
    dns_authorizations = [google_certificate_manager_dns_authorization.internal[0].id]
  }
}
