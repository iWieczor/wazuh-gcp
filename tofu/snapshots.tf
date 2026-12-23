# --- codzienne snapshoty dysku maszyny Wazuha ---
# Harmonogram (resource policy) to osobny zasób, podpięty do dysku osobnym zasobem.
# Wpisanie go w boot_disk.initialize_params wymusiłoby odtworzenie maszyny.
resource "google_compute_resource_policy" "wazuh_snapshots" {
  name   = "wazuh-daily-snapshots"
  region = var.region

  snapshot_schedule_policy {
    schedule {
      daily_schedule {
        days_in_cycle = 1
        start_time    = "02:00" # UTC, czyli 03:00 czasu polskiego zimą
      }
    }

    retention_policy {
      max_retention_days = 7 # krócej niż 30 dni retencji alertów (RODO, docs/operacje.md: Retencja alertów)
      # Snapshoty usuniętego dysku żyją dalej według retencji (do 7 dni), potem znikają same:
      # wystarczy na odtworzenie, a dane osobowe nie zostają bez końca.
      on_source_disk_delete = "APPLY_RETENTION_POLICY"
    }

    snapshot_properties {
      storage_locations = [var.region] # dane osobowe zostają w regionie maszyny
      labels = {
        app = "wazuh"
      }
    }
  }
}

resource "google_compute_disk_resource_policy_attachment" "wazuh_snapshots" {
  name = google_compute_resource_policy.wazuh_snapshots.name
  disk = google_compute_instance.wazuh.name # dysk systemowy ma nazwę maszyny
  zone = var.zone

  lifecycle {
    # Po odtworzeniu maszyny (-replace) nazwa dysku się nie zmienia, więc bez tego
    # OpenTofu nie wiedziałby, że nowy dysk nie ma harmonogramu.
    replace_triggered_by = [google_compute_instance.wazuh.id]
  }
}
