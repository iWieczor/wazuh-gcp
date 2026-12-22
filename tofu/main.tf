locals {
  iap_cidr = "35.235.240.0/20" # stały zakres tunelu IAP Google, ten sam w każdym projekcie
}

resource "google_compute_network" "wazuh" {
  name                    = "wazuh-vpc"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "wazuh" {
  name          = "wazuh-subnet"
  region        = var.region
  ip_cidr_range = var.wazuh_subnet_cidr
  network       = google_compute_network.wazuh.id
}

resource "google_compute_firewall" "agents" {
  name          = "wazuh-allow-agents"
  network       = google_compute_network.wazuh.name
  direction     = "INGRESS"
  source_ranges = var.agent_cidrs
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
  zone                = var.zone
  machine_type        = "e2-custom-4-8192" # oficjalne minimum all-in-one
  tags                = ["wazuh"]          # na ten tag celują reguły firewalla
  deletion_protection = true               # GCP odmówi usunięcia (konsola, gcloud, tofu)

  boot_disk {
    auto_delete = true
    initialize_params {
      # Odtworzenie ze snapshotu (sekcja „Odbudowa” w README):
      #   tofu apply -replace=google_compute_instance.wazuh -var wazuh_boot_snapshot=global/snapshots/NAZWA
      image    = var.wazuh_boot_snapshot == null ? "ubuntu-os-cloud/ubuntu-2404-lts-amd64" : null
      snapshot = var.wazuh_boot_snapshot
      size     = 60
      type     = "pd-balanced"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.wazuh.id
    network_ip = var.wazuh_manager_ip
    access_config {}
    # efemeryczny publiczny adres: ruch wychodzący (apt, pakiety Wazuha); firewall nie wpuszcza na niego nic
  }

  metadata = {
    enable-oslogin         = "TRUE"
    block-project-ssh-keys = "TRUE" # klucze SSH z metadanych projektu nie działają na tej maszynie
  }

  # Brak bloku service_account = maszyna bez konta serwisowego (jak --no-service-account)

  lifecycle {
    prevent_destroy = true
    # Źródło dysku liczy się tylko przy tworzeniu maszyny: nowy obraz w rodzinie Ubuntu
    # ani powrót wazuh_boot_snapshot do null nie mogą powodować jej odtworzenia.
    ignore_changes = [
      boot_disk[0].initialize_params[0].image,
      boot_disk[0].initialize_params[0].snapshot,
    ]
  }
}

resource "google_compute_network_peering" "to_inkwell" {
  name         = "to-inkwell"
  network      = google_compute_network.wazuh.self_link
  peer_network = var.inkwell_network
}
