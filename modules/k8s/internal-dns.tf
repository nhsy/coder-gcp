###
# Split-horizon DNS.
#
# A private zone with the same name as the public one, visible only to this
# VPC. Workspace VMs resolve through the metadata server, and pods through
# kube-dns, which forwards non-cluster names to the node's resolver -- the same
# metadata server -- so both see these records instead of the public ones.
# coderd's own self-checks against CODER_ACCESS_URL land here too.
#
# The private zone shadows the public one entirely inside the VPC: a name that
# exists only in the public zone does not resolve from in here. Only the apex
# and the wildcard are needed, because those are the two names Coder serves.
#
# It lives beside the internal Gateway rather than in modules/network so split
# horizon arrives in the same apply as the load balancer it points at. The
# depends_on orders creation after the release only; it does not wait for the
# load balancer or the regional certificate, which is what internal:wait is for.
###
resource "google_dns_managed_zone" "private" {
  count = var.create ? 1 : 0

  project     = var.project
  name        = "coder-private-${var.unique_id}"
  dns_name    = "${var.coder_fqdn}."
  description = "Split horizon: Coder names resolve to the internal Gateway inside the VPC"
  visibility  = "private"

  private_visibility_config {
    networks {
      network_url = var.network_self_link
    }
  }
}

resource "google_dns_record_set" "private" {
  for_each = var.create ? toset([var.coder_fqdn, var.coder_wildcard_fqdn]) : toset([])

  project      = var.project
  managed_zone = google_dns_managed_zone.private[0].name
  name         = "${each.value}."
  type         = "A"
  ttl          = 300
  rrdatas      = [var.internal_lb_ip_address]

  depends_on = [helm_release.coder_prereqs]
}
