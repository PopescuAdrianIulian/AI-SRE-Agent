import json
import unittest
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest import mock

with mock.patch("boto3.client"), mock.patch("boto3.resource"):
    import agent
    import exam
    import postmortem


def reply(text, stop_reason="end_turn"):
    content = [SimpleNamespace(type="thinking"), SimpleNamespace(type="text", text=text)]
    return SimpleNamespace(stop_reason=stop_reason, content=content)


class AllowedTest(unittest.TestCase):
    def test_correct_answers_can_be_chosen(self):
        for name, facts, correct in exam.CASES:
            with self.subTest(name):
                self.assertTrue(correct & set(agent.allowed(facts)))

    def test_new_and_normal_servers_are_protected(self):
        servers = [exam.server("i-1", exam.A, 99, minutes_old=4), exam.server("i-2", exam.B, 50)]
        self.assertEqual(agent.allowed(exam.incident("cpu", servers, roll_back=False)), ["wait", "escalate", "add_server"])

    def test_cpu_waits_only_when_something_is_in_progress(self):
        servers = [exam.server("i-1", exam.A, 99), exam.server("i-2", exam.B, 5)]
        self.assertNotIn("wait", agent.allowed(exam.incident("cpu", servers)))
        servers.append(exam.server("i-3", exam.C, 5, minutes_old=1))
        self.assertIn("wait", agent.allowed(exam.incident("cpu", servers)))

    def test_working_server_is_replaced_only_with_a_spare(self):
        servers = [exam.server("i-1", exam.A, 99), exam.server("i-2", exam.B, 5)]
        self.assertNotIn("replace_server:i-1", agent.allowed(exam.incident("cpu", servers)))
        servers.append(exam.server("i-3", exam.C, 5, minutes_old=3))
        self.assertIn("replace_server:i-1", agent.allowed(exam.incident("cpu", servers)))

    def test_last_zone_and_quiet_site(self):
        facts = exam.incident("healthy-hosts", [exam.server("i-1", exam.A, 5), exam.server("i-2", exam.B, 5)], dead_zone=exam.B)
        self.assertIn("leave_zone:eu-north-1b", agent.allowed(facts))
        self.assertNotIn("leave_zone:eu-north-1b", agent.allowed({**facts, "zones_in_use": 1}))
        quiet = {**facts, "zone_requests_last_minute": {exam.A: 5, exam.B: 0}}
        self.assertNotIn("leave_zone:eu-north-1b", agent.allowed(quiet))


class AskTest(unittest.TestCase):
    def setUp(self):
        agent.model_client = mock.Mock()
        self.create = agent.model_client.return_value.messages.create

    def test_valid_answer(self):
        self.create.return_value = reply('{"choice": "wait", "reason": "r"}')
        self.assertEqual(agent.ask({}, ["wait"]), ("wait", "r"))

    def test_bad_answers_raise(self):
        for text in ('{"choice": "delete_everything", "reason": "r"}', "nu stiu", '{"reason": "r"}'):
            self.create.return_value = reply(text)
            with self.subTest(text), self.assertRaises((ValueError, KeyError)):
                agent.ask({}, ["wait"])

    def test_cut_off_answer_raises(self):
        self.create.return_value = reply('{"choice": "wait", "reason": "r"}', stop_reason="max_tokens")
        with self.assertRaises(ValueError):
            agent.ask({}, ["wait"])


class HandlerTest(unittest.TestCase):
    def test_collects_and_chooses(self):
        now = datetime.now(timezone.utc)

        def instance(id, zone):
            return {"InstanceId": id, "SubnetId": f"s-{zone}", "LaunchTime": now - timedelta(hours=1), "Placement": {"AvailabilityZone": zone}}

        def metric_data(MetricDataQueries, **_):
            values = {"i-1": [99, 98, 97], "i-2": [5, 5, 5], "i-3": [5, 5, 5], "errors": []}
            minute = now.replace(second=0, microsecond=0)
            times = [minute - timedelta(minutes=m) for m in (3, 2, 1)]
            results = []
            for query in MetricDataQueries:
                v = values.get(query["Label"], [60, 60, 0])  # ultimul minut e incomplet
                results.append({"Label": query["Label"], "Timestamps": times[: len(v)], "Values": v})
            return {"MetricDataResults": results}

        agent.autoscaling = mock.Mock()
        agent.autoscaling.describe_auto_scaling_groups.return_value = {
            "AutoScalingGroups": [{"LaunchTemplate": {"Version": "2"}, "VPCZoneIdentifier": "s-a,s-b"}]
        }
        agent.ec2 = mock.Mock()
        agent.ec2.describe_instances.return_value = {"Reservations": [{"Instances": [instance("i-1", "a"), instance("i-2", "b"), instance("i-3", "b")]}]}
        agent.ec2.describe_launch_template_versions.return_value = {
            "LaunchTemplateVersions": [{"VersionNumber": n, "CreateTime": now - timedelta(minutes=50)} for n in (2, 1)]
        }
        agent.cloudwatch = mock.Mock()
        agent.cloudwatch.get_metric_data.side_effect = metric_data
        agent.incidents = mock.Mock()
        agent.incidents.query.return_value = {"Items": [{"tried": ["wait"], "outcome": "reparat", "minutes": 4}]}
        agent.model_client = mock.Mock()
        create = agent.model_client.return_value.messages.create
        create.return_value = reply('{"choice": "replace_server:i-1", "reason": "doar i-1 e plin"}')

        result = agent.handler(
            {
                "alarm": "ai-sre-dev-cpu",
                "healthy": ["i-1", "i-2", "i-3"],
                "targetGroup": "arn:aws:elasticloadbalancing:eu-north-1:1:targetgroup/ai-sre-dev/1",
                "loadBalancer": "arn:aws:elasticloadbalancing:eu-north-1:1:loadbalancer/app/ai-sre-dev/2",
                "rolledBack": False,
                "actions": [],
            },
            None,
        )

        self.assertEqual(result["action"], "replace_server")
        self.assertEqual([s["id"] for s in result["server"]], ["i-1"])
        sent = json.loads(create.call_args.kwargs["messages"][0]["content"])
        self.assertEqual(sent["incident"]["servers"][0]["cpu_percent"], 98)
        self.assertEqual(sent["incident"]["zone_requests_last_minute"], {"a": 60, "b": 60})
        self.assertEqual(sent["incident"]["requests_per_minute"], [60, 60])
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
