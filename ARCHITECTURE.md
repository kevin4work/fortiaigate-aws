# FortiAIGate on AWS — Architecture Design

This document captures the architectural design decisions, tradeoffs, and constraints for deploying FortiAIGate v8.0.1 on AWS EKS. It is a companion to the [DEPLOYMENT_GUIDE.md](DEPLOYMENT_GUIDE.md) and explains the *why* behind each choice.

---

## Table of Contents

1. [System Overview](#1-system-overview)
2. [Node Group Design](#2-node-group-design)
3. [Instance Sizing](#3-instance-sizing)
4. [Scheduling & Pod Placement](#4-scheduling--pod-placement)
5. [Licensing Model](#5-licensing-model)
6. [Triton Inference Server](#6-triton-inference-server)
7. [Scanner Architecture](#7-scanner-architecture)
8. [Container Image Structure](#8-container-image-structure)
9. [Storage Design](#9-storage-design)
10. [Networking & Ingress](#10-networking--ingress)
11. [High Availability Analysis](#11-high-availability-analysis)
12. [Known Gaps & Recommendations](#12-known-gaps--recommendations)

---

## 1. System Overview

FortiAIGate is an AI security gateway that sits between AI applications and upstream LLM providers. It scans all prompts and responses in real-time for security threats using ML models running on a GPU.

```
                    ┌─────────────────────────────────────────────────────────────┐
                    │                    FortiAIGate Cluster                       │
                    │                                                              │
 AI Application     │   ┌──────┐    ┌──────┐    ┌──────────┐    ┌─────────────┐  │    Upstream LLM
 (Chatbot, Agent)  ──┼──►│ Ingress├───►│ Core ├───►│   API    ├───►│  Scanners   │  ├───►  Providers
                    │   │ (ALB) │    │:8080 │    │  :8000   │    │  (×8 types) │  │    (OpenAI, etc.)
                    │   └──────┘    └──┬───┘    └──────────┘    └──────┬──────┘  │
                    │                  │                                │         │
                    │                  │         ┌──────────┐           │         │
                    │                  │         │  Triton   │◄──────────┘         │
                    │                  │         │  Server   │  gRPC :8001         │
                    │                  │         │  (GPU)    │                     │
                    │                  │         └──────────┘                      │
                    │                  │                                           │
                    │   ┌──────┐    ┌──┴───┐    ┌──────────┐    ┌─────────────┐   │
                    │   │WebUI │    │  PG  │    │  Redis   │    │  License    │   │
                    │   │:3000 │    │  DB   │    │          │    │  Manager    │   │
                    │   └──────┘    └──────┘    └──────────┘    └─────────────┘   │
                    └─────────────────────────────────────────────────────────────┘
```

### Component Inventory

| Component | Type | Replicas | Port | GPU | Role |
|-----------|------|:--------:|------|:---:|------|
| **Core** | Deployment | 1 | 8080 | No | Main orchestrator, request routing, AI Gateway proxy |
| **API** | Deployment | 1 | 8000 | No | REST API for management and scanning |
| **WebUI** | Deployment | 1 | 3000 | No | Admin dashboard |
| **Triton Server** | Deployment | 1 | 8000/8001/8002 | **Yes** | ML inference engine (5 security models) |
| **Scanners** (×8) | Deployment | 1 each | 50051 | No | Pre/post-processing for each scan type |
| **License Manager** | DaemonSet | 1/node | 9000/9443 | No | License validation per node |
| **LogD** | Deployment | 1 | — | No | Logging daemon |
| **PostgreSQL** | StatefulSet | 1 | 5432 | No | Relational data (bundled Bitnami sub-chart) |
| **Redis** | StatefulSet | 1 | 6379 | No | Cache and message queue (bundled Bitnami sub-chart) |

**Total pods: 16** (1 Core + 1 API + 1 WebUI + 1 Triton + 8 Scanners + 1 License Manager + 1 LogD + 1 PostgreSQL + 1 Redis)

---

## 2. Node Group Design

### Decision: Two Separate EKS Managed Node Groups

| Node Group | Instance Type | Count | Purpose |
|-----------|---------------|:-----:|---------|
| **GPU node** | `g5.4xlarge` (16 vCPU, 64 GiB, 1× A10G) | 1 | All FortiAIGate workloads |
| **CPU node** | `m5.large` (2 vCPU, 8 GiB) | 1 | Cluster system pods |

All FortiAIGate components run with `replicas: 1` on the single GPU node.

### Why the GPU Node Is Tainted

The GPU node carries a taint `nvidia.com/gpu=true:NoSchedule` so that only FortiAIGate pods (which carry a matching toleration) can be scheduled there. This prevents unrelated workloads from consuming expensive GPU resources.

### Why a Separate CPU Node

EKS system pods — CoreDNS, EFS CSI driver, AWS Load Balancer Controller — run as Deployments/DaemonSets on worker nodes. Although CoreDNS is a *managed add-on* (AWS manages the deployment config), the pods themselves still run on your nodes, not in the EKS control plane.

Since the GPU node is tainted, system pods can't schedule there without a toleration. The CPU node provides an untainted home.

### Tradeoff: With vs. Without CPU Node

| | With CPU node | Without CPU node |
|---|---|---|
| **Cost** | +~$70/mo for 1× m5.large | Saves that |
| **Complexity** | Simpler — no toleration patching | Must patch system pod tolerations |
| **Isolation** | System pods isolated from FortiAIGate | Everything shares GPU node |
| **GPU node replacement** | Cluster stays healthy during GPU node replacement | Cluster breaks — no DNS, no EFS, no ALB |

**Decision rationale:** The GPU node replacement resilience is decisive for production. If the GPU node is terminated (ASG replacement, maintenance), a single-node-group design loses all cluster infrastructure. With a dedicated CPU node, the cluster remains functional.

---

## 3. Instance Sizing

### Resource Budget

All FortiAIGate workloads land on GPU nodes. Here's the total resource **requests**:

| Component | CPU Request | Memory Request |
|-----------|:-----------:|:--------------:|
| Triton Server | 1000m | 12 Gi |
| Core | 1000m | 2 Gi |
| API | 250m | 512 Mi |
| WebUI | 250m | 256 Mi |
| LogD | 250m | 256 Mi |
| License Manager (per node) | 250m | 256 Mi |
| Scanner: language | 1000m | 1 Gi |
| Scanner: code | 1000m | 1 Gi |
| Scanner: promptinjection | 1000m | 1 Gi |
| Scanner: toxicity | 1000m | 1 Gi |
| Scanner: deanonymize | 1000m | 1 Gi |
| Scanner: customrule | 1000m | 1 Gi |
| Scanner: sensitive | 1000m | 6 Gi |
| Scanner: anonymize | 1000m | 6 Gi |
| **TOTAL** | **11.2 vCPU** | **~34 Gi** |

### Instance Comparison

| Instance | vCPU | RAM | GPU VRAM | Verdict |
|----------|:----:|:---:|:--------:|---------|
| `g5.xlarge` | 4 | 16 GiB | 1× A10G (24 GB) | **Insufficient** — memory 2× over |
| `g5.2xlarge` | 8 | 32 GiB | 1× A10G (24 GB) | **Tight** — 34 Gi requests on 32 Gi, minus system reserved |
| `g5.4xlarge` | 16 | 64 GiB | 1× A10G (24 GB) | **Sufficient** — single node, comfortable headroom |
| 2× `g5.2xlarge` | 8 each | 32 each | 1 each | **Sufficient** — if workloads spread evenly (~17 Gi each) |

### Decision: `g5.4xlarge` (single node)

The GPU itself (A10G 24 GB VRAM) is sufficient — the bottleneck is **RAM**, driven by:
- Triton: 12 Gi (model weights + TensorRT workspace)
- Sensitive scanner: 6 Gi (NER model data structures)
- Anonymize scanner: 6 Gi (entity masking buffers)

These three components account for 24 of the 34 Gi total. `g5.4xlarge` with 64 GiB RAM provides comfortable headroom on a single node.

> **To scale out:** Add more GPU nodes with corresponding license files, and increase component replicas in the Helm values. See [High Availability Analysis](#11-high-availability-analysis) for HA considerations.

---

## 4. Scheduling & Pod Placement

### Current Design: Node-Pinned via `global.licenses`

Every FortiAIGate workload template uses the same `nodeAffinity`:

```yaml
affinity:
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values:
                {{- keys .Values.global.licenses | toYaml | nindent 22 }}
```

This means all pods can **only** run on nodes listed in `global.licenses` — the same nodes that hold license files.

### Current Placement Behavior

With 1 license on 1 GPU node:

```
GPU Node (g5.4xlarge, licensed)
┌─────────────────────────────────┐
│ api                             │
│ core                            │
│ webui                           │
│ triton-server                   │
│ license-manager                 │
│ logd                            │
│ scanner-language                │
│ scanner-code                    │
│ scanner-promptinjection         │
│ scanner-sensitive               │
│ scanner-toxicity                │
│ scanner-anonymize               │
│ scanner-deanonymize             │
│ scanner-customrule              │
│                                 │
│ ~34 Gi memory requests          │
│ ~11.2 vCPU requests             │
│ (fits within 64 GiB / 16 vCPU)  │
└─────────────────────────────────┘
```

All 16 pods land on the single GPU node. With 64 GiB RAM and 16 vCPU, the `g5.4xlarge` has sufficient headroom.

> **If scaling to multiple GPU nodes:** Without `podAntiAffinity`, Kubernetes fills one node first — one node may overflow while others sit idle. See [High Availability Analysis](#11-high-availability-analysis).

### What's Missing

| Feature | Status | Impact |
|---------|--------|--------|
| `tolerations` for GPU taint | **Not present** in chart templates | Pods can't schedule on tainted GPU nodes (deployment blocker) |
| `podAntiAffinity` | **Not present** | No workload spreading across nodes |
| `topologySpreadConstraints` | **Not present** | No balanced distribution guarantee |

---

## 5. Licensing Model

### Node-Pinned Licensing

FortiGates uses a hardware-bound license model where each license file is tied to a specific node by its Kubernetes hostname.

### How It Works

```
Step 1: License files placed in chart
        fortiaigate/files/licenses/FAIGCNSD26000605.lic
        fortiaigate/files/licenses/FAIGCNSD26000606.lic
                    │
Step 2: Helm reads files at render time via $.Files.Get
        (templates/license.yaml)
                    │
Step 3: File contents packaged into ConfigMap
        Name: {release}-fortiaigate-license-config
        Keys: node-hostname → license file content
                    │
Step 4: ConfigMap mounted into License Manager pods
        Mount path: /etc/licenses/
                    │
Step 5: License Manager DaemonSet (runs on each licensed node)
        validates the license for its specific node
        (matched by kubernetes.io/hostname)
                    │
Step 6: All FortiAIGate workloads use nodeAffinity restricted to
        keys .Values.global.licenses — pods ONLY run on licensed nodes
```

### Constraints

- License files **must** exist inside the chart directory before `helm install` (Helm reads them at render time, not runtime)
- Paths in `global.licenses` are **relative to the chart root** (e.g., `files/licenses/FAIGCNSD26000605.lic`)
- Number of GPU nodes must be **≥** number of license files
- Adding a GPU node requires a new license file and a new entry in `global.licenses`

### License-to-Node Mapping Example

```yaml
global:
  licenses:
    "ip-10-0-20-100.us-west-2.compute.internal": files/licenses/FAIGCNSD26000605.lic
    "ip-10-0-21-200.us-west-2.compute.internal": files/licenses/FAIGCNSD26000606.lic
```

---

## 6. Triton Inference Server

### What It Is

NVIDIA Triton Inference Server is the ML model serving engine. It loads trained security models onto the GPU and serves inference requests from the scanners via gRPC.

### Architecture: Thick Server, Thin Client

```
┌──────────────────────────────────┐          ┌──────────────────────────────────┐
│  Scanner Pods (CPU only)         │          │  Triton Server Pod (GPU)          │
│                                  │  gRPC    │                                   │
│  ┌────────────────────────────┐  │────────►│  ┌──────────────────────────────┐  │
│  │ • Receives text from Core  │  │ :8001   │  │  NVIDIA A10G GPU (24 GB)     │  │
│  │ • Tokenizes + chunks text  │          │  │                                │  │
│  │ • Sends tensors to Triton  │          │  │  Models loaded:                │  │
│  │ • Gets inference result    │◄────────│  │  ├── prompt_injection_model    │  │
│  │ • Applies thresholds       │          │  │  ├── toxicity_model           │  │
│  │ • Returns scan verdict     │          │  │  ├── sensitive_model          │  │
│  └────────────────────────────┘  │          │  │  ├── language_model           │  │
│                                  │          │  └──────────────────────────────┘  │
│  All 8 scanners share the       │          │                                    │
│  same Triton instance            │          │  Features:                         │
│                                  │          │  • Dynamic batching (batch 8/16)   │
│  No GPU resources requested      │          │  • TensorRT optimization           │
│  (stripped from resource spec)   │          │  • Rate limiting (gpu_slots:100)   │
│                                  │          │  • gRPC keepalive for LB           │
└──────────────────────────────────┘          └──────────────────────────────────┘
```

### Two Triton Images

| Image | What It Contains | Size |
|-------|-----------------|------|
| `FAIG_triton-models-*.tar` | Pre-trained ONNX model weights | 4.2 GB |
| `FAIG_custom-triton-*.tar` | Triton binary + CUDA + TensorRT runtime | 9.0 GB |

At startup, an init container copies models from the `triton-models` image into a shared emptyDir volume, then the `custom-triton` container loads them onto the GPU.

### Hardcoded Image Tags

The Triton template uses **hardcoded tags** that don't follow the standard pattern:

```yaml
# Model loader init container
image: {repository}/triton-models:0.1.6-s1

# Triton server container
image: {repository}/custom-triton:25.11-onnx-trt-agt-s1
```

These must match the tags used when pushing to ECR.

### Resource Footprint

| | Requests | Limits |
|--|----------|--------|
| CPU | 1000m (1 core) | 2000m (2 cores) |
| Memory | 12 Gi | 25 Gi |
| GPU | 1× nvidia.com/gpu | 1× nvidia.com/gpu |
| Shared memory (`/dev/shm`) | — | 6 Gi (for TensorRT) |

Triton is the **heaviest single component** — it alone consumes 12 of the ~34 Gi total memory requests.

### Single Point of Failure

If Triton goes down, **all 5 ML-based scanners stop working** (language, code, promptinjection, toxicity, sensitive). The remaining scanners (deanonymize, customrule, anonymize) may still function depending on their implementation.

---

## 7. Scanner Architecture

### The 8 Scanners

Each scanner is a separate Kubernetes Deployment using the **same container image** (`scanner:{tag}`) but differentiated by the `SCANNER_TYPE` environment variable:

| # | Deployment Name | `SCANNER_TYPE` | Detects | Memory Request |
|:-:|----------------|---------------|---------|:--------------:|
| 1 | `language-scanner` | Language | Language compliance (profanity, banned words) | 1 Gi |
| 2 | `code-scanner` | Code | Code injection, malicious code snippets | 1 Gi |
| 3 | `promptinjection-scanner` | PromptInjection | Jailbreaks, prompt injection attacks | 1 Gi |
| 4 | `sensitive-scanner` | Sensitive | PII, secrets, credentials (NER model) | **6 Gi** |
| 5 | `toxicity-scanner` | Toxicity | Toxic, harmful, or biased content | 1 Gi |
| 6 | `anonymize-scanner` | Anonymize | Data masking and anonymization | **6 Gi** |
| 7 | `deanonymize-scanner` | Deanonymize | Detects patterns in anonymized data | 1 Gi |
| 8 | `customrule-scanner` | CustomRule | User-defined custom scanning rules | 1 Gi |

### Coupling with Triton

**Tightly coupled at runtime, loosely coupled at deployment.**

| Aspect | Coupling Level | Detail |
|--------|:-:|---------|
| Network | **Tight** | Scanners call Triton via `dns:///triton-server:8001` (hardcoded) |
| Scheduling | **Tight** | Same `nodeAffinity` — both pinned to licensed GPU nodes |
| Image | **Loose** | Scanners use `scanner:{tag}`, Triton uses separate images |
| GPU | **None** | Scanners are CPU-only; GPU resources stripped from their spec |
| Scaling | **Loose** | Scanner replicas can scale independently, but Triton is the bottleneck |
| Failure | **Tight** | Triton down = all ML-based scanners fail |
| Startup | **Loose** | Scanners can start before Triton; they just can't serve inference |

### Connection Configuration

The scanner-to-Triton connection is a single environment variable (line 120–121 in `scanners.yaml`):

```yaml
- name: TRITON_URL
  value: "dns:///triton-server:8001"
```

The `dns:///` prefix enables client-side load balancing via the headless Kubernetes service.

### Resource Design

Scanners explicitly strip GPU resources from their spec (lines 132–142 in `scanners.yaml`):

```yaml
resources:
  limits:
    {{- range $k, $v := $finalResources.limits }}
      {{- if or (eq $k "cpu") (eq $k "memory") }}   ← GPU excluded
    {{ $k }}: {{ $v }}
      {{- end }}
    {{- end }}
```

Despite being CPU-only, scanners are still scheduled on GPU nodes due to the shared `nodeAffinity`. This is because the license model requires all workloads to run on licensed (GPU) nodes.

---

## 8. Container Image Structure

### Image Configuration Flow

```
values.yaml                          templates/*.yaml
───────────                          ────────────────
fortiaigate:
  image:
    repository: ──────────────────►  {{ .Values.fortiaigate.image.repository }}/{name}:{{ tag }}
    tag:        ──────────────────►  {{ .Values.fortiaigate.image.tag }}
```

### ECR Repository Mapping

| Tarball (local) | ECR Repository | Helm Template Reference |
|-----------------|---------------|----------------------|
| `FAIG_api-*.tar` | `fortiaigate/api` | `{repo}/api:{tag}` |
| `FAIG_core-*.tar` | `fortiaigate/core` | `{repo}/core:{tag}` |
| `FAIG_webui-*.tar` | `fortiaigate/webui` | `{repo}/webui:{tag}` |
| `FAIG_custom-triton-*.tar` | `fortiaigate/triton` | `{repo}/custom-triton:25.11-onnx-trt-agt-s1` ⚠️ |
| `FAIG_triton-models-*.tar` | `fortiaigate/triton-models` | `{repo}/triton-models:0.1.6-s1` ⚠️ |
| `FAIG_license_manager-*.tar` | `fortiaigate/license-manager` | `{repo}/license_manager:{tag}` |
| `FAIG_logd-*.tar` | `fortiaigate/logd` | `{repo}/logd:{tag}` |
| `FAIG_scanner-*.tar` | `fortiaigate/scanner` | `{repo}/scanner:{tag}` |

⚠️ = hardcoded tags in the template that don't match the standard `{tag}` pattern.

### Sub-Chart Images (Not in ECR)

PostgreSQL and Redis use their own image config and pull from Docker Hub:

```yaml
postgresql:
  image:
    repository: bitnamilegacy/postgresql    # Docker Hub
    tag: 17.4.0-debian-12-r19

redis:
  image:
    repository: bitnamilegacy/redis         # Docker Hub
    tag: 8.2.0-debian-12-r0
```

These are standard Bitnami images, not FortiAIGate images.

---

## 9. Storage Design

### Why EFS

The Helm chart + sub-charts create **3 separate PVCs**, each requiring `ReadWriteMany` access:

| PVC | Created By | Purpose |
|-----|-----------|---------|
| `fortiaigate-storage` | Main chart (storage.yaml) | Shared data for API, Core, License Manager |
| `data-fortiaigate-postgresql-0` | PostgreSQL sub-chart (Bitnami) | PostgreSQL data directory |
| `redis-data-fortiaigate-redis-master-0` | Redis sub-chart (Bitnami) | Redis data directory |

On AWS:
- **EBS** only supports `ReadWriteOnce` (single node) — doesn't work
- **EFS** supports `ReadWriteMany` (multiple nodes) — correct choice
- **FSx** supports `ReadWriteMany` but is overkill and more expensive

### Storage Topology

All 3 PVCs are backed by separate PVs, but all PVs point to the **same EFS filesystem**. This ensures data isolation at the PVC level while sharing the underlying storage.

```
┌──────────────────────────────────────────────────────────────┐
│  EFS Filesystem (fortiaigate-prod)                            │
│  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐     │
│  │ /postgres │  │ /redis   │  │ /forti-  │  │ /shared  │     │
│  │  (data)   │  │ (data)   │  │  aigate/ │  │ (API +   │     │
│  │           │  │          │  │ (config) │  │  Core)   │     │
│  └─────┬─────┘  └────┬─────┘  └────┬─────┘  └────┬─────┘     │
│        └──────────────┴─────────────┴─────────────┘           │
│                          │                                     │
│   3 PVs (same EFS, different names):                           │
│   ├── fortiaigate-prod-pv       → fortiaigate-storage          │
│   ├── fortiaigate-prod-pv-pg    → data-fortiaigate-postgresql  │
│   └── fortiaigate-prod-pv-redis → redis-data-fortiaigate-redis │
│   StorageClass: efs-sc (provisioningMode: efs-ap)              │
└──────────────────────────┬───────────────────────────────────┘
                           │
                           │
                      GPU Node (g5.4xlarge)
                      CPU Node (m5.large)
```
   (EFS mount)        (EFS mount)        (EFS CSI driver)
```

### PVC-to-PV Binding

Each PVC binds to a separate PV via dynamic binding (no `volumeName` specified). All PVs share the same `storageClassName: efs-sc` and `ReadWriteMany` access mode, so the Kubernetes scheduler assigns them in creation order. Since all PVs point to the same EFS filesystem, data is accessible across all pods regardless of which PV/PVC pair they use.

> **Note:** If PVCs bind to the wrong PVs (e.g., PostgreSQL gets the shared PV), delete the PVCs and PVs and recreate. The PV names are: `fortiaigate-prod-pv`, `fortiaigate-prod-pv-pg`, `fortiaigate-prod-pv-redis`.

---

## 10. Networking & Ingress

### Ingress Routing

The ALB Ingress routes traffic by path prefix:

| Path | Service | Port | Purpose |
|------|---------|------|---------|
| `/ui` | `webui` | 3000 | Admin dashboard |
| `/api/` | `api` | 8000 | REST API |
| `/` | `core` | 8080 | AI Gateway proxy (catch-all) |

### Internal Service Communication

```
External traffic
      │
      ▼
┌──────────┐     ┌──────────┐     ┌──────────┐     ┌──────────┐
│   ALB    │────►│  Core    │────►│   API    │────►│ Scanners │
│(internet │     │  :8080   │     │  :8000   │     │  :50051  │
│ facing)  │     └──────────┘     └──────────┘     └────┬─────┘
└──────────┘                                            │
      │                                                 │ gRPC
      │         ┌──────────┐     ┌──────────┐           │
      ├────────►│  WebUI   │     │  Triton  │◄──────────┘
      │         │  :3000   │     │  :8001   │
      │         └──────────┘     └──────────┘
      │
      │         ┌──────────┐     ┌──────────┐
      └────────►│ Postgres │     │  Redis   │
                │  :5432   │     │  :6379   │
                └──────────┘     └──────────┘
```

All internal services communicate over ClusterIP. Triton uses a **headless service** (`clusterIP: None`) for gRPC client-side load balancing.

### TLS

FortiAIGate uses internal TLS (self-signed by default) for all inter-service communication. The ALB terminates external TLS (via ACM) and re-encrypts to the backend.

---

## 11. High Availability Analysis

### Current State: Single Node, No HA

| Component | Replicas | HA? | Notes |
|-----------|:--------:|:---:|-------|
| Core | 1 | No | Single point of failure for routing |
| API | 1 | No | Single point of failure for management |
| WebUI | 1 | No | Dashboard unavailable if pod dies (brief) |
| Triton | 1 | No | **Critical** — all ML scanners fail |
| Each Scanner | 1 | Partial | Independent failure domains, but no redundancy |
| License Manager | DaemonSet | Yes | Runs on every licensed node (1 node = 1 pod) |
| PostgreSQL | 1 | No | Database single point of failure |
| Redis | 1 | No | Cache single point of failure |

With a single GPU node, any pod crash triggers a restart on the same node. A node failure takes down the entire FortiAIGate stack.

### Why Adding Nodes Doesn't Automatically Give HA

Even if you scale to 2+ GPU nodes, the current chart has no mechanism to spread workloads:

1. **No `podAntiAffinity`** — all pods can land on one node
2. **No `topologySpreadConstraints`** — no balanced distribution
3. **Single replicas** — Core, API, Triton, PostgreSQL, Redis all have `replicas: 1`
4. **Shared PVC** — PostgreSQL and Redis use `ReadWriteMany` on a single EFS filesystem

### What True HA Would Require

| Change | Effort | Effect |
|--------|--------|--------|
| Add `podAntiAffinity` to templates | Medium | Spreads replicas across nodes |
| Increase Core/API/WebUI replicas to 2 | Low | Service-level redundancy |
| Increase Triton replicas to 2 | Low (but needs 2 GPUs) | ML inference redundancy |
| Switch PostgreSQL to master-replica | Medium (sub-chart config) | Database redundancy |
| Switch Redis to master-replica | Medium (sub-chart config) | Cache redundancy |

### Practical HA: Minimum Viable

For a production deployment where full HA isn't required but single-node failure should be survivable:

1. Use 2× GPU nodes with `podAntiAffinity` to spread workloads
2. Set Core, API, Triton replicas to 2
3. Keep PostgreSQL and Redis as singletons (data can be restored from backups)
4. This gives ~5 minutes of degraded service during a node failure (pods reschedule to the surviving node)

---

## 12. Known Gaps & Recommendations

### Issues Fixed During Initial Deployment

The following issues were identified in the original chart/infrastructure and have been **resolved**:

| # | Issue | Fix Applied |
|:-:|-------|-------------|
| 1 | **Missing GPU tolerations** | Added `tolerations` to all 7 FortiAIGate templates + PG/Redis values |
| 2 | **Hardcoded Triton image tags** | Changed to `{{ .Values.fortiaigate.image.tag }}` |
| 3 | **Triton image name mismatch** | Changed `custom-triton` to `triton` in template |
| 4 | **License Manager image name** | Changed `license_manager` (underscore) to `license-manager` (hyphen) |
| 5 | **EFS SG blocked GPU nodes** | Changed SG rule from node SG to VPC CIDR |
| 6 | **StorageClass missing `provisioningMode`** | Added `provisioningMode: efs-ap` |
| 7 | **Single PV for multiple PVCs** | Created 3 PVs (shared, PG, Redis) all backed by same EFS |
| 8 | **LB Controller IAM insufficient** | Added `ec2:CreateSecurityGroup`, `ec2:CreateTags`, etc. |
| 9 | **LB Controller Pod Identity wrong** | Switched to IRSA with OIDC role annotation |

### Remaining Design Improvements

| # | Issue | Impact | Recommended Fix |
|:-:|-------|--------|-----------------|
| 1 | **No podAntiAffinity** | All pods pack onto one node; no HA with 2+ nodes | Add `podAntiAffinity` with `topologyKey: kubernetes.io/hostname` |
| 2 | **No topologySpreadConstraints** | Unbalanced distribution across nodes | Add spread constraints for even distribution |
| 3 | **Scanners on GPU nodes** | 8 CPU-only scanner pods use GPU node RAM/CPU | Add `nodeAffinity` override to schedule scanners on CPU nodes |
| 4 | **HTTP-only ingress** | No TLS termination at ALB | Add ACM certificate and switch to HTTPS listener |

### Optional Enhancements

| # | Enhancement | Benefit |
|:-:|-------------|---------|
| 5 | Increase Triton replicas to 2 | ML inference HA (requires 2 GPU nodes + licenses) |
| 6 | PostgreSQL master-replica mode | Database HA |
| 7 | Redis master-replica mode | Cache HA |
| 8 | Pod Disruption Budgets | Controlled upgrades without full downtime |
| 9 | HPA for scanners | Auto-scale scanners based on queue depth |
