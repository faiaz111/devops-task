terraform {
  required_version = ">= 1.11" # first release with stable S3 state locking (use_lockfile)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }

  # The rest comes from envs/<environment>.s3.tfbackend and -backend-config, so that
  # each environment has its own state file. Variables are not allowed in this block.
  backend "s3" {}
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
