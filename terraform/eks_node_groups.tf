# -----------------------------------------------------------------------------
# FortiAIGate on AWS — EKS Node Groups
# -----------------------------------------------------------------------------
# Two managed node groups:
#   1. gpu-nodes — g5.xlarge instances with NVIDIA A10G GPUs for Triton
#   2. cpu-nodes — m5.large instances for system pods (CoreDNS, EFS CSI, etc.)
#
# GPU nodes are tainted so only GPU workloads (FortiAIGate) are scheduled there.
# -----------------------------------------------------------------------------

module "eks_node_groups" {
  source  = "terraform-aws-modules/eks/aws//modules/eks-managed-node-group"
  version = "~> 20.33"

  # ---------------------------------------------------------------------------
  # GPU Node Group — runs all FortiAIGate workloads
  # ---------------------------------------------------------------------------
  name            = "${local.name}-gpu"
  cluster_name    = module.eks.cluster_name
  cluster_version = var.eks_cluster_version
  cluster_service_cidr = "172.20.0.0/16"

  subnet_ids = module.vpc.private_subnets

  instance_types = [var.gpu_instance_type]
  ami_type       = "AL2023_x86_64_NVIDIA"
  capacity_type  = "ON_DEMAND"

  min_size     = var.gpu_node_min
  max_size     = var.gpu_node_max
  desired_size = var.gpu_node_count

  # Labels for node selection
  labels = {
    role = "fortiaigate-gpu"
    gpu  = "true"
  }

  # Taint GPU nodes — only FortiAIGate pods tolerate this
  taints = {
    gpu = {
      key    = "nvidia.com/gpu"
      value  = "true"
      effect = "NO_SCHEDULE"
    }
  }

  # Instance storage — GPU instances need adequate disk for container images
  block_device_mappings = {
    xvda = {
      device_name = "/dev/xvda"
      ebs = {
        volume_size           = 100
        volume_type           = "gp3"
        iops                  = 3000
        throughput            = 250
        encrypted             = true
        delete_on_termination = true
      }
    }
  }

  tags = {
    Component = "fortiaigate-gpu-node"
  }
}

# -----------------------------------------------------------------------------
# CPU Node Group — system workloads (CoreDNS, EFS CSI driver, etc.)
# -----------------------------------------------------------------------------
module "eks_cpu_node_group" {
  source  = "terraform-aws-modules/eks/aws//modules/eks-managed-node-group"
  version = "~> 20.33"

  name            = "${local.name}-cpu"
  cluster_name    = module.eks.cluster_name
  cluster_version = var.eks_cluster_version
  cluster_service_cidr = "172.20.0.0/16"

  subnet_ids = module.vpc.private_subnets

  instance_types = [var.cpu_instance_type]
  ami_type       = "AL2023_x86_64_STANDARD"
  capacity_type  = "ON_DEMAND"

  min_size     = 1
  max_size     = var.cpu_node_count + 1
  desired_size = var.cpu_node_count

  labels = {
    role = "system"
  }

  block_device_mappings = {
    xvda = {
      device_name = "/dev/xvda"
      ebs = {
        volume_size           = 50
        volume_type           = "gp3"
        encrypted             = true
        delete_on_termination = true
      }
    }
  }

  tags = {
    Component = "fortiaigate-system-node"
  }
}

# -----------------------------------------------------------------------------
# CPU Benchmark Node Groups (for performance testing)
# -----------------------------------------------------------------------------
# These node groups are disabled by default. Enable via terraform.tfvars:
#   enable_cpu_bench_8x  = true
#   enable_cpu_bench_12x = true
# -----------------------------------------------------------------------------

# c8i-flex.8xlarge — 32 vCPU, 64 GiB RAM
module "eks_cpu_bench_8x" {
  source  = "terraform-aws-modules/eks/aws//modules/eks-managed-node-group"
  version = "~> 20.33"
  count   = var.enable_cpu_bench_8x ? 1 : 0

  name            = "${local.name}-cpu-bench-8x"
  cluster_name    = module.eks.cluster_name
  cluster_version = var.eks_cluster_version
  cluster_service_cidr = "172.20.0.0/16"

  subnet_ids = module.vpc.private_subnets

  instance_types = ["c8i-flex.8xlarge"]
  ami_type       = "AL2023_x86_64_STANDARD"
  capacity_type  = "ON_DEMAND"

  min_size     = 0
  max_size     = 1
  desired_size = 1

  labels = {
    role = "cpu-bench-8x"
  }

  # Taint to prevent system pods from landing here
  taints = {
    bench = {
      key    = "bench-only"
      value  = "true"
      effect = "NO_SCHEDULE"
    }
  }

  block_device_mappings = {
    xvda = {
      device_name = "/dev/xvda"
      ebs = {
        volume_size           = 100
        volume_type           = "gp3"
        encrypted             = true
        delete_on_termination = true
      }
    }
  }

  tags = {
    Component = "cpu-benchmark-8x"
  }
}

# c8i-flex.12xlarge — 48 vCPU, 96 GiB RAM
module "eks_cpu_bench_12x" {
  source  = "terraform-aws-modules/eks/aws//modules/eks-managed-node-group"
  version = "~> 20.33"
  count   = var.enable_cpu_bench_12x ? 1 : 0

  name            = "${local.name}-cpu-bench-12x"
  cluster_name    = module.eks.cluster_name
  cluster_version = var.eks_cluster_version
  cluster_service_cidr = "172.20.0.0/16"

  subnet_ids = module.vpc.private_subnets

  instance_types = ["c8i-flex.12xlarge"]
  ami_type       = "AL2023_x86_64_STANDARD"
  capacity_type  = "ON_DEMAND"

  min_size     = 0
  max_size     = 1
  desired_size = 1

  labels = {
    role = "cpu-bench-12x"
  }

  taints = {
    bench = {
      key    = "bench-only"
      value  = "true"
      effect = "NO_SCHEDULE"
    }
  }

  block_device_mappings = {
    xvda = {
      device_name = "/dev/xvda"
      ebs = {
        volume_size           = 100
        volume_type           = "gp3"
        encrypted             = true
        delete_on_termination = true
      }
    }
  }

  tags = {
    Component = "cpu-benchmark-12x"
  }
}
