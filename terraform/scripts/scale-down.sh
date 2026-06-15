#!/usr/bin/env bash
# =============================================================================
# FortiAIGate — Scale Down
# =============================================================================
# Scales GPU and CPU node groups to 0. EKS cluster, EFS, ECR all stay intact.
# Takes ~2 min. Run scale-up.sh to restore.
#
# The license auto-releases after ~1 hour, so the next scale-up can
# use the alternate license file automatically.
#
# Usage:  bash scripts/scale-down.sh
# =============================================================================
set -euo pipefail

export AWS_PROFILE=${AWS_PROFILE:-fortinet-admin}
REGION="us-west-2"
CLUSTER="fortiaigate-prod"

# Discover node group names
GPU_NG=$(aws eks list-nodegroups --cluster-name "$CLUSTER" --region "$REGION" \
  --query 'nodegroups[?contains(@, `gpu`)] | [0]' --output text)
CPU_NG=$(aws eks list-nodegroups --cluster-name "$CLUSTER" --region "$REGION" \
  --query 'nodegroups[?contains(@, `cpu`)] | [0]' --output text)

echo "============================================="
echo " FortiAIGate — Scale Down"
echo "============================================="
echo ""
echo "  GPU node group: $GPU_NG"
echo "  CPU node group: $CPU_NG"
echo ""

# Scale GPU node group to 0
echo "[1/2] Scaling GPU node group to 0..."
aws eks update-nodegroup-config \
  --cluster-name "$CLUSTER" \
  --nodegroup-name "$GPU_NG" \
  --scaling-config minSize=0,maxSize=1,desiredSize=0 \
  --region "$REGION" \
  --query 'update.status' --output text 2>&1
echo "  ✓ GPU node group scaling down"

# Scale CPU node group to 0
echo "[2/2] Scaling CPU node group to 0..."
aws eks update-nodegroup-config \
  --cluster-name "$CLUSTER" \
  --nodegroup-name "$CPU_NG" \
  --scaling-config minSize=0,maxSize=1,desiredSize=0 \
  --region "$REGION" \
  --query 'update.status' --output text 2>&1
echo "  ✓ CPU node group scaling down"

# Wait for nodes to terminate
echo ""
echo "Waiting for nodes to terminate..."
for i in $(seq 1 24); do
  NODES=$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')
  if [[ "$NODES" -eq 0 ]]; then
    echo "  ✓ All nodes terminated!"
    break
  fi
  if [[ $i -eq 24 ]]; then
    echo "  ⚠ Nodes still terminating (they'll clear within a few minutes)"
  fi
  sleep 10
  printf "  ... %d nodes remaining (%ds)\n" "$NODES" $((i * 10))
done

echo ""
echo "============================================="
echo " Scale-down initiated. Nodes terminate in ~2 min."
echo ""
echo " Remaining costs while scaled down: ~\$190/mo"
echo "   EKS cluster:    \$73"
echo "   2× ALB:         \$70"
echo "   NAT Gateway:    \$32"
echo "   EFS + ECR:      \$15"
echo ""
echo " Saved by scaling down: ~\$1,240/mo"
echo ""
echo " To restore:  bash scripts/scale-up.sh"
echo " (License auto-releases after ~1 hour)"
echo "============================================="
