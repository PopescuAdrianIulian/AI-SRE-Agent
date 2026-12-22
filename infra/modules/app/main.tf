

resource "aws_dynamodb_table" "app" {
  name         = var.name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }
}

resource "aws_lb" "this" {
  name               = var.name
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = var.subnet_ids
}

resource "aws_lb_target_group" "app" {
  name                 = var.name
  port                 = 8080
  protocol             = "HTTP"
  vpc_id               = var.vpc_id
  deregistration_delay = 30

  health_check {
    path                = "/health"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

output "url" {
  value = "http://${aws_lb.this.dns_name}"
}

data "aws_region" "current" {}

data "aws_ssm_parameter" "ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

resource "aws_launch_template" "app" {
  name                   = var.name
  image_id               = data.aws_ssm_parameter.ami.insecure_value
  instance_type          = "t4g.micro"
  vpc_security_group_ids = [aws_security_group.app.id]

  iam_instance_profile {
    name = var.instance_profile
  }

  credit_specification {
    cpu_credits = "unlimited"
  }
  monitoring {
    enabled = true
  }

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 8
      volume_type = "gp3"
      encrypted   = true
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = var.name, Project = "ai-sre" }
  }

  user_data = base64encode(templatefile("${path.module}/user_data.sh", {
    region     = data.aws_region.current.region
    repository = var.image_repository
    tag        = var.image_tag
    table      = aws_dynamodb_table.app.name
  }))
}

resource "aws_autoscaling_group" "app" {
  max_size                         = 4
  min_size                         = 2
  name                             = var.name
  desired_capacity                 = 2
  vpc_zone_identifier              = var.subnet_ids
  target_group_arns                = [aws_lb_target_group.app.arn]
  health_check_type                = "ELB"
  health_check_grace_period        = 300
  wait_for_elb_capacity            = 2
  ignore_failed_scaling_activities = true

  launch_template {
    id      = aws_launch_template.app.id
    version = aws_launch_template.app.latest_version
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
    }
  }

  depends_on = [
    aws_lb_listener.http,
    aws_vpc_security_group_egress_rule.app_https,
    aws_vpc_security_group_ingress_rule.app_from_alb,
    aws_vpc_security_group_egress_rule.alb_to_app,
  ]
}