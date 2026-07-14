module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.0"

  cluster_name    = var.cluster_name
  cluster_version = var.cluster_version

  # Public endpoint for kubectl access from developer machines and CodeBuild
  cluster_endpoint_public_access = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Enable IRSA (IAM Roles for Service Accounts) — lets pods assume IAM roles
  # without node-level credentials
  enable_irsa = true

  eks_managed_node_groups = {
    default = {
      instance_types = [var.node_instance_type]
      min_size       = var.node_min_size
      max_size       = var.node_max_size
      desired_size   = var.node_desired_size

      # Nodes run in private subnets — only reachable via ALB or kubectl
      subnet_ids = module.vpc.private_subnets

      iam_role_additional_policies = {
        # Allows nodes to pull from ECR
        AmazonEC2ContainerRegistryReadOnly = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
        # Allows EBS volumes for PersistentVolumes (MySQL StatefulSet)
        AmazonEBSCSIDriverPolicy = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
      }
    }
  }

  # Grant cluster-admin to the Terraform caller so initial kubectl commands work
  enable_cluster_creator_admin_permissions = true

  tags = {
    Project = "hive"
  }
}

# EBS CSI driver — required for PersistentVolumeClaims backed by EBS (MySQL pod)
resource "aws_eks_addon" "ebs_csi" {
  cluster_name             = module.eks.cluster_name
  addon_name               = "aws-ebs-csi-driver"
  addon_version            = "v1.28.0-eksbuild.1"
  resolve_conflicts_on_create = "OVERWRITE"

  depends_on = [module.eks]
}
