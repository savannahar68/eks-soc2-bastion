variable "aws_region" {
  description = "AWS region where the EKS cluster lives"
  type        = string
  default     = "us-east-1"
}

variable "account_id" {
  description = "AWS account ID"
  type        = string
}

variable "eks_cluster_name" {
  description = "Name of the EKS cluster"
  type        = string
}

variable "eks_cluster_security_group_id" {
  description = "The cluster security group ID attached to the EKS control plane (eks-cluster-sg-*)"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID where the bastion will be placed"
  type        = string
}

variable "public_subnet_id" {
  description = "Public subnet ID to place the bastion in"
  type        = string
}

variable "ami_id" {
  description = "Amazon Linux 2023 AMI ID — get latest from AWS console or SSM parameter"
  type        = string
}

variable "instance_type" {
  description = "EC2 instance type for the bastion"
  type        = string
  default     = "t3.micro"
}

variable "key_pair_name" {
  description = "EC2 key pair name for emergency SSH access (port 22 stays closed in SG)"
  type        = string
  default     = null
}

variable "environment" {
  description = "Environment tag value"
  type        = string
  default     = "production"
}

variable "project" {
  description = "Project tag value"
  type        = string
  default     = "YOUR_PROJECT_NAME"
}
