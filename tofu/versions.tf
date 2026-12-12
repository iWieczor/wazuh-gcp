terraform {
  required_version = ">= 1.8"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
  }

  backend "gcs" {
    bucket = var.state_bucket
    prefix = "wazuh"
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}
