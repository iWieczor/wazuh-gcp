# --- konto, którym GitHub Actions wdraża managera ---
resource "google_service_account" "github_deploy" {
  account_id   = "github-deploy"
  display_name = "GitHub Actions: wdrożenie Wazuha"
}

# --- Workload Identity Federation: GitHub loguje się do GCP bez kluczy ---
resource "google_iam_workload_identity_pool" "github" {
  workload_identity_pool_id = "github"
  display_name              = "GitHub Actions"
}

resource "google_iam_workload_identity_pool_provider" "github" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github"

  attribute_mapping = {
    "google.subject"        = "assertion.sub"
    "attribute.repository"  = "assertion.repository"
    "attribute.environment" = "assertion.environment"
  }
  # Token przyjmowany tylko z tego repo, ze środowiska "wazuh" i z gałęzi main.
  # Ograniczenie gałęzi jest też w ustawieniach środowiska w GitHubie; tu jest drugą warstwą.
  attribute_condition = join(" && ", [
    "assertion.repository=='${var.github_repo}'",
    "assertion.repository_id=='${var.github_repo_id}'",
    "assertion.repository_owner_id=='${var.github_owner_id}'",
    "assertion.environment=='wazuh'",
    "assertion.ref=='refs/heads/main'",
  ])

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

# Tokeny z tego repo mogą działać jako github-deploy
resource "google_service_account_iam_member" "github_wif" {
  service_account_id = google_service_account.github_deploy.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repository/${var.github_repo}"
}

# --- role github-deploy w projekcie ---
resource "google_project_iam_member" "github_deploy" {
  for_each = toset([
    "roles/iap.tunnelResourceAccessor", # tunel IAP do maszyny
    "roles/compute.viewer",             # gcloud musi znaleźć maszynę, żeby zestawić tunel
  ])

  project = var.project_id
  role    = each.value
  member  = google_service_account.github_deploy.member
}

# SSH z sudo przez OS Login: tylko na maszynie Wazuha, nie w całym projekcie.
# Zależy od maszyny, więc po jej odtworzeniu OpenTofu nada rolę ponownie.
resource "google_compute_instance_iam_member" "github_deploy_os_admin" {
  instance_name = google_compute_instance.wazuh.name
  zone          = google_compute_instance.wazuh.zone
  role          = "roles/compute.osAdminLogin"
  member        = google_service_account.github_deploy.member

  lifecycle {
    # Uprawnienie znika razem z maszyną, a nazwa nowej jest taka sama:
    # bez tego OpenTofu nie nadałby go ponownie w tym samym przebiegu (sprawdzone testem 13.12.2026).
    replace_triggered_by = [google_compute_instance.wazuh.id]
  }
}

# --- tofu plan w pull requestach: osobna pula i konto TYLKO DO ODCZYTU ---
# Osobna pula, nie drugi dostawca w puli "github": principalSet działa na całą pulę,
# więc token z PR-a mógłby wtedy działać jako github-deploy.
resource "google_iam_workload_identity_pool" "github_plan" {
  workload_identity_pool_id = "github-plan"
  display_name              = "GitHub Actions: plan (PR)"
}

resource "google_iam_workload_identity_pool_provider" "github_plan" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github_plan.workload_identity_pool_id
  workload_identity_pool_provider_id = "github"

  attribute_mapping = {
    "google.subject"       = "assertion.sub"
    "attribute.repository" = "assertion.repository"
  }
  # PR-y z tego repo oraz, tylko z main: push (plan przed apply), schedule i workflow_dispatch (drift.yml)
  attribute_condition = join(" && ", [
    "assertion.repository=='${var.github_repo}'",
    "assertion.repository_id=='${var.github_repo_id}'",
    "assertion.repository_owner_id=='${var.github_owner_id}'",
    "(assertion.event_name=='pull_request' || (assertion.event_name in ['push', 'schedule', 'workflow_dispatch'] && assertion.ref=='refs/heads/main'))",
  ])

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

resource "google_service_account" "tofu_plan" {
  account_id   = "tofu-plan"
  display_name = "GitHub Actions: tofu plan (odczyt)"
}

resource "google_service_account_iam_member" "tofu_plan_wif" {
  service_account_id = google_service_account.tofu_plan.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github_plan.name}/attribute.repository/${var.github_repo}"
}

resource "google_project_iam_member" "tofu_plan" {
  for_each = toset([
    "roles/viewer",               # odczyt zasobów (sieć, maszyna, konta, WIF, API)
    "roles/iam.securityReviewer", # odczyt polityk IAM: plan porównuje role z kodem
  ])

  project = var.project_id
  role    = each.value
  member  = google_service_account.tofu_plan.member
}

# Tylko odczyt stanu. Plan w PR-ze działa z -lock=false, więc zapis (plik blokady) nie jest potrzebny.
resource "google_storage_bucket_iam_member" "tofu_plan_state" {
  bucket = var.state_bucket
  role   = "roles/storage.objectViewer"
  member = google_service_account.tofu_plan.member
}

# --- tofu apply po merge'u: osobna pula i konto z uprawnieniami do zmian ---
# Tokeny tylko z main i tylko z zadania w środowisku "infra" (wymaga zatwierdzenia w GitHubie).
resource "google_iam_workload_identity_pool" "github_apply" {
  workload_identity_pool_id = "github-apply"
  display_name              = "GitHub Actions: apply (main)"
}

resource "google_iam_workload_identity_pool_provider" "github_apply" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github_apply.workload_identity_pool_id
  workload_identity_pool_provider_id = "github"

  attribute_mapping = {
    "google.subject"       = "assertion.sub"
    "attribute.repository" = "assertion.repository"
  }
  attribute_condition = join(" && ", [
    "assertion.repository=='${var.github_repo}'",
    "assertion.repository_id=='${var.github_repo_id}'",
    "assertion.repository_owner_id=='${var.github_owner_id}'",
    "assertion.ref=='refs/heads/main'",
    "assertion.environment=='infra'",
  ])

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

resource "google_service_account" "tofu_apply" {
  account_id   = "tofu-apply"
  display_name = "GitHub Actions: tofu apply"
}

resource "google_service_account_iam_member" "tofu_apply_wif" {
  service_account_id = google_service_account.tofu_apply.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github_apply.name}/attribute.repository/${var.github_repo}"
}

# projectIamAdmin pozwala nadać sobie dowolną rolę: to konto jest w praktyce Ownerem.
# Chronią je: warunek WIF (main + środowisko infra) i zatwierdzenie w GitHubie.
resource "google_project_iam_member" "tofu_apply" {
  for_each = toset([
    "roles/compute.admin",
    "roles/iam.serviceAccountAdmin",
    "roles/iam.workloadIdentityPoolAdmin",
    "roles/resourcemanager.projectIamAdmin",
    "roles/serviceusage.serviceUsageAdmin",
  ])

  project = var.project_id
  role    = each.value
  member  = google_service_account.tofu_apply.member
}

# Stan, blokada i uprawnienia do bucketu: tylko na tym jednym buckecie
resource "google_storage_bucket_iam_member" "tofu_apply_state" {
  bucket = var.state_bucket
  role   = "roles/storage.admin"
  member = google_service_account.tofu_apply.member
}

# --- lokalny agent AI (repo wazuh-ai-agent): tylko tunel do indexera ---
# Agent działa na komputerze właściciela. Nie ma kluczy: właściciel podszywa się
# pod to konto swoim zalogowanym gcloud. OS Login bez "Admin", czyli bez sudo:
# agent może zestawić tunel SSH, ale nie może niczego zmienić na maszynie.
resource "google_service_account" "ai_reader" {
  account_id   = "wazuh-ai-reader"
  display_name = "Agent AI (lokalnie): odczyt alertów przez tunel IAP"
}

resource "google_service_account_iam_member" "ai_reader_impersonation" {
  service_account_id = google_service_account.ai_reader.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "user:${var.ai_agent_operator}"
}

resource "google_project_iam_member" "ai_reader" {
  for_each = toset([
    "roles/iap.tunnelResourceAccessor", # tunel IAP do maszyny
    "roles/compute.viewer",             # gcloud musi znaleźć maszynę, żeby zestawić tunel
  ])

  project = var.project_id
  role    = each.value
  member  = google_service_account.ai_reader.member
}

resource "google_compute_instance_iam_member" "ai_reader_os_login" {
  instance_name = google_compute_instance.wazuh.name
  zone          = google_compute_instance.wazuh.zone
  role          = "roles/compute.osLogin"
  member        = google_service_account.ai_reader.member

  lifecycle {
    replace_triggered_by = [google_compute_instance.wazuh.id]
  }
}

# --- domyślne konto Compute Engine: bez roli editor ---
# Google nadaje mu ją automatycznie w nowym projekcie, a nic z tego konta nie korzysta.
# Zasób pilnuje, żeby roli NIE było: gdy ktoś ją przywróci, drift.yml to zgłosi.
data "google_compute_default_service_account" "default" {}

resource "google_project_iam_member_remove" "compute_default_editor" {
  project = var.project_id
  role    = "roles/editor"
  member  = data.google_compute_default_service_account.default.member
}
