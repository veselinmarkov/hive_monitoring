output "cluster_name" {
  description = "EKS cluster name — use in buildspec and kubectl commands"
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "EKS API server endpoint"
  value       = module.eks.cluster_endpoint
}

output "cluster_oidc_issuer_url" {
  description = "OIDC issuer URL for IRSA"
  value       = module.eks.cluster_oidc_issuer_url
}

output "ecr_repository_url" {
  description = "ECR URL for the hive-backend image"
  value       = aws_ecr_repository.hive_backend.repository_url
}

output "hive_pod_role_arn" {
  description = "IAM role ARN to annotate the hive-backend Kubernetes ServiceAccount"
  value       = module.hive_pod_irsa.iam_role_arn
}

output "codebuild_role_arn" {
  description = "IAM role ARN to assign to the CodeBuild EKS project"
  value       = aws_iam_role.codebuild_eks.arn
}

output "configure_kubectl" {
  description = "Run this command to configure kubectl after apply"
  value       = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${var.region}"
}
