import Foundation

/// Everything one slot decision depends on.
struct SlotObservation {
    /// The effective slot, with model defaults resolved.
    let slot: EndpointSlot
    let observed: [ServerInfo]
    let managedReceiptsDirectory: String?
    let state: EndpointState?
    let lastError: String?
    let attempts: [Date]
    let now: Date
    let restartWindow: TimeInterval
    let maxRestarts: Int
    let startGrace: TimeInterval
}

/// Ordered steps for one slot. No steps leaves the slot untouched; a failed step ends the sequence.
struct SlotDecision: Equatable {
    enum Step: Equatable {
        case clearPendingServe
        case setState(EndpointState)
        /// Confirm the receipt's acceleration hash and save it when it differs.
        case commitAccelerationHash(ServerInfo)
        /// Compare the server's receipt with the confirmed serving profile; a mismatch degrades the slot.
        case verifyProfileReceipt(ServerInfo)
        case publish(residency: String?, memoryPolicy: EndpointMemoryPolicy?, loadBlockedReason: String?)
        case configureMemory(EndpointMemoryPolicy, pid: Int?)
        case setLastError(String?)
        case recordServe
        case recordAttempts([Date])
        /// Carries the attempts inside the restart window, before this one.
        case start(attempts: [Date])
    }

    var steps: [Step]
}

extension EndpointReconciler {
    static func decide(_ input: SlotObservation) -> SlotDecision {
        let slot = input.slot
        if let profile = slot.servingProfile, !profile.isValid || profile.modelPath != slot.modelPath || !ServeLaunch.profileAllows(accelerationRequested: slot.inferenceOptions.accelerationRequested, thinkingOff: slot.inferenceOptions.thinkingOff, sharedPrefixCacheRequested: slot.inferenceOptions.sharedPrefixCacheRequested) {
            return SlotDecision(steps: [.setState(.degraded(reason: "The endpoint serving profile is invalid."))])
        }
        guard let server = input.observed.first else { return SlotDecision(steps: stepsWithoutProcess(input)) }
        return SlotDecision(steps: steps(for: server, input))
    }

    private static func steps(for server: ServerInfo, _ input: SlotObservation) -> [SlotDecision.Step] {
        let slot = input.slot
        guard input.observed.count == 1, server.state?.lowercased() == "running" else {
            return [.setState(.statusUnavailable(reason: "The process on port \(slot.port) could not be identified."))]
        }
        if let managedReceiptsDirectory = input.managedReceiptsDirectory,
           server.receiptsDirectory.map({ URL(fileURLWithPath: $0).standardizedFileURL.path }) != managedReceiptsDirectory {
            return [.setState(.degraded(reason: "Port \(slot.port) belongs to another serving location."))]
        }
        guard server.apiKeySHA256 == slot.apiKeySHA256 else {
            return [.setState(.degraded(reason: "Endpoint authentication differs from its configuration. Stop it and review authentication before restarting."))]
        }
        guard slot.isTrainedAdapter ? server.matchesModel(of: slot) : server.matchesUnadaptedModel(slot.modelPath) else {
            let name = server.modelIdentity.isEmpty ? "unknown" : URL(fileURLWithPath: server.modelIdentity).lastPathComponent
            return [.clearPendingServe,
                    .setState(.modelMismatch(servedModel: server.adapterSummary.map { name + " · " + $0 } ?? name, port: slot.port))]
        }

        var steps: [SlotDecision.Step] = []
        if !slot.isTrainedAdapter {
            steps.append(.commitAccelerationHash(server))
            if slot.servingProfile != nil || slot.splashPresetName != nil { steps.append(.verifyProfileReceipt(server)) }
        }
        steps.append(.publish(residency: server.residencySummary, memoryPolicy: server.memoryPolicy, loadBlockedReason: server.loadBlockedReason))
        guard (server.jit == true) == slot.usesJIT else {
            steps.append(.setState(.degraded(reason: "Endpoint load mode differs. Disable and enable it to apply the selected mode.")))
            return steps
        }
        if let expectedRuntime = slot.runtime, !expectedRuntime.isEmpty, expectedRuntime != "auto",
           server.runtime != expectedRuntime {
            steps.append(.setState(.degraded(reason: "Running runtime (\(server.runtime ?? "unknown")) differs from \(expectedRuntime). Restart this endpoint to switch.")))
            return steps
        }
        if slot.usesJIT, let policy = slot.memoryPolicy, server.memoryPolicy != policy {
            steps.append(.configureMemory(policy, pid: server.pid))
        }
        steps.append(.setLastError(server.modelState == "failed" ? server.lastError : nil))
        steps.append(.setState(.running(modelPath: slot.modelPath, port: slot.port)))
        steps.append(.recordServe)
        return steps
    }

    /// Desired but not running: start again until the restart budget is spent.
    private static func stepsWithoutProcess(_ input: SlotObservation) -> [SlotDecision.Step] {
        let cutoff = input.now.addingTimeInterval(-input.restartWindow)
        let attempts = input.attempts.filter { $0 > cutoff }
        if let latest = attempts.last, input.now.timeIntervalSince(latest) < input.startGrace {
            switch input.state {
            case .waitingForServer, .statusUnavailable, .degraded: return []
            default: break
            }
        }
        guard attempts.count < input.maxRestarts else {
            let summary = "server failed to stay up (\(input.maxRestarts) restarts in \(Int(input.restartWindow / 60)) min)"
            let reason = input.lastError.flatMap { $0.isEmpty ? nil : "\(summary) — \($0)" } ?? summary
            return [.clearPendingServe, .recordAttempts(attempts), .setState(.degraded(reason: reason))]
        }
        return [.start(attempts: attempts)]
    }
}
