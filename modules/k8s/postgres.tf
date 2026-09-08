###
# In-cluster PostgreSQL, and the connection URL both database modes share.
#
# The swappable seam has landed: with database_mode = "cloudsql" the instance
# itself lives in modules/cloudsql and the Helm release below drops out, but
# the artefact coderd reads does not change. This file owns the in-cluster
# release plus the URL construction for either mode -- nothing in coder.tf
# knows which one is in play.
#
# Chart 15.5.38 ships PostgreSQL 16.4.0, matching the architecture's PG16
# baseline. The image is pinned to the bitnamilegacy mirror: as of Aug 2025 the
# primary Bitnami catalogue only publishes a rolling `latest` tag for free use,
# which is not reproducible.
###
resource "random_password" "postgres" {
  count = var.create && var.database_mode == "in-cluster" ? 1 : 0

  length  = 32
  special = false
}

resource "helm_release" "postgres" {
  count = var.create && var.database_mode == "in-cluster" ? 1 : 0

  name       = "postgres"
  repository = "https://charts.bitnami.com/bitnami"
  chart      = "postgresql"
  version    = var.postgres_chart_version
  namespace  = kubernetes_namespace_v1.coder[0].metadata[0].name

  timeout = 600
  atomic  = true

  values = [
    templatefile("${path.module}/templates/postgres_values.tftpl", {
      image_repository = var.postgres_image_repository
      image_tag        = var.postgres_image_tag
      database         = var.postgres_database
      username         = var.postgres_username
      password         = one(random_password.postgres[*].result)
      storage_class    = kubernetes_storage_class_v1.workspace[0].metadata[0].name
      storage_size     = var.postgres_storage_size
      cpu_request      = var.postgres_resources.cpu_request
      cpu_limit        = var.postgres_resources.cpu_limit
      memory           = var.postgres_resources.memory
    })
  ]
}

locals {
  # In cloudsql mode the host is the Auth Proxy sidecar listening on loopback
  # inside the coderd pod, so sslmode=disable is correct rather than lax: the
  # hop it describes never leaves the pod, and the proxy holds the TLS 1.3
  # connection out to the instance.
  postgres_host = var.database_mode == "in-cluster" ? "postgres-postgresql.${var.namespace}.svc.cluster.local" : "127.0.0.1"

  # The three parts of the URL that differ by mode. one() rather than [0] on
  # the password: random_password.postgres has no instance in cloudsql mode,
  # and an index into an empty list errors even on the branch of a conditional
  # that is not taken.
  db_username = var.database_mode == "in-cluster" ? var.postgres_username : var.cloudsql_username
  db_name     = var.database_mode == "in-cluster" ? var.postgres_database : var.cloudsql_database_name
  db_password = var.database_mode == "in-cluster" ? one(random_password.postgres[*].result) : var.cloudsql_password

  postgres_url = var.create ? format(
    "postgres://%s:%s@%s:5432/%s?sslmode=disable",
    local.db_username,
    local.db_password,
    local.postgres_host,
    local.db_name,
  ) : ""
}

###
# The single artefact coderd reads, created in both modes -- only the host in
# the URL differs. Gated on var.create alone, which is now correct: before the
# URL was built for either mode this secret was created with an empty string in
# cloudsql mode, and coderd started with no database.
###
resource "kubernetes_secret_v1" "coder_db_url" {
  count = var.create ? 1 : 0

  metadata {
    name      = "coder-db-url"
    namespace = kubernetes_namespace_v1.coder[0].metadata[0].name
  }

  data = {
    url = local.postgres_url
  }

  type = "Opaque"
}
