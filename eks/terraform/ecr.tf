resource "aws_ecr_repository" "hive_backend" {
  name                 = var.ecr_repository_name
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = { Project = "hive" }
}

# Keep only the last 10 images to control storage costs
resource "aws_ecr_lifecycle_policy" "hive_backend" {
  repository = aws_ecr_repository.hive_backend.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Expire images beyond the last 10"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 10
      }
      action = { type = "expire" }
    }]
  })
}
