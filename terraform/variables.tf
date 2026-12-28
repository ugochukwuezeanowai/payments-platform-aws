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
