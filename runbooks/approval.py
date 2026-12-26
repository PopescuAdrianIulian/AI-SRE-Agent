import base64
import html
from urllib.parse import parse_qs

import boto3
from botocore.exceptions import ClientError

stepfunctions = boto3.client("stepfunctions")

# Linkul din email doar arată butoanele: filtrele de email deschid singure linkurile și ar aproba în locul omului.
FORM = """<h1>Revenim la versiunea veche?</h1>
<form method="post">
<input type="hidden" name="token" value="{token}">
<button name="answer" value="yes">Da, aprob</button>
<button name="answer" value="no">Nu</button>
</form>"""


def page(status, body):
    return {
        "statusCode": status,
        "headers": {"Content-Type": "text/html; charset=utf-8", "Referrer-Policy": "no-referrer"},
        "body": f'<!doctype html><html lang="ro"><meta name="viewport" content="width=device-width"><title>AI SRE</title>{body}</html>',
    }


def handler(event, context):
    if event["requestContext"]["http"]["method"] != "POST":
        token = event.get("queryStringParameters", {}).get("token", "")
        return page(200, FORM.format(token=html.escape(token)))

    body = event.get("body", "")
    if event.get("isBase64Encoded"):
        body = base64.b64decode(body).decode()
    form = parse_qs(body)
    token, answer = form.get("token", [""])[0], form.get("answer", [""])[0]
    if not token or answer not in ("yes", "no"):
        return page(400, "<h1>Cerere greșită</h1>")

    try:
        if answer == "yes":
            stepfunctions.send_task_success(taskToken=token, output="{}")
        else:
            stepfunctions.send_task_failure(taskToken=token, error="Refuzat")
    except ClientError as error:
        if error.response["Error"]["Code"] not in ("InvalidToken", "TaskDoesNotExist", "TaskTimedOut"):
            raise
        return page(410, "<h1>Linkul a expirat sau a fost deja folosit</h1>")
    return page(200, "<h1>Aprobat</h1>" if answer == "yes" else "<h1>Refuzat</h1>")
