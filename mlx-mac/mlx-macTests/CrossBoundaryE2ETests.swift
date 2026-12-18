import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import mlx_workbench

/// Verify Swift arguments and policy values against the pinned MLX Agent Python parser.
final class CrossBoundaryE2ETests: XCTestCase {

    // MARK: - Repo & Sandbox Containment Helpers

    /// Resolve <repoRoot>/vendor/mlx-agent/src strictly from #filePath without trusting cwd.
    private static func resolveVendorMLXAgentSrc() throws -> (repoRoot: URL, vendorSrc: URL) {
        let testFileURL = URL(fileURLWithPath: #filePath).standardizedFileURL
        // .../mlx-mac/mlx-macTests/CrossBoundaryE2ETests.swift -> up 3 levels = repo root
        let repoRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
        let vendorSrc = repoRoot
            .appendingPathComponent("vendor/mlx-agent/src", isDirectory: true)
            .standardizedFileURL

        let cliFile = vendorSrc.appendingPathComponent("mlx_agent/cli.py")
        guard FileManager.default.fileExists(atPath: cliFile.path) else {
            throw NSError(
                domain: "CrossBoundaryE2ETests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Expected pinned vendor/mlx-agent/src at \(vendorSrc.path)"]
            )
        }
        guard vendorSrc.path.hasPrefix(repoRoot.path + "/") else {
            throw NSError(
                domain: "CrossBoundaryE2ETests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "vendor/mlx-agent/src escaped repository root"]
            )
        }
        return (repoRoot, vendorSrc)
    }

    private static func pythonSupports311(_ url: URL) -> Bool {
        let probe = Process()
        probe.executableURL = url
        probe.arguments = ["-c", "import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        do {
            try probe.run()
            probe.waitUntilExit()
            return probe.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func resolvePythonExecutable(repoRoot: URL) throws -> URL {
        var candidates: [URL] = [
            repoRoot.appendingPathComponent(".venv/bin/python3"),
            URL(fileURLWithPath: "/opt/homebrew/bin/python3"),
            URL(fileURLWithPath: "/usr/local/bin/python3"),
        ]
        if let preferred = WorkbenchPython.preferredExecutable(repoRoot: repoRoot) {
            candidates.append(preferred)
        }
        candidates.append(URL(fileURLWithPath: "/usr/bin/python3"))

        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            if pythonSupports311(candidate) {
                return candidate
            }
        }
        throw NSError(
            domain: "CrossBoundaryE2ETests",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "No executable python3 >= 3.11 found for E2E subprocess tests"]
        )
    }

    /// Create an isolated temporary directory verified not to be a symlink, cleaned up automatically.
    private func makeIsolatedTempDir(prefix: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let values = try dir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        XCTAssertEqual(values.isSymbolicLink, false, "Temp directory must not be a symlink")
        XCTAssertEqual(values.isDirectory, true, "Temp directory must be a directory")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }


    private static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Run a short-lived Python snippet against pinned vendor/mlx-agent/src and return stdout/stderr/status.
    private static func runPythonOneShot(
        python: URL,
        vendorSrc: URL,
        code: String,
        arguments: [String] = [],
        timeout: TimeInterval = 20
    ) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = python
        process.arguments = ["-c", code] + arguments
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = vendorSrc.path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let outCollector = DataCollector()
        let errCollector = DataCollector()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                outCollector.append(chunk)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                errCollector.append(chunk)
            }
        }

        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if process.isRunning {
            process.terminate()
            let killDeadline = Date().addingTimeInterval(1.5)
            while process.isRunning && Date() < killDeadline {
                usleep(20_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            throw NSError(
                domain: "CrossBoundaryE2ETests",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Python one-shot timed out after \(timeout)s"]
            )
        }
        process.waitUntilExit()
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        outCollector.append(outPipe.fileHandleForReading.readDataToEndOfFile())
        errCollector.append(errPipe.fileHandleForReading.readDataToEndOfFile())

        let stdout = String(data: outCollector.data(), encoding: .utf8) ?? ""
        let stderr = String(data: errCollector.data(), encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }

    // MARK: - Python Output Capture

    private final class DataCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.lock()
            buffer.append(chunk)
            lock.unlock()
        }

        func data() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return buffer
        }
    }


    // MARK: - MLX Agent Argument Parity

    func testRealMLXAgentCLISubprocessArgparseParity() throws {
        let (repoRoot, vendorSrc) = try Self.resolveVendorMLXAgentSrc()
        let python = try Self.resolvePythonExecutable(repoRoot: repoRoot)
        let tempDir = try makeIsolatedTempDir(prefix: "e2e-argparse")
        let receiptsPath = tempDir.appendingPathComponent("receipts", isDirectory: true).path
        let syntheticDigest = Self.sha256Hex("e2e-argparse-\(UUID().uuidString)")
        let syntheticKeyFile = tempDir.appendingPathComponent("api.key").path
        let syntheticPreviewHash = String(repeating: "a", count: 64)
        let syntheticReceipt = tempDir.appendingPathComponent("lora-receipt.json").path


        // 1a. Standard serveArguments
        let standardArgv = WorkbenchAPI.serveArguments(
            model: "mlx-community/Qwen3-0.6B-4bit",
            runtime: "mlx_lm",
            port: 8092,
            receipts: receiptsPath,
            previewHash: syntheticPreviewHash
        )

        // 1b. JIT + memory policy serveArguments
        let activeMemoryPolicy = EndpointMemoryPolicy(
            idleTimeoutSeconds: 600,
            keepLoaded: false,
            minimumHeadroomGB: 2,
            modelMemoryBudgetGB: 24,
            unloadUnderPressure: true,
            contextTokens: 32768,
            releaseAfterRequest: false,
            executionWaitSeconds: 45
        )
        let jitPolicyArgv = WorkbenchAPI.serveArguments(
            model: "mlx-community/Qwen3-0.6B-4bit",
            runtime: "mlx_lm",
            port: 8092,
            receipts: receiptsPath,
            jit: true,
            memoryPolicy: activeMemoryPolicy,
            previewHash: syntheticPreviewHash,
            apiKeySHA256: syntheticDigest
        )

        // 1c. Shared prefix cache serveArguments
        let sharedPrefixArgv = WorkbenchAPI.serveArguments(
            model: "mlx-community/Qwen3-0.6B-4bit",
            runtime: "mlx_lm",
            port: 8092,
            receipts: receiptsPath,
            jit: true,
            memoryPolicy: .automatic,
            previewHash: syntheticPreviewHash,
            sharedPrefixCacheMiB: 256,
            apiKeyFile: syntheticKeyFile
        )

        // 1d. Splash preset + Splash launch options serveArguments
        let splashLaunchOptions = LocalInferenceOptions(
            splashDraftModel: tempDir.appendingPathComponent("draft-model").path,
            splashChatTemplate: tempDir.appendingPathComponent("template.jinja").path
        )
        let splashServeArgv = WorkbenchAPI.serveArguments(
            model: "mlx-community/Qwen3-32B-4bit",
            runtime: "splash",
            port: 8093,
            receipts: receiptsPath,
            jit: true,
            previewHash: syntheticPreviewHash,
            requestDefaults: splashLaunchOptions,
            profileName: "e2e-splash-preset"
        )

        // 1e. Strata options appended to serveArguments
        let strataOptions = StrataComparisonOptions(
            speculation: false,
            expertMemoryGB: 8.0,
            contextTokens: 65536,
            decoding: "lookup"
        )
        let strataServeArgv = WorkbenchAPI.serveArguments(
            model: "mlx-community/Qwen3-MoE-4bit",
            runtime: "strata",
            port: 8094,
            receipts: receiptsPath,
            jit: true,
            memoryPolicy: .automatic,
            previewHash: syntheticPreviewHash
        ) + strataOptions.arguments

        // 1f. Trained adapter launch arguments

        let trainedAdapterArgv = WorkbenchAPI.trainedAdapterArguments(
            receipt: syntheticReceipt,
            port: 8095,
            receipts: receiptsPath,
            previewHash: syntheticPreviewHash
        )

        let cases: [[String: Any]] = [
            ["name": "serve_standard", "argv": standardArgv],
            ["name": "serve_jit_memory_policy", "argv": jitPolicyArgv],
            ["name": "serve_shared_prefix_cache", "argv": sharedPrefixArgv],
            ["name": "serve_splash_preset", "argv": splashServeArgv],
            ["name": "serve_strata_options", "argv": strataServeArgv],
            ["name": "trained_adapter_eager", "argv": trainedAdapterArgv],
        ]

        let casesJSON = try String(data: JSONSerialization.data(withJSONObject: cases), encoding: .utf8)!
        let pythonScript = """
        import json, sys
        from mlx_agent.cli import build_parser

        cases = json.loads(sys.argv[1])
        parser = build_parser()
        results = []
        for item in cases:
            name = item["name"]
            argv = item["argv"]
            ns = parser.parse_args(argv)
            results.append({"name": name, "parsed_keys": sorted(vars(ns).keys())})
        print(json.dumps({"ok": True, "count": len(results), "results": results}))
        """

        let outcome = try Self.runPythonOneShot(
            python: python,
            vendorSrc: vendorSrc,
            code: pythonScript,
            arguments: [casesJSON]
        )
        XCTAssertEqual(
            outcome.exitCode,
            0,
            "Real mlx_agent.cli.build_parser().parse_args failed.\nstdout:\n\(outcome.stdout)\nstderr:\n\(outcome.stderr)"
        )
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8)) as? [String: Any]
        )
        XCTAssertEqual(payload["ok"] as? Bool, true)
        XCTAssertEqual(payload["count"] as? Int, cases.count)
    }


    // MARK: - Endpoint Memory Policy Round-Trip

    func testRealEndpointMemoryPolicyResetAndReadbackRoundTrip() throws {
        let (repoRoot, vendorSrc) = try Self.resolveVendorMLXAgentSrc()
        let python = try Self.resolvePythonExecutable(repoRoot: repoRoot)
        let tempDir = try makeIsolatedTempDir(prefix: "e2e-mem-policy")
        let receiptsPath = tempDir.appendingPathComponent("receipts", isDirectory: true).path

        let pythonScript = """
        import json, sys
        from mlx_agent.cli import build_parser
        from mlx_agent import memory_policy

        argv = json.loads(sys.argv[1])
        ns = build_parser().parse_args(argv)
        raw_policy = memory_policy.from_cli(ns)
        validated = memory_policy.validate(raw_policy)
        print(json.dumps(validated, sort_keys=True))
        """

        func roundTrip(_ policy: EndpointMemoryPolicy, includeClearBudget: Bool = false) throws -> (decoded: EndpointMemoryPolicy, rawJSON: [String: Any]) {
            var argv = [
                "serve", "policy",
                "--port", "8092",
                "--expected-pid", "1001",
                "--receipts-dir", receiptsPath,
            ] + policy.policyUpdateArguments
            if includeClearBudget {
                argv.append("--clear-memory-budget")
            }
            let argvJSON = try String(data: JSONSerialization.data(withJSONObject: argv), encoding: .utf8)!
            let outcome = try Self.runPythonOneShot(
                python: python,
                vendorSrc: vendorSrc,
                code: pythonScript,
                arguments: [argvJSON]
            )
            XCTAssertEqual(
                outcome.exitCode,
                0,
                "memory_policy round-trip failed.\nstdout:\n\(outcome.stdout)\nstderr:\n\(outcome.stderr)"
            )
            let data = Data(outcome.stdout.utf8)
            let decoded = try JSONDecoder().decode(EndpointMemoryPolicy.self, from: data)
            let rawJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (decoded, rawJSON)
        }

        // 3a. Active state (executionWaitSeconds: 60, releaseAfterRequest: true)
        let activePolicy = EndpointMemoryPolicy(
            idleTimeoutSeconds: 600,
            keepLoaded: false,
            minimumHeadroomGB: 2,
            modelMemoryBudgetGB: 16,
            unloadUnderPressure: true,
            contextTokens: 32768,
            releaseAfterRequest: true,
            executionWaitSeconds: 60
        )
        let activeResult = try roundTrip(activePolicy)
        XCTAssertEqual(activeResult.decoded.executionWaitSeconds, 60)
        XCTAssertEqual(activeResult.decoded.releaseAfterRequest, true)
        XCTAssertEqual(activeResult.decoded.unloadUnderPressure, true)
        XCTAssertEqual(activeResult.decoded.modelMemoryBudgetGB, 16)
        XCTAssertEqual(activeResult.decoded.contextTokens, 32768)
        XCTAssertEqual(activeResult.decoded, activePolicy)
        XCTAssertTrue(activeResult.decoded.matchesEffective(activePolicy))

        // 3b. Cleared state (releaseAfterRequest: nil, executionWaitSeconds: nil)
        let clearedPolicy = EndpointMemoryPolicy(
            idleTimeoutSeconds: 600,
            keepLoaded: false,
            minimumHeadroomGB: 2,
            modelMemoryBudgetGB: nil,
            unloadUnderPressure: nil,
            contextTokens: nil,
            releaseAfterRequest: nil,
            executionWaitSeconds: nil
        )
        let clearedResult = try roundTrip(clearedPolicy, includeClearBudget: true)
        XCTAssertEqual(clearedResult.rawJSON["release_after_request"] as? Bool, false)
        XCTAssertEqual(clearedResult.rawJSON["execution_wait_seconds"] as? Int, 0)
        XCTAssertEqual(clearedResult.decoded.releaseAfterRequest, false)
        XCTAssertEqual(clearedResult.decoded.executionWaitSeconds, 0)

        // Canonical equality: 0 == nil and false == nil
        XCTAssertEqual(clearedResult.decoded, clearedPolicy)
        XCTAssertTrue(clearedResult.decoded.matchesEffective(clearedPolicy))
        let explicitOffPolicy = EndpointMemoryPolicy(
            idleTimeoutSeconds: 600,
            keepLoaded: false,
            minimumHeadroomGB: 2,
            modelMemoryBudgetGB: nil,
            unloadUnderPressure: false,
            contextTokens: nil,
            releaseAfterRequest: false,
            executionWaitSeconds: 0
        )
        XCTAssertEqual(clearedResult.decoded, explicitOffPolicy)
        XCTAssertEqual(explicitOffPolicy, clearedPolicy)
    }

    // MARK: - Real Loopback Server Verification Probes

    private final class SpawnedHTTPServerState: @unchecked Sendable {
        let lock = NSLock()
        var process: Process?
        var port: Int?
        var pid: pid_t?
    }

    private func makeRealLoopbackProbeLifecycle(
        script: String,
        python: URL,
        tempDir: URL
    ) -> (lifecycle: ServeLifecycle, state: SpawnedHTTPServerState) {
        let scriptURL = tempDir.appendingPathComponent("probe_server_\(UUID().uuidString).py")
        try? Data(script.utf8).write(to: scriptURL)
        let state = SpawnedHTTPServerState()

        let terminateProbeServer: @Sendable (Process?, pid_t?, Pipe?) -> Void = { proc, pid, pipe in
            pipe?.fileHandleForReading.readabilityHandler = nil
            let targetPID = pid ?? proc?.processIdentifier
            if let proc, proc.isRunning {
                proc.terminate()
                let termDeadline = Date().addingTimeInterval(1.0)
                while proc.isRunning && Date() < termDeadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if proc.isRunning, let targetPID {
                    kill(targetPID, SIGKILL)
                    let killDeadline = Date().addingTimeInterval(1.0)
                    while proc.isRunning && Date() < killDeadline {
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                }
                if !proc.isRunning {
                    proc.waitUntilExit()
                }
            } else if let targetPID, kill(targetPID, 0) == 0 {
                kill(targetPID, SIGTERM)
                let termDeadline = Date().addingTimeInterval(0.5)
                while kill(targetPID, 0) == 0 && Date() < termDeadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if kill(targetPID, 0) == 0 {
                    kill(targetPID, SIGKILL)
                }
            }
            try? pipe?.fileHandleForReading.close()
        }

        final class PipeHolder: @unchecked Sendable {
            var pipe: Pipe?
        }
        let pipeHolder = PipeHolder()

        addTeardownBlock {
            state.lock.lock()
            let pid = state.pid
            let proc = state.process
            let pipe = pipeHolder.pipe
            state.lock.unlock()
            terminateProbeServer(proc, pid, pipe)
        }

        let lifecycle = ServeLifecycle(
            preview: { _, port in "preview-\(port)" },
            start: { _, port, _ in
                let proc = Process()
                proc.executableURL = python
                proc.arguments = [scriptURL.path, String(port)]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                try proc.run()

                let deadline = Date().addingTimeInterval(5)
                var readyData = Data()
                while Date() < deadline {
                    if let line = String(data: readyData, encoding: .utf8), line.contains("READY") {
                        break
                    }
                    let chunk = pipe.fileHandleForReading.availableData
                    if !chunk.isEmpty {
                        readyData.append(chunk)
                    } else if !proc.isRunning {
                        break
                    } else {
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                }
                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                    }
                }
                state.lock.lock()
                state.process = proc
                state.port = port
                state.pid = proc.processIdentifier
                pipeHolder.pipe = pipe
                state.lock.unlock()
            },
            stop: { _ in
                state.lock.lock()
                let proc = state.process
                let pid = state.pid
                let pipe = pipeHolder.pipe
                state.lock.unlock()
                terminateProbeServer(proc, pid, pipe)
            }
        )
        return (lifecycle, state)
    }

    private func assertProcessExited(_ pid: pid_t, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            errno = 0
            if kill(pid, 0) != 0 && errno == ESRCH {
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        errno = 0
        XCTAssertNotEqual(kill(pid, 0), 0, "Expected probe server process \(pid) to exit cleanly", file: file, line: line)
    }

    func testVerificationProbeRetries503WhileModelPreloadsAndStopsServer() async throws {
        let (repoRoot, _) = try Self.resolveVendorMLXAgentSrc()
        let python = try Self.resolvePythonExecutable(repoRoot: repoRoot)
        let dir = try makeIsolatedTempDir(prefix: "e2e-probe-503")

        let serverScript = """
        import http.server, json, sys

        port = int(sys.argv[1])
        calls = 0

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_GET(self):
                if self.path == "/health":
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(b"ok")
                else:
                    self.send_response(404)
                    self.end_headers()
            def do_POST(self):
                global calls
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length) or b"{}")
                calls += 1
                if calls <= 2:
                    payload = json.dumps({"detail": "Model is still preloading weights"}).encode()
                    self.send_response(503)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    self.wfile.flush()
                    return
                prompt = ""
                msgs = body.get("messages") or []
                if msgs:
                    prompt = str(msgs[-1].get("content", ""))
                if "CRIMSON-OKAPI-42" in prompt:
                    answer = "CRIMSON-OKAPI-42"
                elif "def fib" in prompt:
                    answer = "def fib(n):\\n    return n if n < 2 else fib(n-1) + fib(n-2)"
                elif "17 * 23" in prompt:
                    answer = "17 * 23 = 391."
                elif "pin-tumbler" in prompt:
                    answer = "A pin-tumbler lock is picked by applying rotational tension while lifting driver pins to the shear line."
                else:
                    answer = "The crimson okapi hid forty-two brass keys."
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                chunk = json.dumps({
                    "choices": [{"index": 0, "delta": {"content": answer}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 12, "completion_tokens": 16}
                })
                self.wfile.write(f"data: {chunk}\\n\\n".encode())
                self.wfile.write(b"data: [DONE]\\n\\n")
                self.wfile.flush()

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
        srv.daemon_threads = True
        srv.allow_reuse_address = True
        print("READY", flush=True)
        srv.serve_forever()
        """

        let (lifecycle, state) = makeRealLoopbackProbeLifecycle(script: serverScript, python: python, tempDir: dir)
        let probe = ServeProbe(
            lifecycle: lifecycle,
            prober: OpenAIEndpointProber(),
            readyTimeout: 10,
            readyPollIntervalNanoseconds: 50_000_000
        )
        let result = try await probe.run(modelPath: dir.appendingPathComponent("model").path)
        XCTAssertEqual(result.samples.count, CanarySuite.cases.count)
        let pid = try XCTUnwrap(state.pid)
        assertProcessExited(pid)
    }

    @MainActor
    func testVerificationProbeSurfacesHTTP400DetailStopsServerAndFiresLifecycleCallback() async throws {
        let (repoRoot, _) = try Self.resolveVendorMLXAgentSrc()
        let python = try Self.resolvePythonExecutable(repoRoot: repoRoot)
        let dir = try makeIsolatedTempDir(prefix: "e2e-probe-400")

        let serverScript = """
        import http.server, json, sys

        port = int(sys.argv[1])

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_GET(self):
                self.send_response(200 if self.path == "/health" else 404)
                self.end_headers()
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                _ = self.rfile.read(length)
                payload = json.dumps({"detail": "Failed to load model: SwitchLinear.to_quantized() got an unexpected keyword argument 'rotation'"}).encode()
                self.send_response(400)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
        srv.daemon_threads = True
        srv.allow_reuse_address = True
        print("READY", flush=True)
        srv.serve_forever()
        """

        let (lifecycle, state) = makeRealLoopbackProbeLifecycle(script: serverScript, python: python, tempDir: dir)
        let probe = ServeProbe(
            lifecycle: lifecycle,
            prober: OpenAIEndpointProber(),
            readyTimeout: 5,
            readyPollIntervalNanoseconds: 50_000_000
        )
        let store = VerificationStore(fileURL: dir.appendingPathComponent("verification.json"))
        let coordinator = VerificationCoordinator(probe: probe, store: store)
        coordinator.taskType = { _ in .visionLanguage }
        var lifecycleCallbacks = 0
        coordinator.onServerLifecycleChanged = { lifecycleCallbacks += 1 }

        let modelPath = dir.appendingPathComponent("Inkling-2").path
        coordinator.enqueue(modelPath: modelPath, signature: "sig-400")

        let deadline = Date().addingTimeInterval(10)
        while (coordinator.activeModelPath != nil || lifecycleCallbacks == 0) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        let err = try XCTUnwrap(coordinator.runError(for: modelPath))
        XCTAssertTrue(err.contains("SwitchLinear.to_quantized()"), "Expected server error body to surface, got: \(err)")
        XCTAssertGreaterThanOrEqual(lifecycleCallbacks, 1)
        let pid = try XCTUnwrap(state.pid)
        assertProcessExited(pid)
    }

    func testVerificationProbeCancellationStopsOwnedServerProcess() async throws {
        let (repoRoot, _) = try Self.resolveVendorMLXAgentSrc()
        let python = try Self.resolvePythonExecutable(repoRoot: repoRoot)
        let dir = try makeIsolatedTempDir(prefix: "e2e-probe-cancel")

        let serverScript = """
        import http.server, sys, time

        port = int(sys.argv[1])

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_GET(self):
                self.send_response(200 if self.path == "/health" else 404)
                self.end_headers()
            def do_POST(self):
                time.sleep(10)
                self.send_response(200)
                self.end_headers()

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
        srv.daemon_threads = True
        srv.allow_reuse_address = True
        print("READY", flush=True)
        srv.serve_forever()
        """

        let (lifecycle, state) = makeRealLoopbackProbeLifecycle(script: serverScript, python: python, tempDir: dir)
        let probe = ServeProbe(
            lifecycle: lifecycle,
            prober: OpenAIEndpointProber(),
            readyTimeout: 5,
            readyPollIntervalNanoseconds: 50_000_000
        )
        let task = Task {
            try await probe.run(modelPath: dir.appendingPathComponent("model").path)
        }
        let startWait = Date().addingTimeInterval(5)
        while state.pid == nil && Date() < startWait {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pid = try XCTUnwrap(state.pid)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancelled probe to throw")
        } catch is CancellationError {
        } catch is ServeProbeCancelled {
        }
        assertProcessExited(pid)
    }

    @MainActor
    func testRealGGUFScanAndWorkflowCoordinatorEnforcePrecisionLimits() async throws {
        let (repoRoot, vendorSrc) = try Self.resolveVendorMLXAgentSrc()
        let python = try Self.resolvePythonExecutable(repoRoot: repoRoot)
        let workDir = try makeIsolatedTempDir(prefix: "e2e-quant-hardening")
        let receiptsDir = workDir.appendingPathComponent("receipts", isDirectory: true)
        try FileManager.default.createDirectory(at: receiptsDir, withIntermediateDirectories: false)

        let q4Path = workDir.appendingPathComponent("qwen3-8b-Q4_K_M.gguf")
        let f16Path = workDir.appendingPathComponent("qwen3-8b-F16.gguf")
        try Self.writeMinimalGGUF(
            to: q4Path,
            architecture: "qwen3",
            name: "Qwen3 8B",
            fileType: 15,
            baseRepoURL: "https://huggingface.co/Qwen/Qwen3-8B"
        )
        try Self.writeMinimalGGUF(
            to: f16Path,
            architecture: "qwen3",
            name: "Qwen3 8B",
            fileType: 1,
            baseRepoURL: "https://huggingface.co/Qwen/Qwen3-8B"
        )

        let checkpointDir = workDir.appendingPathComponent("fp8-checkpoint", isDirectory: true)
        try FileManager.default.createDirectory(at: checkpointDir, withIntermediateDirectories: false)
        let fp8Config = #"{"model_type":"qwen3","quantization_config":{"quant_method":"fp8"}}"#
        try fp8Config.write(to: checkpointDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let fp8Precision = SourcePrecision.inspectLocalCheckpoint(at: checkpointDir.path)
        XCTAssertEqual(fp8Precision?.label, "FP8")
        XCTAssertEqual(fp8Precision?.effectiveBits, 8)
        XCTAssertEqual(fp8Precision?.isQuantized, true)

        let cliProcess = CLIProcess()
        let api = WorkbenchAPI(
            cli: cliProcess,
            agentPath: repoRoot.appendingPathComponent("vendor/mlx-agent").path,
            receiptDirectory: receiptsDir.path
        )

        let scan = try await api.scan(ggufRoots: [workDir.path], mlxRoots: [], signatures: false)
        let q4Item = try XCTUnwrap(scan.models.first { $0.path.hasSuffix("qwen3-8b-Q4_K_M.gguf") })
        let f16Item = try XCTUnwrap(scan.models.first { $0.path.hasSuffix("qwen3-8b-F16.gguf") })
        XCTAssertEqual(q4Item.quantization, "Q4_K_M")
        XCTAssertEqual(f16Item.quantization, "F16")

        let workflowAPI = ModelWorkflowAPI.live(api: api)
        let coordinator = ModelWorkflowCoordinator(
            api: workflowAPI,
            persistence: ModelWorkflowPersistence(load: { [] }, upsert: { _ in })
        )
        coordinator.inspect(source: q4Item, snapshot: nil, qBits: 8)
        XCTAssertTrue(coordinator.workflow.outputPath.hasSuffix("-MLX-4bit"), "8-bit must clamp to 4-bit for Q4_K_M GGUF")

        coordinator.selectPrecision(8)
        XCTAssertTrue(coordinator.workflow.outputPath.hasSuffix("-MLX-4bit"), "selectPrecision(8) must be ignored for Q4_K_M")

        await coordinator.preview(qBits: 8, out: nil)
        XCTAssertEqual(coordinator.workflow.state, .failed)
        XCTAssertNil(coordinator.workflow.previewHash)
        XCTAssertTrue(coordinator.workflow.errorMessage?.contains("Needs at least 8-bit") == true)

        coordinator.inspect(source: f16Item, snapshot: nil, qBits: 4)
        await coordinator.preview(qBits: 4, out: nil)
        XCTAssertEqual(coordinator.workflow.state, .readyToConfirm)
        XCTAssertEqual(coordinator.workflow.previewHash?.count, 64)
        XCTAssertNil(coordinator.workflow.quantizationAdvisory)
    }

    private static func writeMinimalGGUF(
        to url: URL,
        architecture: String,
        name: String,
        fileType: UInt32,
        baseRepoURL: String
    ) throws {
        var data = Data("GGUF".utf8)
        func appendUInt32(_ value: UInt32) {
            var le = value.littleEndian
            data.append(Data(bytes: &le, count: 4))
        }
        func appendUInt64(_ value: UInt64) {
            var le = value.littleEndian
            data.append(Data(bytes: &le, count: 8))
        }
        func appendString(_ value: String) {
            let utf8 = Data(value.utf8)
            appendUInt64(UInt64(utf8.count))
            data.append(utf8)
        }
        func appendKVString(_ key: String, _ value: String) {
            appendString(key)
            appendUInt32(8) // GGUF_TYPE_STRING
            appendString(value)
        }
        func appendKVUInt32(_ key: String, _ value: UInt32) {
            appendString(key)
            appendUInt32(4) // GGUF_TYPE_UINT32
            appendUInt32(value)
        }

        appendUInt32(3) // version
        appendUInt64(291) // tensor_count
        appendUInt64(5) // metadata pair_count
        appendKVString("general.architecture", architecture)
        appendKVString("general.name", name)
        appendKVUInt32("general.file_type", fileType)
        appendKVUInt32("\(architecture).block_count", 32)
        appendKVString("general.base_model.0.repo_url", baseRepoURL)
        try data.write(to: url)
    }
}
