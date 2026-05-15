locals {
  tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

resource "aws_iam_role" "bastion" {
  name        = "${var.environment}-bastion-role"
  description = "Role for the ${var.environment} bastion EC2 — SSM access and EKS kubeconfig setup"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })

  tags = local.tags
}

# Lets the SSM agent register and accept sessions — no AWS resource access
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.bastion.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Scoped to exactly the target cluster — only allows reading cluster endpoint/cert for kubeconfig
resource "aws_iam_role_policy" "eks_describe" {
  name = "BastionEKSAccess"
  role = aws_iam_role.bastion.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "EKSDescribeOnly"
        Effect   = "Allow"
        Action   = ["eks:DescribeCluster"]
        Resource = "arn:aws:eks:${var.aws_region}:${var.account_id}:cluster/${var.eks_cluster_name}"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "bastion" {
  name = "${var.environment}-bastion-role"
  role = aws_iam_role.bastion.name
  tags = local.tags
}

resource "aws_security_group" "bastion" {
  name        = "${var.environment}-bastion-sg"
  description = "Bastion security group — no inbound, outbound 443 for SSM"
  vpc_id      = var.vpc_id

  egress {
    description = "HTTPS outbound for SSM agent and kubectl"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.tags, { Name = "${var.environment}-bastion-sg" })
}

resource "aws_security_group_rule" "eks_from_bastion" {
  description              = "Allow bastion to reach EKS private API endpoint"
  type                     = "ingress"
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  security_group_id        = var.eks_cluster_security_group_id
  source_security_group_id = aws_security_group.bastion.id
}

resource "aws_instance" "bastion" {
  ami                         = var.ami_id
  instance_type               = var.instance_type
  subnet_id                   = var.public_subnet_id
  associate_public_ip_address = true
  iam_instance_profile        = aws_iam_instance_profile.bastion.name
  key_name                    = var.key_pair_name

  vpc_security_group_ids = [aws_security_group.bastion.id]

  # IMDSv2 required — matches production node group config
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 8
    encrypted             = true
    delete_on_termination = true
  }

  user_data = <<-EOF
    #!/bin/bash
    set -e

    # ----------------------------------------------------------
    # kubectl
    # ----------------------------------------------------------
    KUBECTL_VERSION=$(aws eks describe-cluster \
      --name ${var.eks_cluster_name} \
      --region ${var.aws_region} \
      --query 'cluster.version' \
      --output text)

    curl -o /tmp/kubectl -L \
      "https://dl.k8s.io/release/v$${KUBECTL_VERSION}.0/bin/linux/amd64/kubectl"
    chmod +x /tmp/kubectl
    mv /tmp/kubectl /usr/local/bin/kubectl

    # Set up kubeconfig for ssm-user (the user SSM sessions run as)
    mkdir -p /home/ssm-user/.kube
    aws eks update-kubeconfig \
      --region ${var.aws_region} \
      --name ${var.eks_cluster_name} \
      --kubeconfig /home/ssm-user/.kube/config
    chown -R ssm-user:ssm-user /home/ssm-user/.kube

    # ----------------------------------------------------------
    # Automatic security updates (security patches only, not all updates)
    # Runs daily via systemd timer, logs to /var/log/dnf.log
    # ----------------------------------------------------------
    dnf install -y dnf-automatic

    sed -i 's/^upgrade_type\s*=.*/upgrade_type = security/' /etc/dnf/automatic.conf
    sed -i 's/^apply_updates\s*=.*/apply_updates = yes/' /etc/dnf/automatic.conf
    sed -i 's/^emit_via\s*=.*/emit_via = stdio/' /etc/dnf/automatic.conf

    systemctl enable --now dnf-automatic.timer

    # ----------------------------------------------------------
    # auditd — kernel-level command audit log
    # Logs every execve syscall (every command run) with user + timestamp
    # View with: sudo ausearch -sc execve --start recent
    # ----------------------------------------------------------
    systemctl enable --now auditd

    # Audit all command executions for 64-bit and 32-bit processes
    cat >> /etc/audit/rules.d/bastion.rules << 'RULES'
    -a always,exit -F arch=b64 -S execve -k commands
    -a always,exit -F arch=b32 -S execve -k commands
    RULES

    augenrules --load
  EOF

  tags = merge(local.tags, { Name = "${var.environment}-bastion" })
}
