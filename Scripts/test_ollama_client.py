"""Test the macOS client on disposable loopback ports using synthetic requests."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import gzip
import json
from pathlib import Path
import subprocess
import tempfile
import threading


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def handle_api(self):
        if self.path.startswith("/control/"):
            _, _, key, operation = self.path.split("/")
            arrived, release = self.server.gates[key]
            if operation == "release":
                release.set()
                ready = True
            else:
                ready = arrived.wait(4)
            self.send_response(200 if ready else 408)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        base, _, action = self.path.strip("/").split("/")
        self.server.requests.append((self.command, base, action, self.headers.get("Cookie"), data))
        status = 200
        headers = {}
        payload = {
            "version": [{"version": "fixture"}],
            "tags": [{"models": [{"name": "fixture", "size": 512}]}],
            "pull": [{"status": "downloading", "completed": 12, "total": 12}, {"status": "success"}],
            "chat": [{"message": {"content": "確"}}, {"message": {"content": "認"}, "done": True}],
            "delete": [{}],
        }[action]
        if base in self.server.gates:
            arrived, release = self.server.gates[base]
            if action == base.partition("-")[0] and not arrived.is_set():
                arrived.set()
                release.wait(5)
                if action == "version":
                    payload = [{"version": "late"}]
                elif action == "tags":
                    payload = [{"models": [{"name": "late", "size": 7}]}]
                elif action == "delete":
                    status = 503
        if base == "broken-list" and action == "tags":
            payload = [{"unexpected": []}]
        if action == "delete" and base.startswith("reject-"):
            base = base.removeprefix("reject-")
        if base in ("same", "permanent", "other"):
            status = 308 if base == "permanent" else 307
            port = self.server.other if base == "other" else self.server.server_port
            headers["Location"] = f"http://127.0.0.1:{port}/forwarded/api/{action}"
            payload = []
        elif base == "failure":
            status = 503
            payload = [{"error": "offline"}]
        elif base == "interrupted":
            payload = payload[:1]
        elif base == "empty":
            payload = []
        elif base == "stream-error":
            payload = [payload[0], {"error": "server stopped"}, *payload[1:]]
        elif base == "error-at-end":
            payload[-1]["error"] = "incomplete"
        elif base == "separators" and action == "chat":
            payload = [{"message": {"thinking": "…"}, "done": False},
                       {"message": {"content": "A\u2028B\u0085C\u2029D"}}, {"done": True}]
        elif base == "hold" and action == "pull":
            payload = [{"status": "downloading", "completed": 3, "total": 4}, {"error": "stale pull"}]
        elif base in ("long-error", "unknown-length"):
            status = 502
            payload = [{"error": "x" * 65536}]
        body = b"".join(json.dumps(row, ensure_ascii=False).encode() + b"\n" for row in payload)
        if base == "malformed":
            body = body.replace(b"\n", b"\n{broken\n", 1)
        elif base == "spaces":
            body = b"  \r\n" + body.rstrip(b"\n").replace(b"\n", b"\r\n\t \n")
        elif base == "trailing":
            body += b'{"error":"after completion"}\n'
        if base == "exact" and action in ("version", "tags"):
            body = body.ljust(64 * 1024 if action == "version" else 16 * 1024 * 1024)
        elif base.startswith("oversize-") and base.endswith("-" + action):
            # Whitespace keeps the entire response valid JSON past the limit.
            limit = 64 * 1024 if action == "version" else 16 * 1024 * 1024
            body = body.ljust(limit + 1)
            if "compressed" in base:
                headers["Content-Encoding"] = "gzip"
                body = gzip.compress(body, compresslevel=1)
        elif base == "delete-empty" and action == "delete":
            status, body = 204, b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        if base != "unknown-length" and not base.startswith("oversize-unknown-"):
            self.send_header("Content-Length", str(len(body)))
        self.send_header("Set-Cookie", "fixture=example; Path=/")
        self.send_header("Cache-Control", "max-age=3600")
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        if base == "hold":
            head, body = body.split(b"\n", 1)
            self.wfile.write(head + b"\n")
            self.wfile.flush()
            self.server.resume.wait(5)
        elif base == "retry":
            self.server.resume.set()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # Cancellation and bounded reads may close a response early.

    do_GET = do_POST = do_DELETE = handle_api


def exercise(binary):
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server, \
            ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as other:
        server.other = other.server_port
        server.resume = threading.Event()
        server.gates = {
            key: (threading.Event(), threading.Event())
            for key in ("version-late", "tags-late", "delete-late", "pull-late", "tags-cancel")
        }
        other.gates = {}
        for target in (server, other):
            target.requests = []
            threading.Thread(target=target.serve_forever, daemon=True).start()
        try:
            result = subprocess.run([binary, f"http://127.0.0.1:{server.server_port}"], timeout=40)
        finally:
            server.shutdown()
            other.shutdown()
        result.check_returncode()
        assert not other.requests, "A request left the configured origin"
        assert all(cookie is None for _, _, _, cookie, _ in server.requests)
        for path in ("interrupted", "empty", "malformed", "stream-error", "error-at-end", "hold"):
            assert not any(base == path and action == "tags" for _, base, action, _, _ in server.requests)
        deletes = [r[1] for r in server.requests if r[2] == "delete"]
        assert "new" not in deletes and deletes.count("direct") == 1, "Stale delete sent"
        assert sum(base == "new" and action == "tags" for _, base, action, _, _ in server.requests) == 3
        assert sum(base == "retry" and action == "pull" for _, base, action, _, _ in server.requests) == 2
        for base in ("direct", "forwarded"):
            requests = [r for r in server.requests if r[1] == base]
            assert {r[2] for r in requests} == {"version", "tags", "pull", "delete", "chat"}
            assert sum(r[2] == "tags" for r in requests) >= (3 if base == "direct" else 6)
            for method, _, action, _, data in requests:
                if action == "chat":
                    assert method == "POST" and json.loads(data)["messages"][-1]["content"] == "テスト"
                elif action == "pull":
                    assert method == "POST" and json.loads(data)["model"] == "fixture"
                elif action == "delete":
                    assert method == "DELETE" and json.loads(data)["name"] == "fixture"


if __name__ == "__main__":
    root = Path(__file__).resolve().parents[1]
    sources = root / "Sources/Youyaku"
    with tempfile.TemporaryDirectory() as temp:
        binary = Path(temp) / "test-ollama"
        subprocess.run([
            "swiftc", sources / "LLM/OllamaClient.swift", sources / "Models/Settings.swift",
            sources / "Support/AudioDevices.swift", sources / "Support/L10n.swift", sources / "Support/Theme.swift",
            sources / "Speech/RecordingTransition.swift", sources / "Speech/SpeechInputTap.swift",
            sources / "Speech/SpeechRecognizer.swift", root / "Scripts/TestOllamaClient.swift", "-o", binary,
        ], check=True)
        exercise(binary)
