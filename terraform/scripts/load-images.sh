#!/usr/bin/env bash
# =============================================================================
# FortiAIGate on AWS — Push container images to ECR using crane
# =============================================================================
# Uses crane (https://github.com/google/go-containerregistry) to push images
# directly from tarballs to ECR without needing Docker Desktop.
#
# Install crane:  brew install crane   (macOS)
#
# Prerequisites:
#   - aws CLI configured with appropriate IAM permissions
#   - crane installed
#   - Terraform has been applied (to create ECR repos)
#
# Usage:
#   cd terraform/
#   bash scripts/load-images.sh
# =============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TERRAFORM_DIR="${SCRIPT_DIR}/.."
IMAGE_DIR="$(cd "${TERRAFORM_DIR}/../image" && pwd)"

echo "============================================="
echo " FortiAIGate — Push Container Images to ECR"
echo "============================================="
echo ""

# Verify crane is installed
if ! command -v crane &>/dev/null; then
  echo "ERROR: crane not found. Install it with: brew install crane"
  exit 1
fi

# ---------------------------------------------------------------------------
# Step 1: Get ECR registry URL from Terraform output
# ---------------------------------------------------------------------------
echo "[1/3] Reading ECR registry URL from Terraform output..."

cd "${TERRAFORM_DIR}"
ECR_REGISTRY=$(terraform output -raw ecr_registry_url)
echo "  ECR Registry: ${ECR_REGISTRY}"

# ---------------------------------------------------------------------------
# Step 2: Authenticate crane to ECR
# ---------------------------------------------------------------------------
echo ""
echo "[2/3] Authenticating crane to ECR..."

# Use an isolated Docker config to avoid conflicts with Docker Desktop
export DOCKER_CONFIG=/tmp/crane-config-$$
mkdir -p "$DOCKER_CONFIG"

AWS_REGION=$(grep -m1 'aws_region' terraform.tfvars 2>/dev/null | cut -d'"' -f2 || echo "us-west-2")
PASS=$(aws ecr get-login-password --region "${AWS_REGION}")
echo "$PASS" | crane auth login -u AWS --password-stdin "${ECR_REGISTRY}" 2>/dev/null
echo "  Authenticated."

# ---------------------------------------------------------------------------
# Step 3: Push images (smallest to largest)
# ---------------------------------------------------------------------------
# Image mapping: tarball prefix -> ECR repo name
# The Helm chart references these by: {repository}/{repo_name}:{tag}
#
# NOTE: The license-manager image uses an underscore in the chart template
#       (license_manager) but we push to the hyphenated ECR repo name.
#       The chart template has been fixed to use the hyphen.
# ---------------------------------------------------------------------------

TAG="V8.0.1-build0031-FORTINET"

echo ""
echo "[3/3] Pushing images to ECR..."
echo "  Image directory: ${IMAGE_DIR}"
echo "  Tag: ${TAG}"
echo ""

push_image() {
  local prefix="$1"
  local repo="$2"
  local tarball
  tarball=$(find "${IMAGE_DIR}" -maxdepth 1 -name "${prefix}-*.tar" -print -quit 2>/dev/null || true)

  if [[ -z "${tarball}" ]]; then
    echo "  [SKIP] No tarball for ${prefix}"
    return 1
  fi

  local size
  size=$(du -h "${tarball}" | cut -f1)
  local ecr_image="${ECR_REGISTRY}/fortiaigate/${repo}:${TAG}"

  echo "  [${prefix}] (${size}) -> ${ecr_image}"
  crane push "${tarball}" "${ecr_image}" 2>&1 | tail -1
  echo "  ✓ Done"
  echo ""
}

# Push in order (smallest to largest)
push_image "FAIG_webui"            "webui"
push_image "FAIG_license_manager"  "license-manager"
push_image "FAIG_logd"             "logd"
push_image "FAIG_api"              "api"
push_image "FAIG_core"             "core"
push_image "FAIG_scanner"          "scanner"
push_image "FAIG_triton-models"    "triton-models"
push_image "FAIG_custom-triton"    "triton"

# Cleanup
rm -rf "$DOCKER_CONFIG"

echo "============================================="
echo " All images pushed!"
echo "============================================="
echo ""
echo " For Helm deployment, set these values:"
echo "   fortiaigate.image.repository = ${ECR_REGISTRY}/fortiaigate"
echo "   fortiaigate.image.tag        = ${TAG}"
echo "============================================="
