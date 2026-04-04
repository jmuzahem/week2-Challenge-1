############################################################
# PROVIDER
# - Terraform uses this to know which AWS account/region to use.
# - Every AWS resource below implicitly depends on this provider.
############################################################
provider "aws" {
  region  = var.region
  profile = "hashi_aws"
}

############################################################
# 1) VPC (FOUNDATION)
# - This module is the "network base layer".
# - It creates the VPC + public/private subnets.
# - If NAT is enabled, it also creates NAT Gateway + route tables.
#
# OUTPUTS we use later:
# - module.vpc.vpc_id            -> used by security groups + target group
# - module.vpc.public_subnets    -> used by ALB (must be public)
# - module.vpc.private_subnets   -> used by EC2 (must be private)
#
# DEPENDENCY NOTE:
# - Everything else needs the VPC ID and/or subnet IDs produced here.
############################################################
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "5.1.2"

  # Naming + CIDR are the core identity of the VPC
  name = var.vpc_name
  cidr = var.vpc_cidr

  # Multi-AZ networking layout
  azs             = var.vpc_azs
  private_subnets = var.vpc_private_subnets
  public_subnets  = var.vpc_public_subnets

  # NAT is required for private subnet instances to access the internet OUTBOUND
  # (Example: yum/dnf install nginx during bootstrapping).
  # Without NAT: user_data installs would fail unless you used VPC endpoints or baked AMIs.
  enable_nat_gateway = var.vpc_enable_nat_gateway

  # Tagging for cost tracking / ownership / cleanup
  tags = var.vpc_tags
}

############################################################
# 2) SECURITY GROUPS (NETWORK ACCESS CONTROL)
# Security groups are stateful firewalls for ENIs (network interfaces).
# We use TWO security groups to enforce the core requirement:
# - ALB is public and accepts Internet traffic on 80
# - EC2 is private and accepts traffic ONLY from the ALB (not from the Internet)
#
# DEPENDENCY NOTE:
# - Both security groups depend on module.vpc.vpc_id
############################################################

############################################################
# 2a) ALB SECURITY GROUP
# - Inbound: allow HTTP 80 from anywhere (Internet users)
# - Outbound: allow all (ALB must be able to talk to targets)
#
# RELATIONSHIP:
# - Attached to aws_lb.alb
############################################################
resource "aws_security_group" "alb_sg" {
  name        = "${var.vpc_name}-alb-sg"
  description = "Allow HTTP from Internet to ALB"
  vpc_id      = module.vpc.vpc_id

  # Internet -> ALB :80
  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # ALB -> Targets (EC2) and health checks, etc.
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = var.vpc_tags
}

############################################################
# 2b) WEB (EC2) SECURITY GROUP
# - Inbound: allow HTTP 80 ONLY from the ALB security group
# - Outbound: allow all (actual internet access from the instance is via NAT routing)
#
# KEY SECURITY IDEA:
# - We do NOT allow 0.0.0.0/0 inbound to EC2.
# - This guarantees EC2 is reachable ONLY through the ALB.
#
# RELATIONSHIP:
# - Attached to aws_instance.web
# - References aws_security_group.alb_sg.id (dependency)
############################################################
resource "aws_security_group" "web_sg" {
  name        = "${var.vpc_name}-web-sg"
  description = "Allow HTTP from ALB only"
  vpc_id      = module.vpc.vpc_id

  # ALB -> EC2 :80 only
  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"

    # IMPORTANT: only traffic that comes from the ALB SG is allowed
    security_groups = [aws_security_group.alb_sg.id]
  }

  # EC2 -> anywhere (updates/downloads go out through NAT)
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = var.vpc_tags
}

############################################################
# 3) LOAD BALANCER LAYER (PUBLIC ENTRYPOINT)
# This is the "front door" to the application.
#
# Components:
# - aws_lb.alb            : internet-facing load balancer in PUBLIC subnets
# - aws_lb_target_group   : defines backend destination (port/protocol/health checks)
# - aws_lb_listener       : tells ALB to listen on 80 and forward to TG
#
# DEPENDENCY NOTE:
# - ALB depends on: public subnets + alb_sg
# - Target group depends on: VPC ID
# - Listener depends on: ALB + target group
############################################################

############################################################
# 3a) APPLICATION LOAD BALANCER (ALB)
# - Must be in PUBLIC subnets to be reachable from the Internet.
# - Uses alb_sg to allow inbound HTTP.
#
# TRAFFIC:
# Internet -> ALB -> Target Group -> EC2 (private)
############################################################
resource "aws_lb" "alb" {
  name               = "${var.vpc_name}-alb"
  load_balancer_type = "application"
  internal           = false

  security_groups = [aws_security_group.alb_sg.id]
  subnets         = module.vpc.public_subnets

  tags = var.vpc_tags
}

############################################################
# 3b) TARGET GROUP
# - Logical group of backends (our EC2 instance).
# - ALB forwards traffic to this group.
# - Health checks decide if the target should receive traffic.
#
# RELATIONSHIP:
# - Listener forwards to this TG
# - TG attachment registers EC2 into this TG
############################################################
resource "aws_lb_target_group" "tg" {
  name     = "${var.vpc_name}-tg"
  port     = 80
  protocol = "HTTP"

  # Target group must belong to the same VPC as the targets (EC2)
  vpc_id = module.vpc.vpc_id

  # Health check path must exist on nginx
  # "/" works because nginx serves index.html at root
  health_check {
    path = "/"
  }

  tags = var.vpc_tags
}

############################################################
# 3c) LISTENER
# - Opens port 80 on the ALB.
# - Default action: forward all traffic to the target group.
#
# RELATIONSHIP:
# - Depends on ALB ARN and TG ARN
############################################################
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.alb.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.tg.arn
  }
}

############################################################
# 4) COMPUTE LAYER (PRIVATE WEBSERVER)
# We launch ONE EC2 instance:
# - in a PRIVATE subnet (no direct Internet inbound)
# - without a public IP
# - with nginx installed via user_data
#
# DEPENDENCY NOTE:
# - EC2 depends on AMI lookup + private subnet + web_sg
############################################################

############################################################
# 4a) AMI LOOKUP
# - Finds the latest Amazon Linux 2023 AMI.
# - This keeps AMI current without hardcoding.
############################################################
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

############################################################
# 4b) EC2 INSTANCE (PRIVATE)
# Key requirements satisfied here:
# - private subnet placement
# - no public IP
# - inbound only from ALB via security group rules
# - nginx installed automatically
#
# OUTBOUND NOTE:
# - If NAT is enabled in the VPC module, the instance can reach the internet
#   for package installs (dnf install nginx).
############################################################
resource "aws_instance" "web" {
  ami           = data.aws_ami.al2023.id
  instance_type = var.instance_type

  # PRIVATE subnet (critical for the challenge requirement)
  subnet_id = module.vpc.private_subnets[0]

  # Only allow inbound from ALB SG (via web_sg)
  vpc_security_group_ids = [aws_security_group.web_sg.id]

  # Enforce no public IP
  associate_public_ip_address = false

  # Bootstrapping: install and start nginx, serve a simple page
  user_data = <<-EOF
              #!/bin/bash
              set -euxo pipefail
              dnf install -y nginx
              systemctl enable nginx
              echo "Hello from private EC2 behind ALB" > /usr/share/nginx/html/index.html
              systemctl start nginx
              EOF

  tags = var.vpc_tags
}

############################################################
# 5) CONNECT EC2 TO THE LOAD BALANCER (REGISTRATION)
# - This is the "wiring" step that makes ALB forward traffic to EC2.
# - It registers the EC2 instance into the target group.
#
# DEPENDENCY NOTE:
# - Depends on both aws_lb_target_group.tg and aws_instance.web
############################################################
resource "aws_lb_target_group_attachment" "attach" {
  target_group_arn = aws_lb_target_group.tg.arn
  target_id        = aws_instance.web.id
  port             = 80
}

############################################################
# 6) OUTPUT (TESTING)
# - After apply, Terraform prints ALB DNS.
# - You test with:
#   curl http://<alb_dns_name>
############################################################
output "alb_dns_name" {
  value = aws_lb.alb.dns_name
}
