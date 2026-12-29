terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }

    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "payments-platform"
      ManagedBy = "terraform"
    }
  }
}

# The firewall for CloudFront must live in us-east-1, whatever region the rest runs in.
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  default_tags {
    tags = {
      Project   = "payments-platform"
      ManagedBy = "terraform"
    }
  }
}
