data "google_compute_network" "wazuh" {
  name = "wazuh-vpc"
}

output "siec" {
  value = {
    id        = data.google_compute_network.wazuh.id
    podsieci  = data.google_compute_network.wazuh.subnetworks_self_links
  }
}
