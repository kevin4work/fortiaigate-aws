# FortiAIGate Performance Benchmark

Compare FortiAIGate performance across different instance types:

| Config | Instance | vCPU | RAM | GPU | License |
|--------|----------|:----:|:----:|:---:|---------|
| **gpu** (production) | g5.4xlarge | 16 | 64 GiB | 1× A10G | FAIGCNSD26000606 |
| **cpu-8x** (test) | c8i-flex.8xlarge | 32 | 64 GiB | — | FAIGCNSD26000727 |
| **cpu-12x** (test) | c8i-flex.12xlarge | 48 | 96 GiB | — | FAIGCNSD26000728 |

## Setup

### 1. Enable CPU benchmark node groups

```bash
# Add to terraform/terraform.tfvars:
enable_cpu_bench_8x  = true
enable_cpu_bench_12x = true
```

```bash
cd terraform && terraform apply -auto-approve
```

### 2. Deploy FortiAIGate on each node group

Each test config has its own values file and runs in a separate namespace.

**CPU 8x:**
```bash
# Get node hostname
kubectl get nodes -l role=cpu-bench-8x

# Edit tests/cpu-8x/fortiaigate-values-cpu8x.local.yaml
# Replace <CPU_8X_NODE_HOSTNAME> with actual hostname

# Deploy
helm install fortiaigate-bench-8x ../fortiaigate \
  -n fortiaigate-bench-8x --create-namespace \
  -f cpu-8x/fortiaigate-values-cpu8x.local.yaml
```

**CPU 12x:**
```bash
# Same process with cpu-12x/ directory and fortiaigate-bench-12x namespace
helm install fortiaigate-bench-12x ../fortiaigate \
  -n fortiaigate-bench-12x --create-namespace \
  -f cpu-12x/fortiaigate-values-cpu12x.local.yaml
```

### 3. Wait for pods and get ALB URLs

```bash
# Check pods
kubectl get pods -n fortiaigate-bench-8x
kubectl get pods -n fortiaigate-bench-12x

# Get ALB URLs
kubectl get ingress -n fortiaigate-bench-8x
kubectl get ingress -n fortiaigate-bench-12x
```

## Running Benchmarks

```bash
# Quick smoke test
python3 benchmark.py --url http://<ALB>/v1/chat/completions \
  -c 5 -n 20 --api-key sk-xxx

# Full benchmark at various concurrency levels
for c in 10 50 100 500 1000; do
  python3 benchmark.py --url http://<ALB>/v1/chat/completions \
    -c $c -n 1000 --api-key sk-xxx \
    -o results/gpu-c${c}.json
done
```

## Key Differences from Production Config

| Setting | Production (GPU) | CPU Benchmark |
|---------|-----------------|---------------|
| `gpu.enabled` | `true` | `false` |
| `triton.resources.limits.gpuCount` | `1` | `0` |
| `updateStrategy` | `Recreate` | `RollingUpdate` |
| License file | FAIGCNSD26000606 | FAIGCNSD26000727/728 |
| Node toleration | `nvidia.com/gpu` | `bench-only` |

## Expected Results

- **GPU (g5.4xlarge):** Baseline — Triton uses A10G for ML inference
- **CPU 8x:** Triton may fail to start (image is CUDA-compiled) or fall back to CPU inference (very slow)
- **CPU 12x:** Same as 8x but more vCPU/RAM headroom

> **Note:** The CPU tests are primarily to confirm that GPU is required for FortiAIGate's ML scanners to function. Don't expect comparable performance.
