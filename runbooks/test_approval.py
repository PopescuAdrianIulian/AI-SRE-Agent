import base64
import unittest
from unittest import mock
from urllib.parse import urlencode

from botocore.exceptions import ClientError

with mock.patch("boto3.client"):
    import approval


def event(method, query=None, form=None):
    result = {"requestContext": {"http": {"method": method}}}
    if query:
        result["queryStringParameters"] = query
    if form:
        result["body"] = base64.b64encode(urlencode(form).encode()).decode()
        result["isBase64Encoded"] = True
    return result


class ApprovalTest(unittest.TestCase):
    def setUp(self):
        approval.stepfunctions = mock.Mock()

    def test_opening_the_link_does_not_approve(self):
        response = approval.handler(event("GET", {"token": 'a"><script>'}), None)
        self.assertEqual(response["statusCode"], 200)
        self.assertNotIn("<script>", response["body"])
        self.assertEqual(approval.stepfunctions.mock_calls, [])

    def test_yes_and_no(self):
        approval.handler(event("POST", form={"token": "a+/=", "answer": "yes"}), None)
        approval.stepfunctions.send_task_success.assert_called_once_with(taskToken="a+/=", output="{}")
        approval.handler(event("POST", form={"token": "t", "answer": "no"}), None)
        approval.stepfunctions.send_task_failure.assert_called_once_with(taskToken="t", error="Refuzat")

    def test_bad_request(self):
        self.assertEqual(approval.handler(event("POST", form={"token": "t"}), None)["statusCode"], 400)
        self.assertEqual(approval.stepfunctions.mock_calls, [])

    def test_expired_link(self):
        approval.stepfunctions.send_task_success.side_effect = ClientError({"Error": {"Code": "TaskTimedOut"}}, "SendTaskSuccess")
        self.assertEqual(approval.handler(event("POST", form={"token": "t", "answer": "yes"}), None)["statusCode"], 410)


if __name__ == "__main__":
    unittest.main()
