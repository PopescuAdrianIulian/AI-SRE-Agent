resource "aws_cloudwatch_event_rule" "alarm" {
  name        = "ai-sre-alarm"
  description = "O alarma ai-sre-dev a inceput sa sune"

  event_pattern = jsonencode({
    source        = ["aws.cloudwatch"]
    "detail-type" = ["CloudWatch Alarm State Change"]
    detail = {
      alarmName     = ["ai-sre-dev-healthy-hosts", "ai-sre-dev-cpu", "ai-sre-dev-5xx"]
      state         = { value = ["ALARM"] }
      previousState = { value = ["OK"] }
    }
  })
}

data "aws_iam_policy_document" "remediation_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "remediation" {
  name               = "ai-sre-remediation"
  assume_role_policy = data.aws_iam_policy_document.remediation_trust.json
}

data "aws_iam_policy_document" "remediation" {
  statement {
    sid       = "CheckHealth"
    actions   = ["elasticloadbalancing:DescribeTargetGroups", "elasticloadbalancing:DescribeTargetHealth"]
    resources = ["*"]
  }

  statement {
    sid       = "SendEmail"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alarms.arn]
  }

  statement {
    sid = "ReadPlatform"
    actions = [
      "autoscaling:DescribeAutoScalingGroups",
      "cloudwatch:DescribeAlarms",
      "cloudwatch:GetMetricData",
      "ec2:DescribeInstances",
      "ec2:DescribeLaunchTemplates",
      "ec2:DescribeLaunchTemplateVersions",
    ]
    resources = ["*"]
  }

  statement {
    sid = "RepairServers"
    actions = [
      "autoscaling:CancelInstanceRefresh",
      "autoscaling:SetDesiredCapacity",
      "autoscaling:StartInstanceRefresh",
      "autoscaling:TerminateInstanceInAutoScalingGroup",
      "autoscaling:UpdateAutoScalingGroup",
    ]
    resources = ["arn:aws:autoscaling:eu-north-1:${data.aws_caller_identity.current.account_id}:autoScalingGroup:*:autoScalingGroupName/ai-sre-dev"]
  }

  statement {
    sid       = "MoveLoadBalancer"
    actions   = ["elasticloadbalancing:SetSubnets"]
    resources = ["arn:aws:elasticloadbalancing:eu-north-1:${data.aws_caller_identity.current.account_id}:loadbalancer/app/ai-sre-dev/*"]
  }

  # Cerute de AWS ca sa pornim servere din alta versiune de launch template
  statement {
    sid       = "LaunchFromTemplate"
    actions   = ["ec2:RunInstances"]
    resources = ["*"]
    condition {
      test     = "ArnLike"
      variable = "ec2:LaunchTemplate"
      values   = ["arn:aws:ec2:eu-north-1:${data.aws_caller_identity.current.account_id}:launch-template/*"]
    }
  }

  statement {
    sid       = "TagNewServers"
    actions   = ["ec2:CreateTags"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["RunInstances"]
    }
  }

  statement {
    sid       = "PassInstanceRole"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.instance.arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "remediation" {
  name   = "remediation"
  role   = aws_iam_role.remediation.id
  policy = data.aws_iam_policy_document.remediation.json
}

locals {
  sdk         = "arn:aws:states:::aws-sdk"
  check_error = [{ ErrorEquals = ["States.ALL"], Next = "Escalate" }]
  fix_error   = [{ ErrorEquals = ["States.ALL"], Next = "WaitForRepair" }]

  # Noteaza pentru raport ce regula s-a folosit
  rule_used = { for choice in ["leave_zone", "replace_server", "add_server", "wait", "roll_back"] :
    choice => { actions = "{% [$actions, {'by': 'reguli', 'choice': '${choice}', 'reason': 'regula fixa pentru ' & $alarm}] %}" }
  }
}

resource "aws_sfn_state_machine" "remediation" {
  name     = "ai-sre-remediation"
  role_arn = aws_iam_role.remediation.arn

  definition = jsonencode({
    QueryLanguage = "JSONata"
    StartAt       = "Start"
    States = {
      Start = {
        Type = "Pass"
        Assign = {
          alarm      = "{% $states.input.detail.alarmName %}"
          tries      = 0
          rolledBack = false
          wait       = 180
          useAgent   = var.use_agent
          actions    = []
          outcome    = "escaladat"
        }
        Next = "FindTargetGroup"
      }

      # Verificarea
      FindTargetGroup = {
        Type      = "Task"
        Resource  = "${local.sdk}:elasticloadbalancingv2:describeTargetGroups"
        Arguments = { Names = ["ai-sre-dev"] }
        Assign = {
          targetGroup  = "{% $states.result.TargetGroups[0].TargetGroupArn %}"
          loadBalancer = "{% $states.result.TargetGroups[0].LoadBalancerArns[0] %}"
        }
        Catch = local.check_error
        Next  = "CheckHealth"
      }

      CheckHealth = {
        Type      = "Task"
        Resource  = "${local.sdk}:elasticloadbalancingv2:describeTargetHealth"
        Arguments = { TargetGroupArn = "{% $targetGroup %}" }
        Assign = {
          healthy = "{% [$states.result.TargetHealthDescriptions[TargetHealth.State = 'healthy'].Target.Id] %}"
          sick    = "{% [$states.result.TargetHealthDescriptions[TargetHealth.State = 'unhealthy'].Target.Id] %}"
        }
        Catch = local.check_error
        Next  = "CheckAlarm"
      }

      CheckAlarm = {
        Type      = "Task"
        Resource  = "${local.sdk}:cloudwatch:describeAlarms"
        Arguments = { AlarmNames = ["{% $alarm %}"] }
        Assign    = { ringing = "{% $states.result.MetricAlarms[0].StateValue = 'ALARM' %}" }
        Catch     = local.check_error
        Next      = "CheckNight"
      }

      # Noaptea serverele sunt oprite intentionat, deci nu e nimic de reparat
      CheckNight = {
        Type      = "Task"
        Resource  = "${local.sdk}:autoscaling:describeAutoScalingGroups"
        Arguments = { AutoScalingGroupNames = ["ai-sre-dev"] }
        Assign    = { stopped = "{% $states.result.AutoScalingGroups[0].DesiredCapacity = 0 %}" }
        Catch     = local.check_error
        Next      = "Decide"
      }

      # Alege drumul
      Decide = {
        Type = "Choice"
        Choices = [
          { Condition = "{% $stopped %}", Next = "Repaired" },
          { Condition = "{% $count($healthy) >= 2 and $not($ringing) and $tries = 0 %}", Next = "Repaired" },
          { Condition = "{% $count($healthy) >= 2 and $not($ringing) %}", Next = "SaveIncident", Assign = { outcome = "reparat" } },
          { Condition = "{% $tries >= 3 %}", Next = "Escalate" },
          { Condition = "{% $useAgent %}", Next = "AskAgent" },
        ]
        Default = "RulesDecide"
      }

      # AI-ul alege; la orice eroare decid regulile
      AskAgent = {
        Type           = "Task"
        Resource       = "arn:aws:states:::lambda:invoke"
        TimeoutSeconds = 30
        Arguments = {
          FunctionName = aws_lambda_function.agent.arn
          Payload = {
            alarm        = "{% $alarm %}"
            healthy      = "{% $healthy %}"
            targetGroup  = "{% $targetGroup %}"
            loadBalancer = "{% $loadBalancer %}"
            rolledBack   = "{% $rolledBack %}"
            actions      = "{% $actions %}"
          }
        }
        Assign = {
          action  = "{% $states.result.Payload.action %}"
          server  = "{% [$states.result.Payload.server] %}"
          actions = "{% [$states.result.Payload.actions] %}"
        }
        Catch = [{ ErrorEquals = ["States.ALL"], Next = "RulesDecide" }]
        Next  = "AgentDecide"
      }

      # Un server care inca merge e scos abia dupa ce exista al treilea
      AgentDecide = {
        Type = "Choice"
        Choices = [
          { Condition = "{% $action = 'replace_server' and ($count($healthy) >= 3 or $not($server[0].id in $healthy)) %}", Next = "RemoveServer" },
          { Condition = "{% $action in ['replace_server', 'add_server'] %}", Next = "AddServer" },
          { Condition = "{% $action = 'leave_zone' %}", Next = "FindZones" },
          { Condition = "{% $action = 'roll_back' %}", Next = "FindCurrentVersion" },
          { Condition = "{% $action = 'wait' %}", Next = "WaitForRepair" },
        ]
        Default = "Escalate"
      }

      # Regulile fixe din faza 3
      RulesDecide = {
        Type = "Choice"
        Choices = [
          { Condition = "{% $alarm = 'ai-sre-dev-healthy-hosts' %}", Next = "FindOldServers", Assign = local.rule_used["leave_zone"] },
          { Condition = "{% $alarm = 'ai-sre-dev-cpu' and $count($healthy) >= 3 %}", Next = "FindHottestServer", Assign = local.rule_used["replace_server"] },
          { Condition = "{% $alarm = 'ai-sre-dev-cpu' %}", Next = "AddServer", Assign = local.rule_used["add_server"] },
          { Condition = "{% $alarm = 'ai-sre-dev-5xx' and $rolledBack %}", Next = "WaitForRepair", Assign = local.rule_used["wait"] },
          { Condition = "{% $alarm = 'ai-sre-dev-5xx' %}", Next = "FindCurrentVersion", Assign = local.rule_used["roll_back"] },
        ]
        Default = "Escalate"
      }

      # Reparatia 1: server bolnav pe care ASG nu l-a inlocuit.
      # Serverele mai noi de 5 minute le lasam lui ASG.
      FindOldServers = {
        Type      = "Task"
        Resource  = "${local.sdk}:ec2:describeInstances"
        Arguments = { Filters = [{ Name = "tag:aws:autoscaling:groupName", Values = ["ai-sre-dev"] }, { Name = "instance-state-name", Values = ["running"] }] }
        Assign    = { oldServers = "{% [$states.result.Reservations.Instances[$toMillis(LaunchTime) < $millis() - 300000].{'id': InstanceId, 'subnet': SubnetId, 'zone': Placement.AvailabilityZone}] %}" }
        Catch     = local.fix_error
        Next      = "FindSickServer"
      }

      # Cand pica o zona, ALB si ASG vad serverul sanatos; doar traficul zonei scade la 0.
      FindSickServer = {
        Type     = "Task"
        Resource = "${local.sdk}:cloudwatch:getMetricData"
        Arguments = {
          StartTime         = "{% $fromMillis($millis() - 120000) %}"
          EndTime           = "{% $now() %}"
          MetricDataQueries = "{% [$map(['eu-north-1a', 'eu-north-1b', 'eu-north-1c'], function($zone, $i) { {'Id': 'm' & $string($i), 'Label': $zone, 'MetricStat': {'Period': 60, 'Stat': 'Sum', 'Metric': {'Namespace': 'AWS/ApplicationELB', 'MetricName': 'RequestCount', 'Dimensions': [{'Name': 'TargetGroup', 'Value': $split($targetGroup, ':')[5]}, {'Name': 'LoadBalancer', 'Value': $substringAfter($loadBalancer, 'loadbalancer/')}, {'Name': 'AvailabilityZone', 'Value': $zone}]}}} })] %}"
        }
        Assign = { server = "{% ($busy := $states.result.MetricDataResults[$sum(Values) > 0].Label; $total := $sum($states.result.MetricDataResults.Values); [$oldServers[id in $sick or ($total >= 20 and $not(zone in $busy))]]) %}" }
        Catch  = local.fix_error
        Next   = "HasSickServer"
      }

      HasSickServer = {
        Type    = "Choice"
        Choices = [{ Condition = "{% $count($server) > 0 %}", Next = "FindZones" }]
        Default = "WaitForRepair"
      }

      FindZones = {
        Type      = "Task"
        Resource  = "${local.sdk}:autoscaling:describeAutoScalingGroups"
        Arguments = { AutoScalingGroupNames = ["ai-sre-dev"] }
        Assign    = { zones = "{% [$split($states.result.AutoScalingGroups[0].VpcZoneIdentifier, ',')[$ != $server[0].subnet]] %}" }
        Catch     = local.fix_error
        Next      = "LeaveZone"
      }

      LeaveZone = {
        Type      = "Task"
        Resource  = "${local.sdk}:autoscaling:updateAutoScalingGroup"
        Arguments = { AutoScalingGroupName = "ai-sre-dev", VpcZoneIdentifier = "{% $count($zones) > 0 ? $join($zones, ',') : $server[0].subnet %}" }
        Catch     = local.fix_error
        Next      = "MoveLoadBalancer"
      }

      # Altfel load balancerul ramane si in zona picata, iar alarma nu se mai stinge.
      # Are nevoie de cel putin 2 zone; daca nu se poate, inlocuim oricum serverul.
      MoveLoadBalancer = {
        Type      = "Task"
        Resource  = "${local.sdk}:elasticloadbalancingv2:setSubnets"
        Arguments = { LoadBalancerArn = "{% $loadBalancer %}", Subnets = "{% $zones %}" }
        # Metrica alarmei mai arata zona scoasa inca vreo 10 minute, deci asteptam o data mai mult
        Assign = { wait = 900 }
        Catch  = [{ ErrorEquals = ["States.ALL"], Next = "RemoveServer" }]
        Next   = "RemoveServer"
      }

      # Reparatia 2: procesor plin
      AddServer = {
        Type      = "Task"
        Resource  = "${local.sdk}:autoscaling:setDesiredCapacity"
        Arguments = { AutoScalingGroupName = "ai-sre-dev", DesiredCapacity = 3 }
        Catch     = local.fix_error
        Next      = "WaitForRepair"
      }

      FindHottestServer = {
        Type     = "Task"
        Resource = "${local.sdk}:cloudwatch:getMetricData"
        Arguments = {
          StartTime         = "{% $fromMillis($millis() - 300000) %}"
          EndTime           = "{% $now() %}"
          MetricDataQueries = "{% [$map($healthy, function($id, $i) { {'Id': 'm' & $string($i), 'Label': $id, 'MetricStat': {'Period': 60, 'Stat': 'Average', 'Metric': {'Namespace': 'AWS/EC2', 'MetricName': 'CPUUtilization', 'Dimensions': [{'Name': 'InstanceId', 'Value': $id}]}}} })] %}"
        }
        Assign = { server = "{% [$sort($states.result.MetricDataResults[$count(Values) > 0], function($a, $b) { $average($a.Values) < $average($b.Values) })[0].{'id': Label}] %}" }
        Catch  = local.fix_error
        Next   = "RemoveServer"
      }

      # Reparatia 3: erori dupa o versiune noua
      FindCurrentVersion = {
        Type      = "Task"
        Resource  = "${local.sdk}:autoscaling:describeAutoScalingGroups"
        Arguments = { AutoScalingGroupNames = ["ai-sre-dev"] }
        Assign    = { current = "{% $number($states.result.AutoScalingGroups[0].LaunchTemplate.Version) %}" }
        Catch     = local.fix_error
        Next      = "FindPreviousVersion"
      }

      FindPreviousVersion = {
        Type      = "Task"
        Resource  = "${local.sdk}:ec2:describeLaunchTemplateVersions"
        Arguments = { LaunchTemplateName = "ai-sre-dev" }
        Assign = {
          previous     = "{% [$max($states.result.LaunchTemplateVersions[VersionNumber < $current].VersionNumber)] %}"
          recentDeploy = "{% $toMillis($states.result.LaunchTemplateVersions[VersionNumber = $current].CreateTime) > $millis() - 1800000 %}"
        }
        Catch = local.fix_error
        Next  = "CanRollBack"
      }

      CanRollBack = {
        Type = "Choice"
        Choices = [
          { Condition = "{% $count($previous) = 0 %}", Next = "Escalate" },
          { Condition = "{% $recentDeploy and $alarm = 'ai-sre-dev-5xx' %}", Next = "CancelDeploy" },
        ]
        Default = "AskApproval"
      }

      AskApproval = {
        Type           = "Task"
        Resource       = "arn:aws:states:::sns:publish.waitForTaskToken"
        TimeoutSeconds = 1800
        Arguments = {
          TopicArn = aws_sns_topic.alarms.arn
          Subject  = "ai-sre: aprobi revenirea la versiunea veche?"
          Message  = "{% 'Alarma ' & $alarm & ' suna. ' & ($recentDeploy ? 'A fost' : 'Nu a fost') & ' un deploy in ultimele 30 de minute. Deschide linkul ca sa aprobi sau sa refuzi (30 de minute): ${aws_lambda_function_url.approval.function_url}?token=' & $encodeUrlComponent($states.context.Task.Token) %}"
        }
        Catch = local.check_error
        Next  = "CancelDeploy"
      }

      # Da eroare cand nu e niciun deploy in curs; atunci mergem mai departe.
      CancelDeploy = {
        Type      = "Task"
        Resource  = "${local.sdk}:autoscaling:cancelInstanceRefresh"
        Arguments = { AutoScalingGroupName = "ai-sre-dev" }
        Catch     = [{ ErrorEquals = ["States.ALL"], Next = "RollBack" }]
        Next      = "RollBack"
      }

      # Retry: anularea deploy-ului dureaza putin.
      RollBack = {
        Type     = "Task"
        Resource = "${local.sdk}:autoscaling:startInstanceRefresh"
        Arguments = {
          AutoScalingGroupName = "ai-sre-dev"
          DesiredConfiguration = { LaunchTemplate = { LaunchTemplateName = "ai-sre-dev", Version = "{% $string($previous[0]) %}" } }
          Preferences          = { MinHealthyPercentage = 100, MaxHealthyPercentage = 200, InstanceWarmup = 0, SkipMatching = true }
        }
        # Alarma 5xx se stinge abia la vreo 9 minute dupa ultima eroare
        Assign = { rolledBack = true, wait = 900 }
        Retry  = [{ ErrorEquals = ["States.ALL"], IntervalSeconds = 15, MaxAttempts = 8, BackoffRate = 1 }]
        Catch  = local.fix_error
        Next   = "WaitForRepair"
      }

      # Folosit de reparatiile 1 si 2
      RemoveServer = {
        Type     = "Task"
        Resource = "${local.sdk}:autoscaling:terminateInstanceInAutoScalingGroup"
        Arguments = {
          InstanceId                     = "{% $server[0].id %}"
          ShouldDecrementDesiredCapacity = "{% $count($healthy) >= 3 %}"
        }
        Catch = local.fix_error
        Next  = "WaitForRepair"
      }

      WaitForRepair = {
        Type    = "Wait"
        Seconds = "{% $wait %}"
        Assign  = { tries = "{% $tries + 1 %}", wait = 180 }
        Next    = "CheckHealth"
      }

      # Finalul
      Repaired = { Type = "Succeed" }

      Escalate = {
        Type     = "Task"
        Resource = "arn:aws:states:::sns:publish"
        Arguments = {
          TopicArn = aws_sns_topic.alarms.arn
          Subject  = "ai-sre: nu am reusit repararea"
          Message  = "{% 'Alarma ' & $alarm & ' nu s-a rezolvat dupa ' & $string($tries) & ' incercari. Verifica platforma.' %}"
        }
        Next = "SaveIncident"
      }

      SaveIncident = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Arguments = {
          FunctionName = aws_lambda_function.postmortem.arn
          Payload = {
            alarm     = "{% $alarm %}"
            startTime = "{% $states.context.Execution.StartTime %}"
            outcome   = "{% $outcome %}"
            actions   = "{% $actions %}"
          }
        }
        End = true
      }
    }
  })
}

data "aws_iam_policy_document" "eventbridge_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "eventbridge" {
  name               = "ai-sre-eventbridge"
  assume_role_policy = data.aws_iam_policy_document.eventbridge_trust.json
}

data "aws_iam_policy_document" "eventbridge" {
  statement {
    sid       = "StartRemediation"
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.remediation.arn]
  }
}

resource "aws_iam_role_policy" "eventbridge" {
  name   = "start-remediation"
  role   = aws_iam_role.eventbridge.id
  policy = data.aws_iam_policy_document.eventbridge.json
}

resource "aws_cloudwatch_event_target" "remediation" {
  rule     = aws_cloudwatch_event_rule.alarm.name
  arn      = aws_sfn_state_machine.remediation.arn
  role_arn = aws_iam_role.eventbridge.arn
}

# Daca pasii insisi se opresc cu eroare, trimite email; altfel ar cadea in tacere.
resource "aws_cloudwatch_metric_alarm" "remediation_failed" {
  alarm_name          = "ai-sre-remediation-failed"
  alarm_description   = "Repararea automata s-a oprit cu eroare"
  namespace           = "AWS/States"
  metric_name         = "ExecutionsFailed"
  statistic           = "Sum"
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  period              = 60
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms.arn]

  dimensions = {
    StateMachineArn = aws_sfn_state_machine.remediation.arn
  }
}
