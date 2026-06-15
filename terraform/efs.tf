# -----------------------------------------------------------------------------
# FortiAIGate on AWS — EFS (Elastic File System)
# -----------------------------------------------------------------------------
# Creates an EFS filesystem for FortiAIGate persistent storage.
# The storage is shared between API, Core, PostgreSQL, Redis, and License Manager.
#
# The EFS filesystem is mounted via the EFS CSI driver (installed in addons.tf).
# A PV and StorageClass are created to integrate with the Helm chart's PVC.
#
# Access is restricted to the EKS node security group via a mount target in each
# private subnet.
# -----------------------------------------------------------------------------

resource "aws_efs_file_system" "fortiaigate" {
  creation_token = "${local.name}-storage"

  encrypted = true

  performance_mode = "generalPurpose"
  throughput_mode  = "bursting"

  tags = {
    Name = "${local.name}-efs"
  }
}

# Mount targets — one per private subnet
resource "aws_efs_mount_target" "fortiaigate" {
  count = length(module.vpc.private_subnets)

  file_system_id  = aws_efs_file_system.fortiaigate.id
  subnet_id       = module.vpc.private_subnets[count.index]
  security_groups = [aws_security_group.efs.id]
}

# Security group — allow NFS from all nodes in the VPC
# NOTE: EKS managed node groups may use different security groups (node SG vs cluster SG),
# so we allow from the entire VPC CIDR to avoid mount failures.
resource "aws_security_group" "efs" {
  name_prefix = "${local.name}-efs-"
  description = "Allow NFS (2049) from VPC"
  vpc_id      = module.vpc.vpc_id

  tags = {
    Name = "${local.name}-efs-sg"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_security_group_rule" "efs_inbound" {
  type              = "ingress"
  from_port         = 2049
  to_port           = 2049
  protocol          = "tcp"
  security_group_id = aws_security_group.efs.id
  cidr_blocks       = [var.vpc_cidr]
  description       = "NFS from VPC (covers both node SG and cluster SG)"
}

resource "aws_security_group_rule" "efs_outbound" {
  type              = "egress"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  security_group_id = aws_security_group.efs.id
  cidr_blocks       = ["0.0.0.0/0"]
  description       = "Allow all outbound"
}
