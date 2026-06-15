# -----------------------------------------------------------------------------
# FortiAIGate on AWS — Terraform Configuration
# -----------------------------------------------------------------------------
# Provisions: VPC, EKS cluster, GPU + CPU node groups, ECR, EFS, and
# the AWS Load Balancer Controller for ALB-based ingress.
# -----------------------------------------------------------------------------

terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.70"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.16"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.35"
    }
  }
}

# -----------------------------------------------------------------------------
# AWS Provider
# -----------------------------------------------------------------------------
provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "fortiaigate"
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}

# -----------------------------------------------------------------------------
# Data Sources
# -----------------------------------------------------------------------------
data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

data "aws_caller_identity" "current" {}

data "aws_ecr_authorization_token" "token" {}

# -----------------------------------------------------------------------------
# Local Values
# -----------------------------------------------------------------------------
locals {
  name = "fortiaigate-${var.environment}"

  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)

  account_id = data.aws_caller_identity.current.account_id
  ecr_url    = "${data.aws_ecr_authorization_token.token.proxy_endpoint}"

  # FortiAIGate image names (ECR repository names)
  fortiaigate_images = [
    "api",
    "core",
    "webui",
    "triton",
    "triton-models",
    "license-manager",
    "logd",
    "scanner",
  ]

  # EKS cluster endpoint and CA for Kubernetes/Helm providers
  eks_cluster_endpoint = module.eks.cluster_endpoint
  eks_cluster_ca       = module.eks.cluster_certificate_authority_data
}

# -----------------------------------------------------------------------------
# Helm & Kubernetes Providers (configured after EKS is created)
# -----------------------------------------------------------------------------
provider "helm" {
  kubernetes {
    host                   = local.eks_cluster_endpoint
    cluster_ca_certificate = base64decode(local.eks_cluster_ca)

    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name]
    }
  }
}

provider "kubernetes" {
  host                   = local.eks_cluster_endpoint
  cluster_ca_certificate = base64decode(local.eks_cluster_ca)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name]
  }
}
