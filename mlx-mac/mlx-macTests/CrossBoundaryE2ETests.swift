import CryptoKit
import Darwin
import Foundation
import os
import XCTest

@testable import mlx_workbench

/// Real, non-mocked cross-boundary E2E tests verifying compiled Swift code against
/// pinned vendor/mlx-agent subprocesses, live loopback FrontDoorServer TCP traffic,
/// isolated --receipts-dir discovery, real WiringCoordinator config output,
/// QuickConnectSnippets, and EndpointMemoryPolicy round-trips.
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

    /// Dynamically reserve a free ephemeral loopback port via 127.0.0.1:0.
    private static func reserveEphemeralLoopbackPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0)
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(fd, saPtr, &length)
            }
        }
        guard nameResult == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let port = Int(UInt16(bigEndian: assigned.sin_port))
        guard (1...65535).contains(port) else {
            throw NSError(domain: "CrossBoundaryE2ETests", code: 4, userInfo: [NSLocalizedDescriptionKey: "Invalid ephemeral port \(port)"])
        }
        return port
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
        extraEnv: [String: String] = [:],
        timeout: TimeInterval = 20
    ) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = python
        process.arguments = ["-c", code] + arguments
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = vendorSrc.path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        for (k, v) in extraEnv { env[k] = v }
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

    // MARK: - Loopback Process Harness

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

    private final class LineCollector: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var buffer = Data()
        private var lines: [String] = []
        private var signaledFirstLine = false

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.lock()
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let lineData = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if let line = String(data: Data(lineData), encoding: .utf8) {
                    lines.append(line)
                    if !signaledFirstLine {
                        signaledFirstLine = true
                        semaphore.signal()
                    }
                }
            }
            lock.unlock()
        }

        func markClosed() {
            lock.lock()
            if !buffer.isEmpty, let trailing = String(data: buffer, encoding: .utf8) {
                lines.append(trailing)
                buffer.removeAll()
            }
            if !signaledFirstLine {
                signaledFirstLine = true
                semaphore.signal()
            }
            lock.unlock()
        }

        func waitForFirstLine(timeout: TimeInterval) -> String? {
            _ = semaphore.wait(timeout: .now() + timeout)
            lock.lock()
            defer { lock.unlock() }
            return lines.first
        }

        func allLines() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return lines
        }
    }

    /// Owns spawned Python child processes and guarantees deterministic SIGTERM/SIGKILL cleanup.
    private final class LoopbackProcessHarness: @unchecked Sendable {
        private let lock = NSLock()
        private var processes: [(process: Process, exited: DispatchGroup)] = []

        struct SpawnedProcess {
            let process: Process
            let exited: DispatchGroup
            let argv: [String]
            let firstLine: String
            let stderr: DataCollector
        }

        func spawnAndAwaitReadyLine(
            executable: URL,
            arguments: [String],
            environment: [String: String],
            timeout: TimeInterval = 15
        ) throws -> SpawnedProcess {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let lineCollector = LineCollector()
            let stderrCollector = DataCollector()

            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    lineCollector.markClosed()
                } else {
                    lineCollector.append(chunk)
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    stderrCollector.append(chunk)
                }
            }

            let exited = DispatchGroup()
            exited.enter()
            process.terminationHandler = { _ in exited.leave() }
            do {
                try process.run()
            } catch {
                exited.leave()
                throw error
            }
            lock.lock()
            processes.append((process, exited))
            lock.unlock()

            guard let line = lineCollector.waitForFirstLine(timeout: timeout), !line.isEmpty else {
                Self.stopProcess(process, exited: exited)
                let errText = String(data: stderrCollector.data(), encoding: .utf8) ?? ""
                throw NSError(
                    domain: "LoopbackProcessHarness",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "Child process did not emit readiness line within \(timeout)s. stderr=\(errText)"]
                )
            }
            return SpawnedProcess(
                process: process,
                exited: exited,
                argv: [executable.path] + arguments,
                firstLine: line,
                stderr: stderrCollector
            )
        }

        static func stopProcess(_ process: Process, exited: DispatchGroup) {
            guard process.isRunning else { return }
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
        }

        func terminateAll() {
            lock.lock()
            let owned = processes
            processes.removeAll()
            lock.unlock()

            for child in owned where child.process.isRunning {
                child.process.terminate()
            }
            let deadline = DispatchTime.now() + 2
            for child in owned {
                if child.exited.wait(timeout: deadline) == .timedOut, child.process.isRunning {
                    kill(child.process.processIdentifier, SIGKILL)
                }
            }
            let killDeadline = DispatchTime.now() + 2
            for child in owned { _ = child.exited.wait(timeout: killDeadline) }
        }

        deinit {
            terminateAll()
        }
    }

    // MARK: - 1. Real mlx_agent.cli Subprocess Argparse Parity

    func testRealMLXAgentCLISubprocessArgparseParity() async throws {
        let (repoRoot, vendorSrc) = try Self.resolveVendorMLXAgentSrc()
        let python = try Self.resolvePythonExecutable(repoRoot: repoRoot)
        let tempDir = try makeIsolatedTempDir(prefix: "e2e-argparse")
        let receiptsPath = tempDir.appendingPathComponent("receipts", isDirectory: true).path
        let syntheticDigest = Self.sha256Hex("e2e-argparse-\(UUID().uuidString)")
        let syntheticKeyFile = tempDir.appendingPathComponent("api.key").path
        let syntheticPreviewHash = String(repeating: "a", count: 64)
        let syntheticReceipt = tempDir.appendingPathComponent("lora-receipt.json").path

        // Capture real argv emitted by WorkbenchAPI methods without mocking Python.
        final class ArgvRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var captured: [String: [String]] = [:]
            private var currentLabel = ""

            func setLabel(_ label: String) {
                lock.lock()
                currentLabel = label
                lock.unlock()
            }

            func record(_ argv: [String]) {
                lock.lock()
                captured[currentLabel] = argv
                lock.unlock()
            }

            func argv(for label: String) -> [String]? {
                lock.lock()
                defer { lock.unlock() }
                return captured[label]
            }
        }

        let recorder = ArgvRecorder()
        let api = WorkbenchAPI(
            cli: CLIProcess(),
            agentPath: repoRoot.appendingPathComponent("vendor/mlx-agent").path,
            receiptDirectory: receiptsPath,
            command: { _, argv, _, _ in
                recorder.record(argv)
                return [:]
            }
        )

        // 1a. Standard serveArguments
        let standardArgv = WorkbenchAPI.serveArguments(
            model: "mlx-community/Qwen2.5-7B-Instruct-4bit",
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
            model: "mlx-community/Qwen2.5-7B-Instruct-4bit",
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
            model: "mlx-community/Qwen2.5-7B-Instruct-4bit",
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

        // 1f. EndpointMemoryPolicy.policyUpdateArguments via serveMemoryPolicy (active & cleared)
        let activeUpdatePolicy = EndpointMemoryPolicy(
            idleTimeoutSeconds: 600,
            keepLoaded: false,
            minimumHeadroomGB: 2,
            modelMemoryBudgetGB: 16,
            unloadUnderPressure: true,
            contextTokens: 16384,
            releaseAfterRequest: true,
            executionWaitSeconds: 60
        )
        recorder.setLabel("serve_policy_active")
        _ = try await api.serveMemoryPolicy(port: 8092, expectedPID: 4242, policy: activeUpdatePolicy)
        let policyActiveArgv = try XCTUnwrap(recorder.argv(for: "serve_policy_active"))

        let clearedUpdatePolicy = EndpointMemoryPolicy(
            idleTimeoutSeconds: 600,
            keepLoaded: false,
            minimumHeadroomGB: 2,
            modelMemoryBudgetGB: nil,
            unloadUnderPressure: nil,
            contextTokens: nil,
            releaseAfterRequest: nil,
            executionWaitSeconds: nil
        )
        recorder.setLabel("serve_policy_cleared")
        _ = try await api.serveMemoryPolicy(port: 8092, expectedPID: 4242, policy: clearedUpdatePolicy)
        let policyClearedArgv = try XCTUnwrap(recorder.argv(for: "serve_policy_cleared"))

        // 1g. saveSplashPreset (serve profile save)
        let splashSettings: [String: Any] = [
            "splash_max_memory_gb": 24.0,
            "splash_max_context_tokens": 32768,
            "splash_verify_rows": "all",
            "splash_cached_states": "exact",
            "splash_reasoning_effort": "none",
            "splash_thinking_token_budget": 0,
            "splash_persistent_cache": true,
            "splash_max_cache_disk_gb": 16.0,
            "min_headroom_gb": 2.0,
            "idle_timeout": 600,
            "keep_loaded": false,
            "unload_under_pressure": true,
            "release_after_request": false,
            "execution_wait_seconds": 30,
        ]
        let preset = try XCTUnwrap(SplashPreset(name: "e2e-preset", settings: splashSettings))
        recorder.setLabel("save_splash_preset")
        try await api.saveSplashPreset(preset, replace: true)
        let saveSplashArgv = try XCTUnwrap(recorder.argv(for: "save_splash_preset"))

        // 1h. frontDoorRun (serve front-door --receipts-dir)
        recorder.setLabel("front_door_run")
        try await api.frontDoorRun(port: 8090, keySHA256: syntheticDigest)
        let frontDoorArgv = try XCTUnwrap(recorder.argv(for: "front_door_run"))
        XCTAssertTrue(frontDoorArgv.contains("--receipts-dir"), "frontDoorRun must forward --receipts-dir")

        // 1i. trainedAdapterArguments + --jit adapter launch
        let trainedAdapterArgv = WorkbenchAPI.trainedAdapterArguments(
            receipt: syntheticReceipt,
            port: 8095,
            receipts: receiptsPath,
            previewHash: syntheticPreviewHash
        )
        recorder.setLabel("trained_adapter_jit")
        _ = try await api.trainedAdapterStart(
            receipt: syntheticReceipt,
            port: 8095,
            hash: syntheticPreviewHash,
            runtime: "mlx_lm",
            jit: true,
            memoryPolicy: activeMemoryPolicy,
            apiKeySHA256: syntheticDigest
        )
        let trainedAdapterJitArgv = try XCTUnwrap(recorder.argv(for: "trained_adapter_jit"))

        let cases: [[String: Any]] = [
            ["name": "serve_standard", "argv": standardArgv],
            ["name": "serve_jit_memory_policy", "argv": jitPolicyArgv],
            ["name": "serve_shared_prefix_cache", "argv": sharedPrefixArgv],
            ["name": "serve_splash_preset", "argv": splashServeArgv],
            ["name": "serve_strata_options", "argv": strataServeArgv],
            ["name": "serve_policy_active", "argv": policyActiveArgv],
            ["name": "serve_policy_cleared", "argv": policyClearedArgv],
            ["name": "save_splash_preset", "argv": saveSplashArgv],
            ["name": "front_door_run", "argv": frontDoorArgv],
            ["name": "trained_adapter_eager", "argv": trainedAdapterArgv],
            ["name": "trained_adapter_jit", "argv": trainedAdapterJitArgv],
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

    // MARK: - 2. Real Loopback FrontDoor TCP E2E with Isolated --receipts-dir

    @MainActor
    func testRealLoopbackFrontDoorRoutingWiringAndQuickConnectE2E() async throws {
        let (repoRoot, vendorSrc) = try Self.resolveVendorMLXAgentSrc()
        let python = try Self.resolvePythonExecutable(repoRoot: repoRoot)
        let tempDir = try makeIsolatedTempDir(prefix: "e2e-front-door")
        let receiptsRoot = tempDir.appendingPathComponent("receipts", isDirectory: true)
        let serveReceiptsDir = receiptsRoot.appendingPathComponent(".mlx-agent-receipts/serve", isDirectory: true)
        let xdgStateDir = tempDir.appendingPathComponent("xdg-state", isDirectory: true)
        let tempHome = tempDir.appendingPathComponent("home", isDirectory: true)
        let wiringStoreURL = tempDir.appendingPathComponent("wiring-history.json")

        for dir in [serveReceiptsDir, xdgStateDir, tempHome.appendingPathComponent(".openclaw"), tempHome.appendingPathComponent(".config/opencode")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        let harness = LoopbackProcessHarness()
        addTeardownBlock {
            harness.terminateAll()
        }

        // Write a real loopback ThreadingHTTPServer backend script inside tempDir.
        let backendScriptURL = tempDir.appendingPathComponent("loopback_backend.py")
        let backendScript = """
        import argparse
        import json
        import os
        import signal
        import sys
        import threading
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        class BackendHandler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _send_json(self, status, payload):
                raw = json.dumps(payload).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                if self.path == "/health":
                    self._send_json(200, {"status": "ok", "role": self.server.role})
                    return
                self._send_json(404, {"error": {"code": "not_found"}})

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length)) if length > 0 else {}
                if self.path == "/v1/chat/completions":
                    self._send_json(200, {
                        "id": "chatcmpl-e2e",
                        "object": "chat.completion",
                        "model": self.server.model_name,
                        "backend_role": self.server.role,
                        "echo_model": body.get("model"),
                        "choices": [{"index": 0, "message": {"role": "assistant", "content": "ok-from-loopback-chat"}, "finish_reason": "stop"}],
                    })
                elif self.path == "/v1/embeddings":
                    self._send_json(200, {
                        "object": "list",
                        "model": self.server.model_name,
                        "backend_role": self.server.role,
                        "echo_model": body.get("model"),
                        "data": [{"object": "embedding", "index": 0, "embedding": [0.25, 0.5, 0.75]}],
                    })
                elif self.path == "/v1/systemone":
                    self._send_json(200, {
                        "object": "systemone.result",
                        "model": self.server.model_name,
                        "backend_role": self.server.role,
                        "echo_model": body.get("model"),
                        "answers": {"approve": True},
                    })
                else:
                    self._send_json(404, {"error": {"code": "not_found", "path": self.path}})

        def main():
            parser = argparse.ArgumentParser()
            parser.add_argument("--role", required=True)
            parser.add_argument("--model", required=True)
            parser.add_argument("--port", type=int, required=True)
            parser.add_argument("--config", default=None)
            args = parser.parse_args()

            class LoopbackServer(ThreadingHTTPServer):
                allow_reuse_address = True
                daemon_threads = True

            server = LoopbackServer(("127.0.0.1", args.port), BackendHandler)
            server.role = args.role
            server.model_name = args.model

            def stop(*_):
                threading.Thread(target=server.shutdown, daemon=True).start()

            signal.signal(signal.SIGTERM, stop)
            signal.signal(signal.SIGINT, stop)
            print(json.dumps({"ready": True, "port": server.server_port, "pid": os.getpid(), "role": args.role}), flush=True)
            try:
                server.serve_forever()
            finally:
                server.server_close()

        if __name__ == "__main__":
            main()
        """
        try backendScript.write(to: backendScriptURL, atomically: true, encoding: .utf8)

        let isolatedEnv: [String: String] = {
            var env = ProcessInfo.processInfo.environment
            env["PYTHONPATH"] = vendorSrc.path
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            env["PYTHONUNBUFFERED"] = "1"
            env["XDG_STATE_HOME"] = xdgStateDir.path
            env["HOME"] = tempHome.path
            return env
        }()

        // Construct an ephemeral bearer string dynamically (no committed credential literal).
        let dynamicBearer = "e2e_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let keyDigest = Self.sha256Hex(dynamicBearer)

        let chatModel = "e2e/chat-alpha"
        let embedModel = "e2e/embed-beta"
        let classifyModel = "e2e/classify-gamma"
        let collidedModel = "e2e/dup-delta"

        struct BackendSpec {
            let role: String
            let model: String
            let runtime: String
            let jit: Bool
            let taskKinds: [String]?
        }

        let specs: [BackendSpec] = [
            BackendSpec(role: "chat", model: chatModel, runtime: "mlx_lm", jit: true, taskKinds: nil),
            BackendSpec(role: "embedding", model: embedModel, runtime: "tasks", jit: false, taskKinds: ["embedding"]),
            BackendSpec(role: "classification", model: classifyModel, runtime: "tasks", jit: false, taskKinds: ["classification"]),
            BackendSpec(role: "collision-a", model: collidedModel, runtime: "mlx_lm", jit: true, taskKinds: nil),
            BackendSpec(role: "collision-b", model: collidedModel, runtime: "mlx_lm", jit: true, taskKinds: nil),
        ]

        var backendPortsByRole: [String: Int] = [:]

        for spec in specs {
            var launched: LoopbackProcessHarness.SpawnedProcess?
            var chosenPort = 0
            for _ in 0..<5 {
                let candidatePort = try Self.reserveEphemeralLoopbackPort()
                var args = [
                    backendScriptURL.path,
                    "--role", spec.role,
                    "--model", spec.model,
                    "--port", String(candidatePort),
                ]
                if spec.jit {
                    let configPath = serveReceiptsDir.appendingPathComponent("\(candidatePort).jit-config.json").path
                    args += ["--config", configPath]
                }
                if let result = try? harness.spawnAndAwaitReadyLine(
                    executable: python,
                    arguments: args,
                    environment: isolatedEnv,
                    timeout: 10
                ) {
                    launched = result
                    chosenPort = candidatePort
                    break
                }
            }
            let spawned = try XCTUnwrap(launched, "Failed to start loopback backend for \(spec.role)")
            let readyObj = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(spawned.firstLine.utf8)) as? [String: Any]
            )
            XCTAssertEqual(readyObj["ready"] as? Bool, true)
            XCTAssertEqual(readyObj["port"] as? Int, chosenPort)
            backendPortsByRole[spec.role] = chosenPort

            // Write real serve receipt matching exact live PID and argv.
            var receipt: [String: Any] = [
                "kind": "serve",
                "repo": spec.model,
                "runtime": spec.runtime,
                "port": chosenPort,
                "pid": Int(spawned.process.processIdentifier),
                "argv": spawned.argv,
                "jit": spec.jit,
                "api_key_sha256": keyDigest,
            ]
            if let taskKinds = spec.taskKinds {
                receipt["task_kinds"] = taskKinds
            }
            let receiptURL = serveReceiptsDir.appendingPathComponent("\(chosenPort).json")
            let receiptData = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
            try receiptData.write(to: receiptURL, options: .atomic)
        }

        let dupPortA = try XCTUnwrap(backendPortsByRole["collision-a"])
        let dupPortB = try XCTUnwrap(backendPortsByRole["collision-b"])
        let failedRoot = tempDir.appendingPathComponent("failed-source")
        let failedReceipts = failedRoot.appendingPathComponent(".mlx-agent-receipts")
        try FileManager.default.createDirectory(at: failedReceipts, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: failedReceipts.appendingPathComponent("serve"),
                                                   withDestinationURL: serveReceiptsDir)
        let discoveryAPI = WorkbenchAPI(cli: CLIProcess(), agentPath: repoRoot.appendingPathComponent("vendor/mlx-agent").path,
            receiptDirectory: receiptsRoot.path, command: { _, args, _, _ in
                let sourceArgs = args.starts(with: ["serve", "discover"]) ? ["--receipts-dir", failedRoot.path] : []
                let result = try Self.runPythonOneShot(python: python, vendorSrc: vendorSrc, code: """
                    import sys
                    from mlx_agent.cli import main
                    raise SystemExit(main(sys.argv[1:]))
                    """, arguments: args + sourceArgs + ["--json"], extraEnv: isolatedEnv)
                let response = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
                if let error = response["error"] as? [String: Any] {
                    throw BridgeError.remote(code: error.string("code") ?? "unknown", message: error.string("message") ?? "",
                                             remediation: error.string("remediation") ?? "")
                }
                XCTAssertEqual(result.exitCode, 0, result.stderr)
                return try XCTUnwrap(response["data"] as? [String: Any])
            })
        let discovery = try await discoveryAPI.discoverServingServices()
        XCTAssertNotNil(discovery.problem(reading: failedRoot.path))
        XCTAssertNil(discovery.problem(reading: receiptsRoot.path))
        let chatPort = try XCTUnwrap(backendPortsByRole["chat"])
        let discoveredChat = try XCTUnwrap(discovery.servers.first { $0.port == chatPort && $0.modelIdentity == chatModel })
        let pid = try XCTUnwrap(discoveredChat.pid)
        let born = try XCTUnwrap(discoveredChat.processStartedAt)
        XCTAssertEqual(discoveredChat.state, "running")
        let staleStop = WorkbenchAPI.discoveredServiceArguments(action: "stop", port: chatPort, receipts: receiptsRoot.path,
                                                                pid: pid, processStart: born + "-stale")
        do { _ = try await discoveryAPI.runCLI(staleStop); XCTFail("The pinned engine accepted a stale process identity") }
        catch let error as BridgeError { XCTAssertEqual(error.code, "server_changed") }
        let stillRunning = try await discoveryAPI.serveStatus()
        XCTAssertTrue(stillRunning.contains {
            $0.port == chatPort && $0.pid == pid && $0.processStartedAt == born
                && $0.modelIdentity == chatModel && $0.state == "running"
        })

        // Reserve an ephemeral port and start the REAL mlx_agent.cli serve front-door via FrontDoorCoordinator.
        let frontDoorPort = try Self.reserveEphemeralLoopbackPort()
        let readinessBox = OSAllocatedUnfairLock<String?>(initialState: nil)

        let api = WorkbenchAPI(
            cli: CLIProcess(),
            agentPath: repoRoot.appendingPathComponent("vendor/mlx-agent").path,
            receiptDirectory: receiptsRoot.path
        )

        let coordinator = FrontDoorCoordinator(
            api: api,
            token: { requestedDigest in
                guard requestedDigest == keyDigest else {
                    throw NSError(domain: "CrossBoundaryE2ETests", code: 20)
                }
                return dynamicBearer
            },
            run: { port, digest in
                let mlxAgentBin = repoRoot.appendingPathComponent("vendor/mlx-agent/scripts/mlx-agent").path
                let args = [
                    mlxAgentBin,
                    "serve", "front-door",
                    "--port", String(port),
                    "--api-key-sha256", digest,
                    "--receipts-dir", receiptsRoot.path,
                    "--json",
                    "--watch-parent",
                ]
                let spawned = try harness.spawnAndAwaitReadyLine(
                    executable: python,
                    arguments: args,
                    environment: isolatedEnv,
                    timeout: 15
                )
                readinessBox.withLock { $0 = spawned.firstLine }

                try await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        spawned.exited.notify(queue: .global(qos: .utility)) {
                            continuation.resume()
                        }
                    }
                } onCancel: {
                    LoopbackProcessHarness.stopProcess(spawned.process, exited: spawned.exited)
                }
            }
        )

        await coordinator.start(FrontDoorSettings(port: frontDoorPort, apiKeySHA256: keyDigest))
        defer {
            harness.terminateAll()
        }

        XCTAssertNil(coordinator.error, "FrontDoorCoordinator failed to start: \(coordinator.error ?? "")")
        let listening = try XCTUnwrap(coordinator.listening, "FrontDoorCoordinator must become listening")

        // Verify the real front-door stdout JSON readiness line.
        let readinessLine = try XCTUnwrap(readinessBox.withLock { $0 })
        let readinessJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(readinessLine.utf8)) as? [String: Any]
        )
        XCTAssertEqual(readinessJSON["status"] as? String, "ok")
        let readinessData = try XCTUnwrap(readinessJSON["data"] as? [String: Any])
        XCTAssertEqual(readinessData["state"] as? String, "listening")
        XCTAssertEqual(readinessData["port"] as? Int, frontDoorPort)

        // Ephemeral URLSession for direct real loopback HTTP assertions.
        let session = URLSession(configuration: .ephemeral)
        addTeardownBlock {
            session.invalidateAndCancel()
        }

        func httpRequest(
            method: String,
            path: String,
            bearer: String?,
            body: [String: Any]? = nil
        ) async throws -> (status: Int, json: [String: Any]) {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(frontDoorPort)\(path)"))
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = 10
            if let bearer {
                request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            }
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await session.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return (http.statusCode, obj)
        }

        // 2a. 401 unauthorized when omitting or presenting a wrong Bearer token.
        let noAuth = try await httpRequest(method: "GET", path: "/v1/models", bearer: nil)
        XCTAssertEqual(noAuth.status, 401)
        XCTAssertEqual((noAuth.json["error"] as? [String: Any])?["code"] as? String, "access_denied")

        let wrongAuth = try await httpRequest(method: "GET", path: "/v1/models", bearer: "wrong-\(UUID().uuidString)")
        XCTAssertEqual(wrongAuth.status, 401)
        XCTAssertEqual((wrongAuth.json["error"] as? [String: Any])?["code"] as? String, "access_denied")

        // 2b. FrontDoorCoordinator.liveRoutes discovers chat + embedding + classification while omitting collided model.
        let liveRoutes = try await FrontDoorCoordinator.liveRoutes(frontDoorPort, dynamicBearer)
        let routeMap = Dictionary(uniqueKeysWithValues: liveRoutes.map { ($0.id, $0) })
        XCTAssertEqual(Set(routeMap.keys), Set([chatModel, embedModel, classifyModel]))
        XCTAssertNil(routeMap[collidedModel], "Collided model must be omitted from /v1/models")
        XCTAssertEqual(routeMap[chatModel]?.taskKinds, [])
        XCTAssertEqual(routeMap[embedModel]?.taskKinds, ["embedding"])
        XCTAssertEqual(routeMap[classifyModel]?.taskKinds, ["classification"])

        // 2c. FrontDoorCoordinator.endpoint exposes ONLY chatModels; QuickConnectSnippets matches live routes.
        let wireEndpoint = try XCTUnwrap(coordinator.endpoint)
        XCTAssertEqual(wireEndpoint.baseURL, "http://127.0.0.1:\(frontDoorPort)/v1")
        XCTAssertEqual(wireEndpoint.modelName, chatModel)
        XCTAssertEqual(wireEndpoint.models, [chatModel])

        let chatTarget = try XCTUnwrap(QuickConnectTarget.frontDoor(listening, modelID: chatModel))
        XCTAssertTrue(chatTarget.supportsChat)
        XCTAssertFalse(chatTarget.supportsEmbeddings)
        XCTAssertFalse(chatTarget.supportsClassification)
        let chatSnippets = QuickConnectSnippets.snippets(for: chatTarget)
        XCTAssertTrue(chatSnippets.contains { $0.format == .curlChat })
        XCTAssertTrue(chatSnippets.allSatisfy { !$0.code.contains(dynamicBearer) })
        XCTAssertTrue(chatSnippets.allSatisfy { $0.code.contains(QuickConnectSnippets.apiKeyEnvVar) })

        let embedTarget = try XCTUnwrap(QuickConnectTarget.frontDoor(listening, modelID: embedModel))
        XCTAssertFalse(embedTarget.supportsChat)
        XCTAssertTrue(embedTarget.supportsEmbeddings)
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: embedTarget), [.curlEmbeddings, .pythonOpenAI])

        let classifyTarget = try XCTUnwrap(QuickConnectTarget.frontDoor(listening, modelID: classifyModel))
        XCTAssertFalse(classifyTarget.supportsChat)
        XCTAssertTrue(classifyTarget.supportsClassification)
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: classifyTarget), [.curlSystemOne])

        // 2d. Pass live FrontDoorCoordinator.endpoint into real WiringCoordinator targeting isolated temp home.
        let wiring = WiringCoordinator(
            home: tempHome,
            store: JSONStore(fileURL: wiringStoreURL),
            credential: { digest in
                guard digest == keyDigest else { throw WiringError.credentialUnavailable }
                return dynamicBearer
            }
        )
        await wiring.preview(frontDoor: wireEndpoint, clientIDs: ["openclaw", "opencode"])
        XCTAssertNil(wiring.lastError, "Wiring preview failed: \(wiring.lastError ?? "")")
        XCTAssertEqual(Set(wiring.plans.map(\.clientID)), Set(["openclaw", "opencode"]))
        let previewHash = try XCTUnwrap(wiring.previewHash)

        let confirmed = await wiring.confirm(
            frontDoor: wireEndpoint,
            previewHash: previewHash,
            current: { coordinator.endpoint }
        )
        let transaction = try XCTUnwrap(
            confirmed,
            "Wiring confirm failed: \(wiring.lastError ?? "")"
        )
        XCTAssertEqual(Set(transaction.receipts.map(\.clientID)), Set(["openclaw", "opencode"]))

        let normalizedHome = tempHome.resolvingSymlinksInPath().standardizedFileURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for receipt in transaction.receipts {
            let fileURL = URL(fileURLWithPath: receipt.configPath)
            let normalizedConfig = fileURL.resolvingSymlinksInPath().standardizedFileURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            XCTAssertTrue(
                normalizedConfig.hasPrefix(normalizedHome + "/"),
                "Config \(normalizedConfig) must stay inside isolated temp home \(normalizedHome)"
            )
            let contents = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertTrue(contents.contains(chatModel), "\(receipt.clientID) config must include chat model \(chatModel)")
            XCTAssertFalse(contents.contains(embedModel), "\(receipt.clientID) config must exclude embedding route")
            XCTAssertFalse(contents.contains(classifyModel), "\(receipt.clientID) config must exclude classification route")
            XCTAssertFalse(contents.contains(collidedModel), "\(receipt.clientID) config must exclude collided model")
        }

        // 2e. Real HTTP POST forwarding through FrontDoor to chat, embeddings, and systemone backends.
        let chatPost = try await httpRequest(
            method: "POST",
            path: "/v1/chat/completions",
            bearer: dynamicBearer,
            body: ["model": chatModel, "messages": [["role": "user", "content": "ping"]]]
        )
        XCTAssertEqual(chatPost.status, 200)
        XCTAssertEqual(chatPost.json["backend_role"] as? String, "chat")
        XCTAssertEqual(chatPost.json["model"] as? String, chatModel)

        let embedPost = try await httpRequest(
            method: "POST",
            path: "/v1/embeddings",
            bearer: dynamicBearer,
            body: ["model": embedModel, "input": "vectorize me"]
        )
        XCTAssertEqual(embedPost.status, 200)
        XCTAssertEqual(embedPost.json["backend_role"] as? String, "embedding")
        XCTAssertEqual(embedPost.json["model"] as? String, embedModel)

        let classifyPost = try await httpRequest(
            method: "POST",
            path: "/v1/systemone",
            bearer: dynamicBearer,
            body: ["model": classifyModel, "state": "check", "questions": ["approve": ["type": "noul", "instructions": "Proceed?"]]]
        )
        XCTAssertEqual(classifyPost.status, 200)
        XCTAssertEqual(classifyPost.json["backend_role"] as? String, "classification")
        XCTAssertEqual(classifyPost.json["model"] as? String, classifyModel)

        // 2f. Real 400 unsupported_endpoint when posting /v1/chat/completions to typed routes.
        let embedAsChat = try await httpRequest(
            method: "POST",
            path: "/v1/chat/completions",
            bearer: dynamicBearer,
            body: ["model": embedModel, "messages": [["role": "user", "content": "wrong route"]]]
        )
        XCTAssertEqual(embedAsChat.status, 400)
        XCTAssertEqual((embedAsChat.json["error"] as? [String: Any])?["code"] as? String, "unsupported_endpoint")

        let classifyAsChat = try await httpRequest(
            method: "POST",
            path: "/v1/chat/completions",
            bearer: dynamicBearer,
            body: ["model": classifyModel, "messages": [["role": "user", "content": "wrong route"]]]
        )
        XCTAssertEqual(classifyAsChat.status, 400)
        XCTAssertEqual((classifyAsChat.json["error"] as? [String: Any])?["code"] as? String, "unsupported_endpoint")

        // 2g. Real 409 ambiguous_model matching FrontDoorCoordinator.detectCollisions.
        let ambiguousPost = try await httpRequest(
            method: "POST",
            path: "/v1/chat/completions",
            bearer: dynamicBearer,
            body: ["model": collidedModel, "messages": [["role": "user", "content": "collide"]]]
        )
        XCTAssertEqual(ambiguousPost.status, 409)
        XCTAssertEqual((ambiguousPost.json["error"] as? [String: Any])?["code"] as? String, "ambiguous_model")

        let hfCacheStyleCollidedPath = "/tmp/hf-cache/models--e2e--dup-delta/snapshots/rev1"
        var slotA = EndpointSlot(enabled: true, port: dupPortA, modelPath: hfCacheStyleCollidedPath, role: .general, loadOnRequest: true)
        slotA.apiKeySHA256 = keyDigest
        var slotB = EndpointSlot(enabled: true, port: dupPortB, modelPath: hfCacheStyleCollidedPath, role: .coding, loadOnRequest: true)
        slotB.apiKeySHA256 = keyDigest
        let collisions = FrontDoorCoordinator.detectCollisions(slots: [slotA, slotB], frontDoorKeySHA256: keyDigest)
        XCTAssertEqual(collisions, [FrontDoorCollision(modelName: collidedModel, ports: [dupPortA, dupPortB].sorted())])

        await coordinator.stop()
        XCTAssertFalse(coordinator.isRunning)
    }

    // MARK: - 3. Real EndpointMemoryPolicy Reset & Readback Round-Trip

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
}
