data "archive_file" "approval" {
  type        = "zip"
  source_file = "${path.module}/../../runbooks/approval.py"
  output_path = "${path.module}/.terraform/approval.zip"
}

resource "aws_cloudwatch_log_group" "approval" {
  name              = "/aws/lambda/ai-sre-approval"
  retention_in_days = 7
}

data "aws_iam_policy_document" "approval_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "approval" {
  name               = "ai-sre-approval"
  assume_role_policy = data.aws_iam_policy_document.approval_trust.json
}

data "aws_iam_policy_document" "approval" {
  statement {
    sid       = "AnswerRemediation"
    actions   = ["states:SendTaskSuccess", "states:SendTaskFailure"]
    resources = [aws_sfn_state_machine.remediation.arn]
  }

  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.approval.arn}:*"]
  }
}

resource "aws_iam_role_policy" "approval" {
  name   = "approval"
  role   = aws_iam_role.approval.id
  policy = data.aws_iam_policy_document.approval.json
}

resource "aws_lambda_function" "approval" {
  function_name    = "ai-sre-approval"
  role             = aws_iam_role.approval.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "approval.handler"
  timeout          = 10
  filename         = data.archive_file.approval.output_path
  source_code_hash = data.archive_file.approval.output_base64sha256

  depends_on = [aws_cloudwatch_log_group.approval]
}

# Linkul e public, dar nu face nimic fara tokenul secret din email.
resource "aws_lambda_function_url" "approval" {
  function_name      = aws_lambda_function.approval.function_name
  authorization_type = "NONE"
}

resource "aws_lambda_permission" "approval_url" {
  statement_id           = "PublicUrl"
  action                 = "lambda:InvokeFunctionUrl"
  function_name          = aws_lambda_function.approval.function_name
  principal              = "*"
  function_url_auth_type = "NONE"
}

resource "aws_lambda_permission" "approval_invoke" {
  statement_id             = "InvokeOnlyFromUrl"
  action                   = "lambda:InvokeFunction"
  function_name            = aws_lambda_function.approval.function_name
  principal                = "*"
  invoked_via_function_url = true
}
