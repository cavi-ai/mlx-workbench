import XCTest

@testable import mlx_workbench

@MainActor
final class SlotDecisionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func observation(
        _ slot: EndpointSlot,
        observed: [ServerInfo] = [],
        state: EndpointState? = nil,
        lastError: String? = nil,
        attempts: [Date] = []
    ) -> SlotObservation {
        SlotObservation(slot: slot, observed: observed, managedReceiptsDirectory: nil, state: state,
                        lastError: lastError, attempts: attempts, now: now, restartWindow: 300,
                        maxRestarts: 3, startGrace: 30)
    }

    func testAnotherKeyDigestDegradesTheSlot() {
        var slot = EndpointSlot(enabled: true, port: 8925, modelPath: "/Models/a", loadOnRequest: true)
        slot.apiKeySHA256 = String(repeating: "a", count: 64)
        let server = ServerInfo(path: slot.modelPath, runtime: "mlx_lm", port: slot.port, pid: 41, state: "running",
                                jit: true, apiKeySHA256: String(repeating: "b", count: 64))
        XCTAssertEqual(EndpointReconciler.decide(observation(slot, observed: [server])).steps, [
            .setState(.degraded(reason: "Endpoint authentication differs from its configuration. Stop it and review authentication before restarting."))
        ])
    }

    func testAnotherLoadModeDegradesAMatchingModelAfterPublishingItsReadings() {
        let slot = EndpointSlot(enabled: true, port: 8925, modelPath: "/Models/a", loadOnRequest: true)
        let server = ServerInfo(path: slot.modelPath, runtime: "mlx_lm", port: slot.port, pid: 41, state: "running",
                                jit: false, memoryPolicy: .automatic, loadBlockedReason: "Not enough memory")
        XCTAssertEqual(EndpointReconciler.decide(observation(slot, observed: [server])).steps, [
            .commitAccelerationHash(server),
            .publish(residency: server.residencySummary, memoryPolicy: .automatic, loadBlockedReason: "Not enough memory"),
            .setState(.degraded(reason: "Endpoint load mode differs. Disable and enable it to apply the selected mode."))
        ])
    }

    func testSplashPresetChecksItsReceiptAfterTheAccelerationHash() {
        var slot = EndpointSlot(enabled: true, port: 8925, modelPath: "/Models/a", loadOnRequest: true)
        slot.splashPresetName = "Fast"
        let server = ServerInfo(path: slot.modelPath, runtime: "mlx_lm", port: slot.port, pid: 41, state: "running", jit: true)
        XCTAssertEqual(EndpointReconciler.decide(observation(slot, observed: [server])).steps, [
            .commitAccelerationHash(server),
            .verifyProfileReceipt(server),
            .publish(residency: server.residencySummary, memoryPolicy: nil, loadBlockedReason: nil),
            .setLastError(nil),
            .setState(.running(modelPath: "/Models/a", port: 8925)),
            .recordServe
        ])
    }

    func testMatchingAdapterAppliesItsMemoryPolicyBeforeRunning() throws {
        let binding = try XCTUnwrap(TrainedAdapterBinding.decode([
            "training_receipt": "/receipts/trained.json", "training_receipt_sha256": String(repeating: "c", count: 64),
            "training_run_id": "run-a", "base_repo": "org/base", "base_path": "/models/base",
            "base_fingerprint": String(repeating: "d", count: 64), "adapter_path": "/adapters/tuned",
            "adapter_identity": ["adapter_config.json": ["sha256": String(repeating: "a", count: 64), "bytes": 2],
                                 "adapters.safetensors": ["sha256": String(repeating: "b", count: 64), "bytes": 100]]
        ]))
        var slot = EndpointSlot(enabled: true, port: 8766, modelPath: binding.basePath, loadOnRequest: true,
                                memoryPolicy: .automatic)
        slot.trainingReceipt = binding.receiptPath
        let server = ServerInfo(path: binding.basePath, runtime: "mlx_lm", port: slot.port, pid: 77, state: "running",
                                jit: true, modelState: "failed", memoryPolicy: .unmanaged,
                                adapterPath: binding.adapterPath, trainingBinding: binding, lastError: "Worker exited")
        XCTAssertEqual(EndpointReconciler.decide(observation(slot, observed: [server])).steps, [
            .publish(residency: server.residencySummary, memoryPolicy: .unmanaged, loadBlockedReason: nil),
            .configureMemory(.automatic, pid: 77),
            .setLastError("Worker exited"),
            .setState(.running(modelPath: binding.basePath, port: 8766)),
            .recordServe
        ])
    }

    func testSpentRestartBudgetDegradesWithTheLastError() {
        let slot = EndpointSlot(enabled: true, port: 8925, modelPath: "/Models/a")
        let recent = [-200.0, -120, -60].map(now.addingTimeInterval)
        let input = observation(slot, state: .waitingForServer, lastError: "Out of memory",
                                attempts: [now.addingTimeInterval(-400)] + recent)
        XCTAssertEqual(EndpointReconciler.decide(input).steps, [
            .clearPendingServe,
            .recordAttempts(recent),
            .setState(.degraded(reason: "server failed to stay up (3 restarts in 5 min) — Out of memory"))
        ])
    }

    func testRecentStartIsLeftAloneWhileWaiting() {
        let slot = EndpointSlot(enabled: true, port: 8925, modelPath: "/Models/a")
        let input = observation(slot, state: .waitingForServer, attempts: [now.addingTimeInterval(-10)])
        XCTAssertEqual(EndpointReconciler.decide(input).steps, [])
    }

    func testMissingProcessStartsWithTheAttemptsInsideTheWindow() {
        let slot = EndpointSlot(enabled: true, port: 8925, modelPath: "/Models/a")
        let recent = now.addingTimeInterval(-60)
        let input = observation(slot, state: .waitingForServer, attempts: [now.addingTimeInterval(-400), recent])
        XCTAssertEqual(EndpointReconciler.decide(input).steps, [.start(attempts: [recent])])
    }
}
