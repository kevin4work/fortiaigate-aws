# -----------------------------------------------------------------------------
# FortiAIGate on AWS — Variables
# -----------------------------------------------------------------------------

variable "aws_region" {
  description = "AWS region for deployment"
  type        = string
  default     = "us-west-2"
}

variable "environment" {
  description = "Environment name (dev, staging, prod)"
  type        = string
  default     = "prod"
}

variable "az_count" {
  description = "Number of Availability Zones to use"
  type        = number
  default     = 2
}

# -----------------------------------------------------------------------------
# EKS Cluster Configuration
# -----------------------------------------------------------------------------

variable "eks_cluster_version" {
  description = "Kubernetes version for the EKS cluster"
  type        = string
  default     = "1.31"
}

# -----------------------------------------------------------------------------
# GPU Node Group Configuration
# -----------------------------------------------------------------------------

variable "gpu_instance_type" {
  description = "EC2 instance type for GPU worker nodes. Must have NVIDIA GPU."
  type        = string
  default     = "g5.4xlarge" # 1x NVIDIA A10G (24 GB VRAM), 16 vCPU, 64 GiB
}

variable "gpu_node_count" {
  description = "Desired number of GPU worker nodes"
  type        = number
  default     = 1
}

variable "gpu_node_min" {
  description = "Minimum number of GPU worker nodes (for ASG)"
  type        = number
  default     = 1
}

variable "gpu_node_max" {
  description = "Maximum number of GPU worker nodes (for ASG)"
  type        = number
  default     = 1
}

# -----------------------------------------------------------------------------
# CPU Node Group Configuration (for EFS CSI driver, CoreDNS, etc.)
# -----------------------------------------------------------------------------

variable "cpu_instance_type" {
  description = "EC2 instance type for CPU/system worker nodes"
  type        = string
  default     = "m5.large"
}

variable "cpu_node_count" {
  description = "Desired number of CPU worker nodes"
  type        = number
  default     = 1
}

# -----------------------------------------------------------------------------
# CPU Benchmark Node Groups (for performance testing without GPU)
# -----------------------------------------------------------------------------

variable "enable_cpu_bench_8x" {
  description = "Enable c8i-flex.8xlarge benchmark node group (32 vCPU, 64 GiB)"
  type        = bool
  default     = false
}

variable "enable_cpu_bench_12x" {
  description = "Enable c8i-flex.12xlarge benchmark node group (48 vCPU, 96 GiB)"
  type        = bool
  default     = false
}

# -----------------------------------------------------------------------------
# Networking
# -----------------------------------------------------------------------------

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.0.0.0/16"
}

# -----------------------------------------------------------------------------
# FortiAIGate Application
# -----------------------------------------------------------------------------

variable "fortiaigate_hostname" {
  description = "Hostname for FortiAIGate ingress (e.g. fortiaigate.example.com). Leave empty for IP-based access."
  type        = string
  default     = ""
}

variable "fortiaigate_namespace" {
  description = "Kubernetes namespace for FortiAIGate"
  type        = string
  default     = "fortiaigate"
}

variable "fortiaigate_image_tag" {
  description = "Tag for FortiAIGate container images"
  type        = string
  default     = "V8.0.1-build0031-FORTINET"
}

# -----------------------------------------------------------------------------
# Open WebUI (Optional Chat UI)
# -----------------------------------------------------------------------------

variable "enable_chat_ui" {
  description = "Deploy Open WebUI as an optional chat playground UI"
  type        = bool
  default     = false
}

variable "chat_ui_image_tag" {
  description = "Tag for Open WebUI image"
  type        = string
  default     = "main"
}

variable "open_ai_key" {
  description = "FortiAIGate API key for Chat UI (get from FortiAIGate WebUI → Settings → API Keys)"
  type        = string
  default     = ""
  sensitive   = true
}

variable "base_url" {
  description = "FortiAIGate AI Gateway endpoint URL (e.g. http://<ALB>/v1)"
  type        = string
  default     = ""
}

# -----------------------------------------------------------------------------
# TLS Certificate (optional — self-signed default certs are in the chart)
# -----------------------------------------------------------------------------

variable "tls_cert_pem" {
  description = "Path to TLS certificate PEM file. Leave empty to use chart default self-signed cert."
  type        = string
  default     = ""
}

variable "tls_key_pem" {
  description = "Path to TLS private key PEM file. Leave empty to use chart default self-signed cert."
  type        = string
  default     = ""
}
