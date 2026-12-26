import os
from datetime import datetime, timezone

import boto3

incidents = boto3.resource("dynamodb").Table("ai-sre-incidents")
s3 = boto3.client("s3")


def report(event, minutes):
    lines = [
        f"# Incident: {event['alarm']}",
        "",
        f"- **Început:** {event['startTime']}",
        f"- **Durată până la confirmare:** {minutes} min",
        f"- **Rezultat:** {event['outcome']}",
        "",
        "## Ce s-a încercat",
        "",
    ]
    for number, action in enumerate(event["actions"], 1):
        lines.append(f"{number}. **{action['choice']}** (ales de {action['by']}): {action['reason']}")
        if "evidence" in action:
            lines.append(f"   - Date: {action['evidence']}")
    if not event["actions"]:
        lines.append("Nimic: verificarea a eșuat înainte de prima reparație.")
    return "\n".join(lines) + "\n"


def handler(event, context):
    started = datetime.fromisoformat(event["startTime"])
    minutes = round((datetime.now(timezone.utc) - started).total_seconds() / 60)
    s3.put_object(
        Bucket=os.environ["BUCKET"],
        Key=f"{event['startTime']}-{event['alarm']}.md",
        Body=report(event, minutes).encode(),
        ContentType="text/markdown; charset=utf-8",
    )
    incidents.put_item(
        Item={
            "alarm": event["alarm"],
            "time": event["startTime"],
            "tried": [action["choice"] for action in event["actions"]],
            "outcome": event["outcome"],
            "minutes": minutes,
        }
    )
