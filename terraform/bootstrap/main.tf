# BOOTSTRAP stack: creates the S3 bucket that stores Terraform's state for all
# the other stacks. Run once; it rarely changes.
#
# Its own state is a local file (gitignored). If that file is ever lost, nothing
# in AWS is harmed; you'd re-attach the bucket with `terraform import`.

provider "aws" {
  region = var.region

  # Tags stamped on every resource this stack creates. Tags make it easy to see
  # what belongs to this project (and filter the bill by it).
  default_tags {
    tags = {
      Project   = "aws-build"
      ManagedBy = "terraform"
      Stack     = "bootstrap"
    }
  }
}

variable "region" {
  description = "AWS region for the state bucket."
  type        = string
  default     = "ca-central-1"
}

# S3 bucket names are GLOBAL: unique across every AWS customer in the world.
# A random suffix avoids collisions without putting the account ID in a public repo.
resource "random_id" "suffix" {
  byte_length = 4 # 4 bytes = 8 hex characters, e.g. "3f9a1c07"
}

resource "aws_s3_bucket" "tfstate" {
  bucket = "aws-build-tfstate-${random_id.suffix.hex}"

  # Guardrail: Terraform will REFUSE to delete this bucket (plan fails with an error).
  # Losing the state bucket = Terraform forgets everything it manages.
  lifecycle {
    prevent_destroy = true
  }
}

# Versioning keeps every old copy of the state file. If a state file is ever
# corrupted or a bad apply mangles it, you can restore an earlier version.
resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Encrypt state at rest. State can contain sensitive values (it records every
# attribute of every resource), so it should always be encrypted and private.
# SSE-S3 (AES256) is free; a customer-managed KMS key would cost $1/month.
resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Block every form of public access, no exceptions.
resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Refuse any request that isn't encrypted in transit (plain HTTP).
data "aws_iam_policy_document" "tls_only" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.tfstate.arn,
      "${aws_s3_bucket.tfstate.arn}/*",
    ]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  policy = data.aws_iam_policy_document.tls_only.json

  # Apply the public access block first (avoids an API race on brand-new buckets).
  depends_on = [aws_s3_bucket_public_access_block.tfstate]
}

# Housekeeping so old versions don't pile up forever (keeps cost at ~zero).
resource "aws_s3_bucket_lifecycle_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {} # applies to every object in the bucket

    noncurrent_version_expiration {
      noncurrent_days = 90
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  # Lifecycle rules on versioned buckets need versioning switched on first.
  depends_on = [aws_s3_bucket_versioning.tfstate]
}

output "state_bucket_name" {
  description = "Put this in the backend block of every other stack."
  value       = aws_s3_bucket.tfstate.bucket
}
