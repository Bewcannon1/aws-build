# GitHub OIDC: lets GitHub Actions get SHORT-LIVED AWS credentials without any
# stored access keys.
#
# How it works, every time a workflow runs:
#   1. GitHub issues the job a signed ID token ("I am a job in repo X, on branch Y").
#   2. The job hands that token to AWS STS: "please let me assume role Z".
#   3. AWS checks the signature against the OIDC provider below, then checks the
#      role's TRUST POLICY conditions (right audience? right repo and branch?).
#   4. If everything matches, STS returns credentials that expire in about 1 hour.
# Nothing secret is ever stored in GitHub, so there's nothing to leak or rotate.

# The start of the token's "sub" (subject) claim for our repo. Repos created on
# GitHub since mid-2026 use the IMMUTABLE format: names PLUS permanent numeric IDs,
#   repo:OWNER@OWNER_ID/REPO@REPO_ID:...
# (older repos use just repo:OWNER/REPO:...). We learned this the hard way:
# CloudTrail showed the real claim when the old-format trust policy refused us.
locals {
  github_owner      = split("/", var.github_repo)[0]
  github_repo_name  = split("/", var.github_repo)[1]
  github_sub_prefix = "repo:${local.github_owner}@${var.github_owner_id}/${local.github_repo_name}@${var.github_repo_id}"
}

# Tell AWS to trust tokens signed by GitHub Actions. One per AWS account.
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"] # the "audience" GitHub puts in the token for AWS
}

# TRUST POLICY: WHO may assume the deploy role.
data "aws_iam_policy_document" "github_trust" {
  statement {
    sid     = "GitHubActionsOIDC"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    # The token must be meant for AWS STS...
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # ...and come from THIS repo, running on the main branch. Nothing else:
    # not pull requests, not other branches, not anyone else's repo or fork.
    # Phase 7 will add the "staging" and "production" GitHub Environments here.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values = [
        "${local.github_sub_prefix}:ref:refs/heads/main",
      ]
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  name               = "github-actions-deploy"
  description        = "Assumed by GitHub Actions (via OIDC) in ${var.github_repo} to push images and deploy."
  assume_role_policy = data.aws_iam_policy_document.github_trust.json
}

# PERMISSIONS POLICY: WHAT the role may do once assumed. Least privilege: only
# what the pipeline needs today. Phase 6/7 will add the ECS deploy permissions,
# scoped to our cluster and services, once those exist.
data "aws_iam_policy_document" "github_deploy" {
  # Logging in to ECR can't be limited to one repository; AWS requires "*" here.
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Push and read images, but ONLY in our repository.
  statement {
    sid = "EcrPushAndReadThisRepoOnly"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
    ]
    resources = [aws_ecr_repository.app.arn]
  }
}

resource "aws_iam_role_policy" "github_deploy" {
  name   = "deploy-permissions"
  role   = aws_iam_role.github_deploy.id
  policy = data.aws_iam_policy_document.github_deploy.json
}
