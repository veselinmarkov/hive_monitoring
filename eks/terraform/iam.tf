# ---------------------------------------------------------------------------
# IAM role for the hive-backend pods (IRSA)
# Grants SSM read access to /hive/db/* and /hive/django/* without
# embedding credentials in the container or node instance profile.
# ---------------------------------------------------------------------------
module "hive_pod_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.0"

  role_name = "hive-pod-role"

  oidc_providers = {
    main = {
      provider_arn = module.eks.oidc_provider_arn
      # Must match the namespace and service account name in k8s/backend/serviceaccount.yaml
      namespace_service_accounts = ["hive:hive-backend"]
    }
  }

  tags = { Project = "hive" }
}

resource "aws_iam_role_policy" "hive_pod_ssm" {
  name = "hive-pod-ssm-read"
  role = module.hive_pod_irsa.iam_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["ssm:GetParameter"]
      Resource = [
        "arn:aws:ssm:${var.region}:${var.account_id}:parameter/hive/db/*",
        "arn:aws:ssm:${var.region}:${var.account_id}:parameter/hive/django/*",
      ]
    }]
  })
}

# ---------------------------------------------------------------------------
# IAM role for the AWS Load Balancer Controller (IRSA)
# ---------------------------------------------------------------------------
module "alb_controller_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.0"

  role_name                              = "hive-alb-controller"
  attach_load_balancer_controller_policy = true

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:aws-load-balancer-controller"]
    }
  }

  tags = { Project = "hive" }
}

# ---------------------------------------------------------------------------
# IAM role for CodeBuild to deploy to EKS
# ---------------------------------------------------------------------------
resource "aws_iam_role" "codebuild_eks" {
  name = "CodeBuildHiveEKSRole"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codebuild.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = { Project = "hive" }
}

resource "aws_iam_role_policy_attachment" "codebuild_ecr" {
  role       = aws_iam_role.codebuild_eks.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPowerUser"
}

resource "aws_iam_role_policy_attachment" "codebuild_ecr_public" {
  role       = aws_iam_role.codebuild_eks.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonElasticContainerRegistryPublicReadOnly"
}

resource "aws_iam_role_policy" "codebuild_eks_deploy" {
  name = "codebuild-eks-deploy"
  role = aws_iam_role.codebuild_eks.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["eks:DescribeCluster"]
        Resource = "arn:aws:eks:${var.region}:${var.account_id}:cluster/${var.cluster_name}"
      },
      {
        Effect   = "Allow"
        Action   = ["ssm:GetParameter"]
        Resource = [
          "arn:aws:ssm:${var.region}:${var.account_id}:parameter/hive/db/*",
          "arn:aws:ssm:${var.region}:${var.account_id}:parameter/hive/django/*",
        ]
      },
      {
        # CodeBuild logging
        Effect = "Allow"
        Action = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:aws:logs:${var.region}:${var.account_id}:log-group:/aws/codebuild/*"
      }
    ]
  })
}
