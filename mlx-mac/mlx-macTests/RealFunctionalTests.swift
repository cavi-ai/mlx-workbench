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

        let modelPath = "/Users/dev/.models/mlx/Real-Functional-Model"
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
}
