#!/usr/bin/env python3
import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock


class SyntheticUploadServer(ThreadingHTTPServer):
    def __init__(self, address, handler, token):
        super().__init__(address, handler)
        self.token = token
        self.receipts = []
        self.receipts_lock = Lock()


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/health":
            self.respond(200, {"ok": True, "service": "HealthSync synthetic receiver"})
            return
        if self.path == "/receipt":
            with self.server.receipts_lock:
                receipts = list(self.server.receipts)
            self.respond(200, {
                "request_count": len(receipts),
                "synthetic_record_count": sum(receipt["record_count"] for receipt in receipts),
            })
            return
        self.respond(404, {"detail": "Not found"})

    def do_POST(self):
        if self.path != "/api/apple-health/sync":
            self.respond(404, {"detail": "Not found"})
            return
        if self.headers.get("Authorization") != f"Bearer {self.server.token}":
            self.respond(401, {"detail": "Invalid local test credential"})
            return
        length = int(self.headers.get("Content-Length", "0"))
        payload = json.loads(self.rfile.read(length))
        record_count = sum(len(payload.get(key, [])) for key in ("metrics", "workouts", "deletions"))
        with self.server.receipts_lock:
            self.server.receipts.append({"record_count": record_count})
            request_count = len(self.server.receipts)
        print(f"HTTP_RECEIPT status=200 requests={request_count} synthetic_records={record_count}", flush=True)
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
        return


def main():
    parser = argparse.ArgumentParser(description="Local nonproduction HealthSync upload receipt server")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=18765)
    parser.add_argument("--token", default="local-test-token")
    args = parser.parse_args()
    server = SyntheticUploadServer((args.host, args.port), Handler, args.token)
    print(f"LOCAL_SERVER_READY url=http://{args.host}:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
