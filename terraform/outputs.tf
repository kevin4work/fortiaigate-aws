# -----------------------------------------------------------------------------
# FortiAIGate on AWS — Outputs
# -----------------------------------------------------------------------------

output "eks_cluster_name" {
  description = "EKS cluster name"
  value       = module.eks.cluster_name
}

output "eks_cluster_endpoint" {
  description = "EKS cluster API endpoint"
  value       = module.eks.cluster_endpoint
}

output "eks_cluster_ca" {
  description = "EKS cluster CA certificate (base64)"
  value       = module.eks.cluster_certificate_authority_data
  sensitive   = true
}

output "kubeconfig_command" {
  description = "Command to configure kubectl"
  value       = "aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks.cluster_name}"
}

output "ecr_registry_url" {
  description = "ECR registry URL for FortiAIGate images"
  value       = "${local.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
}

output "ecr_repositories" {
  description = "ECR repository URLs for each FortiAIGate image"
  value = {
    for repo in aws_ecr_repository.fortiaigate :
    repo.name => repo.repository_url
  }
}

output "efs_filesystem_id" {
  description = "EFS filesystem ID for FortiAIGate persistent storage"
  value       = aws_efs_file_system.fortiaigate.id
}

output "alb_dns_name" {
  description = "ALB DNS name (available after AWS LB Controller creates the ALB)"
  value       = "Check: kubectl get ingress -n ${var.fortiaigate_namespace}"
}

output "fortiaigate_access_url" {
  description = "FortiAIGate Web UI URL (after deployment)"
  value       = var.fortiaigate_hostname != "" ? "https://${var.fortiaigate_hostname}/ui" : "https://<ALB_DNS>/ui"
}
