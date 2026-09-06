###
# In-cluster PostgreSQL.
#
# This is the swappable database seam. Coder consumes a connection URL from a
# Kubernetes secret and does not care where the database lives, so migrating to
# Cloud SQL means changing this file and the secret below -- nothing in
# coder.tf. Set database_mode = "cloudsql" when that lands.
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
      password         = random_password.postgres[0].result
      storage_class    = kubernetes_storage_class_v1.workspace[0].metadata[0].name
      storage_size     = var.postgres_storage_size
      cpu_request      = var.postgres_resources.cpu_request
      cpu_limit        = var.postgres_resources.cpu_limit
      memory           = var.postgres_resources.memory
    })
  ]
}

locals {
  postgres_host = var.create && var.database_mode == "in-cluster" ? "postgres-postgresql.${var.namespace}.svc.cluster.local" : ""

  postgres_url = var.create && var.database_mode == "in-cluster" ? format(
    "postgres://%s:%s@%s:5432/%s?sslmode=disable",
    var.postgres_username,
    random_password.postgres[0].result,
    local.postgres_host,
    var.postgres_database,
  ) : ""
}

###
# The single artefact coderd reads. Swapping to Cloud SQL replaces the value
# here and leaves the Helm release untouched.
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
