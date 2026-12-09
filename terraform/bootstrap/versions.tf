# Which Terraform and which providers this configuration needs.
#
# A "provider" is a plugin that knows how to talk to one platform's API.
# "~> 6.0" means "any 6.x version, but not 7.0" (a new major version may break things).
# The EXACT versions chosen get recorded in .terraform.lock.hcl, which we commit,
# so everyone (and CI) uses the same ones.

terraform {
  required_version = ">= 1.10, < 2.0" # 1.10+ is needed for S3 native state locking

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.9"
    }
  }

  # NOTE: no "backend" block here, on purpose. This stack keeps its state in a
  # LOCAL file (terraform.tfstate in this folder), because the S3 bucket that will
  # hold every OTHER stack's state doesn't exist yet. Chicken, meet egg.
}
