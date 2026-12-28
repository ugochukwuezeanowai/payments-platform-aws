variable "region" {
  description = "AWS region for the whole platform."
  type        = string
  default     = "ca-central-1"
}

variable "name" {
  description = "Name prefix used on every resource."
  type        = string
  default     = "payments"
}

variable "vpc_cidr" {
  description = "Address range of the VPC."
  type        = string
  default     = "10.0.0.0/16"
}

variable "az_count" {
  description = "Number of Availability Zones to spread across."
  type        = number
  default     = 2
}

variable "db_instance_class" {
  description = "Database instance size."
  type        = string
  default     = "db.m7g.large"
}

variable "db_name" {
  description = "Name of the first database on the instance."
  type        = string
  default     = "ledger"
}

variable "db_storage_gb" {
  description = "Database storage in GB."
  type        = number
  default     = 100
}

variable "db_backup_retention_days" {
  description = "Days of automated backups kept, which also sets the point-in-time restore window."
  type        = number
  default     = 35
}

variable "interface_endpoints" {
  description = "AWS services reached privately from the app subnets instead of through the NAT gateways."
  type        = set(string)
  default     = ["ecr.api", "ecr.dkr", "logs", "secretsmanager", "sqs", "kms"]
}

variable "github_repo_claim" {
  description = "How GitHub names the repository inside its login token: owner@owner-id/name@repo-id. Set with TF_VAR_github_repo_claim."
  type        = string
}

variable "create_github_oidc_provider" {
  description = "Set to false if this AWS account already has the GitHub OIDC identity provider."
  type        = bool
  default     = true
}

variable "image_tag" {
  description = "Tag of the container image to run (the commit it was built from). Set with TF_VAR_image_tag."
  type        = string
}

variable "task_cpu" {
  description = "CPU units per container task (1024 = one vCPU)."
  type        = number
  default     = 512
}

variable "task_memory" {
  description = "Memory in MB per container task."
  type        = number
  default     = 1024
}

variable "service_desired_count" {
  description = "Tasks per service at rest: one in each zone."
  type        = number
  default     = 2
}

variable "service_max_count" {
  description = "Most tasks any one service may scale out to. A hard cap on cost."
  type        = number
  default     = 6
}
