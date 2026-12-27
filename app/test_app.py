import json
import os
import threading
import unittest
from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
from unittest import mock
from urllib.error import HTTPError
from urllib.request import urlopen

os.environ.setdefault("TABLE_NAME", "test")
with mock.patch("boto3.client"):
    import app


class AppTest(unittest.TestCase):
    def setUp(self):
        app.dynamodb = mock.Mock()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), app.Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def get(self, path):
        try:
            with urlopen(f"http://127.0.0.1:{self.server.server_port}{path}") as r:
                return r.status, json.load(r)
        except HTTPError as e:
            with e:
                return e.code, json.load(e)

    def test_visit_is_counted(self):
        app.dynamodb.update_item.return_value = {"Attributes": {"visits": {"N": "7"}}}
        status, body = self.get("/")
        self.assertEqual((status, body["visits"]), (200, 7))

    def test_connection_is_reused(self):
        connection = HTTPConnection("127.0.0.1", self.server.server_port)
        self.addCleanup(connection.close)
        for _ in range(2):
            connection.request("GET", "/health")
            response = connection.getresponse()
            response.read()
            self.assertFalse(response.will_close)

    def test_database_down_fails_home_but_not_health(self):
        app.dynamodb.update_item.side_effect = RuntimeError("down")
        self.assertEqual(self.get("/")[0], 500)
        self.assertEqual(self.get("/health")[0], 200)

    def test_unknown_path(self):
        self.assertEqual(self.get("/nope")[0], 404)


if __name__ == "__main__":
    unittest.main()
