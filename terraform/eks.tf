# -----------------------------------------------------------------------------
# FortiAIGate on AWS — EKS Cluster
# -----------------------------------------------------------------------------
# Creates the EKS control plane using the official AWS EKS module.
# Authentication is configured for the current IAM user.
# -----------------------------------------------------------------------------

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.33"

  cluster_name    = local.name
  cluster_version = var.eks_cluster_version

  # VPC and subnets
  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Cluster access
  cluster_endpoint_public_access  = true
  cluster_endpoint_private_access = true

  # Service CIDR — required by EKS module for node group user data
  cluster_service_ipv4_cidr = "172.20.0.0/16"

  # Authentication
  enable_cluster_creator_admin_permissions = true

  # EKS managed add-ons
  cluster_addons = {
    coredns = {
      most_recent = true
    }
    kube-proxy = {
      most_recent = true
    }
    vpc-cni = {
      most_recent = true
    }
    eks-pod-identity-agent = {
      most_recent = true
    }
  }

  # Node security group rules — allow GPU nodes to reach the cluster
  node_security_group_additional_rules = {
    ingress_cluster_to_nodes = {
      description = "Cluster API to node groups"
      protocol    = "tcp"
      from_port   = 1025
      to_port     = 65535
      type        = "ingress"
      source_cluster_security_group = true
    }
  }
}
