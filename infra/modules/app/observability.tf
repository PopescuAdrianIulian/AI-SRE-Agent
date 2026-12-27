data "aws_caller_identity" "current" {}

locals {
  alarm_topic = "arn:aws:sns:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:ai-sre-alarms"
}

resource "aws_cloudwatch_metric_alarm" "healthy_hosts" {
  alarm_name          = "${var.name}-healthy-hosts"
  alarm_description   = "Mai putin de 2 servere sanatoase"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HealthyHostCount"
  statistic           = "Minimum"
  comparison_operator = "LessThanThreshold"
  threshold           = 2
  period              = 60
  evaluation_periods  = 1
  treat_missing_data  = "breaching"
  alarm_actions       = [local.alarm_topic]
  ok_actions          = [local.alarm_topic]

  dimensions = {
    LoadBalancer = aws_lb.this.arn_suffix
    TargetGroup  = aws_lb_target_group.app.arn_suffix
  }

  depends_on = [aws_autoscaling_group.app]
}

resource "aws_cloudwatch_metric_alarm" "unhealthy_hosts" {
  alarm_name          = "${var.name}-unhealthy-hosts"
  alarm_description   = "Un server nu raspunde la /health"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "UnHealthyHostCount"
  statistic           = "Maximum"
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  period              = 60
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.alarm_topic]
  ok_actions          = [local.alarm_topic]

  dimensions = {
    LoadBalancer = aws_lb.this.arn_suffix
    TargetGroup  = aws_lb_target_group.app.arn_suffix
  }

  depends_on = [aws_autoscaling_group.app]
}


resource "aws_cloudwatch_metric_alarm" "errors" {
  alarm_name          = "${var.name}-5xx"
  alarm_description   = "Aplicatia raspunde cu erori"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_Target_5XX_Count"
  statistic           = "Sum"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 5
  period              = 60
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.alarm_topic]
  ok_actions          = [local.alarm_topic]

  dimensions = {
    LoadBalancer = aws_lb.this.arn_suffix
    TargetGroup  = aws_lb_target_group.app.arn_suffix
  }
}

resource "aws_cloudwatch_metric_alarm" "latency" {
  alarm_name          = "${var.name}-latency"
  alarm_description   = "Aplicatia raspunde greu"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "TargetResponseTime"
  extended_statistic  = "p95"
  comparison_operator = "GreaterThanThreshold"
  threshold           = 1
  period              = 60
  evaluation_periods  = 2
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.alarm_topic]
  ok_actions          = [local.alarm_topic]

  dimensions = {
    LoadBalancer = aws_lb.this.arn_suffix
    TargetGroup  = aws_lb_target_group.app.arn_suffix
  }
}

resource "aws_cloudwatch_metric_alarm" "cpu" {
  alarm_name          = "${var.name}-cpu"
  alarm_description   = "Procesorul unui server e peste 80%"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  statistic           = "Maximum"
  comparison_operator = "GreaterThanThreshold"
  threshold           = 80
  period              = 60
  # 2 minute din ultimele 3: serverul bolnav raporteaza uneori dupa ce se verifica alarma
  evaluation_periods  = 3
  datapoints_to_alarm = 2
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.alarm_topic]
  ok_actions          = [local.alarm_topic]

  dimensions = {
    AutoScalingGroupName = aws_autoscaling_group.app.name
  }
}


locals {
  alb = ["LoadBalancer", aws_lb.this.arn_suffix]
  tg  = concat(local.alb, ["TargetGroup", aws_lb_target_group.app.arn_suffix])

  charts = [
    { title = "Servere", stat = "Minimum", metrics = [
      concat(["AWS/ApplicationELB", "HealthyHostCount"], local.tg),
      concat(["AWS/ApplicationELB", "UnHealthyHostCount"], local.tg, [{ stat = "Maximum" }]),
    ] },
    { title = "Cereri si erori", stat = "Sum", metrics = [
      concat(["AWS/ApplicationELB", "RequestCount"], local.alb),
      concat(["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count"], local.tg),
      concat(["AWS/ApplicationELB", "HTTPCode_ELB_5XX_Count"], local.alb),
    ] },
    { title = "Timp de raspuns (p95)", stat = "p95", metrics = [
      concat(["AWS/ApplicationELB", "TargetResponseTime"], local.tg),
    ] },
    { title = "Procesor (maxim)", stat = "Maximum", metrics = [
      ["AWS/EC2", "CPUUtilization", "AutoScalingGroupName", aws_autoscaling_group.app.name],
    ] },
  ]
}

resource "aws_cloudwatch_dashboard" "app" {
  dashboard_name = var.name
  dashboard_body = jsonencode({
    widgets = [for i, chart in local.charts : {
      type   = "metric"
      width  = 12
      height = 6
      x      = i % 2 * 12
      y      = floor(i / 2) * 6
      properties = merge(chart, {
        region = data.aws_region.current.region
        period = 60
      })
    }]
  })
}