output "unique_id" {
  value = random_string.suffix.result
}

output "project_number" {
  value = data.google_project.current.number
}

output "zone" {
  value = data.google_compute_zones.available.names[0]
}

output "zones" {
  value = data.google_compute_zones.available.names
}

output "node_service_account_emails" {
  value = { for k, v in google_service_account.nodes : k => v.email }
}

output "coderd_service_account_email" {
  value = google_service_account.coderd.email
}

# Null in community, where builds run inside coderd under coderd's identity.
output "provisioner_service_account_email" {
  value = try(google_service_account.provisioner[0].email, null)
}

output "artifact_registry_url" {
  value = "${google_artifact_registry_repository.default.location}-docker.pkg.dev/${var.project}/${google_artifact_registry_repository.default.repository_id}"
}

output "dns_zone_name" {
  value = google_dns_managed_zone.default.name
}

output "dns_zone_domain" {
  value = trimsuffix(google_dns_managed_zone.default.dns_name, ".")
}

output "dns_zone_name_servers" {
  value = google_dns_managed_zone.default.name_servers
}

output "secret_ids" {
  value = { for k, v in google_secret_manager_secret.default : k => v.secret_id }
}

# The same secrets by full resource name, projects/<project>/secrets/<id>, which
# is the form google_secret_manager_secret_version.secret takes. secret_ids above
# carries the short name a gcloud invocation wants; neither substitutes for the
# other.
output "secret_names" {
  value = { for k, v in google_secret_manager_secret.default : k => v.id }
}

output "lb_ip_address" {
  value = google_compute_global_address.default.address
}

output "lb_ip_address_name" {
  value = google_compute_global_address.default.name
}

output "workspace_compute_role_id" {
  value = google_project_iam_custom_role.workspace_compute.role_id
}

output "workspace_gce_service_account_email" {
  value = google_service_account.workspace_vm.email
}
