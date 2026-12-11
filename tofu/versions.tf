terraform {
  required_version = ">= 1.8"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
  }

  backend "gcs" {
    bucket = "wazuh-lab-516914-tfstate"
    prefix = "wazuh"
  }
}

provider "google" {
  project = "wazuh-lab-516914"
  region  = "europe-central2"
  zone    = "europe-central2-a"
}
