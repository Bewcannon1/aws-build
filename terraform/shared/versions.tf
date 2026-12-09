# SHARED stack: long-lived, (almost) free resources that stay up even when the
# runtime stack is destroyed: the image registry and the GitHub -> AWS trust.

terraform {
  required_version = ">= 1.10, < 2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # REMOTE STATE: stored in the bucket the bootstrap stack created.
  # Backend settings can't use variables (they're read before anything else),
  # which is why the bucket name is written out here.
  backend "s3" {
    bucket       = "aws-build-tfstate-77ae5181"
    key          = "shared/terraform.tfstate" # the "path" of this stack's state file
    region       = "ca-central-1"
    encrypt      = true
    use_lockfile = true # LOCKING: writes a .tflock file next to the state while a run is active
  }
}
