"""Test the macOS client on disposable loopback ports using synthetic requests."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import tempfile
import threading


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def handle_api(self):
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
        if base in ("same", "permanent", "other"):
            status = 308 if base == "permanent" else 307
            port = self.server.other if base == "other" else self.server.server_port
            headers["Location"] = f"http://127.0.0.1:{port}/forwarded/api/{action}"
            payload = []
        elif base == "failure":
            status = 503
            payload = [{"error": "offline"}]
        body = b"".join(json.dumps(row, ensure_ascii=False).encode() + b"\n" for row in payload)
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Set-Cookie", "fixture=example; Path=/")
        self.send_header("Cache-Control", "max-age=3600")
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_DELETE = handle_api


def exercise(binary):
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server, \
            ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as other:
        server.other = other.server_port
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
