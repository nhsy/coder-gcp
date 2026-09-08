###
# Private services access.
#
# A private-IP Cloud SQL instance does not live in this VPC: it lives in a
# Google-managed producer network peered to it, and the peering needs a block of
# this VPC's address space reserved for the producer side. That is what the
# global address below is -- an allocation, not a subnet, so nothing in the VPC
# is ever assigned an address from it.
#
# Both resources live here rather than in modules/network so that every piece of
# the Cloud SQL path is gated by one var.create. In in-cluster mode the VPC is
# then byte-identical to what it was before this module existed, which is what
# makes switching database_mode an additive change rather than a network rebuild.
###
resource "google_compute_global_address" "psa" {
  count = var.create ? 1 : 0

  name          = "psa-${var.unique_id}"
  project       = var.project
  description   = "Private services access allocation for Cloud SQL"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  address       = var.psa_address
  prefix_length = var.psa_prefix_length
  network       = var.network_id
}

# REMOVE_PEERING is what makes a teardown complete in one run, and it is the
# same class of trap as the Cloud Armor policy the GKE Gateway controller still
# references at destroy time. A connection cannot be deleted until every service
# instance reachable through it is gone *and the producer has released the
# resources behind them* -- and Cloud SQL deliberately retains them, so that a
# deleted instance can still be restored. The delete is therefore rejected with
# "Producer services (e.g. CloudSQL, Cloud Memstore, etc.) are still using this
# connection", and since a network cannot be deleted while a peering references
# it, that failure lands on module.network rather than here: it stops both
# task destroy and task destroy:lite one step past this module. ABANDON does not
# help -- it drops the connection from state and leaves the peering in place, so
# the VPC is still undeletable.
#
# The caveats are real and this deployment clears all three. The peering is
# removed rather than the connection, so the connection may persist on the
# producer side; it is only safe once the instances are already gone, which
# Terraform's ordering guarantees; and recreating the connection later can
# require the *original* allocated range names, which is fine because
# psa-${var.unique_id} is stable -- the suffix lives in modules/prereqs, which
# survives a destroy:lite. Scoped to ephemeral labs like this one, not to
# routine operation of a network anything else depends on.
resource "google_service_networking_connection" "psa" {
  count = var.create ? 1 : 0

  network                 = var.network_id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.psa[0].name]
  deletion_policy         = "REMOVE_PEERING"
}

###
# The instance.
#
# deletion_protection is set twice, from the same variable, because the two
# flags guard different surfaces: the top-level one stops Terraform planning a
# destroy, and settings.deletion_protection_enabled stops the API accepting one
# from gcloud or the console. Setting only the first leaves the instance
# deletable outside Terraform; setting only the second leaves a destroy failing
# halfway through with an API error. A lab teardown needs both false, which is
# the same trap deletion_protection on the GKE cluster sets.
###
resource "google_sql_database_instance" "default" {
  count = var.create ? 1 : 0

  name             = "coder-${var.unique_id}"
  project          = var.project
  region           = var.region
  database_version = var.database_version

  deletion_protection = var.deletion_protection

  settings {
    # PostgreSQL 16 and later default to ENTERPRISE_PLUS when edition is unset,
    # and that edition accepts only the db-perf-optimized-N-* machine types --
    # so a lab-sized db-custom-* tier fails at create time with an Invalid Tier
    # error unless the edition is stated. It is stated.
    edition = var.edition
    tier    = var.tier

    availability_type           = var.availability_type
    disk_size                   = var.disk_size
    disk_autoresize             = var.disk_autoresize
    deletion_protection_enabled = var.deletion_protection

    backup_configuration {
      enabled                        = var.backup_enabled
      start_time                     = var.backup_start_time
      point_in_time_recovery_enabled = var.pitr_enabled
    }

    maintenance_window {
      day          = var.maintenance_window.day
      hour         = var.maintenance_window.hour
      update_track = var.maintenance_window.update_track
    }

    # Private IP only. ipv4_enabled = false means the instance is never assigned
    # a public address, so it is unreachable from the internet regardless of
    # firewall rules or an authorised-network mistake -- the single most
    # important setting in this module. It is hardcoded rather than a variable:
    # a public IP is not a sizing choice this deployment offers.
    #
    # There is deliberately no authorized_networks block. It applies only to the
    # public IP, so on a private-IP instance it is not a weaker control but no
    # control at all, and its absence is the point rather than an omission.
    # Coderd reaches the instance solely through the Auth Proxy sidecar over the
    # peering above.
    ip_configuration {
      ipv4_enabled    = false
      private_network = var.network_id

      # Pin the instance into the allocation this module reserved. Without it
      # Google picks any range allocated for private services access on the VPC,
      # which is stable today only because there is exactly one.
      allocated_ip_range = google_compute_global_address.psa[0].name

      # enable_private_path_for_google_cloud_services is likewise absent, and
      # left at the API default of false rather than stated. It opens a path to
      # the instance for other Google Cloud services in the project -- BigQuery
      # federated queries, Vertex AI -- reached through Google's own
      # infrastructure rather than the peering above, so it would quietly
      # contradict the sentence before it. Nothing here uses it, and an access
      # path nothing uses is surface without benefit. Turn it on the day
      # something needs it.
      ssl_mode = "ENCRYPTED_ONLY"
    }
  }

  # The peering has to exist before an instance can be given an address out of
  # it; the reference above is to the address, not to the connection, so the
  # dependency is not otherwise in the graph.
  depends_on = [google_service_networking_connection.psa]

  lifecycle {
    # disk_autoresize grows the disk behind Terraform's back, and disk_size is
    # authoritative in the API -- so without this the next apply would plan the
    # disk back down to var.disk_size, which Cloud SQL refuses, and the apply
    # fails. The variable stays a floor at creation and nothing more.
    ignore_changes = [settings[0].disk_size]
  }
}

###
# Coder's database. Charset and collation are deliberately left at the API
# defaults of UTF8 and en_US.UTF8, which is what Coder's migrations expect.
###
resource "google_sql_database" "coder" {
  count = var.create ? 1 : 0

  name     = var.database_name
  project  = var.project
  instance = google_sql_database_instance.default[0].name
}

###
# Alphanumeric only. The password is interpolated into a postgres:// URL in
# modules/k8s, and anything from the special set would have to be
# percent-encoded there -- a step nothing would fail loudly for getting wrong.
# Same shape as random_password.postgres on the in-cluster path.
###
resource "random_password" "db" {
  count = var.create ? 1 : 0

  length  = 32
  special = false
}

# A built-in PostgreSQL user rather than an IAM one. Built-in users are granted
# cloudsqlsuperuser, which carries the CREATE and ALTER rights Coder's schema
# migrations need, so no grants have to be applied out of band.
#
# ABANDON on deletion, for the reason the provider documents against this
# resource: a Postgres role cannot be dropped through the API once it has been
# granted SQL roles or owns objects, and this one owns every table Coder's
# migrations create. Left at the default, a teardown deletes the user before the
# instance -- they are siblings in the graph, both depending only on it -- and
# Postgres refuses, failing the destroy on a role that is about to be discarded
# with the instance seconds later anyway. ABANDON drops it from state and lets
# the instance delete take it, which is the same outcome without the error.
resource "google_sql_user" "coder" {
  count = var.create ? 1 : 0

  name     = var.username
  project  = var.project
  instance = google_sql_database_instance.default[0].name
  password = random_password.db[0].result

  deletion_policy = "ABANDON"
}
