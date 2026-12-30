import SwiftUI

/// A wont-fit fleet action awaiting the user's explicit override.
struct PendingFleetAction: Identifiable {
    let id = UUID()
    let summary: String
    let confirm: () -> Void
}

/// Holds the wont-fit action the Run page asks the user to override.
@MainActor
final class FleetOverrideHold: ObservableObject {
    @Published var pending: PendingFleetAction?

    func hold(_ summary: String, confirm: @escaping () -> Void) {
        pending = PendingFleetAction(summary: summary, confirm: confirm)
    }
}

/// A reviewed endpoint change: add, start or remove. Confirmation rechecks it before acting.
struct EndpointChangeReview: Identifiable {
    let id = UUID()
    let model: LibraryModel?
    let slot: EndpointSlot?
    let port: Int
    let role: ServingRole?
    var runtime: String? = nil
    let loadOnRequest: Bool
    let keepLoaded: Bool
    var memoryPolicy: EndpointMemoryPolicy? = nil
    let requireKey: Bool
    let memoryWarning: String?
    let unverified: Bool
    let remove: Bool
    var inference = LocalInferenceOptions()
    var profile: ServingProfile? = nil
    var splashPreset: SplashPreset? = nil
    /// Set for a model change on `slot`: confirmation swaps the slot to this model on its port.
    var swapTo: LibraryModel? = nil
}

/// Reviews endpoint changes and rechecks them against current state when confirmed.
@MainActor
struct EndpointChanges {
    let appHost: AppHost

    enum AddOutcome {
        case review(EndpointChangeReview)
        case portRejected(String)
        case noModel
        /// The model has no endpoint yet; the caller picks one of the chat roles.
        case chooseRole(LibraryModel)
    }

    enum Confirmation: Equatable {
        case completed
        case memoryHold(String)
        case refused(String)
    }

    private var models: [LibraryModel] { appHost.library.snapshot?.models ?? [] }

    /// Live servers whose ports a new endpoint must not take. Stopped or stale receipts do not hold ports.
    var occupiedServers: [ServerInfo] {
        appHost.servingInventory.snapshot.liveServers
    }

    private var reservedPorts: Set<Int> {
        appHost.endpoint.fleet.frontDoor.map { Set([$0.port]) } ?? []
    }

    func reviewAdd(model: LibraryModel?, portText: String, suggestedPort: Int, role: ServingRole?, runtime: String? = nil, loadOnRequest: Bool,
                   keepLoaded: Bool, memoryPolicy: EndpointMemoryPolicy? = nil, requireKey: Bool, inference: LocalInferenceOptions = .init(), profile: ServingProfile? = nil, splashPreset: SplashPreset? = nil) -> AddOutcome {
        guard let model else { return .noModel }
        if let error = inference.validationError { return .portRejected(error) }
        if splashPreset != nil && (!loadOnRequest || profile != nil) { return .portRejected("Splash presets require a load-on-request endpoint.") }
        let launchRuntime = profile?.effectiveRuntime ?? (splashPreset != nil ? "splash" : (runtime ?? "mlx_lm"))
        if inference.sharedPrefixCacheRequested && !ServeLaunch.sharedPrefixCacheIsLegal(runtime: launchRuntime, jit: loadOnRequest, hasAPIKey: requireKey, hasSplashPreset: splashPreset != nil, hasServingProfile: profile != nil, options: inference) {
            return .portRejected("Shared prefix cache requires a keyed MLX-LM load-on-request endpoint with a 16–2048 MiB budget and no incompatible options.")
        }
        if let profile, !profile.hasPassedVerification || profile.modelPath != model.item.path {
            return .portRejected("Verify the selected serving profile for this model before adding the endpoint.")
        }
        let text = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = text.isEmpty ? suggestedPort : (Int(text) ?? 0)
        guard ServeView.isUsablePort(port, slots: appHost.endpoint.fleet.slots, servers: occupiedServers, reservedPorts: reservedPorts) else {
            return .portRejected("Choose a port from 1024 to 65535 that no endpoint or server uses.")
        }
        return .review(EndpointChangeReview(model: model, slot: nil, port: port, role: role, runtime: runtime, loadOnRequest: loadOnRequest,
            keepLoaded: keepLoaded, memoryPolicy: memoryPolicy, requireKey: requireKey, memoryWarning: memoryWarning(for: model.item.path),
            unverified: !appHost.isModelVerified(model.item.path), remove: false, inference: inference, profile: profile, splashPreset: splashPreset))
    }

    func review(slot: EndpointSlot, remove: Bool) -> EndpointChangeReview {
        EndpointChangeReview(model: appHost.library.index.model(at: slot.modelPath),
            slot: slot, port: slot.port, role: slot.role, loadOnRequest: slot.usesJIT, keepLoaded: false, requireKey: false,
            memoryWarning: remove ? nil : memoryWarning(for: slot.modelPath),
            unverified: !remove && !appHost.isModelVerified(slot.modelPath), remove: remove)
    }

    /// Reviews moving an endpoint to another model on the same port.
    func reviewSwap(slot: EndpointSlot, to model: LibraryModel) -> EndpointChangeReview {
        EndpointChangeReview(model: model, slot: slot, port: slot.port, role: slot.role, loadOnRequest: slot.usesJIT,
            keepLoaded: false, requireKey: false, memoryWarning: slot.enabled ? memoryWarning(for: model.item.path) : nil,
            unverified: !appHost.isModelVerified(model.item.path), remove: false, swapTo: model)
    }

    private func memoryWarning(for path: String) -> String? {
        guard let verdict = appHost.runFleetVerdict(adding: path) else { return nil }
        if case .fits = verdict { return nil }
        return verdict.summary
    }

    func mayStop(_ slot: EndpointSlot) -> Bool {
        appHost.servedModelChange(identity: slot.modelPath, workbenchManaged: true).allowed
    }

    /// Why this endpoint cannot stop or be removed now; nil when it can.
    func stopRefusal(_ slot: EndpointSlot) -> String? {
        guard mayStop(slot) else {
            return "Finish the operation using this model before stopping or removing its endpoint."
        }
        return nil
    }

    /// Stops the endpoint unless work holds its model; returns the refusal reason.
    func stop(_ slot: EndpointSlot) async -> String? {
        if let refusal = stopRefusal(slot) { return refusal }
        await appHost.endpoint.setSlotEnabled(id: slot.id, false)
        return nil
    }

    /// Rechecks the review before changing the fleet, including after a memory override.
    func confirm(_ review: EndpointChangeReview, overrideMemory: Bool = false) async -> Confirmation {
        let endpoint = appHost.endpoint
        if let slot = review.slot {
            guard endpoint.fleet.slots.contains(slot) else { return .refused("Endpoint changed; review it again.") }
            if review.remove {
                if let refusal = stopRefusal(slot) { return .refused(refusal) }
                await endpoint.removeSlot(id: slot.id)
                return endpoint.lastError.map(Confirmation.refused) ?? .completed
            }
            if let target = review.swapTo {
                if slot.enabled, let refusal = stopRefusal(slot) { return .refused(refusal) }
                guard endpoint.pendingStops[slot.id] == nil else {
                    return .refused("Retry the pending server stop before changing its model.")
                }
                guard ServedModelsSelection.canConfirm(model: target, models: models),
                      ServingRolesPresentation.replacements(for: slot, models: models, slots: endpoint.fleet.slots, query: "")
                          .contains(where: { $0.item.path == target.item.path }) else {
                    return .refused("The model changed; review it again.")
                }
                guard !slot.enabled || review.memoryWarning == memoryWarning(for: target.item.path) else { return .refused("Memory conditions changed; review the endpoint again.") }
                guard review.unverified == !appHost.isModelVerified(target.item.path) else { return .refused("Verification changed; review the endpoint again.") }
                if slot.enabled, !overrideMemory, let hold = memoryHold(for: target.item.path) { return .memoryHold(hold) }
                await endpoint.swapSlot(id: slot.id, to: target.item.path, allowUnverified: review.unverified)
                guard endpoint.fleet.slots.first(where: { $0.id == slot.id })?.modelPath == target.item.path else {
                    return .refused(endpoint.lastError ?? "The endpoint model could not be saved.")
                }
                if !slot.enabled { return .completed }
                if endpoint.pendingStops[slot.id] != nil {
                    return .refused(endpoint.lastError ?? "Retry stopping the previous server.")
                }
                return startResult(slotID: slot.id)
            }
            guard review.memoryWarning == memoryWarning(for: slot.modelPath) else { return .refused("Memory conditions changed; review the endpoint again.") }
            guard review.unverified == !appHost.isModelVerified(slot.modelPath) else { return .refused("Verification changed; review the endpoint again.") }
            if !overrideMemory, let hold = memoryHold(for: slot.modelPath) { return .memoryHold(hold) }
            if slot.role != review.role {
                await endpoint.updateSlot(id: slot.id, modelPath: slot.modelPath, port: slot.port, role: review.role)
                if let error = endpoint.lastError { return .refused(error) }
            }
            if !(endpoint.fleet.slots.first(where: { $0.id == slot.id })?.enabled ?? false) {
                guard await endpoint.setSlotEnabled(id: slot.id, true) else {
                    return .refused(endpoint.lastError ?? "The endpoint could not be enabled.")
                }
            }
            return startResult(slotID: slot.id)
        }
        guard let model = review.model, ServedModelsSelection.canConfirm(model: model, models: models),
              ServedModelsSelection.candidates(models: models, slots: endpoint.fleet.slots, query: "").contains(where: { $0.item.path == model.item.path }),
              ServeView.isUsablePort(review.port, slots: endpoint.fleet.slots, servers: occupiedServers, reservedPorts: reservedPorts),
              review.memoryWarning == memoryWarning(for: model.item.path),
              review.unverified == !appHost.isModelVerified(model.item.path) else {
            return .refused("Model, port or memory conditions changed; review the endpoint again.")
        }
        if !overrideMemory, let hold = memoryHold(for: model.item.path) { return .memoryHold(hold) }
        let policy = review.loadOnRequest
            ? (review.memoryPolicy ?? EndpointMemoryPolicy(idleTimeoutSeconds: 0, keepLoaded: review.keepLoaded,
                                                           minimumHeadroomGB: 2, releaseAfterRequest: !review.keepLoaded))
            : nil
        let slotID = await endpoint.addSlot(modelPath: model.item.path, port: review.port, role: review.role, runtime: review.runtime,
            allowUnverified: review.unverified, loadOnRequest: review.loadOnRequest, memoryPolicy: policy,
            requireAPIKey: review.requireKey, inference: review.inference, profile: review.profile, splashPreset: review.splashPreset)
        guard let slotID else { return .refused(endpoint.lastError ?? "The endpoint could not be saved.") }
        return startResult(slotID: slotID)
    }

    private func memoryHold(for path: String) -> String? {
        guard let verdict = appHost.runFleetVerdict(adding: path), case .wontFit = verdict else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent + ": " + verdict.summary
    }

    private func startResult(slotID: UUID) -> Confirmation {
        let endpoint = appHost.endpoint
        switch endpoint.slotStates[slotID] {
        case .degraded(let reason), .statusUnavailable(let reason):
            return .refused(reason)
        case .modelMismatch(let served, let port):
            return .refused(EndpointState.modelMismatch(servedModel: served, port: port).summary)
        case .running, .waitingForServer:
            return .completed
        default:
            return .refused(endpoint.lastError ?? "The endpoint did not start.")
        }
    }
}
