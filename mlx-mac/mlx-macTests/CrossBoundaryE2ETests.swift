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
}
