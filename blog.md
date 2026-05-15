# Your EKS Public Endpoint Is Probably Open to the World — Here's How We Fixed It for SOC 2

We were going through our SOC 2 audit and Vanta flagged something I honestly hadn't thought twice about:

> *"This test verifies if AWS EKS clusters with public endpoint access enabled restrict access by setting specific CIDR blocks and do not allow traffic from all IP addresses (0.0.0.0/0 or ::0/0)."*

Sure enough, our production EKS cluster had `publicAccessCidrs: ["0.0.0.0/0"]`. Anyone on the internet with valid AWS credentials could hit our Kubernetes API endpoint. Not a great look for a SOC 2 audit.

This post is about how we fixed it — what the options were, what we chose, and exactly how we did it including the Terraform.

---

## What the finding actually means

When you create an EKS cluster, by default AWS turns on public endpoint access so you can run `kubectl` commands from your laptop. The endpoint looks like this:

```
https://C44D5C60D34381F*************.gr7.us-east-1.eks.amazonaws.com
```

With `0.0.0.0/0`, that URL is reachable from anywhere on the internet. The only thing protecting it is your IAM credentials. SOC 2 wants more than that — it wants network-level restriction so that even if credentials were somehow compromised, the attacker couldn't reach the API from an arbitrary IP.

AWS lets you set `publicAccessCidrs` to a list of specific IPs or CIDR ranges. Only those IPs can reach the public endpoint. Everything else gets a connection timeout.

---

## The options we considered

**Option 1: Restrict public endpoint to office/VPN IPs**

Simple in theory. Add your office IP and VPN egress IP to `publicAccessCidrs`. Problem: our team is fully remote with dynamic IPs. Managing a list of ever-changing IPs is operational overhead we didn't want.

**Option 2: Turn off the public endpoint entirely**

EKS has both a public endpoint and a private endpoint. The private endpoint is only reachable from inside the VPC. If we turned off the public endpoint, kubectl would only work from inside the VPC — from an EC2 instance, a pod, or a VPN. Clean security story, but we'd need something inside the VPC for the team to run kubectl from.

**Option 3: Tailscale or Headscale mesh VPN**

Tailscale is a mesh VPN built on WireGuard. You install the Tailscale agent on each team member's laptop and on an EC2 inside the VPC. Once connected, every device gets a stable private IP on a virtual network (`100.x.x.x`). Team members kubectl directly from their laptop through the Tailscale tunnel to the EKS private endpoint — no bastion shell needed.

Headscale is the self-hosted open source version of Tailscale's coordination server. You run it yourself instead of using Tailscale's cloud service, which some teams prefer for compliance reasons.

This is genuinely a great option if:
- Your team already uses Tailscale for other things
- You want developers to run kubectl from their local machine (not a bastion shell)
- You're comfortable managing another piece of infrastructure (the Tailscale/Headscale node inside the VPC)

The tradeoff: you now have one more agent running on every developer's laptop and one more EC2 to maintain. Access revocation requires removing someone from the Tailscale ACL, not just revoking their AWS SSO access. For a team that's already AWS-native with IAM Identity Center, that's a parallel access control system to keep in sync.

**Option 4: SSM bastion inside the VPC (what we chose)**

Set up a small EC2 instance inside the production VPC. Disable the EKS public endpoint. Team members connect to the EC2 via AWS Systems Manager Session Manager — no open ports, no SSH keys, pure IAM authentication — and run kubectl from there.

This is the approach we went with and I'll explain why below.

---

## Why SSM over Tailscale and a traditional SSH bastion

A traditional SSH bastion means an EC2 with port 22 open to specific IPs. It works but has problems:

- SSH keys to distribute and rotate across every team member
- Port 22 is an open inbound port — one misconfigured rule and it's exposed to the world
- No built-in audit log of what commands were run inside the session

**Tailscale** is a better option than SSH, but it has its own overhead:

- Agent installed on every developer laptop and a node inside the VPC
- Access control is managed in Tailscale ACLs, separate from your AWS IAM/SSO setup — two systems to keep in sync
- If someone leaves the company, you revoke their AWS SSO access but have to remember to also remove them from Tailscale
- For a Headscale self-hosted setup, you're now maintaining that coordination server too

**SSM** is the right call when your team is already AWS-native:

- Zero inbound ports on the bastion EC2
- Authentication is your existing AWS SSO identity — revoke SSO access and bastion access is gone automatically, no separate system
- Every session logged in CloudTrail with IAM identity, session ID, start/end time — exactly what SOC 2 auditors ask for
- Nothing new to install on developer laptops except a small CLI plugin

```
Team member's laptop ──HTTPS──► AWS SSM Service ◄──HTTPS── SSM Agent on EC2
                                       │
                              session proxied through
```

The EC2 has **zero inbound ports open** — not even port 22. The only traffic is the SSM agent calling out.

---

## What we built

Here's the full picture of what we set up:

```
Team member (infino-prod SSO)
         │
         │  aws ssm start-session
         ▼
   AWS SSM Service
         │
         │  proxied shell session
         ▼
  production-bastion (t3.micro)
  subnet: production-subnet-public-1a
  SG: zero inbound rules
         │
         │  kubectl (private endpoint, port 443)
         ▼
  EKS private endpoint (172.23.x.x:443)
         │
         ▼
  production-eks-cluster
```

The bastion sits in the public subnet (for outbound internet to reach SSM endpoints via NAT), has the `production-bastion-role` IAM role attached, and its security group has no inbound rules. The only traffic is the SSM agent calling out on 443.

The EKS cluster security group has one new inbound rule: TCP 443 from the bastion's security group. That's the only path to the Kubernetes API.

---

## Step-by-step: what we did

### Step 1: Create the ProdSSMPolicy

Team members needed permission to start SSM sessions. We created a customer-managed IAM policy called `ProdSSMPolicy` and attached it to our `ProdClusterAdminAccess` IAM Identity Center permission set.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "SSMSessionOnly",
      "Effect": "Allow",
      "Action": [
        "ssm:StartSession",
        "ssm:TerminateSession",
        "ssm:DescribeSessions",
        "ssm:GetConnectionStatus",
        "ssm:DescribeInstanceInformation"
      ],
      "Resource": "*"
    }
  ]
}
```

We deliberately did not use `AmazonSSMFullAccess` — that includes `ssm:SendCommand` which lets you run arbitrary commands on any EC2, and `ssm:PutParameter` which can write to Parameter Store. We only needed session access.

### Step 2: Create the bastion IAM role

The bastion EC2 needs its own IAM role — not for team members, but for the EC2 itself so the SSM agent can register with the SSM service and so it can set up the kubeconfig.

We created a role called `production-bastion-role` with:
- `AmazonSSMManagedInstanceCore` (AWS managed) — lets the SSM agent register and accept sessions
- A small inline policy for `eks:DescribeCluster` scoped to exactly the production cluster

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "EKSDescribeOnly",
      "Effect": "Allow",
      "Action": ["eks:DescribeCluster"],
      "Resource": "arn:aws:eks:us-east-1:ACCOUNT_ID:cluster/production-eks-cluster"
    }
  ]
}
```

### Step 3: Launch the EC2

- AMI: Amazon Linux 2023 (SSM agent pre-installed, no manual setup needed)
- Instance type: t3.micro (the bastion does nothing except proxy sessions and run kubectl)
- Subnet: production-subnet-public-1a
- Security group: zero inbound rules, all outbound on 443
- IAM instance profile: `production-bastion-role`
- Key pair: attached but port 22 kept closed — emergency access only if SSM ever fails
- IMDSv2 required, hop limit 2

### Step 4: Add the bastion role to the EKS aws-auth ConfigMap

EKS uses the `aws-auth` ConfigMap to map IAM roles to Kubernetes RBAC groups. By default only the cluster creator has implicit access. For the bastion role to run kubectl, we added it:

```yaml
- rolearn: arn:aws:iam::ACCOUNT_ID:role/production-bastion-role
  username: production-bastion
  groups:
    - system:masters
```

### Step 5: Add 443 inbound rule to EKS cluster security group

The EKS private endpoint is protected by the cluster security group. We added one inbound rule: TCP 443 from the bastion's security group. Nothing else.

### Step 6: Install kubectl on the bastion (one-time)

```bash
# SSM into the bastion
aws ssm start-session --target INSTANCE_ID --region us-east-1 --profile infino-prod

# Install kubectl
curl -o /tmp/kubectl -L "https://dl.k8s.io/release/$(curl -Ls https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
chmod +x /tmp/kubectl
sudo mv /tmp/kubectl /usr/local/bin/kubectl

# Set up kubeconfig — uses the instance role automatically, no credentials needed
aws eks update-kubeconfig --region us-east-1 --name production-eks-cluster

# Verify
kubectl get nodes
```

### Step 7: Disable the EKS public endpoint

With the bastion working, we turned off public endpoint access:

```bash
aws eks update-cluster-config \
  --name production-eks-cluster \
  --region us-east-1 \
  --resources-vpc-config endpointPublicAccess=false,endpointPrivateAccess=true
```

Vanta re-ran the check. Pass.

---

## How the team connects now

One-time setup on each laptop:

```bash
brew install --cask session-manager-plugin
```

Daily usage:

```bash
# Login (if SSO session expired)
aws sso login --profile infino-prod

# Open a shell on the bastion
aws ssm start-session \
  --target i-INSTANCE_ID_HERE \
  --region us-east-1 \
  --profile infino-prod

# kubectl works immediately
kubectl get pods -n infino-core
```

---

## Keeping the bastion secure over time

Setting up the bastion is the easy part. The harder part is not letting it drift into an insecure state over time. A bastion that isn't maintained is itself a liability — if an OS vulnerability goes unpatched for months, you've traded one security gap for another.

Two things we added to handle this automatically.

### Automatic security updates

Amazon Linux 2023 uses `dnf-automatic` for unattended updates. We configure it to apply only security updates — not every package upgrade — so we're not risking surprise breakage from a minor version bump while still patching CVEs automatically.

This runs daily via a systemd timer. It patches the OS without any human intervention and logs what it applied to `/var/log/dnf.log`.

The configuration is in the user data script (and in the Terraform). Key settings:

```ini
upgrade_type = security   # only security updates, not all updates
apply_updates = yes       # actually apply them, not just download
```

### Command logging

CloudTrail already tells you *who* connected to the bastion and *when*. But it doesn't tell you *what they did* inside the session — and that's what actually matters for an audit trail.

We set up two layers:

**Layer 1 — SSM Session Manager logs to CloudWatch**

AWS SSM can stream the full content of every session (every command typed, every output) to a CloudWatch Log Group. This happens at the infrastructure level — the user on the bastion has no way to disable or tamper with it. Even if someone does `unset HISTFILE` or clears their bash history, the session content is already streamed to CloudWatch.

Every session creates a log stream named `SessionId/instanceId` with a full transcript.

**Layer 2 — auditd on the EC2**

`auditd` is the Linux kernel audit daemon. It hooks into the kernel's `execve` syscall and logs every command executed on the machine — with the user, timestamp, working directory, and full arguments. This gives you a local record on the EC2 itself, separate from CloudWatch, as a belt-and-suspenders.

```bash
# View recent commands run on the bastion
sudo ausearch -sc execve --start recent
```

Combined, you get: CloudWatch has the session transcript (what was typed and what the output was), and auditd has every syscall-level execution event. For a SOC 2 auditor asking "show me an access log for your production cluster," you have more than enough.

---

## The Terraform

We've open-sourced the Terraform for this setup — [github.com/savannahar68/eks-soc2-bastion](https://github.com/savannahar68/eks-soc2-bastion). It creates:

- The bastion IAM role and instance profile
- The security group (zero inbound)
- The EC2 instance with user data that sets up kubectl, automatic security updates, and auditd
- The inbound rule on the EKS cluster security group
- CloudWatch Log Group for SSM session logs
- SSM Session Manager preferences configured to stream all sessions to CloudWatch
- IAM permissions on the bastion role to write session logs

What it does NOT manage (intentional):
- The aws-auth ConfigMap — we manage that separately via kubectl to avoid Terraform holding Kubernetes state
- Disabling the public endpoint — one-time operation, do it manually or add to your existing EKS Terraform module

---

## What this gets you for SOC 2

**EKS API reachable from internet**
Before: Yes (0.0.0.0/0) → SSH Bastion: No → Tailscale: No → SSM Bastion: No

**Open inbound ports on jump host**
Before: N/A → SSH Bastion: Port 22 → Tailscale: None → SSM Bastion: None

**Credential distribution**
Before: AWS SSO only → SSH Bastion: SSH keys per developer → Tailscale: Tailscale per device → SSM Bastion: AWS SSO only

**Access revocation is automatic**
Before: Partial → SSH Bastion: No (keys linger) → Tailscale: No (separate ACL) → SSM Bastion: Yes — revoke SSO, done

**Audit trail of sessions**
Before: None → SSH Bastion: None (unless you configure it) → Tailscale: Tailscale logs → SSM Bastion: CloudTrail + full CloudWatch transcript

**Command-level audit log**
Before: None → SSH Bastion: None → Tailscale: None → SSM Bastion: auditd + SSM session streaming

**OS patching**
Before: Manual → SSH Bastion: Manual → Tailscale: Manual → SSM Bastion: Automatic (dnf-automatic, security only)

**Extra infra to maintain**
Before: None → SSH Bastion: None → Tailscale: Tailscale/Headscale node → SSM Bastion: None

**Developer laptop setup**
Before: AWS CLI → SSH Bastion: SSH client + key → Tailscale: Tailscale agent → SSM Bastion: one brew install

The Vanta check passes, and honestly the setup is better than what most teams run even without a compliance requirement pushing them toward it.
