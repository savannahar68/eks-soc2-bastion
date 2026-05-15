# Terraform — EKS SSM Bastion

Creates an SSM bastion for private kubectl access to an EKS cluster. See the blog post for full context.

## What this creates

- IAM role (`production-bastion-role`) with `AmazonSSMManagedInstanceCore` and scoped `eks:DescribeCluster`
- IAM instance profile
- Security group with zero inbound rules
- Inbound rule on the EKS cluster security group (TCP 443 from bastion SG)
- EC2 instance (Amazon Linux 2023, t3.micro by default)
- User data script that:
  - Installs kubectl and configures kubeconfig on first boot
  - Installs and enables `dnf-automatic` for automatic security-only OS patches
  - Enables `auditd` with rules to log every command executed on the machine
- CloudWatch Log Group (`/ssm/sessions/<environment>-bastion`) for SSM session transcripts
- SSM Session Manager preferences that stream full session content to CloudWatch
- IAM policy allowing the bastion to write session logs to CloudWatch

## What you do manually after apply

Add the bastion role to the EKS aws-auth ConfigMap. The `aws_auth_entry` output gives you the exact block to paste:

```bash
terraform output aws_auth_entry
kubectl edit configmap aws-auth -n kube-system
```

Then disable the EKS public endpoint:

```bash
aws eks update-cluster-config \
  --name YOUR_CLUSTER \
  --region us-east-1 \
  --resources-vpc-config endpointPublicAccess=false,endpointPrivateAccess=true
```

## Usage

```bash
cp terraform.tfvars.example terraform.tfvars
# edit terraform.tfvars with your values

terraform init
terraform plan
terraform apply
```

After apply, get the connect command:

```bash
terraform output ssm_connect_command
```

## Requirements

- Terraform >= 1.0
- AWS provider >= 5.0
- The EKS cluster must already exist
- The public subnet must have a route to the internet (for SSM agent outbound)
