variable "region" {
  description = "AWS region"
  default     = "eu-central-1"
}

variable "account_id" {
  description = "AWS account ID"
  default     = "412265554969"
}

variable "cluster_name" {
  description = "EKS cluster name"
  default     = "hive-cluster"
}

variable "cluster_version" {
  description = "Kubernetes version"
  default     = "1.30"
}

variable "node_instance_type" {
  description = "EC2 instance type for worker nodes"
  default     = "t3.medium"
}

variable "node_min_size" {
  default = 2
}

variable "node_max_size" {
  default = 4
}

variable "node_desired_size" {
  default = 2
}

variable "ecr_repository_name" {
  default = "hive-backend"
}
