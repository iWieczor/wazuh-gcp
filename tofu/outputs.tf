output "plan_wif_provider" {
  description = "Dostawca WIF dla workflowa planów (workload_identity_provider)"
  value       = google_iam_workload_identity_pool_provider.github_plan.name
}

output "plan_service_account" {
  description = "Konto dla workflowa planów (service_account)"
  value       = google_service_account.tofu_plan.email
}
