# The state bucket name is not stored in the repository.
# Pass it when initialising:
#   terraform init -backend-config="bucket=<state-bucket-name>"
terraform {
  backend "s3" {
    key          = "payments-platform/terraform.tfstate"
    region       = "ca-central-1"
    encrypt      = true
    use_lockfile = true
  }
}
