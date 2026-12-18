import hashlib
import http.client
import json
import re
import socket
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
VENDOR_SRC = ROOT / "vendor" / "mlx-agent" / "src"
if not VENDOR_SRC.is_dir():
    raise RuntimeError(f"Missing vendored mlx-agent source directory: {VENDOR_SRC}")
if str(VENDOR_SRC) not in sys.path:
    sys.path.insert(0, str(VENDOR_SRC))

from mlx_agent import cli as mlx_cli  # noqa: E402
from mlx_agent import front_door, jit_serve, memory_policy, task_serve  # noqa: E402


def _synthetic_bearer(seed: str) -> tuple[str, str]:
    raw = "mlxw_" + hashlib.sha256(seed.encode("utf-8")).hexdigest()
    digest = hashlib.sha256(raw.encode("utf-8")).hexdigest()
    return raw, digest


def _extract_swift_flags(rel_paths: tuple[str, ...]) -> dict[str, set[str]]:
    found: dict[str, set[str]] = {}
    flag_re = re.compile(r'"(--[a-z0-9-]+)"')
    for rel in rel_paths:
        path = (ROOT / rel).resolve()
        if not path.is_relative_to(ROOT) or path.is_symlink() or not path.is_file():
            raise AssertionError(f"Unsafe or missing Swift file: {rel}")
        text = path.read_text(encoding="utf-8")
        found[rel] = set(flag_re.findall(text))
    return found


def _collect_parser_flags(parser) -> set[str]:
    flags: set[str] = set()
    stack = [parser]
    while stack:
        current = stack.pop()
        for action in getattr(current, "_actions", ()):
            for opt in getattr(action, "option_strings", ()):
                if opt.startswith("--"):
                    flags.add(opt)
            sub = getattr(action, "choices", None)
            if isinstance(sub, dict):
                stack.extend(sub.values())
    return flags


class SwiftMlxAgentContractTests(unittest.TestCase):
    def test_swift_cli_flags_and_representative_commands_parse_against_live_cli(self):
        swift_files = (
            "mlx-mac/mlx-mac/Models/EndpointModels.swift",
            "mlx-mac/mlx-mac/Services/FrontDoor.swift",
            "mlx-mac/mlx-mac/Services/WorkbenchAPI.swift",
            "mlx-mac/mlx-mac/Services/TailnetSharing.swift",
            "mlx-mac/mlx-mac/Services/DuplicationPolicy.swift",
            "mlx-mac/mlx-mac/Services/ServingProfiles.swift",
        )
        parser = mlx_cli.build_parser()
        known_flags = _collect_parser_flags(parser)
        # `mlx-agent lab` delegates to mlx_agent.lab (parse_known_args passthrough).
        lab_passthrough_flags = {"--artifacts", "--database", "--reviewer-id"}
        swift_flags = _extract_swift_flags(swift_files)
        for rel, flags in swift_flags.items():
            unknown = sorted(flag for flag in flags if flag not in known_flags and flag not in lab_passthrough_flags)
            self.assertEqual(unknown, [], f"Unknown mlx-agent CLI flag(s) in {rel}: {unknown}")

        # Verify Phase 1 FrontDoor & EndpointModels fixes are present in Swift source.
        fd_src = (ROOT / "mlx-mac/mlx-mac/Services/FrontDoor.swift").read_text(encoding="utf-8")
        self.assertIn('"--receipts-dir", receiptDirectory', fd_src)
        self.assertIn("models: listening.chatModels", fd_src)

        em_src = (ROOT / "mlx-mac/mlx-mac/Models/EndpointModels.swift").read_text(encoding="utf-8")
        self.assertIn("var policyUpdateArguments: [String]", em_src)

        _, digest = _synthetic_bearer("cli-parity")
        sample_invocations = [
            [
                "serve", "start", "--repo", "org/model", "--runtime", "mlx_lm",
                "--receipts-dir", "/tmp/receipts", "--port", "8901", "--jit",
                "--idle-timeout", "600", "--keep-loaded", "--no-release-after-request",
                "--min-headroom-gb", "2.0", "--memory-budget-gb", "8.0",
                "--unload-under-pressure", "--context-tokens", "8192",
                "--execution-wait", "30", "--shared-prefix-cache-mib", "128",
                "--adaptive-prefix-scheduling",
                "--max-tokens", "131072",
                "--default-temperature", "0.7", "--default-top-p", "0.95",
                "--default-top-k", "40", "--default-min-p", "0.05",
                "--default-repetition-penalty", "1.05",
                "--default-presence-penalty", "0.2",
                "--default-frequency-penalty", "0.1",
                "--default-seed", "42",
                "--api-key-sha256", digest,
                "--confirm", "--preview-hash", "a" * 64,
            ],
            [
                "serve", "start", "--path", "/Models/moe", "--runtime", "mlx_lm",
                "--receipts-dir", "/tmp/receipts", "--port", "8902", "--jit",
                "--ssd-moe-expert-memory-gb", "12.5",
                "--confirm", "--preview-hash", "c" * 64,
            ],
            [
                "serve", "start", "--path", "/Models/vlm", "--runtime", "mlx-vlm",
                "--receipts-dir", "/tmp/receipts", "--port", "8903", "--jit",
                "--prefix-cache-gib", "16",
                "--confirm", "--preview-hash", "d" * 64,
            ],
            [
                "serve", "start", "--path", "/Models/splash", "--runtime", "splash",
                "--receipts-dir", "/tmp/receipts", "--port", "8905", "--jit",
                "--splash-max-memory-gb", "48", "--splash-max-context", "65536",
                "--splash-expert-memory-gb", "off", "--splash-ple-memory-gb", "4.0",
                "--splash-sparse-kv-memory-gb", "8.0", "--splash-weights", "auto",
                "--confirm", "--preview-hash", "e" * 64,
            ],
            [
                "serve", "policy", "--port", "8901", "--expected-pid", "4242",
                "--idle-timeout", "600", "--keep-loaded",
                "--no-release-after-request", "--execution-wait", "0",
                "--clear-memory-budget", "--receipts-dir", "/tmp/receipts",
            ],
            [
                "serve", "front-door", "--port", "8939",
                "--api-key-sha256", digest, "--receipts-dir", "/tmp/receipts",
                "--json", "--watch-parent",
            ],
            ["serve", "status", "--receipts-dir", "/tmp/receipts", "--json"],
            ["serve", "discover", "--receipts-dir", "/tmp/receipts"],
            ["serve", "stop", "--port", "8901", "--receipts-dir", "/tmp/receipts"],
            ["serve", "unload", "--port", "8901", "--receipts-dir", "/tmp/receipts"],
            ["serve", "duplication-policy", "--allow-model", "/models/a", "--confirm"],
            [
                "serve", "tailnet", "start", "--port", "8901", "--https-port", "8443",
                "--receipts-dir", "/tmp/receipts", "--confirm",
                "--preview-hash", "b" * 64, "--share-id", "share-1", "--watch-parent",
            ],
        ]
        for argv in sample_invocations:
            ns = parser.parse_args(argv)
            self.assertIsNotNone(ns, argv)
            if argv[:2] == ["serve", "front-door"]:
                self.assertEqual(ns.receipts_dir, ["/tmp/receipts"])

    def test_http_routes_and_systemone_fields_match_swift_sources(self):
        qc_src = (ROOT / "mlx-mac/mlx-mac/Services/QuickConnectSnippets.swift").read_text(encoding="utf-8")
        fd_src = (ROOT / "mlx-mac/mlx-mac/Services/FrontDoor.swift").read_text(encoding="utf-8")
        for path in front_door.CHAT_PATHS:
            if path in ("/v1/chat/completions", "/v1/responses", "/v1/messages"):
                self.assertIn(path.removeprefix("/v1"), qc_src)
        for path in front_door.TASK_PATHS:
            self.assertIn(path.removeprefix("/v1"), qc_src)
        self.assertIn("v1/models", fd_src)
        self.assertIn("health", fd_src)
        self.assertEqual(task_serve.SYSTEMONE_FIELDS, frozenset({"model", "state", "questions"}))
        for key in task_serve.SYSTEMONE_FIELDS:
            self.assertIn(f'"{key}"', qc_src)

    def test_memory_policy_coding_keys_and_reset_semantics_match_engine(self):
        em_src = (ROOT / "mlx-mac/mlx-mac/Models/EndpointModels.swift").read_text(encoding="utf-8")
        expected_keys = (
            "idle_timeout_seconds",
            "keep_loaded",
            "minimum_headroom_gb",
            "model_memory_budget_gb",
            "unload_under_pressure",
            "context_tokens",
            "release_after_request",
            "execution_wait_seconds",
        )
        for key in expected_keys:
            self.assertIn(f'"{key}"', em_src)

        parser = mlx_cli.build_parser()
        ns_reset = parser.parse_args([
            "serve", "policy", "--port", "8901", "--expected-pid", "1234",
            "--idle-timeout", "0", "--keep-loaded",
            "--no-release-after-request", "--execution-wait", "0",
        ])
        parsed_reset = memory_policy.from_cli(ns_reset)
        normalized = memory_policy.validate(parsed_reset)
        self.assertEqual(normalized["idle_timeout_seconds"], 0)
        self.assertTrue(normalized["keep_loaded"])
        self.assertEqual(memory_policy.execution_wait_seconds(normalized), 0)
        self.assertFalse(memory_policy.releases_after_request(normalized))

    def test_public_model_name_matches_front_door_coordinator(self):
        cases = [
            "/Users/demo/.cache/huggingface/hub/models--mlx-community--gemma-3-4b/snapshots/abcdef123",
            "/Users/demo/models/custom-local-model",
        ]
        for path in cases:
            py_name = jit_serve.public_model_name(path)
            if "models--" in path:
                self.assertEqual(py_name, "mlx-community/gemma-3-4b")
            else:
                self.assertEqual(py_name, "custom-local-model")

    def test_real_loopback_front_door_server_routing_and_error_contracts(self):
        secret_val, digest = _synthetic_bearer("loopback-contract")

        def make_backend(payload_fn):
            class Handler(BaseHTTPRequestHandler):
                def log_message(self, format, *args):
                    return

                def do_POST(self):
                    length = int(self.headers.get("Content-Length", "0"))
                    raw_body = self.rfile.read(length) if length > 0 else b"{}"
                    body = json.loads(raw_body.decode("utf-8"))
                    status, resp = payload_fn(self.path, body)
                    encoded = json.dumps(resp).encode("utf-8")
                    self.send_response(status)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(encoded)))
                    self.end_headers()
                    self.wfile.write(encoded)

            srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            self.addCleanup(srv.server_close)
            self.addCleanup(srv.shutdown)
            return srv.server_address[1]

        chat_port = make_backend(lambda p, b: (200, {"backend": "chat", "path": p, "model": b.get("model")}))
        embed_port = make_backend(lambda p, b: (200, {"backend": "embed", "path": p, "model": b.get("model")}))
        sysone_port = make_backend(lambda p, b: (200, {"backend": "systemone", "path": p, "keys": sorted(b.keys())}))
        dup_a_port = make_backend(lambda p, b: (200, {"backend": "dup-a"}))
        dup_b_port = make_backend(lambda p, b: (200, {"backend": "dup-b"}))

        entries = [
            {"repo": "gemma-3", "port": chat_port, "runtime": "mlx_lm", "jit": True, "api_key_sha256": digest, "alive": True, "argv_match": True},
            {"repo": "bge-small", "port": embed_port, "runtime": "tasks", "task_kinds": ["embedding"], "api_key_sha256": digest, "alive": True, "argv_match": True},
            {"repo": "systemone-clf", "port": sysone_port, "runtime": "tasks", "task_kinds": ["classification"], "api_key_sha256": digest, "alive": True, "argv_match": True},
            {"repo": "dup-chat", "port": dup_a_port, "runtime": "mlx_lm", "jit": True, "api_key_sha256": digest, "alive": True, "argv_match": True},
            {"repo": "dup-chat", "port": dup_b_port, "runtime": "mlx_lm", "jit": True, "api_key_sha256": digest, "alive": True, "argv_match": True},
        ]
        config = {"port": 0, "api_key_sha256": digest}
        fd = front_door.FrontDoorServer(("127.0.0.1", 0), config, discover=lambda: {"services": entries, "errors": []})
        fd_thread = threading.Thread(target=fd.serve_forever, daemon=True)
        fd_thread.start()
        self.addCleanup(fd.server_close)
        self.addCleanup(fd.shutdown)
        fd_port = fd.server_address[1]

        def call(method: str, path: str, body: dict | None = None, auth: str | None = secret_val):
            conn = http.client.HTTPConnection("127.0.0.1", fd_port, timeout=5)
            headers = {}
            payload = b""
            if auth is not None:
                headers["Authorization"] = f"Bearer {auth}"
            if body is not None:
                payload = json.dumps(body).encode("utf-8")
                headers["Content-Type"] = "application/json"
                headers["Content-Length"] = str(len(payload))
            conn.request(method, path, body=payload if body is not None else None, headers=headers)
            resp = conn.getresponse()
            data = json.loads(resp.read().decode("utf-8"))
            conn.close()
            return resp.status, data

        # 401 when missing/invalid bearer
        st, _ = call("GET", "/v1/models", auth=None)
        self.assertEqual(st, 401)
        st, _ = call("GET", "/v1/models", auth="wrong")
        self.assertEqual(st, 401)

        # 200 /v1/models excludes colliding dup-chat
        st, models = call("GET", "/v1/models")
        self.assertEqual(st, 200)
        ids = [row["id"] for row in models["data"]]
        self.assertEqual(sorted(ids), ["bge-small", "gemma-3", "systemone-clf"])

        # 200 routing to chat, embeddings, systemone
        st, resp = call("POST", "/v1/chat/completions", {"model": "gemma-3", "messages": []})
        self.assertEqual(st, 200)
        self.assertEqual(resp["backend"], "chat")

        st, resp = call("POST", "/v1/embeddings", {"model": "bge-small", "input": "hi"})
        self.assertEqual(st, 200)
        self.assertEqual(resp["backend"], "embed")

        st, resp = call("POST", "/v1/systemone", {"model": "systemone-clf", "state": "s", "questions": ["q"]})
        self.assertEqual(st, 200)
        self.assertEqual(resp["keys"], ["model", "questions", "state"])

        # 400 unsupported_endpoint when posting typed route to chat endpoint
        st, err = call("POST", "/v1/chat/completions", {"model": "systemone-clf", "messages": []})
        self.assertEqual(st, 400)
        self.assertEqual(err["error"]["code"], "unsupported_endpoint")

        # 409 ambiguous_model on duplicate route
        st, err = call("POST", "/v1/chat/completions", {"model": "dup-chat", "messages": []})
        self.assertEqual(st, 409)
        self.assertEqual(err["error"]["code"], "ambiguous_model")


if __name__ == "__main__":
    unittest.main()
