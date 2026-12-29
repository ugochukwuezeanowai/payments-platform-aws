# Receipts by email. A transfer writes its receipt message to the outbox table in the same
# database transaction. The relay (two containers, one per zone) publishes those rows to a
# queue; a Lambda function reads the queue and sends the email. A message that fails three
# times lands in a dead-letter queue instead of disappearing.
#
# The email address is passed at apply time (TF_VAR_receipt_email) and is not in the repo.
# While the account's email service is in sandbox mode the address must be verified once,
# outside Terraform, so the verification survives the daily teardown:
#   aws sesv2 create-email-identity --email-identity <address>

variable "receipt_email" {
  description = "Address that sends and receives the test receipts. Must be verified in the email service. Set with TF_VAR_receipt_email."
  type        = string
  sensitive   = true
}

data "aws_caller_identity" "current" {}

locals {
  receipt_identity_arn = "arn:aws:ses:${var.region}:${data.aws_caller_identity.current.account_id}:identity/${var.receipt_email}"
}

# ---------- Queue, dead-letter queue and their key ----------

resource "aws_kms_key" "messaging" {
  description             = "${var.name} queue messages"
  enable_key_rotation     = true
  deletion_window_in_days = 7

  tags = { Name = "${var.name}-messaging-key" }
}

resource "aws_kms_alias" "messaging" {
  name          = "alias/${var.name}-messaging"
  target_key_id = aws_kms_key.messaging.key_id
}

resource "aws_sqs_queue" "receipts_dlq" {
  name                      = "${var.name}-receipts-dlq"
  kms_master_key_id         = aws_kms_key.messaging.arn
  message_retention_seconds = 1209600 # 14 days
}

resource "aws_sqs_queue" "receipts" {
  name                       = "${var.name}-receipts"
  kms_master_key_id          = aws_kms_key.messaging.arn
  visibility_timeout_seconds = 45

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.receipts_dlq.arn
    maxReceiveCount     = 3
  })
}

# ---------- The relay: database outbox to queue ----------

data "aws_iam_policy_document" "relay" {
  statement {
    sid       = "ReadDatabaseLogin"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_db_instance.main.master_user_secret[0].secret_arn]
  }

  statement {
    sid       = "DecryptDatabaseLogin"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.database.arn]
  }

  statement {
    sid       = "PublishToTheQueue"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.receipts.arn]
  }

  statement {
    sid       = "UseTheQueueKey"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
    resources = [aws_kms_key.messaging.arn]
  }
}

resource "aws_iam_role" "relay" {
  name               = "${var.name}-relay"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_trust.json
}

resource "aws_iam_role_policy" "relay" {
  name   = "relay"
  role   = aws_iam_role.relay.id
  policy = data.aws_iam_policy_document.relay.json
}

resource "aws_ecs_task_definition" "relay" {
  family                   = "${var.name}-relay"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = aws_iam_role.relay.arn

  runtime_platform {
    cpu_architecture        = "ARM64"
    operating_system_family = "LINUX"
  }

  container_definitions = jsonencode([{
    name        = "app"
    image       = local.image
    essential   = true
    command     = ["python", "-m", "app.relay"]
    environment = concat(local.container_env, [{ name = "QUEUE_URL", value = aws_sqs_queue.receipts.url }])
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.ecs.name
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "relay"
      }
    }
  }])
}

resource "aws_ecs_service" "relay" {
  name            = "relay"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.relay.arn
  desired_count   = 2
  launch_type     = "FARGATE"

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = aws_subnet.app[*].id
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = false
  }
}

# ---------- The sender: queue to email ----------

data "archive_file" "receipts" {
  type        = "zip"
  source_file = "${path.module}/../lambda/receipts.py"
  output_path = "${path.module}/.build/receipts.zip"
}

resource "aws_cloudwatch_log_group" "receipts" {
  name              = "/aws/lambda/${var.name}-receipts"
  retention_in_days = 14
}

data "aws_iam_policy_document" "lambda_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "receipts_lambda" {
  statement {
    sid       = "ReadTheQueue"
    actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:GetQueueAttributes"]
    resources = [aws_sqs_queue.receipts.arn]
  }

  statement {
    sid       = "DecryptQueueMessages"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.messaging.arn]
  }

  statement {
    sid       = "SendTheEmail"
    actions   = ["ses:SendEmail"]
    resources = [local.receipt_identity_arn]
  }
}

resource "aws_iam_role" "receipts_lambda" {
  name               = "${var.name}-receipts-lambda"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
}

resource "aws_iam_role_policy_attachment" "receipts_lambda_logs" {
  role       = aws_iam_role.receipts_lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "receipts_lambda" {
  name   = "receipts"
  role   = aws_iam_role.receipts_lambda.id
  policy = data.aws_iam_policy_document.receipts_lambda.json
}

resource "aws_lambda_function" "receipts" {
  function_name    = "${var.name}-receipts"
  role             = aws_iam_role.receipts_lambda.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "receipts.handler"
  filename         = data.archive_file.receipts.output_path
  source_code_hash = data.archive_file.receipts.output_base64sha256
  timeout          = 10
  memory_size      = 128

  environment {
    variables = {
      RECEIPT_EMAIL = var.receipt_email
      FORCE_FAIL    = "false"
    }
  }

  depends_on = [aws_cloudwatch_log_group.receipts, aws_iam_role_policy_attachment.receipts_lambda_logs]
}

resource "aws_lambda_event_source_mapping" "receipts" {
  event_source_arn        = aws_sqs_queue.receipts.arn
  function_name           = aws_lambda_function.receipts.arn
  batch_size              = 10
  function_response_types = ["ReportBatchItemFailures"]

  # The email service allows about one message a second while in sandbox mode.
  scaling_config {
    maximum_concurrency = 2
  }

  depends_on = [aws_iam_role_policy.receipts_lambda]
}

# ---------- Outputs used by scripts/receipts-test.sh ----------

output "receipts_queue_url" {
  value = aws_sqs_queue.receipts.url
}

output "receipts_queue_arn" {
  value = aws_sqs_queue.receipts.arn
}

output "receipts_dlq_url" {
  value = aws_sqs_queue.receipts_dlq.url
}

output "receipts_dlq_arn" {
  value = aws_sqs_queue.receipts_dlq.arn
}

output "receipts_function_name" {
  value = aws_lambda_function.receipts.function_name
}
