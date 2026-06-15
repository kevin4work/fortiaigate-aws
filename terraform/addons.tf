# -----------------------------------------------------------------------------
# FortiAIGate on AWS — EKS Add-ons
# -----------------------------------------------------------------------------
# Installs Kubernetes add-ons via Helm after the EKS cluster is ready:
#
#   1. NVIDIA Device Plugin  — exposes nvidia.com/gpu resources on GPU nodes
#   2. EFS CSI Driver         — enables EFS-backed PersistentVolumes
#   3. AWS Load Balancer Controller — provisions ALBs from Kubernetes Ingress
#
# Then creates the EFS PV, StorageClass, and FortiAIGate namespace.
# -----------------------------------------------------------------------------

# =============================================================================
# 1. NVIDIA Device Plugin
# =============================================================================
resource "helm_release" "nvidia_device_plugin" {
  name       = "nvidia-device-plugin"
  namespace  = "kube-system"
  repository = "https://nvidia.github.io/k8s-device-plugin"
  chart      = "nvidia-device-plugin"
  version    = "0.17.0"

  # Allow scheduling on tainted GPU nodes
  set {
    name  = "affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key"
    value = "node.kubernetes.io/instance-type"
  }
  set {
    name  = "affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].operator"
    value = "In"
  }
  set {
    name  = "affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].values[0]"
    value = var.gpu_instance_type
  }

  # Tolerate the GPU taint
  set {
    name  = "tolerations[0].key"
    value = "nvidia.com/gpu"
  }
  set {
    name  = "tolerations[0].operator"
    value = "Exists"
  }
  set {
    name  = "tolerations[0].effect"
    value = "NoSchedule"
  }

  depends_on = [module.eks_node_groups]
}

# =============================================================================
# 2. AWS EFS CSI Driver
# =============================================================================
resource "aws_iam_policy" "efs_csi" {
  name_prefix = "${local.name}-efs-csi-"
  description = "IAM policy for EFS CSI driver"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "elasticfilesystem:DescribeAccessPoints",
          "elasticfilesystem:DescribeFileSystems",
          "elasticfilesystem:DescribeMountTargets",
          "elasticfilesystem:CreateAccessPoint",
          "elasticfilesystem:DeleteAccessPoint",
          "elasticfilesystem:TagResource",
        ]
        Resource = "*"
      }
    ]
  })
}

# IAM role for EFS CSI driver via EKS Pod Identity
resource "aws_iam_role" "efs_csi" {
  name_prefix = "${local.name}-efs-csi-"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "pods.eks.amazonaws.com"
        }
        Action = [
          "sts:AssumeRole",
          "sts:TagSession"
        ]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "efs_csi" {
  role       = aws_iam_role.efs_csi.name
  policy_arn = aws_iam_policy.efs_csi.arn
}

resource "aws_eks_pod_identity_association" "efs_csi" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "efs-csi-controller-sa"
  role_arn        = aws_iam_role.efs_csi.arn
}

resource "helm_release" "efs_csi_driver" {
  name       = "aws-efs-csi-driver"
  namespace  = "kube-system"
  repository = "https://kubernetes-sigs.github.io/aws-efs-csi-driver"
  chart      = "aws-efs-csi-driver"
  version    = "3.1.5"

  depends_on = [
    module.eks_cpu_node_group,
    aws_eks_pod_identity_association.efs_csi,
  ]
}

# =============================================================================
# 3. AWS Load Balancer Controller (for ALB Ingress)
# =============================================================================
resource "helm_release" "aws_lb_controller" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = "1.11.0"

  set {
    name  = "clusterName"
    value = module.eks.cluster_name
  }

  set {
    name  = "serviceAccount.name"
    value = "aws-load-balancer-controller"
  }

  # IRSA annotation — links the service account to the IAM role
  set {
    name  = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn"
    value = aws_iam_role.lb_controller.arn
  }

  depends_on = [module.eks_cpu_node_group, aws_iam_role.lb_controller]
}

# IAM role for AWS LB Controller
resource "aws_iam_role" "lb_controller" {
  name_prefix = "${local.name}-lb-ctrl-"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Federated = "arn:aws:iam::${local.account_id}:oidc-provider/${replace(module.eks.cluster_oidc_issuer_url, "https://", "")}"
        }
        Action = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "${replace(module.eks.cluster_oidc_issuer_url, "https://", "")}:aud" = "sts.amazonaws.com"
            "${replace(module.eks.cluster_oidc_issuer_url, "https://", "")}:sub" = "system:serviceaccount:kube-system:aws-load-balancer-controller"
          }
        }
      }
    ]
  })
}

# Attach the official AWS LB Controller policy
resource "aws_iam_role_policy" "lb_controller" {
  name_prefix = "${local.name}-lb-ctrl-"
  role        = aws_iam_role.lb_controller.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "iam:CreateServiceLinkedRole",
          "ec2:DescribeAccountAttributes",
          "ec2:DescribeAddresses",
          "ec2:DescribeAvailabilityZones",
          "ec2:DescribeInternetGateways",
          "ec2:DescribeVpcs",
          "ec2:DescribeVpcPeeringConnections",
          "ec2:DescribeSubnets",
          "ec2:DescribeSecurityGroups",
          "ec2:DescribeInstances",
          "ec2:DescribeNetworkInterfaces",
          "ec2:DescribeTags",
          "ec2:GetCoipPoolUsage",
          "ec2:DescribeCoipPools",
          "ec2:GetSecurityGroupsForVpc",
          "ec2:CreateSecurityGroup",
          "ec2:AuthorizeSecurityGroupIngress",
          "ec2:RevokeSecurityGroupIngress",
          "ec2:DeleteSecurityGroup",
          "ec2:CreateTags",
          "ec2:DeleteTags",
          "elasticloadbalancing:*",
          "cognito-idp:DescribeUserPoolClient",
          "acm:ListCertificates",
          "acm:DescribeCertificate",
          "iam:ListServerCertificates",
          "iam:GetServerCertificate",
          "waf-regional:*",
          "wafv2:*",
          "shield:*",
        ]
        Resource = "*"
      }
    ]
  })
}

# =============================================================================
# 4. EFS PV and StorageClass for FortiAIGate
# =============================================================================
resource "kubernetes_storage_class" "efs" {
  metadata {
    name = "efs-sc"
  }

  storage_provisioner = "efs.csi.aws.com"

  parameters = {
    # provisioningMode is required by the EFS CSI driver.
    # "efs-ap" = dynamic provisioning with access points (recommended).
    provisioningMode = "efs-ap"
    fileSystemId     = aws_efs_file_system.fortiaigate.id
    directoryPerms   = "700"
  }

  mount_options = ["tls", "iam"]

  depends_on = [helm_release.efs_csi_driver]
}

# 3 PVs backed by the same EFS filesystem.
# The Helm chart + sub-charts create 3 separate PVCs (shared storage, PostgreSQL, Redis).
# Each PVC needs its own PV. All PVs point to the same EFS filesystem.
resource "kubernetes_persistent_volume" "fortiaigate" {
  for_each = toset(["pv", "pv-pg", "pv-redis"])

  metadata {
    name = "${local.name}-${each.key}"
  }

  spec {
    capacity = {
      storage = "16Gi"
    }

    access_modes                     = ["ReadWriteMany"]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = kubernetes_storage_class.efs.metadata[0].name

    persistent_volume_source {
      csi {
        driver        = "efs.csi.aws.com"
        volume_handle = aws_efs_file_system.fortiaigate.id
      }
    }
  }

  depends_on = [helm_release.efs_csi_driver]
}

# =============================================================================
# 5. FortiAIGate Namespace
# =============================================================================
resource "kubernetes_namespace" "fortiaigate" {
  metadata {
    name = var.fortiaigate_namespace

    labels = {
      app = "fortiaigate"
    }
  }

  depends_on = [module.eks]
}
