resource "aws_cloudwatch_log_group" "app" {
  name              = "/ai-sre/app"
  retention_in_days = 7
}

variable "alarm_email" {
  type = string
}

resource "aws_sns_topic" "alarms" {
  name = "ai-sre-alarms"
}

resource "aws_sns_topic_subscription" "email" {
  endpoint  = var.alarm_email
  protocol  = "email"
  topic_arn = aws_sns_topic.alarms.arn
}









