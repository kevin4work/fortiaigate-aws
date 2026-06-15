# -----------------------------------------------------------------------------
# FortiAIGate on AWS — ECR Repositories
# -----------------------------------------------------------------------------
# Creates ECR repositories for each FortiAIGate container image.
# Images are loaded from local tarballs and pushed here (see scripts/load-images.sh).
#
# Repository names follow the Helm chart convention:
#   {ECR_URL}/api:{tag}, {ECR_URL}/core:{tag}, etc.
# -----------------------------------------------------------------------------

resource "aws_ecr_repository" "fortiaigate" {
  for_each = toset(local.fortiaigate_images)

  name                 = "fortiaigate/${each.key}"
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }
}

# Lifecycle policy: keep last 5 images per repo
resource "aws_ecr_lifecycle_policy" "fortiaigate" {
  for_each   = aws_ecr_repository.fortiaigate
  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Keep last 5 tagged images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 5
        }
        action = {
          type = "expire"
        }
      }
    ]
  })
}
