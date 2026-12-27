import json
import os
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import boto3

TABLE_NAME = os.environ["TABLE_NAME"]
INFO = {
    "instance": os.environ.get("INSTANCE_ID", "local"),
    "version": os.environ.get("VERSION", "dev"),
}
dynamodb = boto3.client("dynamodb")


def count_visit():
    response = dynamodb.update_item(
        TableName=TABLE_NAME,
        Key={"id": {"S": "visits"}},
        UpdateExpression="ADD visits :one",
        ExpressionAttributeValues={":one": {"N": "1"}},
        ReturnValues="UPDATED_NEW",
    )
    return int(response["Attributes"]["visits"]["N"])


class Server(ThreadingHTTPServer):
    request_queue_size = 128  # implicit e 5, prea puțin la trafic mare
    allow_reuse_port = True


class Handler(BaseHTTPRequestHandler):
    # Load balancerul refolosește conexiunile, în loc să deschidă una la fiecare cerere
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def do_GET(self):
        if self.path == "/health":
            # Fără DynamoDB aici: altfel o problemă la baza de date ar scoate toate serverele din ALB.
            self.reply(200, {"status": "ok"})
        elif self.path == "/":
            try:
                self.reply(200, {"visits": count_visit(), **INFO})
            except Exception:
                traceback.print_exc()
                self.reply(500, {"error": "database unavailable", **INFO})
        else:
            self.reply(404, {"error": "not found"})

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    os.fork()  # două procese pe același port, câte unul pentru fiecare nucleu al serverului
    Server(("", 8080), Handler).serve_forever()
