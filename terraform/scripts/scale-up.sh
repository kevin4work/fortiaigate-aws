#!/usr/bin/env bash
# =============================================================================
# FortiAIGate — Scale Up
# =============================================================================
# Scales GPU and CPU node groups back to 1, then automatically:
#   - Updates GPU hostname in Helm values
#   - Alternates between two license files
#   - Runs helm upgrade
#   - Recreates PostgreSQL StatefulSet if needed
#
# Licenses auto-release after ~1 hour, so alternating works for
# scale-down/scale-up cycles spaced >1 hour apart.
#
# Usage:  bash scripts/scale-up.sh
# =============================================================================
set -euo pipefail

export AWS_PROFILE=${AWS_PROFILE:-fortinet-admin}
REGION="us-west-2"
CLUSTER="fortiaigate-prod"
NAMESPACE="fortiaigate"

# Resolve paths relative to this script's location (terraform/scripts/)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
VALUES_FILE="$PROJECT_DIR/fortiaigate-values-aws.local.yaml"
CHART_DIR="$PROJECT_DIR/fortiaigate"
LIC1="FAIGCNSD26000605.lic"
LIC2="FAIGCNSD26000606.lic"

# Discover node group names
GPU_NG=$(aws eks list-nodegroups --cluster-name "$CLUSTER" --region "$REGION" \
  --query 'nodegroups[?contains(@, `gpu`)] | [0]' --output text)
CPU_NG=$(aws eks list-nodegroups --cluster-name "$CLUSTER" --region "$REGION" \
  --query 'nodegroups[?contains(@, `cpu`)] | [0]' --output text)

echo "============================================="
echo " FortiAIGate — Scale Up"
echo "============================================="

# ---- Step 1: Scale up node groups ----
echo ""
echo "[1/6] Scaling node groups..."
aws eks update-nodegroup-config --cluster-name "$CLUSTER" --nodegroup-name "$CPU_NG" \
  --scaling-config minSize=1,maxSize=2,desiredSize=1 --region "$REGION" --output text >/dev/null 2>&1
aws eks update-nodegroup-config --cluster-name "$CLUSTER" --nodegroup-name "$GPU_NG" \
  --scaling-config minSize=1,maxSize=1,desiredSize=1 --region "$REGION" --output text >/dev/null 2>&1
echo "  ✓ Both node groups scaling up"

# ---- Step 2: Wait for GPU node to be Ready ----
echo ""
echo "[2/6] Waiting for GPU node to be Ready..."
for i in $(seq 1 60); do
  GPU_NODE=$(kubectl get nodes -l role=fortiaigate-gpu -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  if [[ -n "$GPU_NODE" ]]; then
    STATUS=$(kubectl get node "$GPU_NODE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    if [[ "$STATUS" == "True" ]]; then
      echo "  ✓ GPU node Ready: $GPU_NODE"
      break
    fi
  fi
  if [[ $i -eq 60 ]]; then
    echo "  ✗ Timeout waiting for GPU node"
    exit 1
  fi
  sleep 10
  printf "  ... waiting (%ds)\n" $((i * 10))
done

# ---- Step 3: Determine which license to use ----
echo ""
echo "[3/6] Selecting license..."
# Extract current license filename (portable — no Perl regex)
CURRENT_LIC=$(sed -n 's|.*files/licenses/\(FAIG[^"]*\.lic\).*|\1|p' "$VALUES_FILE" | head -1 || true)
if [[ "$CURRENT_LIC" == "$LIC1" ]]; then
  NEW_LIC="$LIC2"
else
  NEW_LIC="$LIC1"
fi
echo "  Current: ${CURRENT_LIC:-none}"
echo "  Switching to: $NEW_LIC"

# ---- Step 4: Update Helm values ----
echo ""
echo "[4/6] Updating Helm values..."
# Update GPU node hostname (matches any ip-xxx hostname pattern)
sed -i '' "s|\"ip-[0-9a-zA-Z.-]*\.compute\.internal\"|\"${GPU_NODE}\"|" "$VALUES_FILE"
# Update license file (replace whichever license is currently set)
sed -i '' "s|files/licenses/${LIC1}|files/licenses/${NEW_LIC}|g; s|files/licenses/${LIC2}|files/licenses/${NEW_LIC}|g" "$VALUES_FILE"
echo "  ✓ Hostname: $GPU_NODE"
echo "  ✓ License:  $NEW_LIC"

# ---- Step 5: Helm upgrade ----
echo ""
echo "[5/6] Running helm upgrade..."
# Delete license secret to force fresh registration with new license
kubectl delete secret -n "$NAMESPACE" fortiaigate-license-manager 2>/dev/null || true
# Delete StatefulSets to clear stale hostname affinity from old nodes
kubectl delete statefulset -n "$NAMESPACE" fortiaigate-postgresql --cascade=orphan 2>/dev/null || true
kubectl delete statefulset -n "$NAMESPACE" fortiaigate-redis-master --cascade=orphan 2>/dev/null || true
kubectl delete pod -n "$NAMESPACE" fortiaigate-postgresql-0 --force --grace-period=0 2>/dev/null || true
kubectl delete pod -n "$NAMESPACE" fortiaigate-redis-master-0 --force --grace-period=0 2>/dev/null || true

helm upgrade fortiaigate "$CHART_DIR" --namespace "$NAMESPACE" -f "$VALUES_FILE" --timeout 10m 2>&1 | tail -1
echo "  ✓ Helm upgrade complete"

# ---- Step 6: Wait for all pods ----
echo ""
echo "[6/6] Waiting for all pods to be Running..."
for i in $(seq 1 60); do
  NOT_READY=$(kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | grep -v "1/1.*Running" | wc -l | tr -d ' ')
  TOTAL=$(kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null | wc -l | tr -d ' ')
  READY=$((TOTAL - NOT_READY))
  if [[ "$NOT_READY" -eq 0 && "$TOTAL" -gt 0 ]]; then
    echo "  ✓ All $TOTAL pods Running!"
    break
  fi
  if [[ $i -eq 60 ]]; then
    echo "  ⚠ Timeout — $READY/$TOTAL pods ready"
    kubectl get pods -n "$NAMESPACE" 2>&1
    exit 1
  fi
  sleep 10
  printf "  ... %d/%d pods ready (%ds)\n" "$READY" "$TOTAL" $((i * 10))
done

# ---- Done ----
FG_ALB=$(kubectl get ingress fortiaigate-ingress -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)
CHAT_ALB=$(kubectl get ingress chat-ui-ingress -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)

echo ""
echo "============================================="
echo " Scale-up complete!"
echo ""
echo " FortiAIGate: http://${FG_ALB}/ui"
echo " Chat UI:     http://${CHAT_ALB}/"
echo "============================================="
