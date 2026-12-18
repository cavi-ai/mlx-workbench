import Darwin
import Foundation
import XCTest

@testable import mlx_workbench

@MainActor
final class RealFunctionalTests: XCTestCase {
    private static let backendScript = """
    import argparse
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    import json

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *args):
            pass
        def _send(self, code, payload):
            encoded = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(encoded)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(encoded)
        def do_GET(self):
            if self.path == "/health":
                self._send(200, {"status": "ok"})
            else:
                self._send(404, {"error": "not_found"})
        def do_POST(self):
            raw = self.rfile.read(int(self.headers.get("Content-Length") or "0"))
            parsed = json.loads(raw) if raw else {}
            self._send(200, {
                "id": "chatcmpl-real",
                "object": "chat.completion",
                "model": parsed.get("model"),
                "choices": [{"index": 0, "message": {"role": "assistant", "content": "CONNECTED real"}}],
            })

    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--config", required=True)
    args = parser.parse_args()
    srv = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    srv.daemon_threads = True
    srv.serve_forever()
    """

    private static func freeLoopbackPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        XCTAssertEqual(got, 0)
        return Int(UInt16(bigEndian: out.sin_port))
    }

    private static func runCaptured(_ executable: URL, arguments: [String]) throws -> String {
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        p.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, new in new }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func testRealFrontDoorProcessRoutesOpenLoopbackRolesAndWiresAllFiveAgents() async throws {
        let testFile = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        let repoRoot = testFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let vendorAgent = repoRoot.appendingPathComponent("vendor/mlx-agent", isDirectory: true)
        guard let python = WorkbenchPython.preferredExecutable(repoRoot: repoRoot) else {
            return XCTFail("No executable Python interpreter found")
        }

        let temp = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("real-functional-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temp) }

        let receiptsRoot = temp.appendingPathComponent("receipts", isDirectory: true)
        let serveDir = receiptsRoot.appendingPathComponent(".mlx-agent-receipts/serve", isDirectory: true)
        try FileManager.default.createDirectory(at: serveDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: receiptsRoot.appendingPathComponent(".mlx-agent-receipts").path)

        let backendScript = temp.appendingPathComponent("jit_serve.py")
        try Self.backendScript.write(to: backendScript, atomically: true, encoding: .utf8)

        let modelPath = temp.appendingPathComponent("Real-Functional-Model").path
        try FileManager.default.createDirectory(atPath: modelPath, withIntermediateDirectories: false)
        let backendPort = try Self.freeLoopbackPort()
        let cfgURL = serveDir.appendingPathComponent("\(backendPort).jit-config.json")
        let cfgData = try JSONSerialization.data(withJSONObject: [
            "local_path": modelPath,
            "port": backendPort,
            "runtime": "mlx_lm",
            "jit": true,
        ])
        try cfgData.write(to: cfgURL)

        let backendArgv = [
            python.path, backendScript.path,
            "--model", modelPath,
            "--port", String(backendPort),
            "--config", cfgURL.path,
        ]
        let backend = Process()
        backend.executableURL = python
        backend.arguments = Array(backendArgv.dropFirst())
        backend.standardOutput = FileHandle.nullDevice
        backend.standardError = FileHandle.nullDevice
        try backend.run()
        defer {
            if backend.isRunning { backend.terminate(); backend.waitUntilExit() }
        }

        // Wait until the real backend HTTP process answers /health.
        let healthURL = URL(string: "http://127.0.0.1:\(backendPort)/health")!
        let backendDeadline = Date().addingTimeInterval(10)
        var healthy = false
        while Date() < backendDeadline {
            if let (_, resp) = try? await URLSession.shared.data(from: healthURL),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                healthy = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(healthy, "Real backend child process did not bind on \(backendPort)")

        let startedAt = try Self.runCaptured(URL(fileURLWithPath: "/bin/ps"), arguments: ["-p", String(backend.processIdentifier), "-o", "lstart="])
        let receiptObj: [String: Any] = [
            "schema_version": 1,
            "kind": "serve",
            "repo": NSNull(),
            "path": modelPath,
            "runtime": "mlx_lm",
            "port": backendPort,
            "pid": Int(backend.processIdentifier),
            "process_started_at": startedAt,
            "argv": backendArgv,
            "jit": true,
        ]
        let receiptURL = serveDir.appendingPathComponent("\(backendPort).json")
        try JSONSerialization.data(withJSONObject: receiptObj).write(to: receiptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receiptURL.path)

        let fleetURL = temp.appendingPathComponent("endpoint-fleet.json")
        let fleet = [EndpointFleetConfig(slots: [
            EndpointSlot(enabled: true, port: backendPort, modelPath: modelPath, role: .coding, loadOnRequest: true),
        ], installedAtLogin: false)]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(fleet).write(to: fleetURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fleetURL.path)

        // Start REAL FrontDoorCoordinator + REAL WorkbenchAPI against the real vendored mlx-agent child process.
        let fdPort = try Self.freeLoopbackPort()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: vendorAgent.path, receiptDirectory: receiptsRoot.path)
        let coordinator = FrontDoorCoordinator(api: api)
        await coordinator.start(port: fdPort, apiKeySHA256: nil, fleetFileURL: fleetURL)

        XCTAssertNil(coordinator.error)
        XCTAssertTrue(coordinator.isRunning)
        XCTAssertEqual(coordinator.listening?.apiKeySHA256, nil)
        XCTAssertTrue(coordinator.listening?.chatModels.contains("Real-Functional-Model") == true)
        XCTAssertEqual(coordinator.endpoint?.baseURL, "http://127.0.0.1:\(fdPort)/v1")

        // Real TCP HTTP calls over the single unified port using both model ID and role alias "coding".
        let modelsData = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(fdPort)/v1/models")!).0
        let modelsJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: modelsData) as? [String: Any])
        let modelRows = try XCTUnwrap(modelsJSON["data"] as? [[String: Any]])
        let functionalRow = try XCTUnwrap(modelRows.first { ($0["id"] as? String) == "Real-Functional-Model" })
        XCTAssertEqual(functionalRow["roles"] as? [String], ["coding"])

        for selector in ["Real-Functional-Model", "coding"] {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(fdPort)/v1/chat/completions")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": selector,
                "messages": [["role": "user", "content": "hello"]],
            ])
            let (replyData, replyResp) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((replyResp as? HTTPURLResponse)?.statusCode, 200)
            let replyJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: replyData) as? [String: Any])
            let content = ((replyJSON["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String
            XCTAssertEqual(content, "CONNECTED real")
        }

        // Real ClientSetupSession wiring across all 5 clients into isolated temp HOME without synthetic HTTP mocks.
        let clientHome = temp.appendingPathComponent("client-home", isDirectory: true)
        try FileManager.default.createDirectory(at: clientHome, withIntermediateDirectories: true)
        let wiring = WiringCoordinator(home: clientHome, store: JSONStore(fileURL: temp.appendingPathComponent("tx.json")))
        for client in ServingClient.allCases {
            let session = ClientSetupSession(
                wiring: wiring,
                client: client,
                servers: { try await api.serveStatus(receiptsDirectory: receiptsRoot.path) },
                frontDoor: { coordinator.endpoint },
                fleet: { fleet[0] }
            )
            await session.load()
            XCTAssertEqual(session.selectedID, ClientSetupSession.frontDoorID, "Expected unified front door for \(client.rawValue)")
            await session.preview()
            XCTAssertEqual(session.stage, .review, session.error ?? client.rawValue)
            await session.apply()
            XCTAssertEqual(session.stage, .saved, session.error ?? client.rawValue)
            let receipt = try XCTUnwrap(session.receipt)
            let attrs = try FileManager.default.attributesOfItem(atPath: receipt.configPath)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }

        await coordinator.stop()
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertNil(coordinator.listening)
    }

    func testKeyProtectedFrontDoorBlocksWebsitesAndServesLocalAgentsViaActiveKeyFile() async throws {
        let testFile = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        let repoRoot = testFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let vendorAgent = repoRoot.appendingPathComponent("vendor/mlx-agent", isDirectory: true)
        guard let python = WorkbenchPython.preferredExecutable(repoRoot: repoRoot) else {
            return XCTFail("No executable Python interpreter found")
        }

        let temp = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("real-protected-functional-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temp) }

        // 1. Verify active.key synchronization enforces 0700 dir, 0600 file, symlink refusal, and atomic rotation.
        let keysDir = temp.appendingPathComponent("keys", isDirectory: true)
        let firstKey = "mlxw_" + String(repeating: "a", count: 64)
        let firstDigest = EndpointCredentialStore.digest(firstKey)
        let activeFile = try EndpointCredentialStore.syncActiveAgentKeyFile(token: firstKey, directory: keysDir)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: keysDir.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: activeFile.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try String(contentsOf: activeFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), firstKey)

        let rawKey = "mlxw_" + String(repeating: "b", count: 64)
        let digest = EndpointCredentialStore.digest(rawKey)
        let rotatedFile = try EndpointCredentialStore.syncActiveAgentKeyFile(token: rawKey, directory: keysDir)
        XCTAssertEqual(rotatedFile.path, activeFile.path)
        let readBackKey = try String(contentsOf: rotatedFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(readBackKey, rawKey)

        let symlinkKeysDir = temp.appendingPathComponent("symlink-keys", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkKeysDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let decoys = temp.appendingPathComponent("decoy.txt")
        try "decoy".write(to: decoys, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: symlinkKeysDir.appendingPathComponent("active.key"), withDestinationURL: decoys)
        XCTAssertThrowsError(try EndpointCredentialStore.syncActiveAgentKeyFile(token: rawKey, directory: symlinkKeysDir))

        // 2. Boot a real backend + key-protected FrontDoor process via FrontDoorCoordinator.
        let receiptsRoot = temp.appendingPathComponent("receipts", isDirectory: true)
        let serveDir = receiptsRoot.appendingPathComponent(".mlx-agent-receipts/serve", isDirectory: true)
        try FileManager.default.createDirectory(at: serveDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: receiptsRoot.appendingPathComponent(".mlx-agent-receipts").path)

        let backendScript = temp.appendingPathComponent("jit_serve.py")
        try Self.backendScript.write(to: backendScript, atomically: true, encoding: .utf8)

        let modelPath = temp.appendingPathComponent("Real-Protected-Model").path
        try FileManager.default.createDirectory(atPath: modelPath, withIntermediateDirectories: false)
        let backendPort = try Self.freeLoopbackPort()
        let cfgURL = serveDir.appendingPathComponent("\(backendPort).jit-config.json")
        try JSONSerialization.data(withJSONObject: [
            "local_path": modelPath,
            "port": backendPort,
            "runtime": "mlx_lm",
            "jit": true,
            "api_key_sha256": digest,
        ]).write(to: cfgURL)

        let backendArgv = [
            python.path, backendScript.path,
            "--model", modelPath,
            "--port", String(backendPort),
            "--config", cfgURL.path,
        ]
        let backend = Process()
        backend.executableURL = python
        backend.arguments = Array(backendArgv.dropFirst())
        backend.standardOutput = FileHandle.nullDevice
        backend.standardError = FileHandle.nullDevice
        try backend.run()
        defer { if backend.isRunning { backend.terminate(); backend.waitUntilExit() } }

        let healthURL = URL(string: "http://127.0.0.1:\(backendPort)/health")!
        let deadline = Date().addingTimeInterval(10)
        var healthy = false
        while Date() < deadline {
            if let (_, resp) = try? await URLSession.shared.data(from: healthURL),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                healthy = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(healthy)

        let startedAt = try Self.runCaptured(URL(fileURLWithPath: "/bin/ps"), arguments: ["-p", String(backend.processIdentifier), "-o", "lstart="])
        let receiptURL = serveDir.appendingPathComponent("\(backendPort).json")
        try JSONSerialization.data(withJSONObject: [
            "schema_version": 1,
            "kind": "serve",
            "repo": NSNull(),
            "path": modelPath,
            "runtime": "mlx_lm",
            "port": backendPort,
            "pid": Int(backend.processIdentifier),
            "process_started_at": startedAt,
            "argv": backendArgv,
            "jit": true,
            "api_key_sha256": digest,
        ]).write(to: receiptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receiptURL.path)

        var slot = EndpointSlot(enabled: true, port: backendPort, modelPath: modelPath, role: .coding, loadOnRequest: true)
        slot.apiKeySHA256 = digest
        let fleetURL = temp.appendingPathComponent("endpoint-fleet.json")
        let fleet = [EndpointFleetConfig(
            slots: [slot],
            installedAtLogin: false,
            frontDoor: FrontDoorSettings(port: try Self.freeLoopbackPort(), apiKeySHA256: digest)
        )]
        let fdPort = fleet[0].frontDoor!.port
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(fleet).write(to: fleetURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fleetURL.path)

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: vendorAgent.path, receiptDirectory: receiptsRoot.path)
        let coordinator = FrontDoorCoordinator(api: api, token: { _ in readBackKey })
        await coordinator.start(port: fdPort, apiKeySHA256: digest, fleetFileURL: fleetURL)
        defer { Task { @MainActor in await coordinator.stop() } }

        XCTAssertNil(coordinator.error)
        XCTAssertTrue(coordinator.isRunning)
        XCTAssertEqual(coordinator.listening?.apiKeySHA256, digest)
        XCTAssertNotEqual(firstDigest, digest)

        // Unauthenticated browser/client fetch is blocked with 401.
        let (_, unauthResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(fdPort)/v1/models")!)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // Cross-origin website request is blocked with 403 even if headers are attached.
        var evilReq = URLRequest(url: URL(string: "http://127.0.0.1:\(fdPort)/v1/models")!)
        evilReq.setValue("Bearer \(readBackKey)", forHTTPHeaderField: "Authorization")
        evilReq.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        let (_, evilResp) = try await URLSession.shared.data(for: evilReq)
        XCTAssertEqual((evilResp as? HTTPURLResponse)?.statusCode, 403)

        // Authorized local agent using the key from active.key lists models and routes by model name and role.
        var authModelsReq = URLRequest(url: URL(string: "http://127.0.0.1:\(fdPort)/v1/models")!)
        authModelsReq.setValue("Bearer \(readBackKey)", forHTTPHeaderField: "Authorization")
        let (authData, authResp) = try await URLSession.shared.data(for: authModelsReq)
        XCTAssertEqual((authResp as? HTTPURLResponse)?.statusCode, 200)
        let modelsJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: authData) as? [String: Any])
        let modelRows = try XCTUnwrap(modelsJSON["data"] as? [[String: Any]])
        let row: [String: Any] = try XCTUnwrap(modelRows.first { ($0["id"] as? String) == "Real-Protected-Model" })
        XCTAssertEqual(row["roles"] as? [String], ["coding"])

        for selector in ["Real-Protected-Model", "coding"] {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(fdPort)/v1/chat/completions")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(readBackKey)", forHTTPHeaderField: "Authorization")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": selector,
                "messages": [["role": "user", "content": "hello"]],
            ])
            let (replyData, replyResp) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((replyResp as? HTTPURLResponse)?.statusCode, 200)
            let replyJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: replyData) as? [String: Any])
            let content = ((replyJSON["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String
            XCTAssertEqual(content, "CONNECTED real")
        }

        // 3. Verify TerminalSession injects Workbench env vars while keeping external OPENAI_BASE_URL unpaired with local keys.
        let preservedEnv = TerminalSession.environment(
            base: ["PATH": "/usr/bin", "OPENAI_BASE_URL": "https://custom.example/v1"],
            shell: "/bin/zsh",
            folder: temp,
            workbenchEnvironment: [
                "MLX_WORKBENCH_API_BASE": "http://127.0.0.1:\(fdPort)/v1",
                "MLX_AGENT_API_KEY": readBackKey,
                "MLX_AGENT_LOCAL_API_KEY": readBackKey,
                "OPENAI_BASE_URL": "http://127.0.0.1:\(fdPort)/v1",
                "OPENAI_API_KEY": readBackKey,
            ]
        )
        XCTAssertTrue(preservedEnv.contains("MLX_WORKBENCH_API_BASE=http://127.0.0.1:\(fdPort)/v1"))
        XCTAssertTrue(preservedEnv.contains("MLX_AGENT_API_KEY=\(readBackKey)"))
        XCTAssertTrue(preservedEnv.contains("MLX_AGENT_LOCAL_API_KEY=\(readBackKey)"))
        XCTAssertTrue(preservedEnv.contains("OPENAI_BASE_URL=https://custom.example/v1"))
        XCTAssertFalse(preservedEnv.contains("OPENAI_API_KEY=\(readBackKey)"))

        let defaultedEnv = TerminalSession.environment(
            base: ["PATH": "/usr/bin"],
            shell: "/bin/zsh",
            folder: temp,
            workbenchEnvironment: [
                "MLX_WORKBENCH_API_BASE": "http://127.0.0.1:\(fdPort)/v1",
                "MLX_AGENT_API_KEY": readBackKey,
                "MLX_AGENT_LOCAL_API_KEY": readBackKey,
                "OPENAI_BASE_URL": "http://127.0.0.1:\(fdPort)/v1",
                "OPENAI_API_KEY": readBackKey,
            ]
        )
        XCTAssertTrue(defaultedEnv.contains("OPENAI_BASE_URL=http://127.0.0.1:\(fdPort)/v1"))
        XCTAssertTrue(defaultedEnv.contains("OPENAI_API_KEY=\(readBackKey)"))

        // 4. Verify ClientSetupSession wires all 5 clients against the key-protected Front Door.
        let clientHome = temp.appendingPathComponent("client-home", isDirectory: true)
        try FileManager.default.createDirectory(at: clientHome, withIntermediateDirectories: true)
        let wiring = WiringCoordinator(
            home: clientHome,
            store: JSONStore(fileURL: temp.appendingPathComponent("tx-protected.json")),
            credential: { _ in readBackKey }
        )
        for client in ServingClient.allCases {
            let session = ClientSetupSession(
                wiring: wiring,
                client: client,
                servers: { try await api.serveStatus(receiptsDirectory: receiptsRoot.path) },
                frontDoor: { coordinator.endpoint },
                fleet: { fleet[0] }
            )
            await session.load()
            XCTAssertEqual(session.selectedID, ClientSetupSession.frontDoorID)
            await session.preview()
            XCTAssertEqual(session.stage, .review, session.error ?? client.rawValue)
            await session.apply()
            XCTAssertEqual(session.stage, .saved, session.error ?? client.rawValue)
            let receipt = try XCTUnwrap(session.receipt)
            let attrs = try FileManager.default.attributesOfItem(atPath: receipt.configPath)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }

        await coordinator.stop()
    }

    func testRealStopIdleRunningStopsNonSplashJITViaRealMLXAgentCLI() async throws {
        let testFile = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        let repoRoot = testFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let vendorAgent = repoRoot.appendingPathComponent("vendor/mlx-agent", isDirectory: true)
        guard let python = WorkbenchPython.preferredExecutable(repoRoot: repoRoot) else {
            return XCTFail("No executable Python interpreter found")
        }

        let rawTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("real-nonsplash-migrate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawTemp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: rawTemp) }
        guard let resolvedCString = Darwin.realpath(rawTemp.path, nil) else {
            return XCTFail("Could not resolve temporary directory")
        }
        let temp = URL(fileURLWithPath: String(cString: resolvedCString), isDirectory: true)
        Darwin.free(resolvedCString)

        let modelDir = temp.appendingPathComponent("NonSplash-Qwen", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try "{\"model_type\":\"qwen2\"}".write(to: modelDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try Data("weights".utf8).write(to: modelDir.appendingPathComponent("model.safetensors"))

        let receiptsRoot = temp.appendingPathComponent("receipts", isDirectory: true)
        let serveDir = receiptsRoot.appendingPathComponent(".mlx-agent-receipts/serve", isDirectory: true)
        try FileManager.default.createDirectory(at: serveDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: receiptsRoot.appendingPathComponent(".mlx-agent-receipts").path)

        let backendScript = temp.appendingPathComponent("worker.py")
        try Self.backendScript.write(to: backendScript, atomically: true, encoding: .utf8)
        let realJitServe = vendorAgent.appendingPathComponent("src/mlx_agent/jit_serve.py")

        let backendPort = try Self.freeLoopbackPort()
        let cfgURL = serveDir.appendingPathComponent("\(backendPort).jit-config.json")
        let stateURL = serveDir.appendingPathComponent("\(backendPort).jit-state.json")
        try JSONSerialization.data(withJSONObject: [
            "model": modelDir.path,
            "local_path": modelDir.path,
            "port": backendPort,
            "runtime": "mlx_lm",
            "control_token": "real-functional-control-token",
            "max_tokens": 8192,
            "state_path": stateURL.path,
            "worker_argv": [
                python.path, backendScript.path,
                "--model", modelDir.path, "--port", "{worker_port}", "--config", cfgURL.path,
            ],
            "jit": true,
        ]).write(to: cfgURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cfgURL.path)

        let backendArgv = [
            python.path, realJitServe.path,
            "--model", modelDir.path,
            "--port", String(backendPort),
            "--config", cfgURL.path,
        ]
        let backend = Process()
        backend.executableURL = python
        backend.arguments = Array(backendArgv.dropFirst())
        backend.environment = ProcessInfo.processInfo.environment.merging([
            "PYTHONPATH": vendorAgent.appendingPathComponent("src").path,
            "PYTHONUNBUFFERED": "1",
        ]) { _, new in new }
        backend.standardOutput = FileHandle.nullDevice
        backend.standardError = FileHandle.nullDevice
        try backend.run()
        defer { if backend.isRunning { backend.terminate(); backend.waitUntilExit() } }

        let healthURL = URL(string: "http://127.0.0.1:\(backendPort)/health")!
        let deadline = Date().addingTimeInterval(10)
        var healthy = false
        while Date() < deadline {
            if let (_, resp) = try? await URLSession.shared.data(from: healthURL),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                healthy = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(healthy)

        let startedAt = try Self.runCaptured(URL(fileURLWithPath: "/bin/ps"), arguments: ["-p", String(backend.processIdentifier), "-o", "lstart="])
        let receiptURL = serveDir.appendingPathComponent("\(backendPort).json")
        try JSONSerialization.data(withJSONObject: [
            "schema_version": 1,
            "kind": "serve",
            "repo": NSNull(),
            "path": modelDir.path,
            "runtime": "mlx_lm",
            "port": backendPort,
            "pid": Int(backend.processIdentifier),
            "process_started_at": startedAt,
            "argv": backendArgv,
            "jit": true,
        ]).write(to: receiptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receiptURL.path)

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: vendorAgent.path, receiptDirectory: receiptsRoot.path)
        let servers = try await api.serveStatus(receiptsDirectory: receiptsRoot.path)
        let runningServer = try XCTUnwrap(servers.first { $0.port == backendPort && $0.state == "running" })

        // Confirm the engine refuses `--if-idle` for non-Splash JIT runtimes.
        do {
            _ = try await api.changeDiscoveredService(runningServer, action: "stop", onlyWhenIdle: true)
            XCTFail("Expected real mlx-agent CLI to reject --if-idle on non-Splash JIT server")
        } catch {
            XCTAssertTrue(AppHost.render(error).contains("Splash"), "Unexpected error: \(error)")
        }

        // EndpointSupervisor using real ServeLifecycle.live migrates the running non-Splash server onto the Workbench key without --if-idle error.
        let rawKey = "mlxw_" + String(repeating: "c", count: 64)
        let digest = EndpointCredentialStore.digest(rawKey)
        let fdPort = try Self.freeLoopbackPort()
        let fleetURL = temp.appendingPathComponent("endpoint-fleet.json")
        let slot = EndpointSlot(enabled: true, port: backendPort, modelPath: modelDir.path, role: .coding, loadOnRequest: true)
        let fleetStore = JSONStore<EndpointFleetConfig>(fileURL: fleetURL)
        try fleetStore.replaceAll([
            EndpointFleetConfig(
                slots: [slot],
                installedAtLogin: false,
                frontDoor: FrontDoorSettings(port: fdPort, apiKeySHA256: digest)
            ),
        ])
        defer { Task { @MainActor in _ = try? await api.serveStop(port: backendPort) } }

        let supervisor = EndpointSupervisor(
            lifecycle: .live(api: api),
            statusProvider: { try await api.serveStatus(receiptsDirectory: receiptsRoot.path) },
            store: JSONStore<EndpointConfig>(fileURL: temp.appendingPathComponent("legacy-endpoint.json")),
            fleetStore: fleetStore
        )
        supervisor.saveAPIKey = { _ in }
        supervisor.removeAPIKey = { _ in }
        supervisor.readAPIKey = { _ in rawKey }

        let review = try await supervisor.previewProtectEndpoints([slot])
        XCTAssertTrue(review.endpoints.first?.restarts == true)
        let ok = await supervisor.confirmProtectEndpoints(review)
        XCTAssertTrue(ok, supervisor.lastError ?? "confirmProtectEndpoints failed")
        XCTAssertNil(supervisor.lastError)
        XCTAssertEqual(supervisor.fleet.slots.first?.apiKeySHA256, digest)
        _ = try? await api.serveStop(port: backendPort)
    }
}
