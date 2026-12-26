import json
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

with mock.patch("boto3.client"), mock.patch("boto3.resource"):
    import agent
    import exam
    import postmortem


def reply(text):
    return {"output": {"message": {"content": [{"reasoningContent": {}}, {"text": text}]}}}


class AllowedTest(unittest.TestCase):
    def test_correct_answers_can_be_chosen(self):
        for name, facts, correct in exam.CASES:
            with self.subTest(name):
                self.assertTrue(correct & set(agent.allowed(facts)))

    def test_new_and_normal_servers_are_protected(self):
        servers = [exam.server("i-1", exam.A, 99, minutes_old=4), exam.server("i-2", exam.B, 50)]
        self.assertEqual(agent.allowed(exam.incident("cpu", servers, roll_back=False)), ["wait", "escalate", "add_server"])

    def test_last_zone_and_quiet_site(self):
        facts = exam.incident("healthy-hosts", [exam.server("i-1", exam.A, 5), exam.server("i-2", exam.B, 5)], dead_zone=exam.B)
        self.assertIn("leave_zone:eu-north-1b", agent.allowed(facts))
        self.assertNotIn("leave_zone:eu-north-1b", agent.allowed({**facts, "zones_in_use": 1}))
        quiet = {**facts, "zone_requests_last_2_minutes": {exam.A: 5, exam.B: 0}}
        self.assertNotIn("leave_zone:eu-north-1b", agent.allowed(quiet))


class AskTest(unittest.TestCase):
    def setUp(self):
        agent.bedrock = mock.Mock()

    def test_valid_answer(self):
        agent.bedrock.converse.return_value = reply('```json\n{"choice": "wait", "reason": "r"}\n```')
        self.assertEqual(agent.ask({}, ["wait"]), ("wait", "r"))

    def test_bad_answers_raise(self):
        for text in ('{"choice": "delete_everything", "reason": "r"}', "nu stiu", '{"reason": "r"}'):
            agent.bedrock.converse.return_value = reply(text)
            with self.subTest(text), self.assertRaises((ValueError, KeyError)):
                agent.ask({}, ["wait"])


class HandlerTest(unittest.TestCase):
    def test_collects_and_chooses(self):
        now = datetime.now(timezone.utc)

        def instance(id, zone):
            return {"InstanceId": id, "SubnetId": f"s-{zone}", "LaunchTime": now - timedelta(hours=1), "Placement": {"AvailabilityZone": zone}}

        def metric_data(MetricDataQueries, **_):
            values = {"i-1": [99, 98, 97], "i-2": [5, 5, 5], "errors": []}
            times = [now - timedelta(minutes=m) for m in (3, 2.5, 1)]
            results = []
            for query in MetricDataQueries:
                v = values.get(query["Label"], [60, 60, 60])
                results.append({"Label": query["Label"], "Timestamps": times[: len(v)], "Values": v})
            return {"MetricDataResults": results}

        agent.autoscaling = mock.Mock()
        agent.autoscaling.describe_auto_scaling_groups.return_value = {
            "AutoScalingGroups": [{"LaunchTemplate": {"Version": "2"}, "VPCZoneIdentifier": "s-a,s-b"}]
        }
        agent.ec2 = mock.Mock()
        agent.ec2.describe_instances.return_value = {"Reservations": [{"Instances": [instance("i-1", "a"), instance("i-2", "b")]}]}
        agent.ec2.describe_launch_template_versions.return_value = {
            "LaunchTemplateVersions": [{"VersionNumber": n, "CreateTime": now - timedelta(minutes=50)} for n in (2, 1)]
        }
        agent.cloudwatch = mock.Mock()
        agent.cloudwatch.get_metric_data.side_effect = metric_data
        agent.incidents = mock.Mock()
        agent.incidents.query.return_value = {"Items": [{"tried": ["wait"], "outcome": "reparat", "minutes": 4}]}
        agent.bedrock = mock.Mock()
        agent.bedrock.converse.return_value = reply('{"choice": "replace_server:i-1", "reason": "doar i-1 e plin"}')

        result = agent.handler(
            {
                "alarm": "ai-sre-dev-cpu",
                "healthy": ["i-1", "i-2"],
                "targetGroup": "arn:aws:elasticloadbalancing:eu-north-1:1:targetgroup/ai-sre-dev/1",
                "loadBalancer": "arn:aws:elasticloadbalancing:eu-north-1:1:loadbalancer/app/ai-sre-dev/2",
                "rolledBack": False,
                "actions": [],
            },
            None,
        )

        self.assertEqual(result["action"], "replace_server")
        self.assertEqual([s["id"] for s in result["server"]], ["i-1"])
        sent = json.loads(agent.bedrock.converse.call_args.kwargs["messages"][0]["content"][0]["text"])
        self.assertEqual(sent["incident"]["servers"][0]["cpu_percent"], 98)
        self.assertEqual(sent["incident"]["zone_requests_last_2_minutes"], {"a": 60, "b": 60})
        self.assertEqual(sent["incident"]["alarm"], "cpu")


class PostmortemTest(unittest.TestCase):
    def test_saves_report_and_memory(self):
        postmortem.s3, postmortem.incidents = mock.Mock(), mock.Mock()
        action = {"by": "AI", "choice": "add_server", "reason": "trafic mare", "evidence": "procesor: i-1 90%"}
        event = {"alarm": "ai-sre-dev-cpu", "startTime": "2026-12-26T18:00:00.123Z", "outcome": "reparat", "actions": [action]}
        with mock.patch.dict("os.environ", BUCKET="b"):
            postmortem.handler(event, None)
        self.assertIn("**add_server** (ales de AI): trafic mare", postmortem.s3.put_object.call_args.kwargs["Body"].decode())
        self.assertEqual(postmortem.incidents.put_item.call_args.kwargs["Item"]["tried"], ["add_server"])


if __name__ == "__main__":
    unittest.main()
