# FortiAIGate AWS Deployment — Change Log

This document details all modifications made to deploy FortiAIGate v8.0.1 on AWS EKS.

---

## Helm Chart Changes (`fortiaigate/` vs `fortiaigate_old/`)

### License Files Added

```
+ fortiaigate/files/licenses/FAIGCNSD26000605.lic
+ fortiaigate/files/licenses/FAIGCNSD26000606.lic
```

**Why:** The chart uses `$.Files.Get` at Helm render time to read license files into a ConfigMap. They must exist inside the chart directory before `helm install`.

### GPU Tolerations Added (7 templates)

Added to: `api.yaml`, `core.yaml`, `webui.yaml`, `triton-server.yaml`, `scanners.yaml`, `license-manager.yaml`, `logd.yaml`

```yaml
      tolerations:
        - key: "nvidia.com/gpu"
          operator: "Exists"
          effect: "NoSchedule"
```

**Why:** GPU nodes are tainted with `nvidia.com/gpu:NoSchedule` so only FortiAIGate pods land there. The original chart had no tolerations — all pods were stuck `Pending` with `untolerated taint`. Deployment blocker.

### Triton Image Tags Fixed (`triton-server.yaml`)

```yaml
# Before (hardcoded):
-  image: .../triton-models:0.1.6-s1
-  image: .../custom-triton:25.11-onnx-trt-agt-s1

# After (parameterized):
+  image: .../triton-models:{{ .Values.fortiaigate.image.tag }}
+  image: .../triton:{{ .Values.fortiaigate.image.tag }}
```

**Why:** Hardcoded tags didn't match tarball versions (`V8.0.1-build0031-FORTINET`). Pods would fail with `ImagePullBackOff`. Also renamed `custom-triton` → `triton` to match the ECR repository name.

### License Manager Image Name Fixed (`license-manager.yaml`)

```yaml
# Before:
-  image: .../license_manager:{{ .Values.fortiaigate.image.tag }}

# After:
+  image: .../license-manager:{{ .Values.fortiaigate.image.tag }}
```

**Why:** ECR repository is `fortiaigate/license-manager` (hyphen), template used `license_manager` (underscore). Pod would fail with `ImagePullBackOff`.

---

## Terraform Infrastructure (all new)

### Core Infrastructure

| File | Resources Created |
|------|------------------|
| `main.tf` | AWS, Helm, Kubernetes provider config |
| `variables.tf` | All configurable inputs |
| `outputs.tf` | ECR URL, cluster endpoint, access URLs |
| `vpc.tf` | VPC (10.0.0.0/16), 2 public + 2 private subnets, NAT gateways, IGW |
| `eks.tf` | EKS cluster v1.31, managed add-ons (CoreDNS, kube-proxy, VPC CNI, pod identity agent) |
| `eks_node_groups.tf` | GPU node group: 1× g5.4xlarge (tainted). CPU node group: 1× m5.large |
| `ecr.tf` | 8 ECR repositories (api, core, webui, triton, triton-models, license-manager, logd, scanner) |
| `efs.tf` | EFS filesystem, 2 mount targets, security group (NFS from VPC CIDR) |

### Add-ons & Storage (`addons.tf`)

| Resource | Detail |
|----------|--------|
| NVIDIA Device Plugin | Helm release, tolerates GPU taint, scheduled on g5.4xlarge only |
| EFS CSI Driver | Helm release + IAM role + Pod Identity association |
| AWS LB Controller | Helm release + IAM role (IRSA via OIDC) |
| StorageClass `efs-sc` | `provisioningMode: efs-ap`, mount options: `tls`, `iam` |
| 3 PersistentVolumes | `fortiaigate-prod-pv`, `fortiaigate-prod-pv-pg`, `fortiaigate-prod-pv-redis` — all backed by same EFS |
| Namespace | `fortiaigate` |

### Optional Chat UI (`chat_ui.tf`)

| Resource | Detail |
|----------|--------|
| `enable_chat_ui` variable | Boolean, default `false`. Set `true` to deploy Open WebUI |
| Kubernetes Secret | Stores API key (not in source code) |
| Deployment | `ghcr.io/open-webui/open-webui:main`, port 8080 |
| Service | ClusterIP on port 8080 |
| Ingress | Own ALB (separate from FortiAIGate), HTTP port 80 |

### Scripts (`scripts/load-images.sh`)

Uses `crane` to push container image tarballs directly to ECR. No Docker daemon required.

---

## Design Decisions

| Decision | Rationale |
|----------|-----------|
| **2 node groups** (GPU + CPU) | GPU nodes tainted for FortiAIGate. CPU nodes run system pods (CoreDNS, EFS CSI). Cluster stays healthy if GPU ASG hits 0. |
| **g5.4xlarge** (16 vCPU, 64 GiB) | All pods need ~34 Gi RAM. g5.xlarge has 16 Gi (insufficient). g5.4xlarge has 64 Gi with headroom. |
| **3 PVs on same EFS** | Helm chart creates 3 PVCs (shared, PostgreSQL, Redis). Each needs its own PV. Same EFS filesystem underneath. |
| **EFS SG allows VPC CIDR** | GPU nodes have a different SG (cluster SG) than the node SG. VPC CIDR covers both. |
| **provisioningMode: efs-ap** | EFS CSI driver requires this. Without it, all mounts fail. |
| **ALB HTTP** | No ACM cert configured. Can switch to HTTPS later. |
| **crane for image push** | Docker Desktop was broken. crane pushes tarballs directly to ECR. |
| **API key in K8s Secret** | Not hardcoded in source. `terraform.tfvars` is gitignored. |
| **Open WebUI** | Better OpenAI-compatible proxy support than ChatGPT-Next-Web. |
