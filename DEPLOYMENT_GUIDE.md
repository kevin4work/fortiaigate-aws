# FortiAIGate on AWS — Complete Deployment Guide

This guide walks you through deploying **FortiAIGate v8.0.1** on AWS from scratch using Terraform for infrastructure and Helm for the application. The entire process takes approximately 60–90 minutes.

---

## Table of Contents

1. [Architecture Overview](#1-architecture-overview)
2. [Prerequisites](#2-prerequisites)
3. [AWS Account Preparation](#3-aws-account-preparation)
4. [Project Directory Structure](#4-project-directory-structure)
5. [Step 1 — Configure Terraform](#5-step-1--configure-terraform)
6. [Step 2 — Provision Infrastructure](#6-step-2--provision-infrastructure)
7. [Step 3 — Configure kubectl](#7-step-3--configure-kubectl)
8. [Step 4 — Push Container Images to ECR](#8-step-4--push-container-images-to-ecr)
9. [Step 5 — Prepare License Files](#9-step-5--prepare-license-files)
10. [Step 6 — Configure Helm Values](#10-step-6--configure-helm-values)
11. [Step 7 — Deploy FortiAIGate with Helm](#11-step-7--deploy-fortiaigate-with-helm)
12. [Step 8 — Verify Deployment](#12-step-8--verify-deployment)
13. [Step 9 — Access FortiAIGate](#13-step-9--access-fortiaigate)
14. [Post-Deployment Configuration](#14-post-deployment-configuration)
15. [Operations & Maintenance](#15-operations--maintenance)
16. [Troubleshooting](#16-troubleshooting)
17. [Cost Estimate](#17-cost-estimate)
18. [Cleanup](#18-cleanup)

---

## 1. Architecture Overview

```
┌─────────────────────────────────────────────────────────────────────────┐
│                              AWS Cloud                                   │
│                                                                          │
│  ┌──────────────────────────────────────────────────────────────────┐    │
│  │                          VPC (10.0.0.0/16)                       │    │
│  │                                                                    │    │
│  │  ┌─────────────┐  ┌──────────────────────────────────────────┐   │    │
│  │  │ Public Sub  │  │          Private Subnets                  │   │    │
│  │  │             │  │                                            │   │    │
│  │  │ ┌─────────┐ │  │  ┌─────────────────────────────────────┐  │   │    │
│  │  │ │   ALB   │ │  │  │     EKS GPU Node (g5.4xlarge)         │  │   │    │
│  │  │ │(internet│ │  │  │                                       │  │   │    │
│  │  │ │ facing) │◄├──┼──┤  ┌──────────┐  ┌──────────────────┐  │  │   │    │
│  │  │ └─────────┘ │  │  │  │  Triton   │  │  FortiAIGate     │  │  │   │    │
│  │  │             │  │  │  │  Server   │  │  Core / API /    │  │  │   │    │
│  │  │ ┌─────────┐ │  │  │  │  (GPU)    │  │  Scanners / UI   │  │  │   │    │
│  │  │ │   NAT   │ │  │  │  └──────────┘  └──────────────────┘  │  │   │    │
│  │  │ │ Gateway │ │  │  │  ┌──────────────────────────────┐    │  │   │    │
│  │  │ └─────────┘ │  │  │  │  License Manager (DaemonSet) │    │  │   │    │
│  │  └─────────────┘  │  │  └──────────────────────────────┘    │  │   │    │
│  │                    │  │                                       │  │   │    │
│  │                    │  │  ┌─────────────────────────────────┐  │  │   │    │
│  │                    │  │  │  EFS Mount (ReadWriteMany)      │  │  │   │    │
│  │                    │  │  │  → PostgreSQL + Redis + shared  │  │  │   │    │
│  │                    │  │  └─────────────────────────────────┘  │  │   │    │
│  │                    │  └───────────────────────────────────────┘  │   │    │
│  │                    │                                             │   │    │
│  │                    │  ┌───────────────────────────────────────┐  │   │    │
│  │                    │  │  EKS CPU Node (m5.large)              │  │   │    │
│  │                    │  │  → CoreDNS, EFS CSI, LB Controller   │  │   │    │
│  │                    │  └───────────────────────────────────────┘  │   │    │
│  │                    │                                             │   │    │
│  │                    │  ┌───────────────────────────────────────┐  │   │    │
│  │                    │  │  ECR (Container Registry)             │  │   │    │
│  │                    │  │  → 8 FortiAIGate images              │  │   │    │
│  │                    │  └───────────────────────────────────────┘  │   │    │
│  └──────────────────────────────────────────────────────────────────┘    │
└─────────────────────────────────────────────────────────────────────────┘
```

### Component Summary

| Component | Workload | Runs On | GPU Required |
|-----------|----------|---------|:------------:|
| **Triton Server** | ML inference (5 security models) | GPU node | Yes (1x A10G) |
| **API** | REST API gateway (port 8000) | GPU node | No |
| **Core** | Main orchestrator (port 8080) | GPU node | No |
| **WebUI** | Admin dashboard (port 3000) | GPU node | No |
| **Scanners** (×8) | Language, Code, Prompt Injection, Sensitive Data, Toxicity, Anonymize, Deanonymize, Custom Rule | GPU node | No |
| **License Manager** | License validation (DaemonSet) | GPU node | No |
| **LogD** | Logging daemon | GPU node | No |
| **PostgreSQL** | Relational database (v17.4) | EFS mount | No |
| **Redis** | Cache / message queue (v8.2) | EFS mount | No |

**Key design decisions:**
- All FortiAIGate workloads are pinned to GPU nodes via `nodeAffinity` tied to the `global.licenses` map.
- The License Manager runs as a DaemonSet on licensed GPU nodes.
- EFS provides `ReadWriteMany` storage shared by PostgreSQL, Redis, and API/Core services.
- An internet-facing ALB exposes the WebUI, API, and Core endpoints.

### Node Group Design — Why Two Groups?

This deployment uses **two separate EKS managed node groups**:

| Node Group | Instance Type | Count | Purpose |
|-----------|---------------|:-----:|---------|
| **GPU node** | `g5.4xlarge` (NVIDIA A10G, 16 vCPU, 64 GiB) | 1 | All FortiAIGate workloads (Triton, API, Core, Scanners, etc.) |
| **CPU node** | `m5.large` (2 vCPU, 8 GiB) | 1 | Cluster system pods (CoreDNS, EFS CSI driver, AWS LB Controller) |

All FortiAIGate components run with `replicas: 1` on the single GPU node. This is the minimum viable deployment. To scale out, increase `gpu_node_count` in Terraform, add more license files, and increase component replicas in the Helm values.

**Why the separation?** GPU nodes are tainted with `nvidia.com/gpu: NoSchedule` so only FortiAIGate pods (which carry a matching toleration) can be scheduled there. Cluster system pods — CoreDNS, EFS CSI driver, AWS Load Balancer Controller — do not carry this toleration and would be stuck in `Pending` state without an untainted place to land. The CPU node group provides that home.

> **Note:** Although CoreDNS is a *managed add-on* (AWS manages the deployment config), the CoreDNS pods themselves still run on your worker nodes, not in the EKS control plane.

**Could you skip the CPU node group?** Yes. You could add the GPU toleration to system pods instead:

```yaml
tolerations:
- key: "nvidia.com/gpu"
  operator: "Exists"
  effect: "NoSchedule"
```

This is the tradeoff:

| | With CPU node (this guide) | Without CPU node |
|---|---|---|
| **Cost** | +~$70/mo for 1× m5.large | Saves that |
| **Complexity** | Simpler — no toleration patching | Must patch system pod tolerations via Helm values or kubectl |
| **Isolation** | System pods isolated from FortiAIGate | Everything shares GPU node |
| **GPU scale-to-zero** | Cluster stays healthy if GPU node is terminated | Cluster breaks — no DNS, no EFS, no ALB controller |

The **scale-to-zero row is the decisive factor**. If the GPU node is terminated (e.g., during maintenance or ASG replacement), a single-node-group design loses all cluster infrastructure — no DNS resolution, no EFS mounts, no ingress. With a dedicated CPU node, the cluster remains functional. For production, the CPU node is recommended.

---

## 2. Prerequisites

### Local Tools

Install these on your workstation before starting:

| Tool | Minimum Version | Purpose |
|------|----------------|---------|
| [Terraform](https://developer.hashicorp.com/terraform/install) | 1.5+ | Infrastructure provisioning |
| [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | 2.x | AWS authentication and ECR login |
| [kubectl](https://kubernetes.io/docs/tasks/tools/) | 1.30+ | Kubernetes cluster management |
| [Helm](https://helm.sh/docs/intro/install/) | 3.14+ | Application deployment |
| [crane](https://github.com/google/go-containerregistry) | 0.20+ | Pushing container images to ECR (lighter than Docker) |
| [jq](https://jqlang.github.io/jq/download/) | 1.6+ | JSON parsing in scripts |

> **Note:** `crane` is used instead of Docker for pushing images. It pushes directly from tarballs to ECR without needing a Docker daemon. Install with: `brew install crane` (macOS) or see [go-containerregistry releases](https://github.com/google/go-containerregistry/releases).

### FortiAIGate Files

You should have the following files ready:

```
FortiAIGate/
├── aws/
│   ├── image/                                    # Container image tarballs
│   │   ├── FAIG_api-V8.0.1-build0031-FORTINET.tar
│   │   ├── FAIG_core-V8.0.1-build0031-FORTINET.tar
│   │   ├── FAIG_custom-triton-V8.0.1-build0031-FORTINET.tar
│   │   ├── FAIG_license_manager-V8.0.1-build0031-FORTINET.tar
│   │   ├── FAIG_logd-V8.0.1-build0031-FORTINET.tar
│   │   ├── FAIG_scanner-V8.0.1-build0031-FORTINET.tar
│   │   ├── FAIG_triton-models-V8.0.1-build0031-FORTINET.tar
│   │   └── FAIG_webui-V8.0.1-build0031-FORTINET.tar
│   └── fortiaigate/                              # Helm chart (unzipped)
│       ├── Chart.yaml
│       ├── values.yaml
│       ├── templates/
│       ├── charts/
│       └── files/
│           ├── certificate/
│           └── licenses/
│               ├── FAIGCNSD26000605.lic          # downloaded from FortiCloud
│               └── FAIGCNSD26000606.lic          # downloaded from FortiCloud
├── terraform/                                    # Terraform code
├── fortiaigate-values-aws.yaml                   # Helm values template (placeholders)
└── fortiaigate-values-aws.local.yaml             # Your local values (gitignored)
```

---

## 3. AWS Account Preparation

### 3.1 Request GPU Instance Quota

By default, AWS accounts have **zero quota** for G5 GPU instances. You must request an increase **before** proceeding.

1. Go to the [AWS Service Quotas console](https://console.aws.amazon.com/servicequotas/)
2. Navigate to **AWS services → Amazon Elastic Compute Cloud (Amazon EC2)**
3. Search for: **"Running On-Demand G and VT Instances"**
4. Click **Request quota increase**
5. Set the value to at least **16 vCPUs** (1× `g5.4xlarge` = 16 vCPUs).
6. Wait for approval (typically 1–24 hours)

> **Tip:** If you need faster approval, open an AWS Support case explaining you're deploying FortiAIGate.

### 3.2 Verify Region Supports G5 Instances

G5 instances are available in most regions. Confirm availability:

```bash
aws ec2 describe-instance-type-offerings \
  --location-type availability-zone \
  --filters Name=instance-type,Values=g5.4xlarge \
  --query 'InstanceTypeOfferings[].Location' \
  --output text \
  --region us-west-2
```

### 3.3 IAM Permissions

Your AWS credentials need these permissions (minimum):

- `ec2:*` (VPC, subnets, security groups, instances)
- `eks:*` (cluster, node groups)
- `ecr:*` (repositories, image push/pull)
- `elasticfilesystem:*` (filesystem, mount targets)
- `iam:*` (roles, policies for EKS add-ons)
- `elasticloadbalancing:*` (ALB creation)
- `route53:*` (optional, for DNS)

---

## 4. Project Directory Structure

After following this guide, your project will look like this:

```
FortiAIGate/aws/
├── terraform/
│   ├── main.tf                    # Provider config and locals
│   ├── variables.tf               # Input variables
│   ├── outputs.tf                 # Output values
│   ├── vpc.tf                     # VPC with public/private subnets
│   ├── eks.tf                     # EKS cluster
│   ├── eks_node_groups.tf         # GPU + CPU managed node groups
│   ├── ecr.tf                     # ECR repositories for container images
│   ├── efs.tf                     # EFS filesystem for persistent storage
│   ├── addons.tf                  # NVIDIA plugin, EFS CSI, ALB controller, PV/SC
│   ├── terraform.tfvars.example   # Example variable values
│   ├── terraform.tfvars           # Your actual values (gitignored)
│   ├── .terraform.lock.hcl        # Provider lock file (auto-generated)
│   └── scripts/
│       └── load-images.sh         # Load tarballs and push to ECR
├── image/                         # Container image tarballs
├── fortiaigate/                   # Helm chart
│   └── files/licenses/            # License files (downloaded from FortiCloud)
├── fortiaigate-values-aws.yaml         # Helm values template (committed, placeholders)
└── fortiaigate-values-aws.local.yaml   # Your local values (gitignored, real values)
```

> **Two values files:** `fortiaigate-values-aws.yaml` is a template with placeholders (safe to commit). Copy it to `fortiaigate-values-aws.local.yaml` and fill in your real values — this file is gitignored and used for actual `helm install/upgrade` commands.

```bash
cp fortiaigate-values-aws.yaml fortiaigate-values-aws.local.yaml
# Edit fortiaigate-values-aws.local.yaml with your real values
```

---

## 5. Step 1 — Configure Terraform

### 5.1 Create Terraform Variables File

```bash
cd FortiAIGate/aws/terraform
cp terraform.tfvars.example terraform.tfvars
```

Edit `terraform.tfvars` with your environment-specific values:

```hcl
aws_region    = "us-west-2"       # Your preferred region
environment   = "prod"

# GPU node configuration
gpu_instance_type = "g5.4xlarge"  # NVIDIA A10G GPU, 16 vCPU, 64 GiB
gpu_node_count    = 1             # Single node deployment

# Optional: Chat UI (ChatGPT-Next-Web)
enable_chat_ui = true             # Deploys a chat playground on a separate ALB
```

### 5.2 Initialize Terraform

```bash
terraform init
```

Expected output:
```
Initializing modules...
- eks in .terraform/modules/eks
- eks_cpu_node_group in .terraform/modules/eks_cpu_node_group
- eks_node_groups in .terraform/modules/eks_node_groups
- vpc in .terraform/modules/vpc

Initializing provider plugins...
- Finding hashicorp/aws versions matching "~> 5.70"...
- Installing hashicorp/aws v5.70.0...
- Installed hashicorp/aws v5.70.0

Terraform has been successfully initialized!
```

### 5.3 Validate Configuration

```bash
terraform validate
```

---

## 6. Step 2 — Provision Infrastructure

### 6.1 Review the Plan

```bash
terraform plan -out=tfplan
```

This will show all resources to be created. Key resources include:
- VPC with 2 public + 2 private subnets
- EKS cluster (v1.31)
- GPU node group (1× g5.4xlarge)
- CPU node group (1× m5.large)
- 8 ECR repositories
- EFS filesystem with mount targets
- IAM roles for add-ons
- Helm releases (NVIDIA device plugin, EFS CSI driver, ALB controller)

> **Estimated time for `terraform apply`: 20–30 minutes** (EKS cluster creation and node group provisioning is the longest step).

### 6.2 Apply the Plan

```bash
terraform apply tfplan
```

### 6.3 Verify Outputs

After successful apply, note the outputs:

```bash
terraform output
```

You should see:
```
ecr_registry_url = "123456789012.dkr.ecr.us-west-2.amazonaws.com"
eks_cluster_endpoint = "https://XXXXX.gr7.us-west-2.eks.amazonaws.com"
efs_filesystem_id = "fs-0abc123def456"
kubeconfig_command = "aws eks update-kubeconfig --region us-west-2 --name fortiaigate-prod"
```

---

## 7. Step 3 — Configure kubectl

```bash
aws eks update-kubeconfig --region us-west-2 --name fortiaigate-prod
```

Verify connectivity:

```bash
kubectl cluster-info
kubectl get nodes
```

Expected output:
```
NAME                                           STATUS   ROLES    AGE   VERSION
ip-10-0-16-100.us-west-2.compute.internal      Ready    <none>   5m    v1.31.x   (CPU node)
ip-10-0-20-100.us-west-2.compute.internal      Ready    <none>   5m    v1.31.x   (GPU node)
```

Verify GPU node has GPU resources:

```bash
kubectl get nodes -l role=fortiaigate-gpu -o jsonpath='{range .items[*]}{.metadata.name}{" → GPU: "}{.status.capacity.nvidia\.com/gpu}{"\n"}{end}'
```

Expected: the GPU node should show `GPU: 1`.

Verify the EFS StorageClass and PV:

```bash
kubectl get storageclass efs-sc
kubectl get pv
```

Verify the NVIDIA device plugin is running:

```bash
kubectl get pods -n kube-system -l app=nvidia-device-plugin
```

---

## 8. Step 4 — Push Container Images to ECR

### 8.1 Run the Image Push Script

```bash
cd FortiAIGate/aws/terraform
bash scripts/load-images.sh
```

The script uses `crane` to push images directly from tarballs to ECR (no Docker required):
1. Reads ECR registry URL from Terraform outputs
2. Authenticates to ECR using AWS credentials
3. Pushes each `.tar` file from `../image/` to the matching ECR repository
4. Total ~20 GB, takes 10–20 minutes depending on upload speed

### 8.2 Verify Images in ECR

```bash
aws ecr list-images --repository-name fortiaigate/api --region us-west-2
aws ecr list-images --repository-name fortiaigate/triton --region us-west-2
```

Each repository should show at least one image with the tag `V8.0.1-build0031-FORTINET`.

### 8.3 Chart Template Fixes (Already Applied)

The following chart template fixes have been applied to `fortiaigate/templates/`:

| Template | Issue | Fix |
|----------|-------|-----|
| `triton-server.yaml` | Hardcoded image tags (`0.1.6-s1`, `25.11-onnx-trt-agt-s1`) | Changed to use `{{ .Values.fortiaigate.image.tag }}` |
| `triton-server.yaml` | `custom-triton` image name | Changed to `triton` (matching ECR repo name) |
| `license-manager.yaml` | `license_manager` image name (underscore) | Changed to `license-manager` (hyphen, matching ECR repo) |
| All 7 templates | Missing GPU toleration | Added `nvidia.com/gpu: NoSchedule` toleration |

---

## 9. Step 5 — Prepare License Files

### How Licensing Works

FortiAIGate uses a **node-pinned license model**. Each license file is bound to a specific GPU node by hostname. The Helm chart:

1. Reads license files from `fortiaigate/files/licenses/` at **Helm render time** via `$.Files.Get` (see `templates/license.yaml`)
2. Packages the file contents into a Kubernetes ConfigMap (`{release}-license-config`)
3. Mounts the ConfigMap into each License Manager pod at `/etc/licenses/`
4. The License Manager DaemonSet validates the license for its specific node (matched by `kubernetes.io/hostname`)
5. All FortiAIGate workloads use `nodeAffinity` restricted to `keys .Values.global.licenses` — so pods **only** run on licensed nodes

This means:
- License files **must** exist inside the chart directory (`fortiaigate/files/licenses/`) before running `helm install`
- The `global.licenses` map in your values file references them by **path relative to the chart root**

### 9.1 Verify Licenses Are in Place

The license files (downloaded from FortiCloud) should already be in the chart directory:

```bash
ls -la FortiAIGate/aws/fortiaigate/files/licenses/
# Should show:
#   FAIGCNSD26000605.lic
#   FAIGCNSD26000606.lic
```

If you're starting fresh and the licenses are elsewhere, copy them in:
```bash
cp /path/to/your/licenses/*.lic FortiAIGate/aws/fortiaigate/files/licenses/
```

### 9.2 Get GPU Node Hostnames

```bash
kubectl get nodes -l role=fortiaigate-gpu \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
```

Example output:
```
ip-10-0-20-100.us-west-2.compute.internal
```

---

## 10. Step 6 — Configure Helm Values

Edit `FortiAIGate/aws/fortiaigate-values-aws.local.yaml` and replace all `<PLACEHOLDER>` values:

### 10.1 Set License-to-Node Mapping

Replace the license mapping with your actual GPU node hostname:

```yaml
global:
  licenses:
    "ip-10-0-20-100.us-west-2.compute.internal": files/licenses/FAIGCNSD26000605.lic
```

### 10.2 Set ECR Registry URL

```yaml
fortiaigate:
  image:
    repository: "123456789012.dkr.ecr.us-west-2.amazonaws.com/fortiaigate"
    tag: "V8.0.1-build0031-FORTINET"
```

Get your ECR URL:
```bash
terraform output -raw ecr_registry_url
```

### 10.3 Set EFS PV Name

The PV name follows the pattern: `{cluster-name}-pv`

```yaml
storage:
  existingPvName: "fortiaigate-prod-pv"
```

Verify the PV name:
```bash
kubectl get pv -o jsonpath='{.items[*].metadata.name}'
```

### 10.4 (Optional) Set Hostname for Ingress

If you have a Route53 domain, set it here:
```yaml
ingress:
  host: "fortiaigate.example.com"
```

And uncomment the ACM certificate ARN annotation:
```yaml
  annotations:
    alb.ingress.kubernetes.io/certificate-arn: "arn:aws:acm:us-west-2:123456789012:certificate/xxxxx"
```

---

## 11. Step 7 — Deploy FortiAIGate with Helm

### 11.1 Install Dependencies

```bash
cd FortiAIGate/aws
helm dependency build ./fortiaigate
```

This downloads the PostgreSQL and Redis sub-charts.

### 11.2 Deploy

```bash
helm install fortiaigate ./fortiaigate \
  --namespace fortiaigate \
  --create-namespace \
  -f fortiaigate-values-aws.local.yaml \
  --timeout 15m
```

Expected output:
```
NAME: fortiaigate
NAMESPACE: fortiaigate
STATUS: deployed
REVISION: 1
```

### 11.3 Watch Deployment Progress

```bash
kubectl get pods -n fortiaigate -w
```

Pods start in this order:
1. PostgreSQL and Redis (database layer)
2. License Manager DaemonSet
3. Core, API, WebUI, LogD
4. Triton Server (takes longest — GPU initialization + model loading ~5 minutes)
5. Scanners (connect to Triton once it's ready)

**Full startup takes 8–15 minutes.** The Triton server has a 60-second initial delay before health checks begin, and model loading adds additional time.

---

## 12. Step 8 — Verify Deployment

### 12.1 Check All Pods Are Running

```bash
kubectl get pods -n fortiaigate
```

Expected — all pods should be `Running` with `READY` status:
```
NAME                                    READY   STATUS    RESTARTS   AGE
api-xxx                                 1/1     Running   0          10m
core-xxx                                1/1     Running   0          10m
webui-xxx                               1/1     Running   0          10m
triton-server-xxx                       1/1     Running   0          10m
fortiaigate-license-manager-xxx         1/1     Running   0          10m
fortiaigate-license-manager-yyy         1/1     Running   0          10m
logd-xxx                                1/1     Running   0          10m
scanner-language-xxx                    1/1     Running   0          9m
scanner-code-xxx                        1/1     Running   0          9m
scanner-promptinjection-xxx             1/1     Running   0          9m
scanner-sensitive-xxx                   1/1     Running   0          9m
scanner-toxicity-xxx                    1/1     Running   0          9m
scanner-anonymize-xxx                   1/1     Running   0          9m
scanner-deanonymize-xxx                 1/1     Running   0          9m
scanner-customrule-xxx                  1/1     Running   0          9m
fortiaigate-postgresql-0                1/1     Running   0          12m
fortiaigate-redis-master-0              1/1     Running   0          12m
```

### 12.2 Verify Triton Server

```bash
kubectl logs -n fortiaigate deployment/triton-server --tail=20
```

Look for:
```
I... server.cc:xxx] ...Started HTTPService...
I... server.cc:xxx] ...Started GRPCService...
```

Check Triton health endpoint:
```bash
kubectl exec -n fortiaigate deployment/api -- curl -sk https://triton-server:8000/v2/health/ready
```

### 12.3 Verify PVC Binding

```bash
kubectl get pvc -n fortiaigate
```

The PVC should be `Bound`:
```
NAME                    STATUS   VOLUME                CAPACITY   ACCESS MODES   STORAGECLASS   AGE
fortiaigate-storage     Bound    fortiaigate-prod-pv   16Gi       RWX            efs-sc         15m
```

### 12.4 Verify Ingress / ALB

```bash
kubectl get ingress -n fortiaigate
```

The ALB takes 2–5 minutes to provision. Wait for the `ADDRESS` field to populate:
```
NAME                  CLASS   HOSTS   ADDRESS                              PORTS   AGE
fortiaigate-ingress   alb     *       k8s-fortiaigate-xxxxxx.elb.us-west-2.amazonaws.com   80, 443   10m
```

### 12.5 Check GPU Utilization

```bash
kubectl get nodes -l role=fortiaigate-gpu \
  -o custom-columns='NAME:.metadata.name,GPU:.status.capacity.nvidia\.com/gpu,GPU-ALLOC:.status.allocatable.nvidia\.com/gpu'
```

---

## 13. Step 9 — Access FortiAIGate

### 13.1 Get the ALB Endpoint

```bash
# FortiAIGate ALB (WebUI, API, Core)
ALB_HOST=$(kubectl get ingress -n fortiaigate fortiaigate-ingress \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')

# Chat UI ALB (if enable_chat_ui = true)
CHAT_ALB=$(kubectl get ingress -n fortiaigate chat-ui-ingress \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)

echo "FortiAIGate: http://${ALB_HOST}/ui"
echo "Chat UI:     http://${CHAT_ALB}/"
```

### 13.2 Access via Browser

**FortiAIGate Admin WebUI:**
```
http://${ALB_HOST}/ui
```

**ChatGPT-Next-Web (if enabled):**
```
http://${CHAT_ALB}/
```
> The Chat UI runs on its own ALB to avoid path conflicts. Once loaded, configure the API endpoint in NextChat settings to point to `http://${ALB_HOST}/v1` to chat through FortiAIGate's AI Gateway with full security scanning.

**FortiAIGate with ACM certificate (if configured):**
```
https://fortiaigate.example.com/ui
```

### 13.3 Default Credentials

On first login to the FortiAIGate WebUI, you will be prompted to create an admin account. Follow the setup wizard.

### 13.4 API Endpoint

The API is available at:
```
http://${ALB_HOST}/api/
```

### 13.5 Core (AI Gateway) Endpoint

The core proxy endpoint (OpenAI-compatible):
```
http://${ALB_HOST}/v1/chat/completions
```

> **Note:** The root path `/` returns 500 because Core is an AI Gateway that only handles API requests (POST), not browser GET requests. Always use `/ui` for the WebUI or `/v1/...` for API calls.

---

## 14. Post-Deployment Configuration

### 14.1 Set Up a Custom Domain with ACM Certificate

1. **Request a certificate in AWS Certificate Manager:**
   ```bash
   aws acm request-certificate \
     --domain-name fortiaigate.example.com \
     --validation-method DNS \
     --region us-west-2
   ```

2. **Validate the certificate** by adding the CNAME record to your Route53 hosted zone.

3. **Update Helm values** (`fortiaigate-values-aws.local.yaml`):
   ```yaml
   ingress:
     host: "fortiaigate.example.com"
     annotations:
       alb.ingress.kubernetes.io/listen-ports: '[{"HTTPS": 443}]'
       alb.ingress.kubernetes.io/certificate-arn: "arn:aws:acm:us-west-2:123456789012:certificate/xxxxx"
   ```

4. **Create a Route53 A record** pointing to the ALB:
   ```bash
   # Get the ALB hosted zone ID
   aws elbv2 describe-load-balancers --query 'LoadBalancers[?contains(DNSName, `elb`)].CanonicalHostedZoneId' --output text
   ```

5. **Upgrade the Helm release:**
   ```bash
   helm upgrade fortiaigate ./fortiaigate \
     --namespace fortiaigate \
     -f fortiaigate-values-aws.local.yaml
   ```

### 14.2 Configure Upstream LLM Providers

After logging into the WebUI, configure your upstream LLM providers (OpenAI, Anthropic, etc.) in the AI Gateway settings. This allows FortiAIGate to proxy and scan AI traffic.

### 14.3 Upload Custom Rules

If you have custom scanning rules, upload them through the WebUI under **Scanners → Custom Rules**.

---

## 15. Operations & Maintenance

### 15.1 View Logs

```bash
# All FortiAIGate logs
kubectl logs -n fortiaigate -l app.kubernetes.io/part-of=fortiaigate-platform --all-containers --tail=50

# Specific component
kubectl logs -n fortiaigate deployment/api -f
kubectl logs -n fortiaigate deployment/triton-server -f
kubectl logs -n fortiaigate deployment/core -f

# Scanner logs
kubectl logs -n fortiaigate deployment/scanner-promptinjection -f
```

### 15.2 Scaling

**Scale scanners** (e.g., increase prompt injection scanner replicas):
```yaml
# In fortiaigate-values-aws.local.yaml
scanners:
  promptinjection:
    replicas: 3
```

**Scale to multi-node** (update Terraform and Helm):

```hcl
# In terraform.tfvars
gpu_node_count = 2
gpu_node_max   = 3
```

Then add the new GPU node's hostname and license file to `global.licenses` in `fortiaigate-values-aws.local.yaml`, and increase component replicas as needed.

### 15.3 Upgrading FortiAIGate

```bash
# Push new images to ECR
bash scripts/load-images.sh

# Update image tag in fortiaigate-values-aws.local.yaml
# fortiaigate.image.tag: "V8.0.2-build0001-FORTINET"

# Upgrade
helm upgrade fortiaigate ./fortiaigate \
  --namespace fortiaigate \
  -f fortiaigate-values-aws.local.yaml
```

> **Note:** The `updateStrategy` is set to `Recreate` in the AWS values file. This means there will be brief downtime during upgrades, but it prevents GPU deadlock where a new Triton pod can't start because the old pod still holds the GPU.

### 15.4 Monitoring GPU Health

```bash
# Check GPU allocation across nodes
kubectl get nodes -l role=fortiaigate-gpu -o custom-columns=\
'NAME:.metadata.name,\
GPU-CAPACITY:.status.capacity.nvidia\.com/gpu,\
GPU-ALLOC:.status.allocatable.nvidia\.com/gpu,\
PODS:.status.conditions[?(@.type=="Ready")].status'

# Check nvidia device plugin logs
kubectl logs -n kube-system -l app=nvidia-device-plugin
```

### 15.5 Backup

**PostgreSQL backup:**
```bash
kubectl exec -n fortiaigate fortiaigate-postgresql-0 -- \
  pg_dump -U fortiaigate_postgres_user fortiaigate_db > backup_$(date +%Y%m%d).sql
```

**EFS backup:** Enable AWS Backup for the EFS filesystem:
```bash
aws backup create-backup-plan --backup-plan file://backup-plan.json
```

---

## 16. Troubleshooting

### Pod stuck in Pending

```bash
kubectl describe pod -n fortiaigate <pod-name>
```

**Common causes:**
- **GPU resource unavailable:** Check `kubectl describe node <gpu-node>` — verify `nvidia.com/gpu` capacity.
- **Node affinity mismatch:** Verify `global.licenses` hostnames match actual node names exactly.
- **Insufficient memory:** GPU nodes need enough memory for all co-scheduled pods.

### Triton server not starting

```bash
kubectl logs -n fortiaigate deployment/triton-server --tail=100
```

**Common causes:**
- **Model loading failure:** Check that `triton-models` image was pushed correctly.
- **GPU driver issues:** Verify NVIDIA device plugin is running.
- **OOM killed:** Triton requires 12–25 Gi memory. Check node resources.

### EFS PV not binding

```bash
kubectl describe pv fortiaigate-prod-pv
kubectl describe pvc -n fortiaigate
```

**Common causes:**
- EFS CSI driver not running: `kubectl get pods -n kube-system -l app=efs-csi-controller`
- Security group blocking NFS: Verify port 2049 is open between nodes and EFS.

### ALB not provisioning

```bash
kubectl describe ingress -n fortiaigate
kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
```

**Common causes:**
- Subnet tagging: Verify public subnets have `kubernetes.io/role/elb: "1"` tag.
- IAM permissions: Check the ALB controller IAM role has required permissions.

### Image pull errors

```bash
kubectl get events -n fortiaigate --field-selector reason=Failed
```

**Fix:** Ensure you're logged in to ECR and images exist:
```bash
aws ecr get-login-password --region us-west-2 | docker login --username AWS --password-stdin <ECR_URL>
aws ecr list-images --repository-name fortiaigate/api --region us-west-2
```

### License validation errors

```bash
kubectl logs -n fortiaigate -l app=license-manager --tail=50
```

Verify:
1. License files are in `fortiaigate/files/licenses/`
2. Hostname-to-license mapping is correct in `global.licenses`
3. Node hostnames in the mapping match exactly (use `kubectl get nodes -o wide`)

---

## 17. Cost Estimate

Approximate monthly costs for the default configuration (us-west-2, On-Demand):

| Resource | Spec | Count | Monthly Cost |
|----------|------|:-----:|------------:|
| EKS Cluster | Control plane | 1 | $73.00 |
| GPU Node | g5.4xlarge (16 vCPU, 64 GiB, 1× A10G) | 1 | ~$1,170.00 |
| CPU Node | m5.large (2 vCPU, 8 GiB) | 1 | ~$70.00 |
| EBS (GPU node) | 100 GiB gp3 | 1 | ~$9.60 |
| EBS (CPU node) | 50 GiB gp3 | 1 | ~$4.80 |
| EFS | ~16 GiB used + I/O | 1 | ~$10.00 |
| NAT Gateway | Per-hour + data | 1 | ~$32.00 |
| ALB | Per-hour + LCU | 1 | ~$35.00 |
| ECR | Storage + data transfer | 8 repos | ~$5.00 |
| **Total** | | | **~$1,409/mo** |

> **To reduce costs:**
> - Use Spot instances for the CPU node (saves ~60%)
> - Use a single NAT gateway (`single_nat_gateway = true`)
> - Use reserved instances for the GPU node (saves ~30-40% with 1-year commitment)
> - Consider `g4dn.xlarge` instead of `g5.4xlarge` (~40% cheaper, older GPU, requires instance type change)

---

## 18. Cleanup

### 18.1 Uninstall FortiAIGate (Helm)

```bash
helm uninstall fortiaigate --namespace fortiaigate
kubectl delete namespace fortiaigate
```

### 18.2 Destroy Infrastructure (Terraform)

```bash
cd terraform/
terraform destroy -auto-approve
```

> **Warning:** This deletes all data in EFS and ECR. Back up any important data first.

### 18.3 Clean Up Local Resources

```bash
# Remove Docker images
docker images | grep fortiaigate | awk '{print $3}' | xargs docker rmi

# Remove local Terraform state
rm -rf terraform/.terraform terraform/.terraform.lock.hcl terraform/tfplan
```

---

## Appendix A: Network Security Groups

| Security Group | Purpose | Inbound Rules |
|---------------|---------|---------------|
| EKS Cluster SG | API server | 443 from node SG |
| Node SG | Worker nodes | 1025–65535 from cluster SG, all from node SG |
| EFS SG | File system | 2049 from VPC CIDR (10.0.0.0/16) |
| ALB SG | Load balancer | 80, 443 from 0.0.0.0/0 |

## Appendix B: Key File Reference

| File | Purpose | Edit Before Deploy? |
|------|---------|:-------------------:|
| `terraform/terraform.tfvars` | Infrastructure variables | Yes |
| `fortiaigate-values-aws.yaml` | Helm values template (placeholders) | No |
| `fortiaigate-values-aws.local.yaml` | Your local Helm values (gitignored) | Yes |
| `terraform/scripts/load-images.sh` | Image push script (crane) | No |

---

## Appendix C: Deployment Issues & Fixes

This appendix documents issues encountered during the initial deployment and their resolutions. The Terraform code and Helm chart have been updated to incorporate these fixes.

### C.1 Terraform Issues

| # | Issue | Root Cause | Fix |
|:-:|-------|-----------|-----|
| 1 | `cluster_service_cidr` is required | EKS module v20.37+ requires this for node group user data | Added `cluster_service_ipv4_cidr = "172.20.0.0/16"` to EKS module and `cluster_service_cidr` to each node group module |
| 2 | Helm chart repos not cached | Fresh workstation has no cached Helm repos | Run `helm repo add` + `helm repo update` before `terraform apply` |
| 3 | LB Controller Pod Identity invalid | ALB controller uses IRSA (OIDC), not EKS Pod Identity | Removed `aws_eks_pod_identity_association.lb_controller`, added IRSA annotation `eks.amazonaws.com/role-arn` to Helm values |
| 4 | LB Controller `ec2:CreateSecurityGroup` denied | IAM policy only had Describe permissions, not Create | Added `ec2:CreateSecurityGroup`, `ec2:AuthorizeSecurityGroupIngress`, `ec2:CreateTags`, etc. to IAM policy |
| 5 | EFS SG blocks NFS from GPU nodes | GPU nodes have a different SG (cluster SG) than the node SG the EFS SG allowed | Changed EFS SG rule from `source_security_group_id` to `cidr_blocks = [var.vpc_cidr]` to cover all nodes |
| 6 | StorageClass missing `provisioningMode` | EFS CSI driver requires this parameter | Added `provisioningMode = "efs-ap"` to StorageClass parameters |
| 7 | Single PV can't serve multiple PVCs | PostgreSQL, Redis, and main chart each create their own PVC but there was only one PV | Changed to 3 PVs (using `for_each`) all backed by same EFS filesystem |

### C.2 Helm Chart Template Issues

| # | Issue | Root Cause | Fix (Applied to chart) |
|:-:|-------|-----------|-----|
| 8 | Pods stuck `Pending` — untolerated taint | GPU nodes tainted `nvidia.com/gpu:NoSchedule`, pods had no toleration | Added `tolerations` block to all 7 FortiAIGate templates |
| 9 | Triton image pull fails — wrong tags | Template hardcoded tags `0.1.6-s1` and `25.11-onnx-trt-agt-s1` | Changed to `{{ .Values.fortiaigate.image.tag }}` |
| 10 | Triton image pull fails — wrong name | Template referenced `custom-triton` but ECR repo is `triton` | Changed to `triton` in template |
| 11 | License Manager image pull fails | Template used `license_manager` (underscore), ECR repo uses `license-manager` (hyphen) | Changed to `license-manager` in template |
| 12 | PostgreSQL/Redis stuck `Pending` | Bitnami sub-charts inherit `nodeAffinity` from `global.licenses` but lack GPU toleration | Added `tolerations` to PostgreSQL and Redis values in `fortiaigate-values-aws.yaml` |

### C.3 Deployment Configuration Issues

| # | Issue | Root Cause | Fix |
|:-:|-------|-----------|-----|
| 13 | PVC `fortiaigate-storage` stays `Pending` | `existingPvName` pointed to a PV already claimed by PostgreSQL | Removed `existingPvName`, let PVCs bind dynamically to available PVs |
| 14 | ALB not created — HTTPS without cert | Ingress configured HTTPS listener but no ACM certificate ARN provided | Changed to HTTP listener (`listen-ports: [{"HTTP": 80}]`), backend still uses HTTPS |
| 15 | Core returns 503 | License Manager was in ImagePullBackOff (issue #11) | Fixed after issue #11 resolved, Core auto-recovers |

### C.4 Environment Issues

| # | Issue | Root Cause | Fix |
|:-:|-------|-----------|-----|
| 16 | Docker Desktop networking broken | Docker VM stuck on Rosetta installation | Installed Rosetta manually (`softwareupdate --install-rosetta`), restarted Docker. Alternatively, use `crane` which bypasses Docker entirely |
| 17 | `crane` hangs on ECR login | Docker's `credsStore: desktop` config intercepted crane's auth | Set `DOCKER_CONFIG=/tmp/crane-config` to use isolated credential store |

### C.5 Image Push Mapping

| Local Tarball | ECR Repository | Helm Template Image |
|---------------|---------------|-------------------|
| `FAIG_api-*.tar` | `fortiaigate/api` | `{repo}/api:{tag}` |
| `FAIG_core-*.tar` | `fortiaigate/core` | `{repo}/core:{tag}` |
| `FAIG_webui-*.tar` | `fortiaigate/webui` | `{repo}/webui:{tag}` |
| `FAIG_custom-triton-*.tar` | `fortiaigate/triton` | `{repo}/triton:{tag}` |
| `FAIG_triton-models-*.tar` | `fortiaigate/triton-models` | `{repo}/triton-models:{tag}` |
| `FAIG_license_manager-*.tar` | `fortiaigate/license-manager` | `{repo}/license-manager:{tag}` |
| `FAIG_logd-*.tar` | `fortiaigate/logd` | `{repo}/logd:{tag}` |
| `FAIG_scanner-*.tar` | `fortiaigate/scanner` | `{repo}/scanner:{tag}` |
