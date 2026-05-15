output "bastion_instance_id" {
  description = "Instance ID — use this with aws ssm start-session --target"
  value       = aws_instance.bastion.id
}

output "bastion_private_ip" {
  description = "Private IP of the bastion inside the VPC"
  value       = aws_instance.bastion.private_ip
}

output "bastion_public_ip" {
  description = "Public IP — only needed for emergency SSH if port 22 is temporarily opened"
  value       = aws_instance.bastion.public_ip
}

output "bastion_role_arn" {
  description = "ARN of the bastion IAM role — add this to your EKS aws-auth ConfigMap"
  value       = aws_iam_role.bastion.arn
}

output "bastion_security_group_id" {
  description = "Security group ID of the bastion"
  value       = aws_security_group.bastion.id
}

output "ssm_connect_command" {
  description = "Command to start an SSM session on the bastion"
  value       = "aws ssm start-session --target ${aws_instance.bastion.id} --region ${var.aws_region} --profile YOUR_AWS_PROFILE"
}

output "aws_auth_entry" {
  description = "Add this block to your EKS aws-auth ConfigMap mapRoles section"
  value       = <<-EOT
    - rolearn: ${aws_iam_role.bastion.arn}
      username: ${var.environment}-bastion
      groups:
        - system:masters
  EOT
}

output "session_log_group" {
  description = "CloudWatch Log Group where all SSM session transcripts are stored"
  value       = aws_cloudwatch_log_group.ssm_sessions.name
}

output "view_session_logs_command" {
  description = "Command to tail recent SSM session logs"
  value       = "aws logs tail ${aws_cloudwatch_log_group.ssm_sessions.name} --follow --region ${var.aws_region}"
}
