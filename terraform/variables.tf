variable "aws_region" {
  default = "ap-south-1"
}

variable "cluster_name" {
  default = "capstone-eks"
}

variable "db_password" {
  type      = string
  sensitive = true
}

variable "app_role_arn" {
  description = "IAM Role ARN for the app pipeline to access EKS"
  type        = string
}

variable "infra_role_arn" {
  description = "IAM Role ARN for the infra pipeline"
  type        = string
}
