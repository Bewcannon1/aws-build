# Outputs: values printed after apply (and readable later with `terraform output`).

output "ecr_repository_url" {
  description = "Where CI pushes images: <account>.dkr.ecr.<region>.amazonaws.com/aws-build"
  value       = aws_ecr_repository.app.repository_url
}

output "deploy_role_arn" {
  description = "The role GitHub Actions assumes. Goes into a GitHub repository variable."
  value       = aws_iam_role.github_deploy.arn
}
