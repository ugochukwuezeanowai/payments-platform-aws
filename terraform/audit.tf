# Watching and audit.
#   - Alarms on the things that go wrong first, sent by email through an SNS topic.
#   - CloudTrail: a permanent record of every action taken in the account, kept in a private bucket.
#   - GuardDuty: looks for suspicious activity and sends serious findings to the same email.
#
# The alerts topic and its email subscription are created once, outside Terraform, so the
# confirmation click survives the daily teardown (see README, "Daily routine"):
#   TOPIC=$(aws sns create-topic --name payments-alerts --query TopicArn --output text)
#   aws sns subscribe --topic-arn $TOPIC --protocol email --notification-endpoint <address>

variable "alerts_topic_name" {
  description = "Name of the existing SNS topic that alarms and findings are sent to."
  type        = string
  default     = "payments-alerts"
}

variable "enable_guardduty" {
  description = "Turn GuardDuty on. Set to false if the account already has a GuardDuty detector."
  type        = bool
  default     = true
}

locals {
  alerts_topic_arn = "arn:aws:sns:${var.region}:${data.aws_caller_identity.current.account_id}:${var.alerts_topic_name}"
  trail_name       = "${var.name}-audit"
  trail_arn        = "arn:aws:cloudtrail:${var.region}:${data.aws_caller_identity.current.account_id}:trail/${var.name}-audit"
}

# ---------- Who may publish to the alerts topic ----------

data "aws_iam_policy_document" "alerts_topic" {
  statement {
    sid = "AccountAdministration"
    actions = [
      "SNS:GetTopicAttributes",
      "SNS:SetTopicAttributes",
      "SNS:AddPermission",
      "SNS:RemovePermission",
      "SNS:DeleteTopic",
      "SNS:Subscribe",
      "SNS:ListSubscriptionsByTopic",
      "SNS:Publish",
    ]
    resources = [local.alerts_topic_arn]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid       = "AlarmsAndFindingsMayPublish"
    actions   = ["SNS:Publish"]
    resources = [local.alerts_topic_arn]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com", "events.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = local.alerts_topic_arn
  policy = data.aws_iam_policy_document.alerts_topic.json
}

# ---------- Alarms ----------

locals {
  alarms = {
    "receipts-dead-letter-queue-not-empty" = {
      description = "A receipt failed three times and is waiting in the dead-letter queue."
      namespace   = "AWS/SQS"
      metric      = "ApproximateNumberOfMessagesVisible"
      dimensions  = { QueueName = aws_sqs_queue.receipts_dlq.name }
      statistic   = "Maximum"
      period      = 60
      evaluations = 1
      threshold   = 0
    }
    "receipts-queue-backed-up" = {
      description = "The oldest receipt has waited more than two minutes: the relay or the sender is stuck."
      namespace   = "AWS/SQS"
      metric      = "ApproximateAgeOfOldestMessage"
      dimensions  = { QueueName = aws_sqs_queue.receipts.name }
      statistic   = "Maximum"
      period      = 60
      evaluations = 1
      threshold   = 120
    }
    "receipts-sender-errors" = {
      description = "The receipts function itself crashed."
      namespace   = "AWS/Lambda"
      metric      = "Errors"
      dimensions  = { FunctionName = aws_lambda_function.receipts.function_name }
      statistic   = "Sum"
      period      = 60
      evaluations = 1
      threshold   = 0
    }
    "load-balancer-server-errors" = {
      description = "Five or more server errors (5xx) from the services in one minute."
      namespace   = "AWS/ApplicationELB"
      metric      = "HTTPCode_Target_5XX_Count"
      dimensions  = { LoadBalancer = aws_lb.main.arn_suffix }
      statistic   = "Sum"
      period      = 60
      evaluations = 1
      threshold   = 4
    }
    "database-cpu-high" = {
      description = "Database CPU above 80 percent for five minutes."
      namespace   = "AWS/RDS"
      metric      = "CPUUtilization"
      dimensions  = { DBInstanceIdentifier = aws_db_instance.main.identifier }
      statistic   = "Average"
      period      = 300
      evaluations = 1
      threshold   = 80
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "simple" {
  for_each = local.alarms

  alarm_name          = "${var.name}-${each.key}"
  alarm_description   = each.value.description
  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = each.value.dimensions
  statistic           = each.value.statistic
  period              = each.value.period
  evaluation_periods  = each.value.evaluations
  threshold           = each.value.threshold
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.alerts_topic_arn]
  ok_actions          = [local.alerts_topic_arn]

  depends_on = [aws_sns_topic_policy.alerts]
}

# A service with a container the load balancer considers unhealthy.
resource "aws_cloudwatch_metric_alarm" "unhealthy" {
  for_each = local.services

  alarm_name          = "${var.name}-${each.key}-unhealthy-container"
  alarm_description   = "The load balancer sees an unhealthy ${each.key} container."
  namespace           = "AWS/ApplicationELB"
  metric_name         = "UnHealthyHostCount"
  dimensions          = { LoadBalancer = aws_lb.main.arn_suffix, TargetGroup = aws_lb_target_group.svc[each.key].arn_suffix }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.alerts_topic_arn]
  ok_actions          = [local.alerts_topic_arn]

  depends_on = [aws_sns_topic_policy.alerts]
}

# Slow tail: 95 percent of requests should finish inside one second.
resource "aws_cloudwatch_metric_alarm" "slow" {
  alarm_name          = "${var.name}-slow-responses"
  alarm_description   = "The slowest 5 percent of requests took over one second for three minutes in a row."
  namespace           = "AWS/ApplicationELB"
  metric_name         = "TargetResponseTime"
  dimensions          = { LoadBalancer = aws_lb.main.arn_suffix }
  extended_statistic  = "p95"
  period              = 60
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = 1
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.alerts_topic_arn]
  ok_actions          = [local.alerts_topic_arn]

  depends_on = [aws_sns_topic_policy.alerts]
}

# ---------- Audit trail: every action in the account, kept in a private bucket ----------

resource "aws_s3_bucket" "audit" {
  bucket        = "${var.name}-audit-${data.aws_caller_identity.current.account_id}"
  force_destroy = true # Test builds are torn down completely. A production trail would keep its logs.
}

resource "aws_s3_bucket_public_access_block" "audit" {
  bucket                  = aws_s3_bucket.audit.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "audit" {
  bucket = aws_s3_bucket.audit.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id

  rule {
    id     = "expire-after-90-days"
    status = "Enabled"

    filter {}

    expiration {
      days = 90
    }

    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }

  depends_on = [aws_s3_bucket_versioning.audit]
}

data "aws_iam_policy_document" "audit_bucket" {
  statement {
    sid       = "CloudTrailChecksTheBucket"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.audit.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid       = "CloudTrailWritesLogs"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.audit.arn}/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid       = "EncryptedConnectionsOnly"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.audit.arn, "${aws_s3_bucket.audit.arn}/*"]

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

resource "aws_s3_bucket_policy" "audit" {
  bucket = aws_s3_bucket.audit.id
  policy = data.aws_iam_policy_document.audit_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.audit]
}

resource "aws_cloudtrail" "main" {
  name                          = local.trail_name
  s3_bucket_name                = aws_s3_bucket.audit.id
  include_global_service_events = true
  is_multi_region_trail         = false
  enable_log_file_validation    = true # a tampered log file is detectable

  depends_on = [aws_s3_bucket_policy.audit]
}

# ---------- GuardDuty: serious findings go to the same email ----------

resource "aws_guardduty_detector" "main" {
  count = var.enable_guardduty ? 1 : 0

  enable                       = true
  finding_publishing_frequency = "FIFTEEN_MINUTES"
}

resource "aws_cloudwatch_event_rule" "guardduty" {
  name        = "${var.name}-guardduty-findings"
  description = "GuardDuty findings of medium severity or higher"

  event_pattern = jsonencode({
    source        = ["aws.guardduty"]
    "detail-type" = ["GuardDuty Finding"]
    detail        = { severity = [{ numeric = [">=", 4] }] }
  })
}

resource "aws_cloudwatch_event_target" "guardduty" {
  rule = aws_cloudwatch_event_rule.guardduty.name
  arn  = local.alerts_topic_arn

  input_transformer {
    input_paths = {
      title    = "$.detail.title"
      severity = "$.detail.severity"
      type     = "$.detail.type"
    }
    input_template = "\"GuardDuty finding, severity <severity>: <title> (<type>)\""
  }

  depends_on = [aws_sns_topic_policy.alerts]
}

# ---------- Outputs used by scripts/audit-test.sh ----------

output "audit_bucket_name" {
  value = aws_s3_bucket.audit.id
}

output "audit_trail_name" {
  value = aws_cloudtrail.main.name
}
