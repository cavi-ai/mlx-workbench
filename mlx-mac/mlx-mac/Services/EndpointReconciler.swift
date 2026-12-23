import Foundation

// MARK: - EndpointReconciler
//
// Desired-state reconcile for EndpointSupervisor. The supervisor keeps the
// public start/stop/reconcile interface; this type owns the timer pass and
// per-slot start/readback.

@MainActor
final class EndpointReconciler {
    unowned let host: EndpointSupervisor

    init(host: EndpointSupervisor) {
        self.host = host
    }

    /// Diff desired state against authoritative serve status. Safe to call
    /// repeatedly; only acts when reality diverges from desired. One status
    /// fetch per pass, then each enabled slot reconciles independently.
    func reconcile() async {
        guard host.activeUserOperations == 0 else { return }
        await reconcile(userRequestedSlotID: nil)
    }

    func reconcile(userRequestedSlotID: UUID?) async {
        if let id = userRequestedSlotID,
           let slot = host.fleet.slots.first(where: { $0.id == id && $0.enabled && !$0.modelPath.isEmpty }) {
            host.pendingUserServeBySlot[id] = (slot.modelPath, slot.port)
        }
        guard !host.isUnloading else { return }
        if host.reconcileInFlight {
            if let id = userRequestedSlotID, !host.queuedUserReconcileIDs.contains(id) {
                host.queuedUserReconcileIDs.append(id)
            }
            return
        }
        if userRequestedSlotID == nil,
           !host.fleet.slots.contains(where: { $0.enabled && !$0.modelPath.isEmpty }),
           !needsIdleSlotOrShimUpdate {
            return
        }
        host.reconcileInFlight = true
        if userRequestedSlotID != nil, !host.isReconciling { host.isReconciling = true }
        defer {
            host.reconcileInFlight = false
            if host.isReconciling { host.isReconciling = false }
        }

        var nextTarget: UUID? = userRequestedSlotID
        while true {
            if nextTarget != nil, !host.isReconciling { host.isReconciling = true }
            await performReconcilePass(userRequestedSlotID: nextTarget)
            guard !host.isUnloading, !host.queuedUserReconcileIDs.isEmpty else { break }
            nextTarget = host.queuedUserReconcileIDs.removeFirst()
        }
        if userRequestedSlotID != nil { host.servingChanged?() }
    }

    private var needsIdleSlotOrShimUpdate: Bool {
        for slot in host.fleet.slots where host.pendingStops[slot.id] == nil {
            if host.slotStates[slot.id] != .disabled { return true }
        }
        if let pending = host.pendingStops.values.sorted(by: { $0.port < $1.port }).first {
            let expected = host.slotStates[pending.id] ?? .degraded(reason: "Server stop has not been confirmed.")
            if host.state != expected { return true }
        } else if host.state != .disabled || host.restartAttempts != 0 {
            return true
        }
        return false
    }

    private func performReconcilePass(userRequestedSlotID: UUID?) async {
        let enabledSlots = host.fleet.slots.filter { $0.enabled && !$0.modelPath.isEmpty }
        guard !enabledSlots.isEmpty else {
            for slot in host.fleet.slots where host.pendingStops[slot.id] == nil { host.setSlotState(.disabled, for: slot.id) }
            host.syncShim()
            return
        }
        let snapshot: ServingEngineSnapshot
        do {
            if let reconcileStatus = host.reconcileStatus {
                snapshot = try await reconcileStatus(userRequestedSlotID != nil)
            } else {
                snapshot = ServingEngineSnapshot(servers: try await host.statusProvider())
            }
            if host.pendingStops.isEmpty, let pollError = host.lastReconcileError {
                host.lastReconcileError = nil
                if host.lastError == pollError { host.lastError = nil }
            }
        } catch {
            // Status is the authority; when it is unavailable, preserve the
            // last known state instead of guessing (mirrors the workflow
            // coordinator's rule).
            let message = "Serve status unavailable: \(AppHost.render(error))"
            host.lastReconcileError = message
            if host.lastError != message { host.lastError = message }
            if let userRequestedSlotID {
                host.pendingUserServeBySlot.removeValue(forKey: userRequestedSlotID)
            } else {
                let queued = Set(host.queuedUserReconcileIDs)
                host.pendingUserServeBySlot = host.pendingUserServeBySlot.filter { queued.contains($0.key) }
            }
            return
        }

        let targetSlots = enabledSlots.filter { slot in
            if let userRequestedSlotID, slot.id != userRequestedSlotID { return false }
            return host.fleet.slots.contains(slot)
        }
        if let problem = host.managedReceiptsDirectory.flatMap(snapshot.problem(reading:)) {
            let message = "Serving status unavailable: \(problem)"
            if host.lastError != message { host.lastError = message }
            for slot in targetSlots where host.pendingStops[slot.id] == nil {
                host.setSlotState(.statusUnavailable(reason: message), for: slot.id)
            }
            host.syncShim()
            return
        }
        let active = snapshot.servers.reduce(into: [Int: [ServerInfo]]()) { ports, server in
            if let port = server.port, server.state?.lowercased() != "stopped" {
                ports[port, default: []].append(server)
            }
        }
        let activePorts = Set(active.keys)
        for slot in targetSlots {
            let matchingReceipts = snapshot.servers.filter { $0.port == slot.port }
            if let logPath = matchingReceipts.compactMap(\.logPath).first(where: { !$0.isEmpty }) {
                host.setSlotLastLogPath(logPath, for: slot.id)
            }
            if active[slot.port]?.isEmpty ?? true,
               let errorText = matchingReceipts.compactMap(\.lastError).first(where: { !$0.isEmpty }) {
                host.setSlotLastError(errorText, for: slot.id)
            }
        }
        if targetSlots.count <= 1 {
            if let slot = targetSlots.first {
                let stale = staleManagedJITReceipts(for: slot, in: snapshot.servers, activePorts: activePorts)
                await reconcileSlot(slot, observed: active[slot.port] ?? [], staleReceipts: stale)
            }
        } else {
            let maxConcurrency = 4
            await withTaskGroup(of: Void.self) { group in
                var iterator = targetSlots.makeIterator()
                for _ in 0..<min(maxConcurrency, targetSlots.count) {
                    if let slot = iterator.next() {
                        let stale = staleManagedJITReceipts(for: slot, in: snapshot.servers, activePorts: activePorts)
                        group.addTask {
                            await self.reconcileSlot(slot, observed: active[slot.port] ?? [], staleReceipts: stale)
                        }
                    }
                }
                while await group.next() != nil {
                    if let slot = iterator.next() {
                        let stale = staleManagedJITReceipts(for: slot, in: snapshot.servers, activePorts: activePorts)
                        group.addTask {
                            await self.reconcileSlot(slot, observed: active[slot.port] ?? [], staleReceipts: stale)
                        }
                    }
                }
            }
        }
        host.syncShim()
    }

    private func staleManagedJITReceipts(for slot: EndpointSlot, in servers: [ServerInfo], activePorts: Set<Int>) -> [ServerInfo] {
        var seenPorts = Set<Int>()
        var result: [ServerInfo] = []
        for server in servers {
            guard server.state?.lowercased() == "stopped",
                  server.jit == true,
                  let port = server.port,
                  !activePorts.contains(port),
                  host.isManagedReceipt(server),
                  !host.fleet.slots.contains(where: { $0.id != slot.id && $0.port == port && $0.enabled }),
                  port == slot.port || (!slot.isTrainedAdapter && server.matchesUnadaptedModel(slot.modelPath)),
                  seenPorts.insert(port).inserted else { continue }
            result.append(server)
        }
        return result
    }

    private func reconcileSlot(_ stored: EndpointSlot, observed: [ServerInfo], staleReceipts: [ServerInfo] = []) async {
        guard host.pendingStops[stored.id] == nil, host.fleet.slots.contains(stored) else { return }
        let slot = host.effectiveSlot(stored)
        if let profile = slot.servingProfile, !profile.isValid || profile.modelPath != slot.modelPath || !ServeLaunch.profileAllows(accelerationRequested: slot.inferenceOptions.accelerationRequested, thinkingOff: slot.inferenceOptions.thinkingOff, sharedPrefixCacheRequested: slot.inferenceOptions.sharedPrefixCacheRequested) {
            host.setSlotState(.degraded(reason: "The endpoint serving profile is invalid."), for: slot.id); return
        }
        if let ours = observed.first {
            guard observed.count == 1, ours.state?.lowercased() == "running" else {
                host.setSlotState(.statusUnavailable(reason: "The process on port \(slot.port) could not be identified."), for: slot.id)
                return
            }
            if let managedReceiptsDirectory = host.managedReceiptsDirectory,
               ours.receiptsDirectory.map({ URL(fileURLWithPath: $0).standardizedFileURL.path }) != managedReceiptsDirectory {
                host.setSlotState(.degraded(reason: "Port \(slot.port) belongs to another serving location."), for: slot.id)
                return
            }
            guard ours.apiKeySHA256 == slot.apiKeySHA256 else {
                host.setSlotState(.degraded(reason: "Endpoint authentication differs from its configuration. Stop it and review authentication before restarting."), for: slot.id)
                return
            }
            if slot.isTrainedAdapter {
                guard ours.matchesModel(of: slot) else {
                    host.pendingUserServeBySlot.removeValue(forKey: slot.id)
                    let name = ours.modelIdentity.isEmpty ? "unknown" : URL(fileURLWithPath: ours.modelIdentity).lastPathComponent
                    host.setSlotState(.modelMismatch(servedModel: ours.adapterSummary.map { name + " · " + $0 } ?? name, port: slot.port), for: slot.id)
                    return
                }
                host.setSlotResidency(ours.residencySummary, for: slot.id)
                host.setSlotMemoryPolicy(ours.memoryPolicy, for: slot.id)
                host.setSlotLoadBlockedReason(ours.loadBlockedReason, for: slot.id)
                guard (ours.jit == true) == slot.usesJIT else {
                    host.setSlotState(.degraded(reason: "Endpoint load mode differs. Disable and enable it to apply the selected mode."), for: slot.id)
                    return
                }
                if let expectedRuntime = slot.runtime, !expectedRuntime.isEmpty, expectedRuntime != "auto",
                   ours.runtime != expectedRuntime {
                    host.setSlotState(.degraded(reason: "Running runtime (\(ours.runtime ?? "unknown")) differs from \(expectedRuntime). Restart this endpoint to switch."), for: slot.id)
                    return
                }
                if slot.usesJIT, let policy = slot.memoryPolicy, ours.memoryPolicy != policy {
                    if !host.isReconciling { host.isReconciling = true }
                    do {
                        guard let configure = host.lifecycle.configureMemory, let pid = ours.pid, pid > 0 else {
                            throw WorkflowEvidenceError.invalid("Memory management is unavailable in this runtime.")
                        }
                        try await configure(slot.port, pid, policy)
                        host.setSlotMemoryPolicy(policy, for: slot.id)
                    } catch {
                        host.setSlotState(.degraded(reason: "Could not apply memory policy: \(AppHost.render(error))"), for: slot.id)
                        return
                    }
                }
                host.setSlotLastError(ours.modelState == "failed" ? ours.lastError : nil, for: slot.id)
                host.setSlotState(.running(modelPath: slot.modelPath, port: slot.port), for: slot.id)
                recordIntentionalServe(slot)
                return
            }
            if ours.matchesUnadaptedModel(slot.modelPath) {
                do {
                    if let hash = try await host.confirmedAccelerationHash(ours, slot: slot), hash != slot.accelerationPreviewHash {
                        guard host.fleet.slots.contains(stored), let index = host.fleet.slots.firstIndex(where: { $0.id == slot.id }) else { return }
                        if !host.isReconciling { host.isReconciling = true }
                        var candidate = host.fleet
                        candidate.slots[index].accelerationPreviewHash = hash
                        guard host.commit(candidate) else {
                            throw WorkflowEvidenceError.invalid(host.persistenceError ?? "Endpoint receipt identity could not be saved.")
                        }
                    }
                } catch {
                    host.setSlotState(.degraded(reason: AppHost.render(error)), for: slot.id)
                    return
                }
                if (slot.servingProfile != nil || slot.splashPresetName != nil) && !ServingProfile.matchesReceipt(ours, previewHash: slot.profilePreviewHash) {
                    host.setSlotState(.degraded(reason: "The running endpoint does not match the confirmed serving profile. Re-enable the profile."), for: slot.id); return
                }
                host.setSlotResidency(ours.residencySummary, for: slot.id)
                host.setSlotMemoryPolicy(ours.memoryPolicy, for: slot.id)
                host.setSlotLoadBlockedReason(ours.loadBlockedReason, for: slot.id)
                guard (ours.jit == true) == slot.usesJIT else {
                    host.setSlotState(.degraded(reason: "Endpoint load mode differs. Disable and enable it to apply the selected mode."), for: slot.id)
                    return
                }
                if let expectedRuntime = slot.runtime, !expectedRuntime.isEmpty, expectedRuntime != "auto",
                   ours.runtime != expectedRuntime {
                    host.setSlotState(.degraded(reason: "Running runtime (\(ours.runtime ?? "unknown")) differs from \(expectedRuntime). Restart this endpoint to switch."), for: slot.id)
                    return
                }
                if slot.usesJIT, let policy = slot.memoryPolicy, ours.memoryPolicy != policy {
                    if !host.isReconciling { host.isReconciling = true }
                    do {
                        guard let configure = host.lifecycle.configureMemory, let pid = ours.pid, pid > 0 else {
                            throw WorkflowEvidenceError.invalid("Memory management is unavailable in this runtime.")
                        }
                        try await configure(slot.port, pid, policy)
                        host.setSlotMemoryPolicy(policy, for: slot.id)
                    } catch {
                        host.setSlotState(.degraded(reason: "Could not apply memory policy: \(AppHost.render(error))"), for: slot.id)
                        return
                    }
                }
                host.setSlotLastError(ours.modelState == "failed" ? ours.lastError : nil, for: slot.id)
                host.setSlotState(.running(modelPath: slot.modelPath, port: slot.port), for: slot.id)
                recordIntentionalServe(slot)
            } else {
                host.pendingUserServeBySlot.removeValue(forKey: slot.id)
                let name = ours.modelIdentity.isEmpty ? "unknown" : URL(fileURLWithPath: ours.modelIdentity).lastPathComponent
                host.setSlotState(.modelMismatch(
                    servedModel: ours.adapterSummary.map { name + " · " + $0 } ?? name,
                    port: slot.port
                ), for: slot.id)
            }
            return
        }

        // Desired but not running: restart, with a per-slot crash-loop guard.
        let cutoff = host.now().addingTimeInterval(-host.restartWindow)
        var attempts = (host.slotAttemptTimestamps[slot.id] ?? []).filter { $0 > cutoff }
        if let latest = attempts.last, host.now().timeIntervalSince(latest) < EndpointSupervisor.startGrace {
            switch host.slotStates[slot.id] {
            case .waitingForServer, .statusUnavailable, .degraded: return
            default: break
            }
        }
        guard attempts.count < host.maxRestarts else {
            host.pendingUserServeBySlot.removeValue(forKey: slot.id)
            host.slotAttemptTimestamps[slot.id] = attempts
            let summary = "server failed to stay up (\(host.maxRestarts) restarts in \(Int(host.restartWindow / 60)) min)"
            let reason = host.slotLastErrors[slot.id].flatMap { $0.isEmpty ? nil : "\(summary) — \($0)" } ?? summary
            host.setSlotState(.degraded(reason: reason), for: slot.id)
            return
        }

        if !host.isReconciling { host.isReconciling = true }
        host.setSlotState(.starting, for: slot.id)
        host.setSlotResidency(nil, for: slot.id)
        host.setSlotMemoryPolicy(nil, for: slot.id)
        host.setSlotLoadBlockedReason(nil, for: slot.id)
        attempts.append(host.now())
        host.slotAttemptTimestamps[slot.id] = attempts
        host.setSlotRestartAttempts(attempts.count, for: slot.id)
        var activeStored = stored
        var activeSlot = slot
        var reassignedOnPortConflict = false
        while true {
            do {
                if activeSlot.isTrainedAdapter {
                    guard let receipt = activeSlot.trainingReceipt, let launch = host.adapterLaunch else {
                        throw WorkflowEvidenceError.invalid("Trained adapter serving is unavailable.")
                    }
                    let reviewed = try await host.reviewTrainedAdapter(activeSlot)
                    guard host.fleet.slots.contains(activeStored) else {
                        throw WorkflowEvidenceError.invalid("The trained adapter endpoint changed. Review it again.")
                    }
                    if !staleReceipts.isEmpty { try await host.cleanupStaleManagedJITReceipts(staleReceipts) }
                    if activeSlot.usesJIT || activeSlot.apiKeySHA256 != nil {
                        guard let start = launch.jitStart else {
                            throw WorkflowEvidenceError.invalid("Load-on-request serving for trained adapters is unavailable in this runtime.")
                        }
                        try await start(receipt, activeSlot.port, reviewed.hash, activeSlot.memoryPolicy, activeSlot.apiKeySHA256)
                    } else {
                        try await launch.start(receipt, activeSlot.port, reviewed.hash)
                    }
                    host.setSlotState(.waitingForServer, for: activeSlot.id)
                    return
                }
                if activeStored.overrides != nil { try EndpointFleetConfig(slots: [activeSlot], installedAtLogin: false).validated() }
                let lifecycle = try host.servingLifecycle(activeSlot)
                let preview: @Sendable (String, Int) async throws -> String
                let start: @Sendable (String, Int, String) async throws -> Void
                if activeSlot.usesJIT {
                    guard let jitPreview = lifecycle.jitPreview, let jitStart = lifecycle.jitStart else {
                        throw WorkflowEvidenceError.invalid("JIT serving is unavailable in this runtime.")
                    }
                    preview = { model, port in try await jitPreview(model, port, activeSlot.memoryPolicy) }
                    start = { model, port, hash in try await jitStart(model, port, hash, activeSlot.memoryPolicy) }
                } else {
                    preview = lifecycle.preview
                    start = lifecycle.start
                }
                let hash = try await preview(activeSlot.modelPath, activeSlot.port)
                guard !hash.isEmpty else { throw ServeProbeError.servePreviewMissingHash }
                guard host.fleet.slots.contains(activeStored) else { return }
                if activeSlot.splashPresetName != nil, let reviewed = activeSlot.profilePreviewHash, reviewed != hash {
                    throw WorkflowEvidenceError.invalid("The Splash preset changed. Review it before restarting.")
                }
                if (activeSlot.servingProfile != nil || activeSlot.splashPresetName != nil),
                   let index = host.fleet.slots.firstIndex(where: { $0.id == activeSlot.id }) {
                    var candidate = host.fleet
                    candidate.slots[index].profilePreviewHash = hash
                    guard host.commit(candidate) else {
                        host.setSlotState(.degraded(reason: host.persistenceError ?? "Endpoint settings could not be saved."), for: activeSlot.id)
                        return
                    }
                }
                if activeSlot.inferenceOptions.requested,
                   let index = host.fleet.slots.firstIndex(where: { $0.id == activeSlot.id }) {
                    var candidate = host.fleet
                    candidate.slots[index].accelerationPreviewHash = hash
                    guard host.commit(candidate) else {
                        host.setSlotState(.degraded(reason: host.persistenceError ?? "Endpoint settings could not be saved."), for: activeSlot.id)
                        return
                    }
                }
                if !staleReceipts.isEmpty { try await host.cleanupStaleManagedJITReceipts(staleReceipts) }
                try await start(activeSlot.modelPath, activeSlot.port, hash)
                host.setSlotState(.waitingForServer, for: activeSlot.id)
                return
            } catch {
                if !reassignedOnPortConflict,
                   Self.isPortInUseError(error),
                   activeSlot.splashPresetName == nil,
                   !activeSlot.isTrainedAdapter,
                   let index = host.fleet.slots.firstIndex(where: { $0.id == activeSlot.id }) {
                    reassignedOnPortConflict = true
                    let extraPorts = Set([activeSlot.port] + observed.compactMap(\.port))
                    let replacement = await host.allocateFreeInternalPort(avoiding: extraPorts)
                    if replacement != activeSlot.port {
                        var candidate = host.fleet
                        candidate.slots[index].port = replacement
                        candidate.slots[index].profilePreviewHash = nil
                        candidate.slots[index].accelerationPreviewHash = nil
                        if host.validate(candidate.slots[index], isNew: false), host.commit(candidate) {
                            host.setSlotLastError(nil, for: activeSlot.id)
                            activeStored = candidate.slots[index]
                            activeSlot = host.effectiveSlot(activeStored)
                            continue
                        }
                    }
                }
                host.pendingUserServeBySlot.removeValue(forKey: activeSlot.id)
                let message = AppHost.render(error)
                host.setSlotLastError(message, for: activeSlot.id)
                host.setSlotState(.degraded(reason: message), for: activeSlot.id)
                return
            }
        }
    }

    private static func isPortInUseError(_ error: Error) -> Bool {
        if let bridge = error as? BridgeError, (bridge.code == "port_in_use" || bridge.code == "front_door_port_unavailable") {
            return true
        }
        let rendered = AppHost.render(error).lowercased()
        return rendered.contains("already in use") || rendered.contains("port is in use")
    }

    private func recordIntentionalServe(_ slot: EndpointSlot) {
        guard let intent = host.pendingUserServeBySlot[slot.id], intent.modelPath == slot.modelPath, intent.port == slot.port,
              host.fleet.slots.contains(where: { $0.id == slot.id && $0.enabled && $0.modelPath == slot.modelPath && $0.port == slot.port }) else { return }
        host.pendingUserServeBySlot.removeValue(forKey: slot.id)
        host.onUserServeStarted?(slot.modelPath)
    }
}
