# Customer-managed encryption keys. Rotation is on for every key.
# More keys (logs, messaging) are added in the stages that need them.

resource "aws_kms_key" "database" {
  description             = "${var.name} database storage, backups and the managed database secret"
  enable_key_rotation     = true
  deletion_window_in_days = 7

  tags = { Name = "${var.name}-database-key" }
}

resource "aws_kms_alias" "database" {
  name          = "alias/${var.name}-database"
  target_key_id = aws_kms_key.database.key_id
}

resource "aws_kms_key" "secrets" {
  description             = "${var.name} application secrets"
  enable_key_rotation     = true
  deletion_window_in_days = 7

  tags = { Name = "${var.name}-secrets-key" }
}

resource "aws_kms_alias" "secrets" {
  name          = "alias/${var.name}-secrets"
  target_key_id = aws_kms_key.secrets.key_id
}
