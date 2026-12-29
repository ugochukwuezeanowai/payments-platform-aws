# Image registry and the keyless login GitHub Actions uses to push to it.
# No AWS access keys are stored anywhere: GitHub proves who it is with a short-lived token,
# and AWS only accepts that token for this one repository's main branch.

resource "aws_ecr_repository" "services" {
  name                 = "${var.name}-services"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true # test builds are torn down completely, images included

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = { Name = "${var.name}-services" }
}

resource "aws_ecr_lifecycle_policy" "services" {
  repository = aws_ecr_repository.services.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the 10 most recent images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 10
      }
      action = { type = "expire" }
    }]
  })
}

# ---------- GitHub OIDC ----------

resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 1 : 0

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 0 : 1

  url = "https://token.actions.githubusercontent.com"
}

locals {
  github_oidc_arn = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn
}

data "aws_iam_policy_document" "github_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Only workflows running on the main branch of this one repository. GitHub names the
    # repository in its token by account and repository numbers as well as by name, so the
    # rule matches on those numbers (they cannot be taken over by re-creating a repo).
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repo_claim}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "github_actions" {
  name               = "${var.name}-github-actions"
  assume_role_policy = data.aws_iam_policy_document.github_trust.json

  # The budget guard (budget.tf) attaches a policy to this role outside Terraform's knowledge;
  # detach it automatically on destroy.
  force_detach_policies = true
}

data "aws_iam_policy_document" "github_push" {
  statement {
    sid       = "RegistryLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid = "PushToThisRepositoryOnly"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [aws_ecr_repository.services.arn]
  }
}

resource "aws_iam_role_policy" "github_push" {
  name   = "push-images"
  role   = aws_iam_role.github_actions.id
  policy = data.aws_iam_policy_document.github_push.json
}
