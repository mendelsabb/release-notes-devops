terraform {
  required_version = ">= 1.5.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.80"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.17"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.35"
    }
  }

  # Remote state in S3 with DynamoDB locking. Values live in backend.hcl
  # (see backend.hcl.example), so this file never names an account:
  #   terraform init -backend-config=backend.hcl
  backend "s3" {}
}
