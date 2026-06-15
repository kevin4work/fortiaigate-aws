# -----------------------------------------------------------------------------
# FortiAIGate on AWS — VPC
# -----------------------------------------------------------------------------
# Creates a VPC with public and private subnets suitable for EKS.
# Uses the official AWS VPC module from the Terraform registry.
#
# Layout:
#   Public subnets  — ALB, NAT Gateways, Bastion
#   Private subnets — EKS GPU/CPU nodes, EFS mounts
# -----------------------------------------------------------------------------

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.17"

  name = local.name
  cidr = var.vpc_cidr

  azs             = local.azs
  public_subnets  = [for k, v in local.azs : cidrsubnet(var.vpc_cidr, 4, k)]
  private_subnets = [for k, v in local.azs : cidrsubnet(var.vpc_cidr, 4, k + length(local.azs))]

  # Single NAT Gateway for cost savings
  enable_nat_gateway     = true
  single_nat_gateway     = true
  one_nat_gateway_per_az = false

  # DNS settings required for EKS
  enable_dns_hostnames = true
  enable_dns_support   = true

  # Tag subnets for EKS load balancer discovery
  public_subnet_tags = {
    "kubernetes.io/role/elb"                    = "1"
    "kubernetes.io/cluster/${local.name}"       = "shared"
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb"           = "1"
    "kubernetes.io/cluster/${local.name}"       = "shared"
    "kubernetes.io/cluster/fortiaigate-efs"     = "shared"
  }
}
