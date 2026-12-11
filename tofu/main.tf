locals {
  project     = "wazuh-lab-516914"
  region      = "europe-central2"
  agents_cidr = "10.10.0.0/24"     # podsieć klastra Inkwell
  iap_cidr    = "35.235.240.0/20"  # stały zakres tunelu IAP Google
}

resource "google_compute_network" "wazuh" {
  name                    = "wazuh-vpc"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "wazuh" {
  name          = "wazuh-subnet"
  region        = local.region
  ip_cidr_range = "10.20.0.0/24"
  network       = google_compute_network.wazuh.id
}

resource "google_compute_firewall" "agents" {
  name          = "wazuh-allow-agents"
  network       = google_compute_network.wazuh.name
  direction     = "INGRESS"
  source_ranges = [local.agents_cidr]
  target_tags   = ["wazuh"]

  allow {
    protocol = "tcp"
    ports    = ["1514", "1515"]
  }
}

resource "google_compute_firewall" "iap" {
  name          = "wazuh-allow-iap"
  network       = google_compute_network.wazuh.name
  direction     = "INGRESS"
  source_ranges = [local.iap_cidr]
  target_tags   = ["wazuh"]

  allow {
    protocol = "tcp"
    ports    = ["22", "443"]
  }
}
