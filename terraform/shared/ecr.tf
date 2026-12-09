# ECR (Elastic Container Registry): AWS's private Docker registry.
# CI will push images here; ECS will pull them from here.

resource "aws_ecr_repository" "app" {
  name = "aws-build"

  # IMMUTABLE tags: once an image is pushed as "a1b2c3d", that tag can never be
  # overwritten with different contents. A tag then always means exactly one
  # build, so "what's running in prod?" has a precise answer.
  image_tag_mutability = "IMMUTABLE"

  # Free "basic scanning" by AWS on every push (a second opinion next to Trivy).
  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256" # free; KMS would add a key cost
  }

  # force_delete is false by default: Terraform refuses to delete the repository
  # while it still contains images. Another accidental-deletion guardrail.
}

# Lifecycle policy: automatic cleanup so storage (and cost) can't grow forever.
resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Delete untagged images (leftover layers from re-pushes) after 1 day"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 1
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep only the 20 most recent images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 20
        }
        action = { type = "expire" }
      },
    ]
  })
}
