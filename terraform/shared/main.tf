provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "aws-build"
      ManagedBy = "terraform"
      Stack     = "shared"
    }
  }
}

variable "region" {
  description = "AWS region for everything in this stack."
  type        = string
  default     = "ca-central-1"
}

variable "github_repo" {
  description = "The GitHub repository (owner/name) allowed to deploy. Case-sensitive."
  type        = string
  default     = "Bewcannon1/aws-build"
}
