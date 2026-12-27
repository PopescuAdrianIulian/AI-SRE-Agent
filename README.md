# Autonomous Incident Response Platform on AWS: LLM-Driven Self-Healing Infrastructure

**A self-healing AWS platform. When an alarm fires, an LLM agent chooses the repair, Step Functions carries it out, and the outcome is kept for the next incident.**

[![Replay of a zone failure and its repair](docs/video/ai-sre-agent.gif)](docs/video/ai-sre-agent.mp4)

*Replay of the zone failure test from 27 December 2026, with the time compressed. Click for the [full video](docs/video/ai-sre-agent.mp4).*

A CloudWatch alarm starts the workflow. The agent reads live metrics and past incidents, then picks one repair from a fixed list. Step Functions runs it and checks target health and the alarm again. The on-call engineer has to step in only to approve a rollback with no recent deploy, or after three failed attempts.

| Result | What it measures |
|---|---|
| **5 of 5** | injected faults repaired on AWS with no human help |
| **70 of 70** | correct decisions in the incident exam, against 55 of 70 for fixed rules |
| **2.4 s** | median time for the model to choose a repair, over 60 exam runs |
| **5:14** | recovery from a simulated Availability Zone failure, against 5:59 by hand |
| **0** | AWS keys stored in GitHub |

![Final architecture](docs/img/final.png)

## The problem

Auto Scaling replaces a dead server, but it cannot handle a zone that stops receiving traffic or a bad release. For those, an on-call engineer has to read the metrics and run the right command, sometimes at 3 a.m.

Fixed rules cover part of this, but a rule ties one symptom to one repair. A CPU at 100% can mean a runaway process on one server, which needs replacing, or real traffic, which needs more capacity.

I built this project to measure how much of that work can be automated safely. I injected the same five faults in three rounds: the first repaired by hand, the second by fixed rules and the third by the agent.

## How it works

1. The load balancer and servers send metrics and logs to CloudWatch.
2. The `healthy-hosts`, `cpu` and `5xx` alarms start the Step Functions workflow through EventBridge.
3. A Lambda function collects the metrics and works out which repairs are safe at that moment. The model receives that list, the metrics and past incidents, then picks one repair.
4. Step Functions runs the repair, waits, and checks target health and the alarm again, for at most 3 attempts.
5. A rollback with no recent deploy needs approval by email. After 3 failed attempts, the engineer is asked to take over.
6. A postmortem is written to S3 and the outcome is saved to the incident memory in DynamoDB.

If the model fails to answer or picks something outside the list, the fixed rules decide.

### What each repair does

| Repair | AWS calls |
|---|---|
| Replace a server | `TerminateInstanceInAutoScalingGroup`. A server that still responds is removed only once a third one is healthy |
| Add a server | `SetDesiredCapacity` to 3 |
| Take a zone out of use | `UpdateAutoScalingGroup` and `SetSubnets` drop the zone's subnet from the group and the load balancer, then the server there is terminated |
| Roll back | `CancelInstanceRefresh` stops a deploy in progress, then `StartInstanceRefresh` moves to the previous launch template version, which pins the previous image tag |

### Guardrails

- The agent's Lambda role can only read from the platform. It receives numbers and resource IDs from AWS APIs and never sees application logs or request content, which leaves visitors no text field for prompt injection.
- The JSON schema sent to the model lists only the repairs allowed at that moment, and the code checks the answer against the same list.
- The Step Functions role can change one Auto Scaling group and one load balancer. It can launch servers only from a launch template, and the only role it can pass to them is the application's own.
- The approval email carries a Step Functions task token that expires after 30 minutes and works once. Opening the link only shows a page with two buttons, so an email scanner that follows links cannot approve a rollback.

### A real incident

<details>
<summary>Zone failure on 27 December 2026: what the agent received and what it chose</summary>

Input from the agent's log, shortened and with the outcomes translated from Romanian:

```json
{
  "alarm": "healthy-hosts",
  "servers": [
    {"id": "i-0ce8a3ff17c2c1159", "zone": "eu-north-1c", "minutes_old": 88, "healthy": true, "cpu_percent": 2},
    {"id": "i-03c024393284e66b5", "zone": "eu-north-1b", "minutes_old": 9, "healthy": true, "cpu_percent": 0}
  ],
  "zone_requests_last_minute": {"eu-north-1b": 0, "eu-north-1c": 107},
  "deploy_minutes_ago": 93,
  "past_incidents": [
    {"tried": ["leave_zone:eu-north-1a"], "outcome": "repaired"},
    {"tried": ["wait", "replace_server:i-0a89b92150532638c", "wait"], "outcome": "escalated"},
    {"tried": ["wait"], "outcome": "repaired"}
  ],
  "choices": ["wait", "escalate", "add_server", "leave_zone:eu-north-1b"]
}
```

The agent chose `leave_zone:eu-north-1b`. Its reason, translated:

> Zone eu-north-1b receives no traffic although its server is healthy, and eu-north-1c takes all of it. Moving out of the zone is the right repair.

Two healthy servers were running again 5:14 after the fault. The load balancer still reported both servers as healthy, so the missing traffic was the only sign of the problem.

</details>

## Learning from past incidents

When an incident closes, a Lambda function writes the repairs tried, the outcome and the duration to DynamoDB. The next time the same alarm fires, the agent gets the repairs and outcomes of its last three incidents along with the live metrics.

The model itself is not retrained: what it learns is context, added to the prompt. That can also mislead it. Several test incidents had closed after a plain `wait`, and with that history the agent waited when it should have acted. The prompt now tells it to weigh current metrics first.

## Model providers

One Terraform variable selects the provider:

| Provider | Setting | Credentials |
|---|---|---|
| Anthropic API | `use_bedrock = false` (default) | API key, encrypted in Parameter Store |
| Amazon Bedrock | `use_bedrock = true` | IAM role, no API key |

I ran all the tests with Claude Haiku 5.5 through the Anthropic API. The Bedrock path is implemented in the code and the IAM policy, but I have not run it end to end because my account had no access to the model there. In production I would choose Bedrock: access goes through IAM, there is no API key to store, and model calls are recorded in CloudTrail.

Claude Haiku 5.5 costs $0.10 per million input tokens and $0.50 per million output tokens through the Anthropic API. Each answer is capped at 4,000 tokens and an incident has at most three, so the model costs less than one cent per incident.

## The original plan

![Original plan](docs/img/original-plan.png)

This is the design from before the first line of code. The incident flow survived. These parts did not:

| Planned | Built |
|---|---|
| 2 Availability Zones | 3 zones |
| AWS Fault Injection Service | Systems Manager and the AWS CLI |
| Model through Bedrock | Anthropic API, with Bedrock as an option |
| Repairs through SSM Automation and Lambda | Direct calls from Step Functions |
| EventBridge Scheduler for the nightly shutdown | Auto Scaling scheduled actions |
| HTTPS | HTTP only |

## Build phases

### Phase 0: foundation

![Phase 0](docs/img/phase-0.png)

GitHub Actions signs in to AWS through OIDC and gets temporary credentials. A pull request runs `plan` automatically, while the `deploy` workflow is started by hand. The `plan` role is read-only and can be assumed only from pull requests. The `deploy` role can create resources and can be assumed only from `main`. Terraform state lives in a versioned S3 bucket with locking, and ECR keeps the last 5 images.

### Phase 1: platform

![Phase 1](docs/img/phase-1.png)

The application is a small Python HTTP service that counts visits in DynamoDB. `/` returns the count, the server ID and the version, and `/health` answers without touching the database, so a DynamoDB problem does not take every server out of the load balancer.

It runs in Docker on two `t4g.micro` servers, one per zone. The load balancer checks `/health` every 15 seconds, and Auto Scaling replaces a server that stops responding. Security groups accept traffic to the servers only from the load balancer. Port 22 is closed, and access goes through Session Manager.

### Phase 2: observability and fault injection

![Phase 2](docs/img/phase-2.png)

Logs go to CloudWatch, so they outlive the server that wrote them. Five alarms send email. They track healthy hosts, unhealthy hosts, 5xx errors, p95 latency and CPU.

I injected 5 faults through Systems Manager and the AWS CLI, and an alarm caught each one. I also moved from 2 zones to 3 in this phase, so the servers still span two zones when one is down.

![Test charts from phase 2](docs/img/phase-2-tests.png)

### Phase 3: repair with fixed rules

![Phase 3](docs/img/phase-3.png)

The workflow can replace a server, take a zone out of use, add a server or roll back to the previous version. A rollback runs on its own only when the `5xx` alarm fires within 30 minutes of a deploy, measured from the creation time of the current launch template version. Otherwise the engineer gets a link to approve or reject it.

### Phase 4: AI agent

![Phase 4](docs/img/phase-4.png)

The agent (Claude Haiku 5.5) replaces the rules at the decision step. The rest of the workflow is unchanged, including approval and escalation by email. This phase also added the incident memory and the automatic postmortems.

### Phase 5: cost control and final tests

![Phase 5](docs/img/phase-5.png)

The servers stop at 22:00 and start at 08:00. Stopping them sets off the `healthy-hosts` alarm, so the workflow checks the desired capacity first. If it is 0, the shutdown was planned and no repair runs.

## The incident exam

The exam gives the rules and the agent the same 14 incidents, five times each. Every incident is a set of metrics with the accepted answers written down in advance. The rules always give the same answer, and they fail 3 of the 14:

| Incident | Rules | Agent |
|---|---|---|
| CPU at 95% on both servers, normal traffic, deploy 9 minutes ago | add a server | roll back |
| Traffic growing, the third server has just started taking load | remove the busiest server | wait |
| Heavy traffic, all three servers loaded | remove the busiest server | wait or call an engineer |

The agent's first round, with 12 incidents, scored 58 of 60. I then adjusted the prompt and added two incidents from failures seen on AWS. Since I wrote the incidents and tuned the prompt against them, 70 of 70 does not predict the score on incidents it has never seen. The code is in [`runbooks/exam.py`](runbooks/exam.py).

## Recovery times

MTTR from the fault until the site responds normally again, in minutes and seconds:

| Fault | Manual | Fixed rules | AI agent | What the agent chose |
|---|---|---|---|---|
| Server killed | 2:59 | 3:46 | 3:22 | wait, Auto Scaling was already replacing it |
| CPU at 100% | 2:55 | 5:59 | 9:12 | add a server, then remove the overloaded one |
| Application frozen | 3:33 | 3:50 | 2:26 | wait, Auto Scaling was already replacing the server |
| Zone down | 5:59 | 5:31 | 5:14 | take the zone out of use |
| Bad release | 2:40 | 6:43 | 7:50 | roll back to the previous version |
| **Average** | **3:37** | **5:10** | **5:37** | |

For the manual round I was already at the keyboard with the commands ready, so an engineer woken at night would be slower. On average the agent is not faster than the rules. Its advantage is choosing correctly in ambiguous cases, where the rules got 15 of 70 answers wrong.

The table shows one successful run per fault, which is too few to read anything into small differences. The bad release times are not directly comparable: in the manual test both servers had the fault, while the automated tests used a deploy stopped halfway.

## Design decisions

| Decision | Reason |
|---|---|
| The agent picks from a fixed list | A wrong answer from the model cannot trigger an unplanned action |
| Fixed rules stay as a fallback | Repairs still run when the model API is down |
| Human approval for a rollback with no recent deploy | If nothing was released, the version is probably not the cause |
| Repairs run directly from Step Functions | Fewer services, and every step shows up in the execution history |
| Anthropic API by default, Bedrock as an option | My account had no access to the model through Bedrock during testing |
| OIDC between GitHub and AWS | There is no long-lived key to steal from the repository |
| State locking in S3 with `use_lockfile = true` (Terraform 1.11 or later) | Terraform has deprecated the DynamoDB lock table |
| No NAT Gateway | The fixed cost is too high for a test project; servers have public IPs but security groups block inbound internet traffic |
| `t4g.micro` on ARM | Low cost, and enough for the demo application |
| `bootstrap` separate from the platform | Logs, incident memory and the email subscription survive `destroy` |
| Faults injected with Systems Manager and the CLI | AWS Fault Injection Service is not available on the AWS Free plan my account used |

## What the tests uncovered

| Problem | Fix | Effect |
|---|---|---|
| After a rollback the alarm took 9 minutes from the last error to clear, so the agent called an engineer for nothing | wait 15 minutes after a rollback | the second run passed without human help |
| With the CPU full, the agent saw an average of 62% instead of 99% | 2-minute average, same as the alarm | the second run passed |
| The agent kept waiting although the third server was already responding | clearer instruction | alarm to repair: from 6:19 to 3:15 |
| At the first check, the failed zone still looked active | use the last full minute of traffic | MTTR: from 8:41 to 5:14 |
| The `cpu` alarm stayed silent for 25 minutes with a server at 99% | 2 datapoints out of the last 3 | it fired after 78 seconds |
| The site locked up under heavy traffic because every request opened a new connection | HTTP/1.1 with reused connections, two processes | at 310 requests per second, about 95% succeed after one minute; before the fix, a third at most |

The 9:12 for the full CPU was measured before the last fix. After it, I measured only the time from alarm to repair.

The load problem is only partly solved. At 310 requests per second, the success rate falls to about half after 80 seconds, and I have not found the cause. The servers run with unlimited CPU credits, so credit throttling does not explain it.

## Cost

Estimate from AWS on-demand prices in `eu-north-1`, for 730 hours a month:

| Resource | Always on | Stopped from 22:00 to 08:00 |
|---|---|---|
| 2 `t4g.micro` servers | $12.56 | $7.32 |
| Application Load Balancer, hourly charge | $17.48 | $17.48 |
| 5 public IPv4 addresses | $18.25 | $15.21 |
| 16 GB of gp3 storage | $1.34 | $0.78 |
| **Total per month** | **$49.62** | **$40.79** |

Usage is billed on top: load balancer capacity units, CloudWatch metrics and logs, DynamoDB, Lambda and Step Functions.

## Known limits

- I have not measured whether decisions improve as the incident memory grows.
- The site is served over plain HTTP.
- An incident closes when the alarm has cleared and two servers are healthy. The responses visitors get are not checked separately.
- Two alarms close together start two repairs in parallel.
- The agent and the rules were compared under heavy traffic only in the exam, not on AWS.

## What I would change for production

- HTTPS with an ACM certificate, and a redirect from port 80.
- Private subnets, with VPC endpoints or a NAT Gateway for outbound access.
- One lock per platform, such as a conditional write in DynamoDB, so two alarms cannot start two repairs.
- A sign-in on the approval page. Today anyone who has the emailed link can approve.
- A synthetic check of the public URL before an incident is closed.
- Bedrock as the default provider, after running the same tests through it.

## Repository layout

```text
app/               Python service and Dockerfile
infra/bootstrap/   IAM, state bucket, ECR, agent, workflow, incident memory
infra/envs/dev/    the environment that is created and destroyed
infra/modules/     network and application modules
runbooks/          agent, approval page, postmortem, exam and tests
.github/workflows/ plan and deploy
docs/              diagrams with draw.io sources, video, roadmap and journal
```

## Running it

You need an AWS account, Terraform, the AWS CLI, `uv` and an Anthropic API key. The one-time setup runs from a local machine.

1. Set `github_repo` in `infra/bootstrap/github.tf` to your own repository, in the form `repo:OWNER@OWNER_ID/REPO@REPO_ID`.

2. Create `infra/bootstrap/terraform.tfvars` with the address that receives alarms. Git ignores this file.

   ```hcl
   alarm_email = "you@example.com"
   ```

3. Store the API key in Parameter Store. The command asks for it, so it stays out of the shell history.

   ```bash
   read -rs API_KEY && aws ssm put-parameter --region eu-north-1 --name /ai-sre/anthropic-api-key --type SecureString --value "$API_KEY"
   ```

4. Download the agent's library and apply the bootstrap.

   ```bash
   uv pip install --python-platform aarch64-manylinux2014 --python-version 3.13 --only-binary :all: --target infra/bootstrap/.terraform/layer/python -r runbooks/requirements.txt
   terraform -chdir=infra/bootstrap init
   terraform -chdir=infra/bootstrap apply
   ```

5. Confirm the subscription email from Amazon SNS.

6. In GitHub, add three repository variables from the Terraform outputs: `AWS_PLAN_ROLE_ARN`, `AWS_DEPLOY_ROLE_ARN` and `TF_STATE_BUCKET`.

After that, the platform is managed from GitHub Actions. Run the `deploy` workflow with `apply` to create it and with `destroy` to delete it. I delete it after every session to keep costs down.
