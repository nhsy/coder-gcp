output "instance_name" {
  value = try(google_sql_database_instance.default[0].name, null)
}

# The <project>:<region>:<instance> triple the Auth Proxy takes as its argument.
output "instance_connection_name" {
  value = try(google_sql_database_instance.default[0].connection_name, null)
}

output "private_ip_address" {
  value = try(google_sql_database_instance.default[0].private_ip_address, null)
}

output "database_name" {
  value = try(google_sql_database.coder[0].name, null)
}

output "username" {
  value = try(google_sql_user.coder[0].name, null)
}

output "password" {
  value     = try(random_password.db[0].result, null)
  sensitive = true
}

output "psa_range_name" {
  value = try(google_compute_global_address.psa[0].name, null)
}
