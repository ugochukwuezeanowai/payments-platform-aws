# Spending guard: when usage cost at normal prices passes the limit, an email goes out and the
# pipeline role is automatically denied permission to push new images, so nothing new can be deployed
# until a person reverses it. The limit is deliberately low for the test (var.budget_limit_usd).
# The free account-level alert "monthly-guardrail" is separate, outside Terraform, and stays.

variable "budget_limit_usd" {
  description = "Monthly usage-cost limit for the guard. The default of 1 is low on purpose, so the guard fires in the test. For normal days set TF_VAR_budget_limit_usd to a real figure, otherwise the guard blocks new image pushes."
  type        = number
  default     = 1
}

resource "aws_budgets_budget" "platform" {
  name         = "${var.name}-spend-guard"
  budget_type  = "COST"
  limit_amount = tostring(var.budget_limit_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # Measure usage at normal prices, not after discounts.
  cost_types {
    include_credit       = false
    include_discount     = false
    include_refund       = false
    include_support      = true
    include_tax          = true
    include_subscription = true
    use_blended          = false
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.receipt_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.receipt_email]
  }
}

# The policy that blocks deploys: no pushing images to the registry.
data "aws_iam_policy_document" "deploy_block" {
  statement {
    sid    = "BudgetExceededNoNewImages"
    effect = "Deny"
    actions = [
      "ecr:PutImage",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "deploy_block" {
  name   = "${var.name}-budget-deploy-block"
  policy = data.aws_iam_policy_document.deploy_block.json
}

# The role the budget service uses to attach that policy.
data "aws_iam_policy_document" "budget_action_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_iam_policy_document" "budget_action_perms" {
  statement {
    actions   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
    resources = [aws_iam_role.github_actions.arn]
    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = [aws_iam_policy.deploy_block.arn]
    }
  }
}

resource "aws_iam_role" "budget_action" {
  name               = "${var.name}-budget-action"
  assume_role_policy = data.aws_iam_policy_document.budget_action_trust.json
}

resource "aws_iam_role_policy" "budget_action" {
  role   = aws_iam_role.budget_action.id
  policy = data.aws_iam_policy_document.budget_action_perms.json
}

resource "aws_budgets_budget_action" "block_deploys" {
  budget_name        = aws_budgets_budget.platform.name
  action_type        = "APPLY_IAM_POLICY"
  approval_model     = "AUTOMATIC"
  notification_type  = "ACTUAL"
  execution_role_arn = aws_iam_role.budget_action.arn

  action_threshold {
    action_threshold_type  = "PERCENTAGE"
    action_threshold_value = 100
  }

  definition {
    iam_action_definition {
      policy_arn = aws_iam_policy.deploy_block.arn
      roles      = [aws_iam_role.github_actions.name]
    }
  }

  subscriber {
    subscription_type = "EMAIL"
    address           = var.receipt_email
  }

  depends_on = [aws_iam_role_policy.budget_action]
}

output "budget_name" {
  value = aws_budgets_budget.platform.name
}

output "deploy_block_policy_arn" {
  value = aws_iam_policy.deploy_block.arn
}

output "pipeline_role_name" {
  value = aws_iam_role.github_actions.name
}
