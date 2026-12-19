import Darwin
import os
import XCTest

@testable import mlx_workbench

final class AgentWorkerTests: XCTestCase {
    func testWorkerStartupConsumesTheInvocationDeadline() throws {
        try Data("import time\ntime.sleep(0.5)\ndef main(argv):\n print('{\"status\":\"ok\",\"data\":{}}')\n".utf8)
            .write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))
        XCTAssertThrowsError(try CLIProcess(worker: worker).run(agentPath: root.path, argv: ["serve", "status"], timeout: 0.05)) {
            guard case BridgeError.skillTimeout = $0 else { return XCTFail("Expected timeout, got \($0)") }
        }
        XCTAssertNil(worker.processIdentifier)
    }

    func testQueuedStatusCannotOutliveItsOwnDeadline() async throws {
        let marker = root.appendingPathComponent("started")
        try Data("""
        import json, time
        from pathlib import Path
        calls = 0
        def main(argv):
            global calls
            calls += 1
            if calls == 2:
                Path(\(String(reflecting: marker.path))).touch()
                time.sleep(0.5)
            print(json.dumps({"status": "ok", "data": {"calls": calls}}))
        """.utf8).write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))
        let cli = CLIProcess(worker: worker), path = root.path
        _ = try cli.run(agentPath: path, argv: ["serve", "status"])
        let first = Task { await WorkbenchIO.perform { Result { try cli.run(agentPath: path, argv: ["serve", "status"], timeout: 3) } } }
        try await waitForMarker(marker)
        let queued = await WorkbenchIO.perform { Result { try cli.run(agentPath: path, argv: ["serve", "status"], timeout: 0.05) } }
        XCTAssertThrowsError(try queued.get()) {
            guard case BridgeError.skillTimeout = $0 else { return XCTFail("Expected timeout, got \($0)") }
        }
        let completed = await first.value
        XCTAssertEqual(try completed.get()["calls"] as? Int, 2)
    }

    func testCancellationStopsTheOwnedWorkerBeforeItsDelayedReply() async throws {
        let marker = root.appendingPathComponent("started")
        try Data("""
        import time
        from pathlib import Path
        def main(argv):
            Path(\(String(reflecting: marker.path))).touch()
            time.sleep(5)
            print('{"status":"ok","data":{}}')
        """.utf8).write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))
        let cli = CLIProcess(worker: worker), path = root.path
        let cancellation = CLIInvocationCancellation()
        let invocation = Task { await WorkbenchIO.perform {
            Result { try cli.run(agentPath: path, argv: ["serve", "status"], timeout: 10, cancellation: cancellation) }
        } }
        try await waitForMarker(marker)
        let started = ProcessInfo.processInfo.systemUptime
        cancellation.cancel()
        let result = await invocation.value
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 3)
        XCTAssertNil(worker.processIdentifier)
    }

    func testFallbackUsesOnlyTheRemainingInvocationBudget() throws {
        let script = root.appendingPathComponent("broken-worker.py")
        try Data("""
        import sys, time
        time.sleep(0.3)
        print('{"ready":true}', flush=True)
        sys.stdin.readline()
        print('{}', flush=True)
        """.utf8).write(to: script)
        worker = AgentWorker(script: script)
        try Data("import time\ntime.sleep(0.4)\nprint('{\"status\":\"ok\",\"data\":{}}')\n".utf8)
            .write(to: root.appendingPathComponent("scripts/mlx-agent"))
        XCTAssertThrowsError(try CLIProcess(worker: worker).run(agentPath: root.path, argv: ["serve", "status"], timeout: 0.5)) {
            guard case BridgeError.skillTimeout = $0 else { return XCTFail("Expected timeout, got \($0)") }
        }
    }

    private func waitForMarker(_ url: URL) async throws {
        for _ in 0..<250 {
            if FileManager.default.fileExists(atPath: url.path) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw NSError(domain: "AgentWorkerTests", code: 1)
    }

    private var root: URL!
    private var worker: AgentWorker!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-worker-\(UUID().uuidString)", isDirectory: true)
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        let package = root.appendingPathComponent("src/mlx_agent", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("""
        import json, os, sys
        print(json.dumps({"status": "ok", "data": {"pid": os.getpid(), "argv": sys.argv[1:]}}))
        """.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
        try Data().write(to: package.appendingPathComponent("__init__.py"))
        try Data("""
        import json, os
        calls = 0
        def main(argv):
            global calls
            calls += 1
            print(json.dumps({"status": "ok", "data": {"pid": os.getpid(), "calls": calls, "argv": argv}}))
            return 0
        """.utf8).write(to: package.appendingPathComponent("cli.py"))
        worker = AgentWorker()
    }

    override func tearDown() {
        worker.stop()
        try? FileManager.default.removeItem(at: root)
    }

    func testServeStatusReusesOneEngineProcessWhileOtherCommandsLaunchTheirOwn() throws {
        let cli = CLIProcess(worker: worker)
        let first = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        let second = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertEqual(first["calls"] as? Int, 1)
        XCTAssertEqual(second["calls"] as? Int, 2)
        XCTAssertEqual(second["argv"] as? [String], ["serve", "status", "--json"])
        let workerPID = try XCTUnwrap(worker.processIdentifier(for: .status))
        XCTAssertEqual(first["pid"] as? Int, Int(workerPID))
        XCTAssertEqual(second["pid"] as? Int, Int(workerPID))

        let start = try cli.run(agentPath: root.path, argv: ["serve", "start"])
        XCTAssertNil(start["calls"])
        XCTAssertNotEqual(start["pid"] as? Int, Int(workerPID))

        let scan = try cli.run(agentPath: root.path, argv: ["convert", "scan"])
        XCTAssertEqual(scan["calls"] as? Int, 1)
        let generalPID = try XCTUnwrap(worker.processIdentifier(for: .general))
        XCTAssertEqual(scan["pid"] as? Int, Int(generalPID))
        XCTAssertNotEqual(generalPID, workerPID)
    }

    func testIdleLaneExitsAndRestartsWithoutFallback() async throws {
        let worker = AgentWorker(idleTimeout: 0.15)
        defer { worker.stop() }
        let cli = CLIProcess(worker: worker)
        let first = try cli.run(agentPath: root.path, argv: ["convert", "scan"])
        let pid = try XCTUnwrap(worker.processIdentifier(for: .general))
        XCTAssertEqual(first["pid"] as? Int, Int(pid))
        for _ in 0..<200 where worker.processIdentifier(for: .general) != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(worker.processIdentifier(for: .general))
        let second = try cli.run(agentPath: root.path, argv: ["convert", "scan"])
        XCTAssertEqual(second["calls"] as? Int, 1)
        XCTAssertNotEqual(second["pid"] as? Int, Int(pid))
    }

    func testAnExitedWorkerIsReplacedOnTheNextStatusCall() throws {
        let cli = CLIProcess(worker: worker)
        _ = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        let firstPID = try XCTUnwrap(worker.processIdentifier)
        kill(firstPID, SIGKILL)
        let replacement = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertNil(replacement["calls"], "the failed request is answered by the CLI")
        let next = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertEqual(next["calls"] as? Int, 1)
        XCTAssertNotEqual(next["pid"] as? Int, Int(firstPID))
    }

    func testAnEngineWithoutAnImportableCoreUsesItsCLI() throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent("src"))
        let cli = CLIProcess(worker: worker)
        let status = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertNil(status["calls"])
        XCTAssertEqual(status["argv"] as? [String], ["serve", "status", "--json"])
        XCTAssertNil(worker.processIdentifier)
    }

    func testHandlesReadOnlyCommandsAndRejectsMutatingFlags() throws {
        XCTAssertTrue(AgentWorker.handles(["serve", "status"]))
        XCTAssertTrue(AgentWorker.handles(["convert", "status"]))
        XCTAssertTrue(AgentWorker.handles(["convert", "status", "--receipts-dir", "/tmp/r"]))
        XCTAssertTrue(AgentWorker.handles(["task", "list"]))
        XCTAssertTrue(AgentWorker.handles(["task", "list", "--active", "--limit", "100"]))
        XCTAssertTrue(AgentWorker.handles(["serve", "discover"]))
        XCTAssertTrue(AgentWorker.handles(["serve", "discover", "--receipts-dir", "/tmp/r"]))
        XCTAssertTrue(AgentWorker.handles(["serve", "duplication-policy"]))
        XCTAssertTrue(AgentWorker.handles(["serve", "duplication-policy", "--json"]))
        XCTAssertTrue(AgentWorker.handles(["convert", "scan"]))
        XCTAssertTrue(AgentWorker.handles(["convert", "scan", "--mlx-root", "/models"]))
        XCTAssertTrue(AgentWorker.handles(["doctor"]))
        XCTAssertTrue(AgentWorker.handles(["doctor", "models", "--project", "/tmp/r"]))
        XCTAssertTrue(AgentWorker.handles(["intake", "inspect"]))
        XCTAssertTrue(AgentWorker.handles(["intake", "inspect", "--json"]))

        XCTAssertEqual(AgentWorker.lane(for: ["serve", "status"]), .status)
        XCTAssertEqual(AgentWorker.lane(for: ["convert", "status"]), .status)
        XCTAssertEqual(AgentWorker.lane(for: ["task", "list", "--limit", "20"]), .status)
        XCTAssertEqual(AgentWorker.lane(for: ["serve", "discover"]), .discovery)
        XCTAssertEqual(AgentWorker.lane(for: ["serve", "duplication-policy"]), .general)
        XCTAssertEqual(AgentWorker.lane(for: ["convert", "scan"]), .general)
        XCTAssertEqual(AgentWorker.lane(for: ["doctor", "models"]), .general)
        XCTAssertEqual(AgentWorker.lane(for: ["intake", "inspect"]), .general)

        XCTAssertFalse(AgentWorker.handles(["serve", "duplication-policy", "--confirm"]))
        XCTAssertFalse(AgentWorker.handles(["serve", "duplication-policy", "--clear"]))
        XCTAssertFalse(AgentWorker.handles(["serve", "duplication-policy", "--allow-model", "/models/a"]))
        XCTAssertFalse(AgentWorker.handles(["serve", "duplication-policy", "--allow-model=/models/a"]))
        XCTAssertFalse(AgentWorker.handles(["doctor", "models", "--prune"]))
        XCTAssertFalse(AgentWorker.handles(["doctor", "--confirm"]))
        XCTAssertFalse(AgentWorker.handles(["convert", "scan", "--write"]))
        XCTAssertFalse(AgentWorker.handles(["intake", "inspect", "--write=/tmp/out"]))
        XCTAssertFalse(AgentWorker.handles(["serve", "start"]))
        XCTAssertFalse(AgentWorker.handles(["serve", "stop"]))
        XCTAssertFalse(AgentWorker.handles([]))
        XCTAssertFalse(AgentWorker.handles(["serve"]))

        let cli = CLIProcess(worker: worker)
        let status = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        let statusPID = try XCTUnwrap(worker.processIdentifier(for: .status))
        let convertStatus = try cli.run(agentPath: root.path, argv: ["convert", "status"])
        let taskList = try cli.run(agentPath: root.path, argv: ["task", "list", "--limit", "20"])
        XCTAssertEqual(status["calls"] as? Int, 1)
        XCTAssertEqual(convertStatus["calls"] as? Int, 2)
        XCTAssertEqual(taskList["calls"] as? Int, 3)
        XCTAssertEqual(convertStatus["pid"] as? Int, Int(statusPID))
        XCTAssertEqual(taskList["pid"] as? Int, Int(statusPID))

        let discover = try cli.run(agentPath: root.path, argv: ["serve", "discover"])
        let discoveryPID = try XCTUnwrap(worker.processIdentifier(for: .discovery))
        let policy = try cli.run(agentPath: root.path, argv: ["serve", "duplication-policy"])
        let generalPID = try XCTUnwrap(worker.processIdentifier(for: .general))
        XCTAssertEqual(Set([discoveryPID, generalPID, statusPID]).count, 3)
        let scan = try cli.run(agentPath: root.path, argv: ["convert", "scan"])
        let doctor = try cli.run(agentPath: root.path, argv: ["doctor", "models"])
        let inspect = try cli.run(agentPath: root.path, argv: ["intake", "inspect"])
        XCTAssertEqual(discover["calls"] as? Int, 1)
        XCTAssertEqual(policy["calls"] as? Int, 1)
        XCTAssertEqual(scan["calls"] as? Int, 2)
        XCTAssertEqual(doctor["calls"] as? Int, 3)
        XCTAssertEqual(inspect["calls"] as? Int, 4)
        XCTAssertEqual(discover["pid"] as? Int, Int(discoveryPID))
        XCTAssertEqual(policy["pid"] as? Int, Int(generalPID))
        XCTAssertEqual(scan["pid"] as? Int, Int(generalPID))
        XCTAssertEqual(doctor["pid"] as? Int, Int(generalPID))
        XCTAssertEqual(inspect["pid"] as? Int, Int(generalPID))

        let confirm = try cli.run(agentPath: root.path, argv: ["serve", "duplication-policy", "--confirm"])
        XCTAssertNil(confirm["calls"], "mutating duplication-policy must bypass the worker")
        XCTAssertNotEqual(confirm["pid"] as? Int, Int(statusPID))
        XCTAssertNotEqual(confirm["pid"] as? Int, Int(generalPID))

        let prune = try cli.run(agentPath: root.path, argv: ["doctor", "models", "--prune"])
        XCTAssertNil(prune["calls"], "mutating doctor --prune must bypass the worker")
    }

    func testSlowScanDoesNotBlockLiveDiscoveryOrStatus() async throws {
        worker = AgentWorker(idleTimeout: 0.4)
        let scanStarted = root.appendingPathComponent("scan-started")
        let scanRelease = root.appendingPathComponent("scan-release")
        try Data("""
        import json, os, time
        from pathlib import Path
        calls = 0
        def main(argv):
            global calls
            calls += 1
            if argv[:2] == ["convert", "scan"]:
                Path(\(String(reflecting: scanStarted.path))).touch()
                deadline = time.monotonic() + 10
                while not Path(\(String(reflecting: scanRelease.path))).exists():
                    if time.monotonic() > deadline:
                        raise TimeoutError("release marker never appeared")
                    time.sleep(0.01)
            print(json.dumps({"status": "ok", "data": {"pid": os.getpid(), "calls": calls, "argv": argv}}))
            return 0
        """.utf8).write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))

        let cli = CLIProcess(worker: worker), path = root.path
        let warm = try cli.run(agentPath: path, argv: ["doctor"])
        let scanTask = Task {
            await WorkbenchIO.perform { Result { try cli.run(agentPath: path, argv: ["convert", "scan"], timeout: 10) } }
        }
        try await waitForMarker(scanStarted)
        // The prior response's expiry must not interrupt a new request in the same lane.
        try await Task.sleep(for: .milliseconds(500))

        let discover = try cli.run(agentPath: path, argv: ["serve", "discover"], timeout: 2)
        let status = try cli.run(agentPath: path, argv: ["serve", "status"], timeout: 2)
        let convertStatus = try cli.run(agentPath: path, argv: ["convert", "status"], timeout: 2)
        XCTAssertEqual(discover["calls"] as? Int, 1)
        XCTAssertEqual(status["calls"] as? Int, 1)
        XCTAssertEqual(convertStatus["calls"] as? Int, 2)
        let statusPID = try XCTUnwrap(worker.processIdentifier(for: .status))
        let generalPID = try XCTUnwrap(worker.processIdentifier(for: .general))
        XCTAssertNotEqual(statusPID, generalPID)

        try Data().write(to: scanRelease)
        let scanResult = try await scanTask.value.get()
        XCTAssertEqual(scanResult["calls"] as? Int, 2)
        XCTAssertEqual(scanResult["pid"] as? Int, warm["pid"] as? Int)
        XCTAssertEqual(scanResult["pid"] as? Int, Int(generalPID))

        worker.stop()
        XCTAssertNil(worker.processIdentifier(for: .status))
        XCTAssertNil(worker.processIdentifier(for: .discovery))
        XCTAssertNil(worker.processIdentifier(for: .general))
        XCTAssertNil(worker.processIdentifier)
    }

    func testStartupFailureUsesExponentialBackoffAndRecoversAfterTTL() throws {
        let clock = OSAllocatedUnfairLock(initialState: TimeInterval(100))
        worker = AgentWorker(initialCooldown: 15, maxCooldown: 60, now: { clock.withLock { $0 } })
        let cli = CLIProcess(worker: worker)
        let cliPy = root.appendingPathComponent("src/mlx_agent/cli.py")
        let healthyCLI = try Data(contentsOf: cliPy)

        // Failure #1 -> 15s cooldown (until t = 115).
        try Data("raise RuntimeError('transient boot error')\n".utf8).write(to: cliPy)
        let first = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertNil(first["calls"])
        XCTAssertNil(worker.processIdentifier)

        // Fix cli.py, but stay within the 15s cooldown: worker must not retry yet.
        try healthyCLI.write(to: cliPy)
        clock.withLock { $0 = 114 }
        let duringCooldown = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertNil(duringCooldown["calls"])
        XCTAssertNil(worker.processIdentifier)

        // Failure #2 at t = 115 -> 30s cooldown (until t = 145).
        try Data("raise RuntimeError('still broken')\n".utf8).write(to: cliPy)
        clock.withLock { $0 = 115 }
        let secondFailure = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertNil(secondFailure["calls"])

        // Fix cli.py, verify 30s backoff is honored at t = 144.
        try healthyCLI.write(to: cliPy)
        clock.withLock { $0 = 144 }
        let duringSecondCooldown = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertNil(duringSecondCooldown["calls"])

        // At t = 145, cooldown expires and worker recovers cleanly.
        clock.withLock { $0 = 145 }
        let recovered = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertEqual(recovered["calls"] as? Int, 1)
        XCTAssertNotNil(worker.processIdentifier)
    }

    func testStartupStderrIsCapturedBoundedAndRedacted() throws {
        try Data("""
        import sys
        sys.stderr.write("boot failed: api_key=sk-super-secret-value\n")
        sys.stderr.write("Authorization: Bearer top-secret-token\n")
        sys.stderr.write("X" * 8192 + "\n")
        sys.stderr.flush()
        raise RuntimeError("boom")
        """.utf8).write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))

        let cli = CLIProcess(worker: worker)
        let result = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        XCTAssertNil(result["calls"])

        let captured = try XCTUnwrap(worker.lastStartupStderr)
        XCTAssertFalse(captured.isEmpty)
        XCTAssertLessThanOrEqual(captured.utf8.count, 4 * 1024)
        XCTAssertFalse(captured.contains("sk-super-secret-value"))
        XCTAssertFalse(captured.contains("top-secret-token"))
        XCTAssertTrue(captured.contains("•••"))
    }

    func testNoisyRuntimeStderrDoesNotBlockWarmWorker() throws {
        try Data("""
        import json, os
        calls = 0
        def main(argv):
            global calls
            calls += 1
            os.write(2, b"W" * (128 * 1024))
            print(json.dumps({"status": "ok", "data": {"pid": os.getpid(), "calls": calls}}))
            return 0
        """.utf8).write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))

        let cli = CLIProcess(worker: worker)
        let first = try cli.run(agentPath: root.path, argv: ["serve", "status"], timeout: 5)
        let second = try cli.run(agentPath: root.path, argv: ["serve", "status"], timeout: 5)
        XCTAssertEqual(first["calls"] as? Int, 1)
        XCTAssertEqual(second["calls"] as? Int, 2)
        XCTAssertEqual(first["pid"] as? Int, second["pid"] as? Int)
    }

    func testWorkerExceptionSurfacesTracebackInErrorDiagnostics() throws {
        try Data("""
        def helper_crash():
            raise RuntimeError("boom api_key=sk-worker-secret")
        def main(argv):
            helper_crash()
        """.utf8).write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))

        let cli = CLIProcess(worker: worker)
        XCTAssertThrowsError(try cli.run(agentPath: root.path, argv: ["serve", "status"], timeout: 5)) { error in
            guard case let BridgeError.remote(code, message, _) = error else {
                return XCTFail("Expected BridgeError.remote, got \(error)")
            }
            XCTAssertEqual(code, "skill_output_unreadable")
            XCTAssertTrue(message.contains("Traceback (most recent call last)"), "Expected traceback, got: \(message)")
            XCTAssertTrue(message.contains("helper_crash"), "Expected frame name, got: \(message)")
            XCTAssertTrue(message.contains("RuntimeError:"), "Expected exception type, got: \(message)")
            XCTAssertFalse(message.contains("sk-worker-secret"))
            XCTAssertFalse(message.contains("The agent did not return JSON."))
        }
    }

    func testWorkerRecyclesProcessWhenCliPyChanges() throws {
        let cli = CLIProcess(worker: worker)
        let first = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        let firstPID = try XCTUnwrap(worker.processIdentifier)
        XCTAssertEqual(first["calls"] as? Int, 1)

        try Data("""
        import json, os
        calls = 0
        def main(argv):
            global calls
            calls += 1
            print(json.dumps({"status": "ok", "data": {"pid": os.getpid(), "calls": calls, "generation": "v2"}}))
            return 0
        """.utf8).write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))

        let second = try cli.run(agentPath: root.path, argv: ["serve", "status"])
        let secondPID = try XCTUnwrap(worker.processIdentifier)
        XCTAssertEqual(second["generation"] as? String, "v2")
        XCTAssertEqual(second["calls"] as? Int, 1)
        XCTAssertNotEqual(secondPID, firstPID)
        XCTAssertNotEqual(second["pid"] as? Int, Int(firstPID))
    }

    func testWorkerNonZeroExitAfterStartupJSONFailsWithStderr() throws {
        try Data("""
        import json, sys
        def main(argv):
            print(json.dumps({"status": "ok", "data": {"partial": True}}), flush=True)
            sys.stderr.write("worker crashed after startup\\n")
            return 2
        """.utf8).write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))

        let cli = CLIProcess(worker: worker)
        XCTAssertThrowsError(try cli.run(agentPath: root.path, argv: ["serve", "status"], timeout: 5)) { error in
            guard case let BridgeError.remote(code, message, _) = error else {
                return XCTFail("Expected BridgeError.remote, got \(error)")
            }
            XCTAssertEqual(code, "skill_failed")
            XCTAssertTrue(message.contains("worker crashed after startup"), "Expected stderr in message, got: \(message)")
        }
    }

    func testWorkerPreservesStructuredErrorEnvelopeOnNonZeroExit() throws {
        try Data("""
        import json
        def main(argv):
            print(json.dumps({"status": "error", "error": {"code": "custom_worker_error", "message": "Denied", "remediation": "Fix it"}}))
            return 2
        """.utf8).write(to: root.appendingPathComponent("src/mlx_agent/cli.py"))

        let cli = CLIProcess(worker: worker)
        XCTAssertThrowsError(try cli.run(agentPath: root.path, argv: ["serve", "status"], timeout: 5)) { error in
            guard case let BridgeError.remote(code, message, remediation) = error else {
                return XCTFail("Expected BridgeError.remote, got \(error)")
            }
            XCTAssertEqual(code, "custom_worker_error")
            XCTAssertEqual(message, "Denied")
            XCTAssertEqual(remediation, "Fix it")
        }
    }
}
