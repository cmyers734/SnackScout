# SnackScout on AWS: one small always-on server (EC2) at https://snackscout.salinerobotics.com,
# running the container image GitHub Actions builds. The server never pulls code from git.
#
# What this makes (all tagged app=snackscout):
#   - an ECR repository "snackscout" for the image (keeps the newest 15)
#   - an Ubuntu 24.04 ARM server (t4g.small, 30 GB disk) with a fixed public IP, running Docker
#   - a firewall that allows only web traffic (80/443); no SSH, admin access is through SSM Session Manager
#   - the DNS record snackscout.salinerobotics.com -> that IP (Caddy on the server gets the https certificate)
#   - daily disk snapshots, kept 7 days (the notes database lives on that disk)
#   - a GitHub Actions role, usable only from the prod branch of var.github_repo, that can push to that ECR
#     repository and run commands on this one server
#
# Secrets are NOT in Terraform. Before the first apply, put them in SSM Parameter Store (see DEPLOY-AWS.md).
#
#   cd deploy/aws && terraform init && terraform apply
# State is local (terraform.tfstate here, gitignored).

terraform {
  required_version = ">= 1.9"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.80"
    }
  }
}

variable "profile" {
  type    = string
  default = "saline-robotics"
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "domain" {
  type    = string
  default = "snackscout.salinerobotics.com"
}

variable "zone_name" {
  type    = string
  default = "salinerobotics.com"
}

variable "instance_type" {
  type    = string
  default = "t4g.small" # 2 vCPU, 2 GB (+2 GB swap). About $12/month.
}

# The GitHub repo allowed to deploy. Override in terraform.tfvars (gitignored) to test from another repo.
variable "github_repo" {
  type    = string
  default = "kieran-snack/SnackScout"
}

# How GitHub names the repo in its sign-in token. Newer repos use an "immutable" form with the owner and
# repo ids, e.g. repo:owner@123/SnackScout@456. Find it with:
#   gh api repos/OWNER/REPO/actions/oidc/customization/sub --jq .sub_claim_prefix
# Leave empty for the classic form, repo:<github_repo>.
variable "github_sub_prefix" {
  type    = string
  default = ""
}

# Pushing to this branch deploys. Only workflow runs on it can use the deploy role.
variable "deploy_branch" {
  type    = string
  default = "prod"
}

# Set to true if this AWS account already has the GitHub OIDC provider (another stack made it).
variable "github_oidc_exists" {
  type    = bool
  default = false
}

provider "aws" {
  profile = var.profile
  region  = var.region
  default_tags {
    tags = { app = "snackscout" }
  }
}

data "aws_caller_identity" "me" {}

# ---------------- network ----------------

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

resource "aws_security_group" "web" {
  name        = "snackscout-web"
  description = "SnackScout: http/https in, anything out"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description      = "http (redirect to https, and the Lets Encrypt check)"
    from_port        = 80
    to_port          = 80
    protocol         = "tcp"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
  }
  ingress {
    description      = "https"
    from_port        = 443
    to_port          = 443
    protocol         = "tcp"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
  }
  egress {
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
  }
}

# ---------------- container registry ----------------

resource "aws_ecr_repository" "app" {
  name                 = "snackscout"
  image_tag_mutability = "MUTABLE" # "latest" moves; every deploy also pushes an immutable git-sha tag
  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the newest 15 images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 15 }
      action       = { type = "expire" }
    }]
  })
}

# ---------------- server role (SSM agent + read its own secrets) ----------------

resource "aws_iam_role" "server" {
  name = "snackscout-server"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "server_ssm" {
  role       = aws_iam_role.server.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "server_params" {
  name = "read-snackscout-params"
  role = aws_iam_role.server.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
      Resource = "arn:aws:ssm:${var.region}:${data.aws_caller_identity.me.account_id}:parameter/snackscout/*"
    }]
  })
}

# App logs: the container's output (everything SnackScout prints) goes to this CloudWatch log group,
# one stream per container start. It also stays in the server's journal (journalctl -u snackscout).
resource "aws_cloudwatch_log_group" "app" {
  name              = "/snackscout/app"
  retention_in_days = 30
}

resource "aws_iam_role_policy" "server_logs" {
  name = "write-snackscout-logs"
  role = aws_iam_role.server.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.app.arn}:*"
    }]
  })
}

resource "aws_iam_role_policy" "server_ecr" {
  name = "pull-snackscout-image"
  role = aws_iam_role.server.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"]
        Resource = aws_ecr_repository.app.arn
      },
    ]
  })
}

resource "aws_iam_instance_profile" "server" {
  name = "snackscout-server"
  role = aws_iam_role.server.name
}

# ---------------- the server ----------------

data "aws_ssm_parameter" "ubuntu_arm64" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id"
}

resource "aws_instance" "server" {
  ami                    = data.aws_ssm_parameter.ubuntu_arm64.value
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [aws_security_group.web.id]
  iam_instance_profile   = aws_iam_instance_profile.server.name

  metadata_options {
    http_tokens = "required" # IMDSv2 only
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
    encrypted   = true
    tags        = { Name = "snackscout", snapshot = "daily" }
  }

  user_data = templatefile("${path.module}/user-data.sh", {
    domain    = var.domain
    region    = var.region
    ecr_repo  = aws_ecr_repository.app.repository_url
    log_group = aws_cloudwatch_log_group.app.name
  })

  tags = { Name = "snackscout" }

  lifecycle {
    # A new Ubuntu image (or a user-data edit) must never replace the server and its notes database.
    ignore_changes = [ami, user_data]
  }
}

resource "aws_eip" "server" {
  domain   = "vpc"
  instance = aws_instance.server.id
  tags     = { Name = "snackscout" }
}

data "aws_route53_zone" "main" {
  name = var.zone_name
}

resource "aws_route53_record" "scout" {
  zone_id = data.aws_route53_zone.main.zone_id
  name    = var.domain
  type    = "A"
  ttl     = 300
  records = [aws_eip.server.public_ip]
}

# ---------------- daily snapshots ----------------

resource "aws_iam_role" "dlm" {
  name = "snackscout-dlm"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "dlm.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "dlm" {
  role       = aws_iam_role.dlm.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSDataLifecycleManagerServiceRole"
}

resource "aws_dlm_lifecycle_policy" "daily" {
  description        = "SnackScout daily disk snapshots"
  execution_role_arn = aws_iam_role.dlm.arn
  state              = "ENABLED"

  policy_details {
    resource_types = ["VOLUME"]
    target_tags    = { snapshot = "daily" }

    schedule {
      name = "daily-7"
      create_rule {
        interval      = 24
        interval_unit = "HOURS"
        times         = ["09:00"] # UTC, early morning in the US
      }
      retain_rule {
        count = 7
      }
      copy_tags = true
    }
  }
}

# ---------------- GitHub Actions deploy role ----------------
# Only workflow runs on var.deploy_branch of var.github_repo can assume it. It can push images to the
# snackscout ECR repository, and run shell commands (AWS-RunShellScript) on this one server.

resource "aws_iam_openid_connect_provider" "github" {
  count           = var.github_oidc_exists ? 0 : 1
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1", "1c58a3a8518e8759bf075b76b750d4f2df264fcd"]
}

locals {
  github_sub      = "${coalesce(var.github_sub_prefix, "repo:${var.github_repo}")}:ref:refs/heads/${var.deploy_branch}"
  github_oidc_arn = "arn:aws:iam::${data.aws_caller_identity.me.account_id}:oidc-provider/token.actions.githubusercontent.com"
}

resource "aws_iam_role" "deploy" {
  name = "snackscout-github-deploy"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.github_oidc_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = local.github_sub
        }
      }
    }]
  })
  depends_on = [aws_iam_openid_connect_provider.github]
}

resource "aws_iam_role_policy" "deploy" {
  name = "push-image-and-deploy-snackscout"
  role = aws_iam_role.deploy.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer",
          "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage",
        ]
        Resource = aws_ecr_repository.app.arn
      },
      {
        Effect = "Allow"
        Action = "ssm:SendCommand"
        Resource = [
          aws_instance.server.arn,
          "arn:aws:ssm:${var.region}::document/AWS-RunShellScript",
        ]
      },
      {
        Effect   = "Allow"
        Action   = ["ssm:GetCommandInvocation", "ssm:ListCommandInvocations"]
        Resource = "*"
      },
    ]
  })
}

# ---------------- outputs ----------------

output "url" {
  value = "https://${var.domain}"
}

output "public_ip" {
  value = aws_eip.server.public_ip
}

output "instance_id" {
  value = aws_instance.server.id
}

output "log_group" {
  value = aws_cloudwatch_log_group.app.name
}

output "ecr_repository" {
  value = aws_ecr_repository.app.repository_url
}

output "deploy_role_arn" {
  description = "Put this in the GitHub repo as the AWS_DEPLOY_ROLE_ARN variable."
  value       = aws_iam_role.deploy.arn
}
