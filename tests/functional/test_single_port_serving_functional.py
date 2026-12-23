import concurrent.futures
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import unittest


ROOT = Path(__file__).resolve().parents[2]
MLX_AGENT_BIN = ROOT / "vendor" / "mlx-agent" / "scripts" / "mlx-agent"
BACKEND_SERVER_SOURCE = """import argparse
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import socket
import threading
import uuid


class BackendState:
    def __init__(self, backend_name, mode):
        self.backend_name = backend_name
        self.mode = mode
        self.lock = threading.Lock()
        self.seen = []
        self.tasks = {}


class RealLoopbackHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send_json(self, status, payload):
        encoded = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(encoded)

    def do_GET(self):
        state = self.server.state
        if self.path == "/health":
            self._send_json(200, {"status": "ok"})
            return
        if self.path == "/_seen":
            with state.lock:
                self._send_json(200, {"seen": list(state.seen)})
            return
        if self.path.startswith("/v1/tasks/"):
            task_id = self.path.split("/", 4)[3]
            with state.lock:
                task = state.tasks.get(task_id)
            if task is None:
                self._send_json(404, {"error": {"code": "task_not_found", "message": "Unknown task"}})
            else:
                self._send_json(200, task)
            return
        self._send_json(404, {"error": {"code": "not_found", "message": "Unknown path"}})

    def do_POST(self):
        state = self.server.state
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length)
        parsed = json.loads(raw) if raw else {}
        with state.lock:
            state.seen.append({
                "path": self.path,
                "body": parsed,
                "authorization": self.headers.get("Authorization"),
                "agent_id": self.headers.get("X-MLX-Agent-Id"),
            })
        if self.path in ("/v1/chat/completions", "/v1/completions", "/v1/responses", "/v1/messages"):
            self._send_json(200, {
                "id": "chatcmpl-" + uuid.uuid4().hex[:8],
                "object": "chat.completion",
                "backend": state.backend_name,
                "model": parsed.get("model"),
                "choices": [{"index": 0, "message": {"role": "assistant", "content": "CONNECTED " + state.backend_name}}],
            })
            return
        if self.path == "/v1/embeddings":
            self._send_json(200, {
                "object": "list",
                "backend": state.backend_name,
                "model": parsed.get("model"),
                "data": [{"object": "embedding", "index": 0, "embedding": [0.1, 0.2, 0.3]}],
            })
            return
        if self.path == "/v1/systemone":
            self._send_json(200, {"backend": state.backend_name, "result": "ok"})
            return
        if self.path == "/v1/tasks":
            task_id = "task-" + uuid.uuid4().hex[:10]
            record = {"id": task_id, "status": "completed", "backend": state.backend_name, "model": parsed.get("model")}
            with state.lock:
                state.tasks[task_id] = record
            self._send_json(202, record)
            return
        self._send_json(404, {"error": {"code": "not_found", "message": "Unknown path"}})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--listen-fd", type=int)
    parser.add_argument("--config", required=True)
    parser.add_argument("--name", required=True)
    parser.add_argument("--mode", default="chat")
    args = parser.parse_args()
    address = ("127.0.0.1", args.port)
    server = ThreadingHTTPServer(address, RealLoopbackHandler, bind_and_activate=args.listen_fd is None)
    if args.listen_fd is not None:
        server.socket.close()
        server.socket = socket.socket(fileno=args.listen_fd)
        server.server_name, server.server_port = address
        server.server_activate()
    server.daemon_threads = True
    server.state = BackendState(args.name, args.mode)
    server.serve_forever()


if __name__ == "__main__":
    main()
"""


def _free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def _lstart_for_pid(pid):
    out = subprocess.check_output(
        ["/bin/ps", "-p", str(pid), "-o", "lstart="],
        env=dict(os.environ, LC_ALL="C"),
        text=True,
        timeout=5,
    )
    return out.strip()


def _http_json(port, method, path, body=None, headers=None, timeout=10):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        req_headers = dict(headers or {})
        payload = None
        if body is not None:
            payload = json.dumps(body).encode("utf-8")
            req_headers.setdefault("Content-Type", "application/json")
        conn.request(method, path, payload, req_headers)
        resp = conn.getresponse()
        raw = resp.read()
        return resp.status, json.loads(raw) if raw else None
    finally:
        conn.close()


class SinglePortServingFunctionalTests(unittest.TestCase):
    def setUp(self):
        if not MLX_AGENT_BIN.is_file():
            self.fail(f"Missing vendored mlx-agent script at {MLX_AGENT_BIN}")
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.root.chmod(0o700)
        self.receipts_root = self.root / "receipts"
        self.serve_dir = self.receipts_root / ".mlx-agent-receipts" / "serve"
        self.serve_dir.mkdir(parents=True, mode=0o700)
        self.receipts_root.chmod(0o700)
        self.receipts_root.joinpath(".mlx-agent-receipts").chmod(0o700)
        self.xdg_home = self.root / "xdg"
        self.xdg_home.mkdir(mode=0o700)
        self.script_path = self.root / "jit_serve.py"
        self.script_path.write_text(BACKEND_SERVER_SOURCE, encoding="utf-8")
        self.script_path.chmod(0o600)
        self.procs = []

    def tearDown(self):
        for proc in reversed(self.procs):
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)
            for stream in (proc.stdout, proc.stderr):
                if stream is not None:
                    try:
                        stream.close()
                    except OSError:
                        pass

    def _wait_health(self, port, proc, deadline_seconds=10):
        import time
        deadline = time.monotonic() + deadline_seconds
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                _, stderr = proc.communicate()
                self.fail(f"Process on port {port} exited with status {proc.returncode}: {stderr}")
            try:
                status, payload = _http_json(port, "GET", "/health", timeout=1)
                if status == 200 and payload == {"status": "ok"}:
                    return
            except OSError:
                time.sleep(0.05)
        self.fail(f"Real process on port {port} did not answer /health")

    def _spawn_backend(self, *, name, model_path, runtime, task_kinds=None, api_key_sha256=None, write_receipt=True):
        Path(model_path).mkdir(exist_ok=True)
        # Keep the port bound until the child takes ownership of the socket.
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
            fd = listener.fileno()
            cfg_path = self.serve_dir / f"{port}.jit-config.json"
            cfg_path.write_text(json.dumps({
                "local_path": model_path,
                "port": port,
                "runtime": runtime,
                "jit": True,
                **({"task_kinds": task_kinds} if task_kinds else {}),
                **({"api_key_sha256": api_key_sha256} if api_key_sha256 else {}),
            }), encoding="utf-8")
            cfg_path.chmod(0o600)
            argv = [
                sys.executable,
                str(self.script_path),
                "--model", model_path,
                "--port", str(port),
                "--listen-fd", str(fd),
                "--config", str(cfg_path),
                "--name", name,
            ]
            proc = subprocess.Popen(
                argv, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, pass_fds=(fd,),
            )
        self.procs.append(proc)
        self._wait_health(port, proc)

        state_path = self.serve_dir / f"{port}.jit-state.json"
        state_path.write_text(json.dumps({"gateway_pid": proc.pid, "model_state": "unloaded"}), encoding="utf-8")
        state_path.chmod(0o600)

        if write_receipt:
            receipt = {
                "schema_version": 1,
                "kind": "serve",
                "repo": None,
                "path": model_path,
                "runtime": runtime,
                "port": port,
                "pid": proc.pid,
                "process_started_at": _lstart_for_pid(proc.pid),
                "argv": argv,
                "jit": True,
                **({"task_kinds": task_kinds} if task_kinds else {}),
                **({"api_key_sha256": api_key_sha256} if api_key_sha256 else {}),
            }
            receipt_path = self.serve_dir / f"{port}.json"
            receipt_path.write_text(json.dumps(receipt), encoding="utf-8")
            receipt_path.chmod(0o600)
        return port, proc

    def _spawn_front_door(self, *, fleet_path=None, api_key_sha256=None):
        port = _free_port()
        cmd = [sys.executable, str(MLX_AGENT_BIN), "serve", "front-door", "--port", str(port)]
        if api_key_sha256:
            cmd.extend(["--api-key-sha256", api_key_sha256])
        else:
            cmd.append("--open-loopback")
        if fleet_path is not None:
            cmd.extend(["--fleet-file", str(fleet_path)])
        cmd.extend(["--receipts-dir", str(self.receipts_root), "--json"])
        env = dict(
            os.environ,
            PYTHONPATH=str(ROOT / "vendor" / "mlx-agent" / "src"),
            PYTHONUNBUFFERED="1",
            XDG_STATE_HOME=str(self.xdg_home),
        )
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, text=True)
        self.procs.append(proc)
        ready_fds, _, _ = select.select([proc.stdout], [], [], 15.0)
        if not ready_fds:
            proc.terminate()
            try:
                _, stderr_out = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                _, stderr_out = proc.communicate(timeout=5)
            self.fail(f"front-door did not emit readiness line within 15s: {stderr_out}")
        line = proc.stdout.readline()
        if not line:
            err = proc.stderr.read() if proc.stderr is not None else ""
            self.fail(f"front-door exited early: {err}")
        ready = json.loads(line)
        self.assertEqual(ready.get("status"), "ok", ready)
        self.assertEqual(ready["data"]["port"], port)
        self._wait_health(port, proc)
        return port, proc

    def test_single_open_loopback_port_routes_concurrent_agents_roles_and_tasks(self):
        coding_path = str(self.root / "coding-model")
        embed_path = str(self.root / "embedding-model")
        image_path = str(self.root / "image-model")

        coding_port, _ = self._spawn_backend(name="coding-backend", model_path=coding_path, runtime="splash")
        embed_port, _ = self._spawn_backend(
            name="embed-backend", model_path=embed_path, runtime="tasks", task_kinds=["embedding"]
        )
        image_port, _ = self._spawn_backend(
            name="image-backend",
            model_path=image_path,
            runtime="tasks",
            task_kinds=["image_generation"],
        )

        fleet_path = self.root / "endpoint-fleet.json"
        fleet_path.write_text(json.dumps([{
            "installedAtLogin": False,
            "slots": [
                {"id": "11111111-1111-1111-1111-111111111111", "enabled": True, "port": coding_port, "modelPath": coding_path, "role": "coding"},
                {"id": "22222222-2222-2222-2222-222222222222", "enabled": True, "port": embed_port, "modelPath": embed_path, "role": "embedding"},
                {"id": "33333333-3333-3333-3333-333333333333", "enabled": True, "port": image_port, "modelPath": image_path, "role": "image"},
            ],
        }]), encoding="utf-8")
        fleet_path.chmod(0o600)

        fd_port, fd_proc = self._spawn_front_door(fleet_path=fleet_path)

        status, models = _http_json(fd_port, "GET", "/v1/models")
        self.assertEqual(status, 200, models)
        by_id = {entry["id"]: entry for entry in models["data"]}
        self.assertTrue({"coding-model", "embedding-model", "image-model"}.issubset(set(by_id.keys())), by_id)
        self.assertEqual(by_id["coding-model"]["roles"], ["coding"])
        self.assertEqual(by_id["embedding-model"]["roles"], ["embedding"])
        self.assertEqual(by_id["image-model"]["roles"], ["image"])

        # Route via model name, role name, optional role param, embeddings, and async tasks + GET task result.
        def run_agent_call(idx):
            if idx % 4 == 0:
                return _http_json(fd_port, "POST", "/v1/chat/completions", {
                    "model": "coding-model",
                    "messages": [{"role": "user", "content": f"ping {idx}"}],
                })
            if idx % 4 == 1:
                return _http_json(fd_port, "POST", "/v1/chat/completions", {
                    "model": "coding",
                    "messages": [{"role": "user", "content": f"role ping {idx}"}],
                })
            if idx % 4 == 2:
                return _http_json(fd_port, "POST", "/v1/chat/completions", {
                    "role": "coding",
                    "messages": [{"role": "user", "content": f"opt role {idx}"}],
                })
            return _http_json(fd_port, "POST", "/v1/embeddings", {
                "model": "embedding",
                "input": f"embed {idx}",
            })

        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(run_agent_call, range(12)))
        for idx, (st, body) in enumerate(results):
            self.assertEqual(st, 200, (idx, body))
            expected_backend = "embed-backend" if idx % 4 == 3 else "coding-backend"
            self.assertEqual(body["backend"], expected_backend)

        # Submit task through single front-door port (by unique task kind and by role) and read it back via GET /v1/tasks/<id>.
        st, submitted = _http_json(fd_port, "POST", "/v1/tasks", {
            "kind": "image_generation",
            "parameters": {"prompt": "sunset"},
        })
        self.assertEqual(st, 202, submitted)
        self.assertEqual(submitted["backend"], "image-backend")
        st_role, submitted_role = _http_json(fd_port, "POST", "/v1/tasks", {
            "kind": "image_generation",
            "role": "image",
            "parameters": {"prompt": "sunrise"},
        })
        self.assertEqual(st_role, 202, submitted_role)
        self.assertEqual(submitted_role["backend"], "image-backend")
        st, fetched = _http_json(fd_port, "GET", f"/v1/tasks/{submitted['id']}")
        self.assertEqual(st, 200, fetched)
        self.assertEqual(fetched["id"], submitted["id"])

        fd_proc.send_signal(signal.SIGTERM)
        self.assertEqual(fd_proc.wait(timeout=10), 0)

    def test_orphaned_jit_config_without_receipt_stays_visible_in_serve_status(self):
        orphan_dir = self.root / "Orphan-Qwen"
        orphan_dir.mkdir(mode=0o700)
        (orphan_dir / "config.json").write_text("{}", encoding="utf-8")
        (orphan_dir / "model.safetensors").write_bytes(b"fixture")
        orphan_port = _free_port()
        cfg_path = self.serve_dir / f"{orphan_port}.jit-config.json"
        state_path = self.serve_dir / f"{orphan_port}.jit-state.json"
        cfg_path.write_text(json.dumps({
            "model": str(orphan_dir),
            "local_path": str(orphan_dir),
            "port": orphan_port,
            "runtime": "mlx_lm",
            "control_token": "orphan-control-token-123456",
            "max_tokens": 8192,
            "state_path": str(state_path),
            "worker_argv": [
                sys.executable, str(self.script_path),
                "--model", str(orphan_dir), "--port", "{worker_port}",
                "--config", str(cfg_path), "--name", "orphan-worker",
            ],
        }), encoding="utf-8")
        cfg_path.chmod(0o600)
        real_jit_serve = ROOT / "vendor" / "mlx-agent" / "src" / "mlx_agent" / "jit_serve.py"
        env = dict(
            os.environ,
            PYTHONPATH=str(ROOT / "vendor" / "mlx-agent" / "src"),
            PYTHONUNBUFFERED="1",
            XDG_STATE_HOME=str(self.xdg_home),
        )
        proc = subprocess.Popen(
            [
                sys.executable, str(real_jit_serve),
                "--model", str(orphan_dir),
                "--port", str(orphan_port),
                "--config", str(cfg_path),
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            env=env,
            text=True,
        )
        self.procs.append(proc)
        self._wait_health(orphan_port, proc)
        self.assertFalse((self.serve_dir / f"{orphan_port}.json").exists())

        out = subprocess.check_output(
            [sys.executable, str(MLX_AGENT_BIN), "serve", "status", "--receipts-dir", str(self.receipts_root), "--json"],
            env=env,
            text=True,
            timeout=10,
        )
        payload = json.loads(out)
        self.assertEqual(payload["status"], "ok")
        matches = [row for row in payload["data"]["servers"] if row["port"] == orphan_port]
        self.assertEqual(len(matches), 1, payload)
        self.assertTrue(matches[0]["alive"])
        self.assertTrue(matches[0]["argv_match"])
        self.assertEqual(matches[0]["path"], str(orphan_dir))

    def test_key_protected_front_door_rejects_missing_auth_and_routes_with_bearer(self):
        raw_key = "mlxw_" + "k" * 64
        digest = hashlib.sha256(raw_key.encode("utf-8")).hexdigest()
        model_path = str(self.root / "protected-model")
        backend_port, _ = self._spawn_backend(
            name="protected-backend", model_path=model_path, runtime="mlx_lm", api_key_sha256=digest
        )
        fd_port, _ = self._spawn_front_door(api_key_sha256=digest)
        st_unauth, err = _http_json(fd_port, "GET", "/v1/models")
        self.assertEqual(st_unauth, 401, err)
        st_origin, origin_err = _http_json(
            fd_port,
            "GET",
            "/v1/models",
            headers={"Authorization": "Bearer " + raw_key, "Origin": "https://evil.example"},
        )
        self.assertEqual(st_origin, 403, origin_err)
        self.assertEqual(origin_err["error"]["code"], "invalid_origin")
        st_auth, models = _http_json(
            fd_port, "GET", "/v1/models", headers={"Authorization": "Bearer " + raw_key}
        )
        self.assertEqual(st_auth, 200, models)
        self.assertEqual([row["id"] for row in models["data"]], ["protected-model"])
        st_post, reply = _http_json(
            fd_port,
            "POST",
            "/v1/chat/completions",
            {"model": "protected-model", "messages": [{"role": "user", "content": "hi"}]},
            headers={"Authorization": "Bearer " + raw_key},
        )
        self.assertEqual(st_post, 200, reply)
        self.assertEqual(reply["backend"], "protected-backend")
        _, seen = _http_json(backend_port, "GET", "/_seen")
        self.assertEqual(len(seen["seen"]), 1)
