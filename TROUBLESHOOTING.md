# FortiAIGate on AWS — Troubleshooting Guide

A component-by-component troubleshooting reference for FortiAIGate v8.0.1 on AWS EKS. Each section covers diagnostic commands, common errors, root causes, and resolution steps.

---

## Table of Contents

1. [Diagnostic Toolkit](#1-diagnostic-toolkit)
2. [Infrastructure Issues (Terraform)](#2-infrastructure-issues-terraform)
3. [Container Image Issues (ECR)](#3-container-image-issues-ecr)
4. [EKS Cluster & Node Issues](#4-eks-cluster--node-issues)
5. [Triton Inference Server](#5-triton-inference-server)
6. [Core Service](#6-core-service)
7. [API Service](#7-api-service)
8. [WebUI Service](#8-webui-service)
9. [Scanner Pods](#9-scanner-pods)
10. [License Manager](#10-license-manager)
11. [LogD Service](#11-logd-service)
12. [PostgreSQL](#12-postgresql)
13. [Redis](#13-redis)
14. [Storage & EFS](#14-storage--efs)
15. [Networking & Ingress (ALB)](#15-networking--ingress-alb)
16. [TLS & Certificates](#16-tls--certificates)
17. [Performance & Resource Issues](#17-performance--resource-issues)
18. [Helm Upgrade & Rollback](#18-helm-upgrade--rollback)

---

## 1. Diagnostic Toolkit

### Quick Health Check

Run these commands first to get an overview:

```bash
# All pods status
kubectl get pods -n fortiaigate -o wide

# Pods with issues (not Running/Completed)
kubectl get pods -n fortiaigate --field-selector=status.phase!=Running,status.phase!=Succeeded

# Recent events (last 30 min)
kubectl get events -n fortiaigate --sort-by='.lastTimestamp' | tail -30

# Resource usage
kubectl top pods -n fortiaigate

# Node status
kubectl get nodes -o wide
```

### Essential Diagnostic Commands

```bash
# Describe a pod (events, scheduling, volume mounts, containers)
kubectl describe pod -n fortiaigate <pod-name>

# Pod logs (current + previous crashed container)
kubectl logs -n fortiaigate <pod-name> --tail=200
kubectl logs -n fortiaigate <pod-name> --previous

# Exec into a running pod
kubectl exec -it -n fortiaigate <pod-name> -- /bin/sh

# Check a specific container in a multi-container pod
kubectl logs -n fortiaigate <pod-name> -c <container-name>

# Port-forward to access a service locally
kubectl port-forward -n fortiaigate svc/<service-name> <local-port>:<service-port>
```

### Kubernetes Events Decoder

| Event | Meaning |
|-------|---------|
| `FailedScheduling` | No node matches pod requirements (affinity, resources, taints) |
| `FailedMount` / `FailedAttachVolume` | Volume can't be mounted (EFS, EBS, or PVC issue) |
| `ImagePullBackOff` | Container image can't be pulled (ECR auth or image doesn't exist) |
| `ErrImagePull` | Same as above, transient |
| `CrashLoopBackOff` | Container starts, crashes, restarts in a loop |
| `OOMKilled` | Container exceeded memory limit |
| `Unhealthy` | Liveness or readiness probe failed |
| `Evicted` | Node ran out of resources, pod was evicted |

---

## 2. Infrastructure Issues (Terraform)

### terraform init fails

**Symptom:**
```
Error: Failed to install providers
```

**Causes & Fixes:**

| Cause | Fix |
|-------|-----|
| No internet access to provider registry | Configure a provider mirror or proxy |
| Terraform version too old | Upgrade to ≥ 1.5: `terraform version` |
| Corrupted `.terraform` directory | `rm -rf .terraform .terraform.lock.hcl && terraform init` |

### terraform apply fails — GPU quota exceeded

**Symptom:**
```
Error: creating EKS Node Group: InsufficientCapacityException
```

**Fix:**
1. Go to [AWS Service Quotas](https://console.aws.amazon.com/servicequotas/)
2. EC2 → "Running On-Demand G and VT Instances"
3. Request increase to at least 16 vCPUs (for `g5.4xlarge`)
4. Wait for approval (1–24 hours)

### terraform apply fails — IAM permissions

**Symptom:**
```
Error: creating EKS Cluster: AccessDeniedException
```

**Fix:** Verify your AWS credentials have required permissions. Use `aws sts get-caller-identity` to confirm which IAM identity is active, then check its policies.

### terraform apply hangs during EKS creation

**Symptom:** EKS cluster creation takes >30 minutes.

**Causes:**
- VPC subnets missing required tags (`kubernetes.io/role/elb`, `kubernetes.io/role/internal-elb`)
- Subnets too small (need at least /28 for EKS ENIs)

**Fix:** Verify subnet tags and CIDR sizes in the VPC console.

---

## 3. Container Image Issues (ECR)

### Docker login to ECR fails

**Symptom:**
```
Error: Cannot perform an interactive login from a non TTY device
```

**Fix:**
```bash
# Ensure AWS CLI is configured
aws configure list

# Re-login
aws ecr get-login-password --region <region> | \
  docker login --username AWS --password-stdin <account>.dkr.ecr.<region>.amazonaws.com
```

### Image push fails — repository not found

**Symptom:**
```
denied: requested access to the resource is denied
```

**Causes & Fixes:**

| Cause | Fix |
|-------|-----|
| ECR repo doesn't exist | `terraform apply` first to create repos |
| Wrong repo URL | Check `terraform output -raw ecr_repositories` |
| Not logged in | Run ECR docker login (above) |

### Image load fails — tarball not found

**Symptom:**
```
open /path/to/image.tar: no such file or directory
```

**Fix:**
```bash
# Verify tarballs exist
ls -lh ../image/*.tar

# Expected files:
# FAIG_api-V8.0.1-build0031-FORTINET.tar
# FAIG_core-V8.0.1-build0031-FORTINET.tar
# FAIG_custom-triton-V8.0.1-build0031-FORTINET.tar
# FAIG_license_manager-V8.0.1-build0031-FORTINET.tar
# FAIG_logd-V8.0.1-build0031-FORTINET.tar
# FAIG_scanner-V8.0.1-build0031-FORTINET.tar
# FAIG_triton-models-V8.0.1-build0031-FORTINET.tar
# FAIG_webui-V8.0.1-build0031-FORTINET.tar
```

### Images pushed but wrong tag

**Symptom:** Pods show `ImagePullBackOff` because the tag in the Helm template doesn't match what was pushed.

**Diagnosis:**
```bash
# Check what tags exist in ECR
aws ecr list-images --repository-name fortiaigate/triton --region <region>
aws ecr list-images --repository-name fortiaigate/triton-models --region <region>
```

**Fix:** The Triton template uses hardcoded tags. Either:

Option A — Push with expected tags:
```bash
ECR=$(terraform output -raw ecr_registry_url)
docker tag $ECR/fortiaigate/triton-models:V8.0.1-build0031-FORTINET $ECR/fortiaigate/triton-models:0.1.6-s1
docker push $ECR/fortiaigate/triton-models:0.1.6-s1

docker tag $ECR/fortiaigate/triton:V8.0.1-build0031-FORTINET $ECR/fortiaigate/triton:25.11-onnx-trt-agt-s1
docker push $ECR/fortiaigate/triton:25.11-onnx-trt-agt-s1
```

Option B — Update the template (`templates/triton-server.yaml`):
```yaml
# Line ~43: change to
image: {{ .Values.fortiaigate.image.repository }}/triton-models:{{ .Values.fortiaigate.image.tag }}
# Line ~51: change to
image: {{ .Values.fortiaigate.image.repository }}/triton:{{ .Values.fortiaigate.image.tag }}
```

---

## 4. EKS Cluster & Node Issues

### Nodes not in Ready state

**Symptom:**
```bash
kubectl get nodes
# STATUS shows NotReady
```

**Diagnosis:**
```bash
kubectl describe node <node-name>
# Check Conditions section
```

**Causes & Fixes:**

| Cause | Fix |
|-------|-----|
| kubelet not running | SSH into node, `systemctl restart kubelet` |
| CNI plugin not ready | Check `kube-system` pods: `kubectl get pods -n kube-system` |
| Node just joined | Wait 2–5 minutes for initialization |

### GPU not detected on GPU node

**Symptom:**
```bash
kubectl get nodes -o custom-columns='NAME:.metadata.name,GPU:.status.capacity.nvidia\.com/gpu'
# GPU shows (none) or 0
```

**Diagnosis:**
```bash
# Check NVIDIA device plugin
kubectl get pods -n kube-system -l app=nvidia-device-plugin
kubectl logs -n kube-system -l app=nvidia-device-plugin

# Check node labels
kubectl get node <gpu-node> --show-labels | grep nvidia
```

**Causes & Fixes:**

| Cause | Fix |
|-------|-----|
| NVIDIA device plugin not running | `helm upgrade nvidia-device-plugin ...` or reinstall |
| Wrong AMI type | Verify node group uses `AL2023_x86_64_NVIDIA` AMI |
| GPU driver not loaded | SSH in, run `nvidia-smi`. If it fails, the AMI is wrong |

### Pods stuck in Pending — no GPU resources

**Symptom:**
```
Events:
  Warning  FailedScheduling  pod/triton-server-xxx
  0/2 nodes are available: 1 Insufficient nvidia.com/gpu, 1 node(s) had taint {nvidia.com/gpu: true}
```

**Diagnosis:**
```bash
# Check GPU allocation
kubectl describe node <gpu-node> | grep -A5 "Allocated resources"

# Check if anything else is using the GPU
kubectl get pods -A -o json | jq '.items[] | select(.spec.containers[].resources.limits["nvidia.com/gpu"] != null) | .metadata.name'
```

**Causes & Fixes:**

| Cause | Fix |
|-------|-----|
| Missing GPU toleration | **Must add tolerations to FortiAIGate templates** (see Known Gaps) |
| Another pod holding the GPU | Kill the stale pod: `kubectl delete pod <pod> -n fortiaigate --force` |
| GPU node at capacity | The `g5.4xlarge` has only 1 GPU — only 1 Triton pod can run |

---

## 5. Triton Inference Server

### Triton pod stuck in Pending

**Symptom:**
```bash
kubectl get pod -n fortiaigate -l app=triton-server
# STATUS: Pending
```

**Diagnosis:**
```bash
kubectl describe pod -n fortiaigate -l app=triton-server
```

**Common causes:**

| Error in Events | Cause | Fix |
|----------------|-------|-----|
| `Insufficient memory` | Node doesn't have 12 Gi available | Free memory on the node or use a larger instance |
| `Insufficient nvidia.com/gpu` | No GPU available or missing toleration | See Section 4 — GPU issues |
| `node(s) didn't match Pod's node affinity/selector` | Hostname in `global.licenses` doesn't match node | Verify: `kubectl get nodes -l role=fortiaigate-gpu -o jsonpath='{.items[*].metadata.name}'` |

### Triton CrashLoopBackOff

**Symptom:**
```bash
kubectl get pod -n fortiaigate -l app=triton-server
# STATUS: CrashLoopBackOff   RESTARTS: 5
```

**Diagnosis:**
```bash
# Current logs
kubectl logs -n fortiaigate -l app=triton-server --tail=100

# Previous crash logs (critical for identifying the crash reason)
kubectl logs -n fortiaigate -l app=triton-server --previous --tail=100
```

**Common errors:**

| Log Message | Cause | Fix |
|-------------|-------|-----|
| `failed to load model 'prompt_injection_model'` | Model files missing or corrupt | Check init container logs: `kubectl logs -n fortiaigate -l app=triton-server -c model-loader` |
| `CUDA out of memory` | GPU VRAM exhausted | Check `nvidia-smi` on the node. Restart the pod. If persistent, check for stale GPU processes |
| `TensorRT engine build failed` | Incompatible GPU architecture | Verify instance type is g5 (Ampere architecture) |
| `OOMKilled` | Container exceeded 25 Gi memory limit | Increase `triton.resources.limits.memory` in values |
| `/dev/shm: no space left` | Shared memory exhausted | The chart allocates 6 Gi for `/dev/shm`. Ensure the node has enough memory |

### Triton running but health check fails

**Symptom:**
```bash
kubectl get pod -n fortiaigate -l app=triton-server
# READY: 0/1   STATUS: Running
```

**Diagnosis:**
```bash
# Check readiness probe
kubectl describe pod -n fortiaigate -l app=triton-server | grep -A10 "Readiness"

# Test health endpoint from inside the cluster
kubectl exec -n fortiaigate deployment/api -- curl -sk https://triton-server:8000/v2/health/ready
kubectl exec -n fortiaigate deployment/api -- curl -sk https://triton-server:8000/v2/health/live

# Check Triton logs for model loading progress
kubectl logs -n fortiaigate -l app=triton-server --tail=50
```

**Note:** Triton takes 3–8 minutes to load all 5 models onto the GPU. The initial delay is 60 seconds, with 15 failure threshold × 10 second period = 150 seconds before Kubernetes considers it failed. If models are still loading, just wait.

### Model loader init container fails

**Symptom:**
```bash
kubectl get pod -n fortiaigate -l app=triton-server
# STATUS: Init:ImagePullBackOff or Init:Error
```

**Diagnosis:**
```bash
kubectl logs -n fortiaigate -l app=triton-server -c model-loader
```

**Causes:**

| Error | Cause | Fix |
|-------|-------|-----|
| `image not found` | triton-models image not pushed to ECR | Push the image (see Section 3) |
| `cp: cannot stat '/models/*'` | Model image is empty or wrong path | Verify the image was built correctly |

---

## 6. Core Service

### Core pod CrashLoopBackOff

**Diagnosis:**
```bash
kubectl logs -n fortiaigate deployment/core --tail=100
kubectl logs -n fortiaigate deployment/core --previous --tail=100
```

**Common errors:**

| Log Message | Cause | Fix |
|-------------|-------|-----|
| `connection refused: postgresql:5432` | PostgreSQL not ready | Wait for PostgreSQL to become ready, check its pod status |
| `connection refused: redis-master:6379` | Redis not ready | Wait for Redis, check its pod status |
| `database "fortiaigate_db" does not exist` | PostgreSQL init failed | Check PostgreSQL logs. May need to delete PVC and reinitialize |
| `TLS handshake error` | Certificate mismatch | Verify TLS secret: `kubectl get secret fortiaigate-tls-secret -n fortiaigate -o yaml` |
| `license validation failed` | License Manager not ready | Check License Manager pods |

### Core responding but slow

**Diagnosis:**
```bash
# Check Core resource usage
kubectl top pod -n fortiaigate -l app=core

# Check Core logs for slow queries or timeouts
kubectl logs -n fortiaigate deployment/core --tail=200 | grep -i "timeout\|slow\|error"
```

**Causes & Fixes:**

| Cause | Fix |
|-------|-----|
| `maxParallelRequests` too low | Increase in values: `core.env.maxParallelRequests: 200` |
| PostgreSQL slow | Check PG resource usage and query performance |
| Upstream LLM timeout | Increase `core.env.upstreamLlmRequestTimeout` |

---

## 7. API Service

### API pod not starting

**Diagnosis:**
```bash
kubectl logs -n fortiaigate deployment/api --tail=100
kubectl describe pod -n fortiaigate -l app=api
```

**Common errors:**

| Error | Cause | Fix |
|-------|-------|-----|
| `CSRF_SECRET_KEY not set` | Secret not created | Check: `kubectl get secret -n fortiaigate fortiaigate-csrf` |
| `connection refused: postgresql:5432` | PostgreSQL not ready | Wait for PostgreSQL |
| `TLS certificate not found` | TLS secret missing | Check: `kubectl get secret fortiaigate-tls-secret -n fortiaigate` |

### API returns 500 errors

**Diagnosis:**
```bash
# Check API logs
kubectl logs -n fortiaigate deployment/api --tail=100

# Test API health
kubectl exec -n fortiaigate deployment/core -- curl -sk https://api:8000/health
```

**Common causes:**

| Cause | Fix |
|-------|-----|
| Database connection pool exhausted | Increase `DB_POOL_SIZE` in configmap |
| Redis connection failure | Check Redis pod and connectivity |
| Scanner not responding | Check scanner pods are Running |

---

## 8. WebUI Service

### WebUI shows blank page or 502

**Diagnosis:**
```bash
kubectl logs -n fortiaigate deployment/webui --tail=50

# Test from inside cluster
kubectl exec -n fortiaigate deployment/api -- curl -sk https://webui:3000/ui
```

**Common causes:**

| Cause | Fix |
|-------|-----|
| WebUI can't reach API | Check Core service is running |
| TLS certificate error | Browser shows cert warning — accept it or configure ACM cert |
| Ingress misconfigured | Check: `kubectl describe ingress -n fortiaigate` |

---

## 9. Scanner Pods

### Scanner pod CrashLoopBackOff

**Diagnosis:**
```bash
# Check which scanner is failing
kubectl get pods -n fortiaigate -l app=scanner

# Get logs for the failing scanner
kubectl logs -n fortiaigate deployment/scanner-<type> --tail=100
kubectl logs -n fortiaigate deployment/scanner-<type> --previous --tail=100
```

**Common errors:**

| Log Message | Scanner | Cause | Fix |
|-------------|---------|-------|-----|
| `connection refused: triton-server:8001` | All ML scanners | Triton not ready | Wait for Triton to become Ready |
| `gRPC connection timeout` | All ML scanners | Triton overloaded or network issue | Check Triton resource usage, increase `upstreamLlmRequestTimeout` |
| `OOMKilled` | sensitive, anonymize | Memory limit too low for NER/masking | Increase scanner memory limits in values |
| `CHUNK_SIZE out of range` | promptinjection, toxicity, sensitive, anonymize | Invalid env var | Verify chunk sizes are within documented ranges |

### Scanner stuck waiting for Triton

**Symptom:** Scanner pods are Running but `READY: 0/1`.

**Diagnosis:**
```bash
# Verify Triton is ready
kubectl get pod -n fortiaigate -l app=triton-server

# Test gRPC connectivity from scanner pod
kubectl exec -n fortiaigate deployment/scanner-language -- \
  python3 -c "import grpc; ch = grpc.insecure_channel('triton-server:8001'); grpc.channel_ready_future(ch).result(timeout=5)" 2>&1
```

**Root cause:** Scanners have a gRPC readiness probe on port 50052 that checks connectivity to Triton. If Triton isn't ready yet, scanners won't become Ready.

**Fix:** This is normal during startup. Triton takes 3–8 minutes to load models. Wait for Triton to become Ready, then scanners will follow.

### Specific scanner issues

| Scanner | Common Issue | Diagnosis |
|---------|-------------|-----------|
| **sensitive** | High memory usage (6 Gi request, 10 Gi limit) | `kubectl top pod -n fortiaigate -l scanner-type=sensitive` |
| **anonymize** | Highest memory usage (6 Gi request, 15 Gi limit) | `kubectl top pod -n fortiaigate -l scanner-type=anonymize` |
| **promptinjection** | Chunk size misconfiguration | Verify `CHUNK_SIZE: "512"` and `CHUNK_OVERLAP_SIZE: "256"` (string values) |
| **customrule** | No custom rules loaded | Upload rules via WebUI → Scanners → Custom Rules |

---

## 10. License Manager

### License Manager pod not scheduled

**Symptom:**
```bash
kubectl get pods -n fortiaigate -l app=license-manager
# No pods found
```

**Diagnosis:**
```bash
# Check DaemonSet status
kubectl get daemonset -n fortiaigate license-manager

# Check if nodes match the license mapping
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
```

**Root cause:** The License Manager DaemonSet uses `nodeAffinity` to schedule only on nodes listed in `global.licenses`. If the hostname doesn't match any node, no pods are created.

**Fix:**
```bash
# Get actual node hostnames
kubectl get nodes -l role=fortiaigate-gpu -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'

# Compare with what's in values
grep -A5 "licenses:" fortiaigate-values-aws.local.yaml

# Hostnames must match EXACTLY
```

### License validation failure

**Diagnosis:**
```bash
kubectl logs -n fortiaigate -l app=license-manager --tail=50
```

**Common errors:**

| Log Message | Cause | Fix |
|-------------|-------|-----|
| `license file not found` | File not in chart directory | Ensure `.lic` files are in `fortiaigate/files/licenses/` |
| `license expired` | License has expired | Contact Fortinet for renewal |
| `node hostname mismatch` | License bound to different hostname | Request new license for correct hostname |
| `invalid license signature` | Corrupt license file | Re-download from FortiCloud |
| `license key mismatch` | License key in secret doesn't match | The key is auto-generated on first install. Check: `kubectl get secret fortiaigate-license-manager -n fortiaigate -o yaml` |

### License Manager running but other pods not starting

**Root cause:** Other pods use `nodeAffinity` tied to `keys .Values.global.licenses`. If the license mapping is empty or incorrect, no pods can schedule.

**Fix:** Verify `global.licenses` has at least one valid entry mapping a node hostname to a license file.

---

## 11. LogD Service

### LogD pod not starting

**Diagnosis:**
```bash
kubectl logs -n fortiaigate deployment/logd --tail=50
kubectl describe pod -n fortiaigate -l app=logd
```

**Common causes:**

| Error | Cause | Fix |
|-------|-------|-----|
| `node affinity mismatch` | Hostname not in `global.licenses` | Fix license mapping |
| `ImagePullBackOff` | logd image not in ECR | Push the image |
| `shared-data volume not mounted` | PVC not bound | Check storage (Section 14) |

### Logs not appearing

**Diagnosis:**
```bash
# Check LogD is receiving logs
kubectl logs -n fortiaigate deployment/logd --tail=20

# Check if other pods are configured to send logs
kubectl exec -n fortiaigate deployment/api -- env | grep LOG
```

---

## 12. PostgreSQL

### PostgreSQL pod stuck in Pending

**Diagnosis:**
```bash
kubectl describe pod -n fortiaigate fortiaigate-postgresql-0
```

**Common causes:**

| Error | Cause | Fix |
|-------|-------|-----|
| `persistentvolumeclaim "fortiaigate-storage" not found` | PVC not created | Check: `kubectl get pvc -n fortiaigate` |
| `pod has unbound immediate PersistentVolumeClaims` | StorageClass or PV issue | See Section 14 |
| `node(s) didn't match Pod's node affinity/selector` | Trying to schedule on wrong node | PostgreSQL should run on GPU node (via shared PVC) |

### PostgreSQL CrashLoopBackOff

**Diagnosis:**
```bash
kubectl logs -n fortiaigate fortiaigate-postgresql-0 --tail=100
kubectl logs -n fortiaigate fortiaigate-postgresql-0 --previous --tail=100
```

**Common errors:**

| Log Message | Cause | Fix |
|-------------|-------|-----|
| `TLS certificate verification failed` | TLS cert issue | Check TLS secret. May need to disable TLS temporarily |
| `permission denied for /bitnami/postgresql` | Volume permissions | The chart enables `volumePermissions` to fix this |
| `database already exists` | Re-initializing on existing data | Delete PVC and let it recreate (data loss!) |
| `FATAL: password authentication failed` | Wrong password in secret | Check: `kubectl get secret fortiaigate-postgresql -n fortiaigate -o yaml` |

### PostgreSQL connection refused from other pods

**Diagnosis:**
```bash
# Check PostgreSQL is running and ready
kubectl get pod -n fortiaigate fortiaigate-postgresql-0

# Test connection from Core pod
kubectl exec -n fortiaigate deployment/core -- \
  pg_isready -h fortiaigate-postgresql -p 5432 -U fortiaigate_postgres_user

# Check service endpoints
kubectl get endpoints -n fortiaigate fortiaigate-postgresql
```

---

## 13. Redis

### Redis pod stuck in Pending

Same causes as PostgreSQL (Section 12) — both share the same PVC and scheduling constraints.

### Redis CrashLoopBackOff

**Diagnosis:**
```bash
kubectl logs -n fortiaigate fortiaigate-redis-master-0 --tail=100
```

**Common errors:**

| Log Message | Cause | Fix |
|-------------|-------|-----|
| `TLS certificate error` | TLS misconfiguration | Check TLS secret matches Redis cert config |
| `MISCONF Redis is configured to save RDB snapshots` | Disk full or permission error | Check PVC space: `kubectl exec fortiaigate-redis-master-0 -- df -h /data` |
| `Can't open append-only file` | AOF corruption | May need to delete Redis data (cache only — safe to lose) |

### Redis connection refused from other pods

**Diagnosis:**
```bash
# Check Redis is running
kubectl get pod -n fortiaigate fortiaigate-redis-master-0

# Test connection
kubectl exec -n fortiaigate deployment/api -- \
  redis-cli -h fortiaigate-redis-master -p 6379 --tls \
  --cert /etc/tls/tls.crt --key /etc/tls/tls.key --cacert /etc/tls/tls.crt ping

# Check password
kubectl get secret -n fortiaigate fortiaigate-redis -o jsonpath='{.data.redis-password}' | base64 -d
```

---

## 14. Storage & EFS

### PVC stuck in Pending

**Diagnosis:**
```bash
kubectl describe pvc -n fortiaigate fortiaigate-storage
```

**Common causes:**

| Error | Cause | Fix |
|-------|-------|-----|
| `no persistent volumes available for this claim` | PV not created | Check: `kubectl get pv` |
| `storageclass "efs-sc" not found` | EFS StorageClass missing | Check add-ons deployed: `kubectl get storageclass` |
| `waiting for first consumer to be created` | Normal — WaitForFirstConsumer binding mode | This resolves when a pod mounts the PVC |

### EFS mount fails

**Symptom:** Pods show `FailedMount` events.

**Diagnosis:**
```bash
kubectl describe pod -n fortiaigate <pod-name> | grep -A10 "Events"

# Check EFS CSI driver
kubectl get pods -n kube-system -l app=efs-csi-controller

# Check EFS CSI driver logs
kubectl logs -n kube-system -l app=efs-csi-controller --tail=50
```

**Common causes:**

| Cause | Fix |
|-------|-----|
| EFS CSI driver not running | Reinstall: `helm upgrade aws-efs-csi-driver ...` |
| EFS security group blocks NFS | Verify port 2049 open from node SG to EFS SG |
| EFS mount target missing in subnet | Check: `aws efs describe-mount-targets --file-system-id <fs-id>` |
| IAM role missing for EFS CSI | Verify pod identity association: `aws eks list-pod-identity-associations --cluster-name <name>` |

### EFS data persistence test

```bash
# Write data
kubectl exec -n fortiaigate deployment/api -- sh -c "echo 'test' > /etc/fortiaigate/test.txt"

# Verify from another pod
kubectl exec -n fortiaigate deployment/core -- cat /etc/fortiaigate/test.txt
```

### PVC capacity issues

```bash
# Check PVC usage
kubectl exec -n fortiaigate fortiaigate-postgresql-0 -- df -h /bitnami/postgresql/data
kubectl exec -n fortiaigate fortiaigate-redis-master-0 -- df -h /data

# EFS grows automatically, but check if any quota is set
aws efs describe-file-systems --file-system-id <fs-id>
```

---

## 15. Networking & Ingress (ALB)

### Ingress has no ADDRESS

**Symptom:**
```bash
kubectl get ingress -n fortiaigate
# ADDRESS is empty after 5+ minutes
```

**Diagnosis:**
```bash
# Check ingress annotations
kubectl describe ingress -n fortiaigate fortiaigate-ingress

# Check ALB controller
kubectl get pods -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller --tail=50
```

**Common causes:**

| Cause | Fix |
|-------|-----|
| ALB controller not running | Check pods in `kube-system` |
| Subnet missing tags | Public subnets need `kubernetes.io/role/elb: "1"` |
| IAM role missing permissions | Check IAM policy attached to ALB controller role |
| Wrong ingress class | Verify `ingressClassName: alb` in the ingress resource |

### ALB returns 503 Service Unavailable

**Diagnosis:**
```bash
# Check target group health
aws elbv2 describe-target-groups --load-balancer-arn <alb-arn>
aws elbv2 describe-target-health --target-group-arn <tg-arn>

# Check backend pods are ready
kubectl get pods -n fortiaigate
```

**Common causes:**

| Cause | Fix |
|-------|-----|
| Backend pods not ready | Wait for all pods to reach Running/Ready |
| TLS mismatch | ALB expects HTTPS backend but pod TLS cert is self-signed — add health-check annotation |
| Target type mismatch | Verify `alb.ingress.kubernetes.io/target-type: ip` |

### ALB health checks failing

**Diagnosis:**
```bash
# Check health check configuration
kubectl describe ingress -n fortiaigate | grep -i health
```

**Fix:** FortiAIGate uses self-signed TLS internally. Ensure annotations include:
```yaml
alb.ingress.kubernetes.io/backend-protocol: HTTPS
alb.ingress.kubernetes.io/healthcheck-protocol: HTTPS
```

### Can't reach FortiAIGate from browser

**Diagnosis:**
```bash
# Get ALB DNS
ALB=$(kubectl get ingress -n fortiaigate -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')
echo "https://$ALB/ui"

# Test from command line
curl -sk "https://$ALB/ui" -o /dev/null -w "%{http_code}"
# Should return 200 or 301
```

**Common causes:**

| Cause | Fix |
|-------|-----|
| Self-signed cert warning | Accept in browser or configure ACM cert |
| DNS not resolving | Use ALB DNS name directly, not hostname |
| Security group blocking | Check ALB security group allows inbound 443 |

---

## 16. TLS & Certificates

### Certificate errors in pod logs

**Diagnosis:**
```bash
# Check TLS secret
kubectl get secret fortiaigate-tls-secret -n fortiaigate -o yaml

# Verify cert validity
kubectl get secret fortiaigate-tls-secret -n fortiaigate -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates
```

**Common errors:**

| Error | Cause | Fix |
|-------|-------|-----|
| `certificate has expired` | Default cert expired | Generate new cert and update `files/certificate/dflt.crt` |
| `certificate signed by unknown authority` | Inter-service TLS trust issue | All services use the same cert — verify the secret is mounted correctly |
| `TLS handshake failed` | Cert/key mismatch | Verify cert and key match: `openssl x509 -noout -modulus -in cert.pem` vs `openssl rsa -noout -modulus -in key.pem` |

### Using custom certificates

1. Place cert and key in `fortiaigate/files/certificate/`
2. Update `fortiaigate-values-aws.local.yaml`:
```yaml
tls:
  cert: files/certificate/your-cert.crt
  key: files/certificate/your-key.key
```
3. `helm upgrade fortiaigate ./fortiaigate -n fortiaigate -f fortiaigate-values-aws.local.yaml`

---

## 17. Performance & Resource Issues

### GPU utilization is low

**Diagnosis:**
```bash
# SSH into GPU node and run nvidia-smi
aws ssm start-session --target <instance-id>
nvidia-smi

# Or check via kubectl (if NVIDIA GPU operator is installed)
kubectl exec -n fortiaigate deployment/triton-server -- nvidia-smi
```

**Causes & Fixes:**

| Cause | Fix |
|-------|-----|
| Scanners not sending requests | Check scanner pods are Running and connected |
| Batch size too small | Triton dynamic batching needs concurrent requests to form batches |
| Single scanner replica | Increase scanner replicas for higher throughput |

### Pod OOMKilled

**Diagnosis:**
```bash
kubectl get pod -n fortiaigate <pod-name> -o yaml | grep -A5 lastState
# Look for reason: OOMKilled
```

**Fix by component:**

| Component | Default Limit | Increase To |
|-----------|:------------:|:-----------:|
| Triton | 25 Gi | 30 Gi |
| Sensitive scanner | 10 Gi | 15 Gi |
| Anonymize scanner | 15 Gi | 20 Gi |
| Core | 4 Gi | 8 Gi |

Edit `fortiaigate-values-aws.local.yaml` and `helm upgrade`.

### Node under memory pressure

**Diagnosis:**
```bash
kubectl describe node <gpu-node> | grep -A10 "Conditions"
kubectl describe node <gpu-node> | grep -A20 "Allocated resources"
```

**Fix:**
```bash
# See what's consuming resources
kubectl top pods -n fortiaigate --sort-by=memory

# Consider reducing scanner memory or replicas
```

### High latency on scan requests

**Diagnosis:**
```bash
# Check Core logs for request timing
kubectl logs -n fortiaigate deployment/core --tail=100 | grep -i "latency\|duration\|elapsed"

# Check Triton inference time
kubectl logs -n fortiaigate deployment/triton-server --tail=100 | grep -i "infer"
```

**Causes & Fixes:**

| Cause | Fix |
|-------|-----|
| `maxScanChars` too high | Reduce `scanners.env.maxScanChars` in values |
| Triton overloaded | Increase `triton.resources.limits.gpuCount` (needs more GPUs) |
| Network latency | Ensure all pods on same node (check nodeAffinity) |

---

## 18. Helm Upgrade & Rollback

### Upgrade fails

**Diagnosis:**
```bash
helm status fortiaigate -n fortiaigate
helm history fortiaigate -n fortiaigate
```

**Common causes:**

| Error | Cause | Fix |
|-------|-------|-----|
| `rendered manifests contain a resource that already exists` | Name collision during upgrade | Check for orphaned resources |
| `UPGRADE FAILED: timed out waiting` | Pods not becoming ready in time | Increase `--timeout 20m` |
| `another operation (install/upgrade/rollback) is in progress` | Previous operation stuck | `helm rollback fortiaigate <previous-revision> -n fortiaigate` |

### Rollback to previous version

```bash
# List revisions
helm history fortiaigate -n fortiaigate

# Rollback to previous
helm rollback fortiaigate <revision> -n fortiaigate

# Rollback and wait
helm rollback fortiaigate <revision> -n fortiaigate --wait --timeout 10m
```

### Complete reinstall (last resort)

```bash
# Uninstall
helm uninstall fortiaigate -n fortiaigate

# Clean up PVCs (WARNING: deletes all data)
kubectl delete pvc -n fortiaigate --all

# Reinstall
helm install fortiaigate ./fortiaigate -n fortiaigate -f fortiaigate-values-aws.local.yaml --timeout 15m
```

---

## Quick Reference: Component → Log Command

| Component | Log Command |
|-----------|-------------|
| API | `kubectl logs -n fortiaigate deployment/api -f` |
| Core | `kubectl logs -n fortiaigate deployment/core -f` |
| WebUI | `kubectl logs -n fortiaigate deployment/webui -f` |
| Triton | `kubectl logs -n fortiaigate deployment/triton-server -f` |
| Triton (init) | `kubectl logs -n fortiaigate deployment/triton-server -c model-loader` |
| Scanner (any) | `kubectl logs -n fortiaigate deployment/scanner-<type> -f` |
| License Manager | `kubectl logs -n fortiaigate -l app=license-manager -f` |
| LogD | `kubectl logs -n fortiaigate deployment/logd -f` |
| PostgreSQL | `kubectl logs -n fortiaigate fortiaigate-postgresql-0 -f` |
| Redis | `kubectl logs -n fortiaigate fortiaigate-redis-master-0 -f` |
| ALB Controller | `kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller -f` |
| EFS CSI | `kubectl logs -n kube-system -l app=efs-csi-controller -f` |
| NVIDIA Plugin | `kubectl logs -n kube-system -l app=nvidia-device-plugin -f` |
