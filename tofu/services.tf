resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",              # sieć, maszyna, firewall
    "iam.googleapis.com",                  # konta serwisowe, WIF
    "iamcredentials.googleapis.com",       # tokeny dla github-deploy (WIF)
    "sts.googleapis.com",                  # wymiana tokenu GitHuba na token Google
    "iap.googleapis.com",                  # tunel SSH i panelu
    "oslogin.googleapis.com",              # SSH przez IAM
    "cloudresourcemanager.googleapis.com", # role IAM na poziomie projektu
    "storage.googleapis.com",              # bucket ze stanem
  ])

  service            = each.value
  disable_on_destroy = false
}
