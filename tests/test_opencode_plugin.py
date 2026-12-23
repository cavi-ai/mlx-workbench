import hashlib
import json
import os
import subprocess
import tempfile
import textwrap
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
PLUGIN = ROOT / "integrations" / "opencode" / "mlx-workbench.ts"


class _ModelsHandler(BaseHTTPRequestHandler):
    payload = {"data": []}
    expected_auth = None

    def do_GET(self):
        self.server.request_received.set()
        if self.path != "/v1/models":
            self.send_error(404)
            return
        auth = self.headers.get("Authorization")
        if self.expected_auth is None:
            if auth:
                self.send_error(401)
                return
        elif auth != self.expected_auth:
            self.send_error(401)
            return
        body = json.dumps(self.payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        return


class OpenCodePluginTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.home = Path(self.temporary.name)
        self.state = self.home / "Library" / "Application Support" / "mlx-workbench"
        (self.state / "keys").mkdir(parents=True)
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), _ModelsHandler)
        self.server.request_received = threading.Event()
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.port = self.server.server_address[1]
        self.plugin_dir = self.home / "plugin"
        self.plugin_dir.mkdir()
        stub = self.plugin_dir / "node_modules" / "@opencode" / "plugin"
        stub.mkdir(parents=True)
        (stub / "package.json").write_text(
            json.dumps({"name": "@opencode/plugin", "type": "module", "exports": "./index.js"}),
            encoding="utf-8",
        )
        (stub / "index.js").write_text(
            "export const Plugin = { define(value) { return value; } };\n",
            encoding="utf-8",
        )
        (self.plugin_dir / "mlx-workbench.ts").write_text(PLUGIN.read_text(encoding="utf-8"), encoding="utf-8")

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.temporary.cleanup()

    def write_fleet(self, digest=None):
        door = {"port": self.port}
        if digest is not None:
            door["apiKeySHA256"] = digest
        (self.state / "endpoint-fleet.json").write_text(json.dumps({"frontDoor": door}), encoding="utf-8")

    def run_front_door(self):
        script = self.plugin_dir / "run.mjs"
        script.write_text(
            textwrap.dedent(
                """
                import { frontDoor } from "./mlx-workbench.ts";
                const door = await frontDoor();
                process.stdout.write(JSON.stringify(door ?? null));
                """
            ),
            encoding="utf-8",
        )
        environment = dict(os.environ)
        environment["HOME"] = str(self.home)
        result = subprocess.run(
            ["node", "--experimental-strip-types", str(script)],
            cwd=self.plugin_dir,
            env=environment,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_matching_digest_lists_chat_routes_and_skips_task_routes(self):
        key = "a" * 32
        digest = hashlib.sha256(key.encode()).hexdigest()
        (self.state / "keys" / f"{digest}.key").write_text(key + "\n", encoding="utf-8")
        self.write_fleet(digest)
        _ModelsHandler.expected_auth = "Bearer " + key
        _ModelsHandler.payload = {
            "data": [
                {"id": "chat-model", "max_model_len": 4096, "vision": True},
                {"id": "task-model", "task_kinds": ["image"]},
            ]
        }
        door = self.run_front_door()
        self.assertEqual(door["baseURL"], f"http://127.0.0.1:{self.port}/v1")
        self.assertEqual(door["apiKey"], key)
        self.assertEqual(door["routes"], [{"id": "chat-model", "context": 4096, "vision": True}])

    def test_digest_mismatch_skips_route_request(self):
        key = "b" * 32
        digest = hashlib.sha256(key.encode()).hexdigest()
        (self.state / "keys" / f"{digest}.key").write_text("c" * 32, encoding="utf-8")
        self.write_fleet(digest)
        self.assertIsNone(self.run_front_door())
        self.assertFalse(self.server.request_received.is_set())

    def test_missing_port_lists_nothing(self):
        (self.state / "endpoint-fleet.json").write_text(json.dumps({"frontDoor": {}}), encoding="utf-8")
        self.assertIsNone(self.run_front_door())


if __name__ == "__main__":
    unittest.main()
