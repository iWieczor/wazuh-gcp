locals {
  project     = "wazuh-lab-516914"
  region      = "europe-central2"
  agents_cidr = "10.10.0.0/24"    # podsieć klastra Inkwell
  iap_cidr    = "35.235.240.0/20" # stały zakres tunelu IAP Google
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
  description   = "SSH i panel tylko przez tunel IAP"
  network       = google_compute_network.wazuh.name
  direction     = "INGRESS"
  source_ranges = [local.iap_cidr]
  target_tags   = ["wazuh"]

  allow {
    protocol = "tcp"
    ports    = ["22", "443"]
  }
}

resource "google_compute_instance" "wazuh" {
  name                = "wazuh"
  zone                = "europe-central2-a"
  machine_type        = "e2-custom-4-8192" # oficjalne minimum all-in-one
  tags                = ["wazuh"]          # na ten tag celują reguły firewalla
  deletion_protection = true               # NOWE: GCP odmówi usunięcia (konsola, gcloud, tofu)

  boot_disk {
    auto_delete = true
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = 60
      type  = "pd-balanced"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.wazuh.id
    network_ip = "10.20.0.10"
    access_config {} # efemeryczny publiczny adres; usuń tę linię, jeśli w 4a accessConfigs jest puste
  }

  metadata = {
    enable-oslogin = "TRUE"
  }

  # Brak bloku service_account = maszyna bez konta serwisowego (jak --no-service-account)

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [boot_disk[0].initialize_params[0].image]
  }
}

resource "google_compute_network_peering" "to_inkwell" {
  name         = "to-inkwell"
  network      = google_compute_network.wazuh.self_link
  peer_network = "https://www.googleapis.com/compute/v1/projects/devops-automation-514010/global/networks/inkwell-vpc"
}
