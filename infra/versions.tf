terraform {
  # Exactly the Terraform that CI installs (.github/workflows/ci.yml, setup-terraform's
  # terraform_version). Pinned (2026-12-08) after HashiCorp's security incident: move it
  # only by hand, here and in ci.yml together.
  required_version = "= 1.15.4"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}
