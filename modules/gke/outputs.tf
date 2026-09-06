output "cluster" {
  value = google_container_cluster.default
}

output "name" {
  value = google_container_cluster.default.name
}

output "location" {
  value = google_container_cluster.default.location
}

output "endpoint" {
  value     = google_container_cluster.default.endpoint
  sensitive = true
}

output "ca_certificate" {
  value     = google_container_cluster.default.master_auth[0].cluster_ca_certificate
  sensitive = true
}

output "node_pools" {
  value = { for k, v in google_container_node_pool.default : k => v.name }
}
