output "project" {
  description = "Project the stack is deployed into"
  value       = var.project
}

output "region" {
  description = "Region the stack is deployed into"
  value       = var.region
}

output "unique_id" {
  description = "Random suffix applied to resource names"
  value       = module.prereqs.unique_id
}

# Consumed by task coder:template:push:gce, which has to name the service
# account and subnet in template variables and cannot read module state.
output "workspace_gce_service_account_email" {
  description = "Service account attached to GCE workspace VMs. Holds no roles; exists for instance identity"
  value       = module.prereqs.workspace_gce_service_account_email
}

# Consumed by task coder:template:push, which passes it to the kubernetes
# template's runtime_class variable so workspace pods ask for the runtime the
# workspaces pool actually has. "runc" rather than empty for an unsandboxed
# pool, so the template variable can be required without having to accept an
# empty value. node_pools validates that the workspaces key exists.
output "workspace_runtime_class" {
  description = "Runtime pod workspaces run under: \"gvisor\" or \"runc\""
  value       = coalesce(local.node_pools["workspaces"].sandbox, "runc")
}

output "workspace_subnet_name" {
  description = "Subnet GCE workspace VMs are created in"
  value       = local.workspace_subnet_name
}

output "dns_zone_name" {
  description = "Name of the public Cloud DNS managed zone"
  value       = module.prereqs.dns_zone_name
}

output "dns_zone_name_servers" {
  description = "Nameservers to delegate at the registrar. Certificate issuance blocks until this delegation resolves"
  value       = module.prereqs.dns_zone_name_servers
}

output "artifact_registry_url" {
  description = "Docker repository for mirrored control plane and workspace images"
  value       = module.prereqs.artifact_registry_url
}

output "network_name" {
  description = "Name of the VPC"
  value       = module.network.network_name
}

output "nat_ip_addresses" {
  description = "Static Cloud NAT egress addresses, allowlisted on the GKE control plane"
  value       = module.network.nat_ip_addresses
}

output "gke_cluster_name" {
  description = "Name of the GKE cluster"
  value       = module.gke.name
}

output "gke_cluster_endpoint" {
  description = "GKE control plane endpoint"
  value       = module.gke.endpoint
  sensitive   = true
}

output "coder_fqdn" {
  description = "FQDN Coder is served on"
  value       = local.coder_fqdn
}

output "coder_url" {
  description = "URL of the Coder dashboard"
  value       = local.coder_url
}

output "coder_ip_address" {
  description = "Static global address fronting Coder"
  value       = module.prereqs.lb_ip_address
}

output "alert_notification_channel" {
  description = "Notification channel alerts are delivered to; unverified until the confirmation mail is acknowledged"
  value       = module.monitoring.notification_channel_id
}

output "alert_policies" {
  description = "Cloud Monitoring alert policies watching the Coder control plane"
  value       = module.monitoring.alert_policy_names
}

# Null in in-cluster mode. The password is deliberately not exposed: it reaches
# coderd through the coder-db-url Kubernetes secret and nothing else needs it.
output "cloudsql_instance_connection_name" {
  description = "Connection name the Auth Proxy sidecar dials, in project:region:instance form"
  value       = try(module.cloudsql.instance_connection_name, null)
}

output "cloudsql_private_ip_address" {
  description = "Private address of the Cloud SQL instance, reachable only over the VPC peering. The instance has no public address"
  value       = try(module.cloudsql.private_ip_address, null)
}
