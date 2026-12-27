resource "aws_autoscaling_schedule" "night" {
  scheduled_action_name  = "${var.name}-night"
  autoscaling_group_name = aws_autoscaling_group.app.name
  recurrence             = "0 22 * * *"
  time_zone              = "Europe/Bucharest"
  min_size               = 0
  max_size               = -1 # -1 = nu schimba
  desired_capacity       = 0
}

resource "aws_autoscaling_schedule" "morning" {
  scheduled_action_name  = "${var.name}-morning"
  autoscaling_group_name = aws_autoscaling_group.app.name
  recurrence             = "0 8 * * *"
  time_zone              = "Europe/Bucharest"
  min_size               = 2
  max_size               = -1
  desired_capacity       = 2
}