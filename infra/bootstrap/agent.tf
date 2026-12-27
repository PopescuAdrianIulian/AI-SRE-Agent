variable "use_agent" {
  type        = bool
  default     = true
  description = "false = doar regulile fixe din faza 3"
}

variable "use_bedrock" {
  type        = bool
  default     = false
  description = "true = modelul din Bedrock; false = acelasi model, direct de la Anthropic"
}

locals {
  model   = var.use_bedrock ? "eu.anthropic.claude-haiku-5-5" : "claude-haiku-5-5"
  account = data.aws_caller_identity.current.account_id
}

resource "aws_dynamodb_table" "incidents" {
  name         = "ai-sre-incidents"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "alarm"
  range_key    = "time"

  attribute {
    name = "alarm"
    type = "S"
  }
  attribute {
    name = "time"
    type = "S"
  }
}

resource "aws_s3_bucket" "postmortems" {
  bucket = "ai-sre-postmortems-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_public_access_block" "postmortems" {
  bucket                  = aws_s3_bucket.postmortems.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Agentul: citeste platforma si intreaba modelul. Nu poate modifica nimic.
data "archive_file" "agent" {
  type        = "zip"
  source_file = "${path.module}/../../runbooks/agent.py"
  output_path = "${path.module}/.terraform/agent.zip"
}

resource "aws_cloudwatch_log_group" "agent" {
  name              = "/aws/lambda/ai-sre-agent"
  retention_in_days = 7
}

resource "aws_iam_role" "agent" {
  name               = "ai-sre-agent"
  assume_role_policy = data.aws_iam_policy_document.approval_trust.json
}

data "aws_iam_policy_document" "agent" {
  statement {
    sid = "ReadPlatform"
    actions = [
      "autoscaling:DescribeAutoScalingGroups",
      "cloudwatch:GetMetricData",
      "ec2:DescribeInstances",
      "ec2:DescribeLaunchTemplateVersions",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "ReadMemory"
    actions   = ["dynamodb:Query"]
    resources = [aws_dynamodb_table.incidents.arn]
  }

  statement {
    sid     = "AskModel"
    actions = [var.use_bedrock ? "bedrock:InvokeModel" : "ssm:GetParameter"]
    resources = var.use_bedrock ? [
      "arn:aws:bedrock:eu-north-1:${local.account}:inference-profile/${local.model}",
      "arn:aws:bedrock:*::foundation-model/anthropic.claude-haiku-5-5",
    ] : ["arn:aws:ssm:eu-north-1:${local.account}:parameter/ai-sre/anthropic-api-key"]
  }

  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.agent.arn}:*"]
  }
}

resource "aws_iam_role_policy" "agent" {
  name   = "agent"
  role   = aws_iam_role.agent.id
  policy = data.aws_iam_policy_document.agent.json
}

# Biblioteca anthropic, instalata separat de codul agentului
data "archive_file" "layer" {
  type        = "zip"
  source_dir  = "${path.module}/.terraform/layer"
  output_path = "${path.module}/.terraform/layer.zip"
}

resource "aws_lambda_layer_version" "anthropic" {
  layer_name               = "ai-sre-anthropic"
  compatible_runtimes      = ["python3.13"]
  compatible_architectures = ["arm64"]
  filename                 = data.archive_file.layer.output_path
  source_code_hash         = data.archive_file.layer.output_base64sha256
}

resource "aws_lambda_function" "agent" {
  function_name    = "ai-sre-agent"
  role             = aws_iam_role.agent.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "agent.handler"
  timeout          = 28
  memory_size      = 1024
  layers           = [aws_lambda_layer_version.anthropic.arn]
  filename         = data.archive_file.agent.output_path
  source_code_hash = data.archive_file.agent.output_base64sha256

  environment {
    variables = { MODEL = local.model }
  }

  depends_on = [aws_cloudwatch_log_group.agent]
}

# Postmortem: scrie raportul in S3 si incidentul in memorie
data "archive_file" "postmortem" {
  type        = "zip"
  source_file = "${path.module}/../../runbooks/postmortem.py"
  output_path = "${path.module}/.terraform/postmortem.zip"
}

resource "aws_cloudwatch_log_group" "postmortem" {
  name              = "/aws/lambda/ai-sre-postmortem"
  retention_in_days = 7
}

resource "aws_iam_role" "postmortem" {
  name               = "ai-sre-postmortem"
  assume_role_policy = data.aws_iam_policy_document.approval_trust.json
}

data "aws_iam_policy_document" "postmortem" {
  statement {
    sid       = "WriteReport"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.postmortems.arn}/*"]
  }

  statement {
    sid       = "WriteMemory"
    actions   = ["dynamodb:PutItem"]
    resources = [aws_dynamodb_table.incidents.arn]
  }

  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.postmortem.arn}:*"]
  }
}

resource "aws_iam_role_policy" "postmortem" {
  name   = "postmortem"
  role   = aws_iam_role.postmortem.id
  policy = data.aws_iam_policy_document.postmortem.json
}

resource "aws_lambda_function" "postmortem" {
  function_name    = "ai-sre-postmortem"
  role             = aws_iam_role.postmortem.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "postmortem.handler"
  timeout          = 10
  filename         = data.archive_file.postmortem.output_path
  source_code_hash = data.archive_file.postmortem.output_base64sha256

  environment {
    variables = { BUCKET = aws_s3_bucket.postmortems.bucket }
  }

  depends_on = [aws_cloudwatch_log_group.postmortem]
}

# Step Functions are voie sa porneasca cele doua functii
data "aws_iam_policy_document" "remediation_agent" {
  statement {
    sid       = "RunAgent"
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.agent.arn, aws_lambda_function.postmortem.arn]
  }
}

resource "aws_iam_role_policy" "remediation_agent" {
  name   = "agent"
  role   = aws_iam_role.remediation.id
  policy = data.aws_iam_policy_document.remediation_agent.json
}
