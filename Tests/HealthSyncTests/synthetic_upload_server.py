#!/usr/bin/env python3
"""A local, nonproduction receiver that proves the app's uploads reach a real socket.

SyncEngineTests talks to it when it is running: it accepts `POST /api/apple-health/sync` with a
fixed bearer token, counts the synthetic records, and reports the totals at `GET /receipt`. It
keeps only two counters, never the payloads, so it holds no health data and cannot grow.
"""

import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock

SYNC_PATH = "/api/apple-health/sync"
# The hosted API accepts 8 MiB; the local receiver allows more so that it never rejects a batch
# the app could send, while a broken client still cannot make it buffer without bound.
REQUEST_BYTES_MAX = 64 * 1024 * 1024
RECORD_KEYS = ("metrics", "workouts", "deletions")


class SyntheticUploadServer(ThreadingHTTPServer):
    def __init__(self, address, handler, token):
        super().__init__(address, handler)
        assert token, "A local test credential is required."
        self.token = token
        self.request_count = 0
        self.synthetic_record_count = 0
        self.receipts_lock = Lock()

    def record_receipt(self, record_count):
        """Count one accepted upload and return the number of uploads so far."""
        assert record_count >= 0
        with self.receipts_lock:
            self.request_count += 1
            self.synthetic_record_count += record_count
            request_count = self.request_count
        assert request_count >= 1
        return request_count

    def receipt_totals(self):
        with self.receipts_lock:
            return self.request_count, self.synthetic_record_count


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/health":
            self.respond(200, {"ok": True, "service": "HealthSync synthetic receiver"})
            return
        if self.path == "/receipt":
            request_count, synthetic_record_count = self.server.receipt_totals()
            self.respond(200, {
                "request_count": request_count,
                "synthetic_record_count": synthetic_record_count,
            })
            return
        self.respond(404, {"detail": "Not found"})

    def do_POST(self):
        if self.path != SYNC_PATH:
            self.respond(404, {"detail": "Not found"})
            return
        if self.headers.get("Authorization") != f"Bearer {self.server.token}":
            self.respond(401, {"detail": "Invalid local test credential"})
            return
        length = int(self.headers.get("Content-Length", "0"))
        if length > REQUEST_BYTES_MAX:
            self.respond(413, {"detail": "Request body is too large"})
            return
        payload = json.loads(self.rfile.read(length))
        record_count = 0
        for key in RECORD_KEYS:
            record_count += len(payload.get(key, []))
        request_count = self.server.record_receipt(record_count)
        print(
            f"HTTP_RECEIPT status=200 requests={request_count} synthetic_records={record_count}",
            flush=True,
        )
        self.respond(200, {
            "ok": True,
            "received": record_count,
            "duplicates": 0,
            "deleted": len(payload.get("deletions", [])),
        })

    def respond(self, status, body):
        data = json.dumps(body, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, _format, *_args):
        # Request lines are silenced on purpose; HTTP_RECEIPT lines are the test's signal.
        return


def main():
    parser = argparse.ArgumentParser(
        description="Local nonproduction HealthSync upload receipt server"
    )
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=18765)
    parser.add_argument("--token", default="local-test-token")
    args = parser.parse_args()
    server = SyntheticUploadServer((args.host, args.port), Handler, args.token)
    print(f"LOCAL_SERVER_READY url=http://{args.host}:{args.port}", flush=True)
    try:
        # The server runs until it is interrupted; that is its only way to stop.
        server.serve_forever()
    except KeyboardInterrupt:
        # Ctrl-C is the expected way to stop a local test server, so it is not an error.
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
