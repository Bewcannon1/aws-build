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

# GitHub's permanent numeric IDs for the owner and the repo. Unlike names, these
# are never reused, even if the repo is renamed or deleted and the name is taken.
# Look them up with:  gh api repos/OWNER/REPO --jq '{repo_id: .id, owner_id: .owner.id}'
variable "github_owner_id" {
  description = "Numeric ID of the GitHub account that owns the repo."
  type        = number
  default     = 353861317
}

variable "github_repo_id" {
  description = "Numeric ID of the GitHub repository."
  type        = number
  default     = 1489168917
}
