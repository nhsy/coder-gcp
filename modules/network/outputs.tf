output "project" {
  value = google_compute_network.vpc.project
}

output "network" {
  value = google_compute_network.vpc
}

output "network_name" {
  value = google_compute_network.vpc.name
}

output "network_self_link" {
  value = google_compute_network.vpc.self_link
}

output "subnetworks" {
  value = google_compute_subnetwork.subnetwork
}

output "nat_ip_addresses" {
  value = google_compute_address.nat[*].address
}

output "router_name" {
  value = google_compute_router.router.name
}
