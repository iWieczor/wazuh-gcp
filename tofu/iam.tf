locals {
  github_repo = "iWieczor/wazuh-gcp"
}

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
  # Token przyjmowany tylko z tego repo i tylko z zadania w środowisku "wazuh"
  attribute_condition = "assertion.repository=='${local.github_repo}' && assertion.environment=='wazuh'"

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

# Tokeny z tego repo mogą działać jako github-deploy
resource "google_service_account_iam_member" "github_wif" {
  service_account_id = google_service_account.github_deploy.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repository/${local.github_repo}"
}

# --- role github-deploy w projekcie ---
resource "google_project_iam_member" "github_deploy" {
  for_each = toset([
    "roles/iap.tunnelResourceAccessor", # tunel IAP do maszyny
    "roles/compute.viewer",             # gcloud musi znaleźć maszynę, żeby zestawić tunel
    "roles/compute.osAdminLogin",       # TYMCZASOWO: w następnym kroku przeniesiemy na maszynę
  ])

  project = local.project
  role    = each.value
  member  = google_service_account.github_deploy.member
}
