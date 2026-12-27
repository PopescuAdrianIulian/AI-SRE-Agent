import json
import os
from datetime import datetime, timedelta, timezone
from functools import cache

import anthropic
import boto3
from boto3.dynamodb.conditions import Key

NAME = "ai-sre-dev"
MODEL = os.environ.get("MODEL", "claude-haiku-5-5")
MIN_AGE = 5  # minute; serverele mai noi le lăsăm lui ASG
HOT = 80  # același prag ca alarma de procesor

autoscaling = boto3.client("autoscaling")
cloudwatch = boto3.client("cloudwatch")
ec2 = boto3.client("ec2")
incidents = boto3.resource("dynamodb").Table("ai-sre-incidents")
ssm = boto3.client("ssm")

PROMPT = """Ești inginer de gardă pentru un site cu 2 servere în spatele unui load balancer.
Primești datele unui incident și lista de reparații permise. Alegi exact o reparație din listă.

Ce face fiecare reparație:
- add_server: pornește încă un server. Ajută când traficul a crescut și toate serverele sunt încărcate. E și primul pas când un singur server are procesorul plin, dar încă răspunde: abia după ce pornește al treilea poate fi înlocuit.
- replace_server:<id>: scoate serverul respectiv și pune altul. Ajută când doar acel server are o problemă. Dacă un singur server are procesorul plin și celelalte două răspund, înlocuiește-l imediat, chiar dacă al treilea abia a pornit.
- leave_zone:<zona>: mută serverele din zona respectivă. Ajută când zona nu mai primește deloc trafic.
- roll_back: revine la versiunea anterioară a aplicației. Ajută când problema a apărut imediat după un deploy.
- wait: așteaptă 3 minute. Ajută când o reparație e deja în curs, de exemplu un server abia pornit. Fiecare așteptare inutilă prelungește problema.
- escalate: cheamă un om. Doar când nicio altă reparație nu se potrivește.

Compară serverele între ele, uită-te cum s-a schimbat traficul și ține cont de ce s-a încercat deja.
Incidentele trecute (past_incidents) sunt doar orientative: contează întâi datele de acum.
Scrie motivul (reason) numai în limba română, într-o propoziție de cel mult 25 de cuvinte."""


def minutes_since(moment):
    return int((datetime.now(timezone.utc) - moment).total_seconds() // 60)


def read_metrics(servers, zones, target_group, load_balancer):
    target_group = {"Name": "TargetGroup", "Value": target_group.split(":")[5]}
    load_balancer = {"Name": "LoadBalancer", "Value": load_balancer.split("loadbalancer/")[1]}
    alb = [target_group, load_balancer]
    wanted = [("requests", "AWS/ApplicationELB", "RequestCount", "Sum", alb)]
    wanted.append(("errors", "AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "Sum", alb))
    for zone in zones:
        dimensions = [*alb, {"Name": "AvailabilityZone", "Value": zone}]
        wanted.append((zone, "AWS/ApplicationELB", "RequestCount", "Sum", dimensions))
    for server in servers:
        dimensions = [{"Name": "InstanceId", "Value": server}]
        wanted.append((server, "AWS/EC2", "CPUUtilization", "Average", dimensions))

    now = datetime.now(timezone.utc)
    response = cloudwatch.get_metric_data(
        StartTime=now - timedelta(minutes=15),
        EndTime=now,
        ScanBy="TimestampAscending",
        MetricDataQueries=[
            {
                "Id": f"m{i}",
                "Label": label,
                "MetricStat": {
                    "Period": 60,
                    "Stat": stat,
                    "Metric": {"Namespace": namespace, "MetricName": metric, "Dimensions": dimensions},
                },
            }
            for i, (label, namespace, metric, stat, dimensions) in enumerate(wanted)
        ],
    )
    return {r["Label"]: list(zip(r["Timestamps"], r["Values"])) for r in response["MetricDataResults"]}


def collect(event):
    group = autoscaling.describe_auto_scaling_groups(AutoScalingGroupNames=[NAME])["AutoScalingGroups"][0]
    reservations = ec2.describe_instances(
        Filters=[
            {"Name": "tag:aws:autoscaling:groupName", "Values": [NAME]},
            {"Name": "instance-state-name", "Values": ["running"]},
        ]
    )["Reservations"]
    instances = [i for r in reservations for i in r["Instances"]]
    zones = sorted({i["Placement"]["AvailabilityZone"] for i in instances})
    metrics = read_metrics([i["InstanceId"] for i in instances], zones, event["targetGroup"], event["loadBalancer"])

    servers = []
    for instance in instances:
        cpu = [value for _, value in metrics[instance["InstanceId"]][-2:]]  # 2 minute, ca alarma
        servers.append(
            {
                "id": instance["InstanceId"],
                "zone": instance["Placement"]["AvailabilityZone"],
                "subnet": instance["SubnetId"],
                "minutes_old": minutes_since(instance["LaunchTime"]),
                "healthy": instance["InstanceId"] in event["healthy"],
                "cpu_percent": round(sum(cpu) / len(cpu)) if cpu else None,
            }
        )

    current = int(group["LaunchTemplate"]["Version"])
    versions = ec2.describe_launch_template_versions(LaunchTemplateName=NAME)["LaunchTemplateVersions"]
    created = next(v["CreateTime"] for v in versions if v["VersionNumber"] == current)
    # Traficul ultimului minut ajunge incomplet în CloudWatch și ar părea că a scăzut la 0
    complete = datetime.now(timezone.utc).replace(second=0, microsecond=0) - timedelta(minutes=1)
    recent = complete - timedelta(minutes=1)
    past = incidents.query(KeyConditionExpression=Key("alarm").eq(event["alarm"]), ScanIndexForward=False, Limit=3)

    return {
        "alarm": event["alarm"].removeprefix(f"{NAME}-"),
        "servers": servers,
        "requests_per_minute": [int(value) for t, value in metrics["requests"] if t < complete],
        "errors_per_minute": [int(value) for _, value in metrics["errors"]],
        "zone_requests_last_minute": {z: int(sum(v for t, v in metrics[z] if recent <= t < complete)) for z in zones},
        "zones_in_use": len(group["VPCZoneIdentifier"].split(",")),
        "deploy_minutes_ago": minutes_since(created),
        "can_roll_back": not event["rolledBack"] and any(v["VersionNumber"] < current for v in versions),
        "already_tried": [action["choice"] for action in event["actions"]],
        "past_incidents": [{"tried": i["tried"], "outcome": i["outcome"]} for i in past["Items"]],
    }


def allowed(facts):
    """Doar reparațiile sigure acum; modelul nu poate alege altceva."""
    old = [s for s in facts["servers"] if s["minutes_old"] >= MIN_AGE]
    traffic = facts["zone_requests_last_minute"]
    spare = sum(s["healthy"] for s in facts["servers"]) >= 3
    choices = ["wait", "escalate"]
    if facts["alarm"] == "cpu" and not facts["already_tried"] and len(old) == len(facts["servers"]):
        choices.remove("wait")  # nimic nu e în curs, așteptarea ar consuma degeaba o încercare
    if len(facts["servers"]) < 3:
        choices.append("add_server")
    # Un server care încă răspunde se scoate abia când există al treilea
    choices += [f"replace_server:{s['id']}" for s in old if not s["healthy"] or (spare and (s["cpu_percent"] or 0) > HOT)]
    if sum(traffic.values()) >= 20 and facts["zones_in_use"] > 1:
        choices += [f"leave_zone:{zone}" for zone in sorted({s["zone"] for s in old}) if traffic[zone] == 0]
    if facts["can_roll_back"]:
        choices.append("roll_back")
    return choices


@cache
def model_client():
    options = {"timeout": 15, "max_retries": 0}
    if MODEL.startswith("eu.anthropic."):  # numele modelului în Bedrock
        return anthropic.AnthropicBedrock(aws_region="eu-north-1", **options)
    key = ssm.get_parameter(Name="/ai-sre/anthropic-api-key", WithDecryption=True)["Parameter"]["Value"]
    return anthropic.Anthropic(api_key=key, **options)


def ask(facts, choices):
    schema = {
        "type": "object",
        "properties": {"choice": {"type": "string", "enum": choices}, "reason": {"type": "string"}},
        "required": ["choice", "reason"],
        "additionalProperties": False,
    }
    response = model_client().messages.create(
        model=MODEL,
        max_tokens=4000,
        system=PROMPT,
        messages=[{"role": "user", "content": json.dumps({"incident": facts, "choices": choices})}],
        output_config={"effort": "medium", "format": {"type": "json_schema", "schema": schema}},
    )
    if response.stop_reason != "end_turn":
        raise ValueError(f"Raspuns incomplet: {response.stop_reason}")
    answer = json.loads("".join(block.text for block in response.content if block.type == "text"))
    if answer["choice"] not in choices:
        raise ValueError(f"Alegere nepermisa: {answer['choice']}")
    return answer["choice"], str(answer["reason"])[:300]


# Orice eroare de aici ajunge în Step Functions, care trece pe regulile fixe.
def handler(event, context):
    facts = collect(event)
    choices = allowed(facts)
    print(json.dumps({"facts": facts, "choices": choices}))
    choice, reason = ask(facts, choices)

    action, _, target = choice.partition(":")
    servers = [s for s in facts["servers"] if target in (s["id"], s["zone"]) and s["minutes_old"] >= MIN_AGE]
    cpu = ", ".join(f"{s['id']} {s['cpu_percent']}%" for s in facts["servers"])
    evidence = f"procesor: {cpu}; cereri pe minut: {facts['requests_per_minute']}"
    return {
        "action": action,
        "server": servers[:1],
        "actions": [*event["actions"], {"by": "AI", "choice": choice, "reason": reason, "evidence": evidence}],
    }
