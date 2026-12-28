# PostgreSQL in the data subnets, Multi-AZ: a standby in the second zone takes over
# on failure, and the same endpoint name follows the failover.
# The admin password is generated and rotated by AWS in Secrets Manager. It never
# appears in this code or in the Terraform state.

resource "aws_db_subnet_group" "main" {
  name       = "${var.name}-db"
  subnet_ids = aws_subnet.data[*].id

  tags = { Name = "${var.name}-db-subnets" }
}

resource "aws_db_instance" "main" {
  identifier = "${var.name}-db"

  engine         = "postgres"
  engine_version = "16"
  instance_class = var.db_instance_class

  db_name  = var.db_name
  username = "ledger_admin"

  manage_master_user_password   = true
  master_user_secret_kms_key_id = aws_kms_key.database.arn

  allocated_storage = var.db_storage_gb
  storage_type      = "gp3"
  storage_encrypted = true
  kms_key_id        = aws_kms_key.database.arn

  multi_az               = true
  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.database.id]
  publicly_accessible    = false

  backup_retention_period         = var.db_backup_retention_days
  copy_tags_to_snapshot           = true
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]
  auto_minor_version_upgrade      = true
  apply_immediately               = true

  # Test builds are torn down completely. A production copy would turn both of these around.
  deletion_protection = false
  skip_final_snapshot = true

  tags = { Name = "${var.name}-db" }
}
