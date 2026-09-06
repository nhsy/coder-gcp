output "namespace" {
  value = try(kubernetes_namespace_v1.coder[0].metadata[0].name, null)
}

output "workspace_namespace" {
  value = try(kubernetes_namespace_v1.workspaces[0].metadata[0].name, null)
}

output "db_secret_name" {
  value = try(kubernetes_secret_v1.coder_db_url[0].metadata[0].name, null)
}

output "storage_class_name" {
  value = try(kubernetes_storage_class_v1.workspace[0].metadata[0].name, null)
}

output "certificate_map_name" {
  value = try(google_certificate_manager_certificate_map.default[0].name, null)
}

output "security_policy_name" {
  value = try(google_compute_security_policy.default[0].name, null)
}
