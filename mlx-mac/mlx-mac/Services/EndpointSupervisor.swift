import Darwin
import Foundation

struct EndpointServingProfileReview {
    let slot: EndpointSlot
    let profile: ServingProfile?
    let hash: String
}

// MARK: - EndpointSupervisor
//
// Always-on Endpoint (premium spec 06), fleet-shaped internally (spec 09
// P1). Keeps every enabled slot's model serving on its stable loopback port
// by reconciling desired state (persisted fleet config) against
// authoritative serve status on a timer and on app launch.
//
// The legacy single-slot API (`config`, `state`, `restartAttempts`,
// `enable`/`swap`/`disable`) is kept as a shim over the first slot so the
// existing call sites and tests stay green during the transition.
//
// Boundaries: serving goes through mlx-agent's serve preview/confirm/start/
// stop (argv tokens, preview hashes); the supervisor never invents process
// state — `serve status` is the authority. Crash-loop guard: at most
// `maxRestarts` starts per slot inside `restartWindow`, then degraded.

struct AdapterEndpointLaunch: Sendable {
    var preview: @Sendable (_ receipt: String, _ basePath: String, _ port: Int) async throws -> (hash: String, binding: TrainedAdapterBinding)
    var start: @Sendable (_ receipt: String, _ port: Int, _ hash: String) async throws -> Void
    var jitPreview: (@Sendable (_ receipt: String, _ basePath: String, _ port: Int, _ memoryPolicy: EndpointMemoryPolicy?, _ apiKeySHA256: String?) async throws -> (hash: String, binding: TrainedAdapterBinding))? = nil
    var jitStart: (@Sendable (_ receipt: String, _ port: Int, _ hash: String, _ memoryPolicy: EndpointMemoryPolicy?, _ apiKeySHA256: String?) async throws -> Void)? = nil

    var supportsJIT: Bool { jitPreview != nil && jitStart != nil }
}

@MainActor
final class EndpointSupervisor: ObservableObject {
    @Published private(set) var fleet: EndpointFleetConfig
    @Published private(set) var state: EndpointState = .disabled
    @Published private(set) var restartAttempts = 0
    @Published private(set) var lastError: String?
    @Published private(set) var persistenceError: String?
    /// Stops awaiting confirmation, including saved removals recovered at launch.
    @Published private(set) var pendingStops: [UUID: EndpointSlot] = [:]
    @Published private(set) var isUnloading = false
    @Published private var isReconciling = false
    private var reconcileInFlight = false
    @Published private var activeUserOperations = 0
    var isChanging: Bool { activeUserOperations > 0 || isUnloading || isReconciling }
    /// Per-slot live state and restart counters (fleet surface; P2 UI).
    @Published private(set) var slotStates: [UUID: EndpointState] = [:]
    @Published private(set) var slotRestartAttempts: [UUID: Int] = [:]
    @Published private(set) var slotResidencies: [UUID: String] = [:]
    @Published private(set) var slotMemoryPolicies: [UUID: EndpointMemoryPolicy] = [:]
    @Published private(set) var slotLoadBlockedReasons: [UUID: String] = [:]
    @Published private(set) var slotLastErrors: [UUID: String] = [:]
    @Published private(set) var slotLastLogPaths: [UUID: String] = [:]

    func lastError(for slotID: UUID) -> String? { slotLastErrors[slotID] }
    func lastLogPath(for slotID: UUID) -> String? { slotLastLogPaths[slotID] }

    /// Legacy single-slot view: the first slot plus the login-item flag.
    /// Removed when the transition shim is dropped (spec 09 rollout).
    var config: EndpointConfig {
        let slot = fleet.slots.first
        return EndpointConfig(
            enabled: slot?.enabled ?? false,
            port: slot?.port ?? EndpointConfig.defaultPort,
            modelPath: slot?.modelPath ?? "",
            installedAtLogin: fleet.installedAtLogin
        )
    }

    var profileLifecycle: ((ServingProfile) throws -> ServeLifecycle)?
    var inferenceLifecycle: ((LocalInferenceOptions) throws -> ServeLifecycle)?
    var runtimeLifecycle: ((String, LocalInferenceOptions) throws -> ServeLifecycle)?
    var splashLifecycle: ((String) throws -> ServeLifecycle)?
    var splashPresetLookup: ((String) async throws -> SplashPreset)?
    /// Explicit MLX-LM launch for a trained-adapter endpoint. Nil in tests that do not serve adapters.
    var adapterLaunch: AdapterEndpointLaunch?
    /// Per-model defaults that slots with `overrides != nil` follow. Nil in tests that do not use them.
    var modelDefaultsStore: ModelDefaultsStore?
    @Published private var displayedDefaults: [ModelDefaultsRecord] = []
    private var defaultsRead = 0
    /// Resolves a default's serving profile id through the profile owner.
    var profileResolver: ((UUID) -> ServingProfile?)?
    /// Occupancy gate for stopping a slot's model; nil allows it.
    var mayStopSlot: ((EndpointSlot) -> Bool)?
    /// A nil source requests a new key. A selected file must pass the engine's inspection.
    var requestAPIKey: (URL?) async throws -> String = { _ in
        throw WorkflowEvidenceError.invalid("MLX Agent is unavailable for serving keys.")
    }
    var saveAPIKey: (String) throws -> Void = EndpointCredentialStore.save
    var removeAPIKey: (String) throws -> Void = EndpointCredentialStore.remove
    var readAPIKey: (String) throws -> String = EndpointCredentialStore.token(for:)
    /// Restarts the running Workbench API on its new key; true when restarted or not running.
    var restartWorkbenchAPI: ((FrontDoorSettings) async -> Bool)?
    /// Socket availability check used when auto-assigning free internal ports or recovering occupied ones.
    var portInUse: @Sendable (Int) async -> Bool = FrontDoorCoordinator.livePortInUse
    private let lifecycle: ServeLifecycle
    private let statusProvider: @Sendable () async throws -> [ServerInfo]
    private let fleetStore: EndpointFleetStore
    var fleetFileURL: URL { fleetStore.fleetStore.url }
    private let now: () -> Date
    private let maxRestarts: Int
    private let restartWindow: TimeInterval

    /// Verification gate: returns true when the model passed the canary
    /// suite. Wired by AppHost; nil means "no gate attached" (allow).
    var isVerified: ((String) -> Bool)?
    /// Successful explicit user choice of a serving model. Timer reconciliation
    /// and automatic restarts never emit this intentional-usage evidence.
    var onUserServeStarted: ((String) -> Void)?

    private struct FleetFileStamp: Equatable {
        let exists: Bool
        let dev: Int32
        let ino: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int

        static func capture(at url: URL) -> FleetFileStamp {
            var st = stat()
            guard stat(url.path, &st) == 0 else {
                return FleetFileStamp(exists: false, dev: 0, ino: 0, size: 0, mtimeSec: 0, mtimeNsec: 0, ctimeSec: 0, ctimeNsec: 0)
            }
            return FleetFileStamp(
                exists: true,
                dev: st.st_dev,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                ctimeSec: st.st_ctimespec.tv_sec,
                ctimeNsec: st.st_ctimespec.tv_nsec
            )
        }
    }

    private var slotAttemptTimestamps: [UUID: [Date]] = [:]
    private var pendingUserServeBySlot: [UUID: (modelPath: String, port: Int)] = [:]
    private var queuedUserReconcileIDs: [UUID] = []
    private var cachedFleetLoad: (fleetStamp: FleetFileStamp, legacyStamp: FleetFileStamp, load: EndpointFleetLoad)?
    private var lastReconcileError: String?
    /// A slot started within this window is waiting for its server, not restarted.
    private static let startGrace: TimeInterval = 30
    var reconcileStatus: (@Sendable (_ fresh: Bool) async throws -> ServingEngineSnapshot)?
    var managedReceiptsDirectory: String?
    /// Called after a user-requested pass changed serving state.
    var servingChanged: (() -> Void)?

    init(
        lifecycle: ServeLifecycle,
        statusProvider: @escaping @Sendable () async throws -> [ServerInfo],
        store: JSONStore<EndpointConfig>,
        fleetStore: JSONStore<EndpointFleetConfig>? = nil,
        now: @escaping () -> Date = Date.init,
        maxRestarts: Int = 3,
        restartWindow: TimeInterval = 300
    ) {
        self.lifecycle = lifecycle
        self.statusProvider = statusProvider
        self.fleetStore = EndpointFleetStore(
            fleetStore: fleetStore ?? EndpointFleetStore.defaultFleetStore(legacyStore: store),
            legacyStore: store
        )
        self.now = now
        self.maxRestarts = maxRestarts
        self.restartWindow = restartWindow
        let loaded = self.fleetStore.load()
        self.fleet = loaded.config
        for slot in loaded.config.slots where slot.removalStopPending == true {
            pendingStops[slot.id] = slot
        }
        self.persistenceError = loaded.problem
        self.cachedFleetLoad = (
            FleetFileStamp.capture(at: self.fleetStore.fleetStore.url),
            FleetFileStamp.capture(at: self.fleetStore.legacyStore.url),
            loaded
        )
    }

    // MARK: - User actions (single-slot shim)

    /// Read durable and in-memory references; disabled slots still own their configuration.
    /// This synchronous check cannot interleave with another main-actor fleet mutation.
    func requireUnreferencedProfile(_ id: UUID) throws {
        guard activeUserOperations == 0, !reconcileInFlight, !isUnloading else {
            throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish before removing a profile.")
        }
        let persisted = loadPersistedFleet()
        guard persisted.problem == nil, persistenceError == nil else {
            throw WorkflowEvidenceError.invalid("Endpoint configuration is unavailable. The profile was kept.")
        }
        let references = (fleet.slots + persisted.config.slots).filter { $0.servingProfile?.id == id }
        guard references.isEmpty else {
            let ports = Set(references.map(\.port)).sorted().map(String.init).joined(separator: ", ")
            throw WorkflowEvidenceError.invalid("Endpoints on ports \(ports) use this profile. Replace their profile or remove those slots first; disabling them keeps the reference.")
        }
    }

    /// Enable the endpoint for a model. Verified models only, unless the
    /// user explicitly overrides (the same discipline as the quality gate).
    /// Enable from raw UI text: an empty field means the default port; a
    /// non-numeric or out-of-range value is refused with an error instead of
    /// being silently coerced onto the default port.
    func enable(modelPath: String, portText: String, allowUnverified: Bool = false, loadOnRequest: Bool? = nil) async {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            await enable(modelPath: modelPath, port: EndpointConfig.defaultPort, allowUnverified: allowUnverified, loadOnRequest: loadOnRequest)
            return
        }
        guard let port = Int(trimmed), (1...65535).contains(port) else {
            lastError = "Port must be a number between 1 and 65535."
            return
        }
        await enable(modelPath: modelPath, port: port, allowUnverified: allowUnverified, loadOnRequest: loadOnRequest)
    }

    func enable(modelPath: String, port: Int, allowUnverified: Bool = false, loadOnRequest: Bool? = nil) async {
        guard beginUserOperation() else { return }
        defer { activeUserOperations -= 1 }
        guard passesGate(modelPath: modelPath, allowUnverified: allowUnverified, action: "enable") else { return }
        let old = fleet.slots.first
        var slot = old ?? EndpointSlot(enabled: false, port: port, modelPath: modelPath)
        if slot.modelPath != modelPath { slot.acceleration = nil; slot.accelerationPreviewHash = nil; slot.overrides = [] }
        slot.enabled = true; slot.port = port; slot.modelPath = modelPath
        slot.servingProfile = nil; slot.splashPresetName = nil; slot.profilePreviewHash = nil
        if let mode = loadOnRequest ?? (old == nil ? lifecycle.jitPreview != nil : nil) { slot.loadOnRequest = mode }
        if old == nil, slot.usesJIT { slot.memoryPolicy = .automatic }
        if old == nil { slot.overrides = [] }
        guard validate(slot, isNew: old == nil), commit(replacing: slot) else { return }
        pendingUserServeBySlot.removeValue(forKey: slot.id)
        slotAttemptTimestamps[slot.id] = []
        if let old, old.servingProfile != nil, !(await stopServing(old)) { return }
        await reconcile(userRequestedSlotID: slot.id)
    }

    func enableProfile(_ profile: ServingProfile, port: Int, loadOnRequest: Bool) async {
        guard !isUnloading, profile.hasPassedVerification, profileLifecycle != nil, (1...65535).contains(port) else {
            lastError = "Verify the serving profile and choose a valid port before enabling it."; return
        }
        guard beginUserOperation() else { return }
        defer { activeUserOperations -= 1 }
        do {
            let selected = try profileLifecycle!(profile)
            if loadOnRequest {
                guard let preview = selected.jitPreview else { throw WorkflowEvidenceError.invalid("Profile JIT serving is unavailable.") }
                _ = try await preview(profile.modelPath, port, .automatic)
            } else { _ = try await selected.preview(profile.modelPath, port) }
        } catch { lastError = AppHost.render(error); return }
        var candidate = fleet.slots.first ?? EndpointSlot(enabled: false, port: port, modelPath: profile.modelPath)
        candidate.enabled = true; candidate.port = port; candidate.modelPath = profile.modelPath
        candidate.loadOnRequest = loadOnRequest; candidate.memoryPolicy = loadOnRequest ? .automatic : nil
        candidate.servingProfile = profile; candidate.splashPresetName = nil; candidate.profilePreviewHash = nil
        candidate.acceleration = nil; candidate.accelerationPreviewHash = nil
        guard validate(candidate, isNew: fleet.slots.isEmpty) else { return }
        let old = fleet.slots.first
        guard commit(replacing: candidate) else { return }
        if let old, old.enabled, !(await stopServing(old)) { syncShim(); return }
        slotAttemptTimestamps[candidate.id] = []
        await reconcile(userRequestedSlotID: candidate.id)
    }

    func disable() async {
        guard beginUserOperation() else { return }
        defer { activeUserOperations -= 1; servingChanged?() }
        guard var slot = fleet.slots.first else { return }
        slot.enabled = false
        guard commit(replacing: slot) else { return }
        pendingUserServeBySlot.removeValue(forKey: slot.id)
        guard await stopServing(slot) else { syncShim(); return }
        setSlotState(.disabled, for: slot.id)
        syncShim()
    }

    /// Swap the served model: stop the current server, update the desired
    /// model, and let reconcile start the new one on the same port — clients
    /// never reconfigure.
    func swap(to modelPath: String, allowUnverified: Bool = false) async {
        guard config.enabled, let id = fleet.slots.first?.id else {
            await enable(modelPath: modelPath, port: config.port, allowUnverified: allowUnverified)
            return
        }
        await swapSlot(id: id, to: modelPath, allowUnverified: allowUnverified)
    }

    // MARK: - Fleet actions (spec 09; P2 UI consumes these)

    /// Add an enabled slot. Refused (with `lastError`) at the slot cap, on a
    /// duplicate port or role, or when the model fails the verified gate.
    /// Returns the saved slot ID so callers can read its startup state.
    @discardableResult
    func addSlot(modelPath: String, port: Int, role: ServingRole? = nil, runtime: String? = nil, allowUnverified: Bool = false, loadOnRequest: Bool? = nil, memoryPolicy: EndpointMemoryPolicy? = nil, requireAPIKey: Bool = false, inference: LocalInferenceOptions = .init(), profile: ServingProfile? = nil, splashPreset: SplashPreset? = nil) async -> UUID? {
        guard beginUserOperation() else { return nil }
        defer { activeUserOperations -= 1 }
        guard passesGate(modelPath: modelPath, allowUnverified: allowUnverified, action: "enable") else { return nil }
        let normalizedRuntime = runtime?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedRuntime = (normalizedRuntime == nil || normalizedRuntime == "auto" || normalizedRuntime?.isEmpty == true) ? nil : normalizedRuntime
        if let storedRuntime, !Self.supportedSlotRuntimes.contains(storedRuntime) {
            lastError = "Unsupported runtime selection: \(storedRuntime)."
            return nil
        }
        if let profile {
            if !profile.hasPassedVerification || profile.modelPath != modelPath || profileLifecycle == nil {
                lastError = "Verify the selected serving profile for this model before enabling it."
                return nil
            }
            if let storedRuntime, storedRuntime != profile.effectiveRuntime {
                lastError = "The selected serving profile requires \(profile.effectiveRuntime)."
                return nil
            }
        }
        let usesJIT = loadOnRequest ?? (lifecycle.jitPreview != nil)
        var candidate = EndpointSlot(enabled: true, port: port, modelPath: modelPath, role: role,
                                     runtime: storedRuntime, loadOnRequest: usesJIT,
                                     memoryPolicy: usesJIT ? (memoryPolicy ?? .automatic) : nil)
        candidate.acceleration = inference.requested ? inference : nil
        candidate.servingProfile = profile
        candidate.overrides = ServingSettings.changedKeys(from: .init(), to: inference)
        if loadOnRequest != nil { candidate.overrides?.insert(.loadOnRequest) }
        if memoryPolicy != nil { candidate.overrides?.insert(.memoryPolicy) }
        if profile != nil { candidate.overrides?.insert(.servingProfile) }
        if splashPreset != nil { candidate.overrides?.insert(.splashPreset) }
        if let splashPreset {
            guard profile == nil, usesJIT, let lookup = splashPresetLookup else { lastError = "Splash presets require a load-on-request endpoint."; return nil }
            do { guard try await lookup(splashPreset.name) == splashPreset else { lastError = "The preset changed. Review it again."; return nil } }
            catch { lastError = AppHost.render(error); return nil }
            candidate.splashPresetName = splashPreset.name
            candidate.memoryPolicy = ServeLaunch.retainedMemoryPolicy(candidate.memoryPolicy, jit: candidate.usesJIT, splashPresetName: splashPreset.name)
        }
        do {
            var draft: (digest: String, created: String?)?
            if requireAPIKey {
                let key = try await draftWorkbenchKey()
                draft = key
                candidate = authenticationCandidate(candidate, digest: key.digest)
            }
            let effective = effectiveSlot(candidate)
            guard validate(candidate, isNew: true), validate(effective, isNew: true) else { return nil }
            if role != nil || inference.requested || profile != nil || splashPreset != nil {
                let before = fleet
                let hash = try await accelerationPreviewHash(effective, pendingKey: try planKey(effective, pending: draft?.created))
                guard !hash.isEmpty, fleet == before else { throw WorkflowEvidenceError.invalid("Endpoint configuration changed. Review the new endpoint again.") }
                if inference.requested { candidate.accelerationPreviewHash = hash }
                if profile != nil || splashPreset != nil { candidate.profilePreviewHash = hash }
            }
            guard validate(candidate, isNew: true), try commit(adding: candidate, key: draft) else { return nil }
        } catch {
            lastError = AppHost.render(error); return nil
        }
        await reconcile(userRequestedSlotID: candidate.id)
        return candidate.id
    }

    /// Save a reviewed adapter as an enabled endpoint. The base model's verdict is never consulted;
    /// allowUnverified is the explicit override. Eager serving remains the safe default; optional JIT
    /// and API-key serving require engine JIT adapter support and fail closed when unavailable.
    func addTrainedAdapterSlot(
        binding: TrainedAdapterBinding,
        port: Int,
        allowUnverified: Bool,
        loadOnRequest: Bool = false,
        requireAPIKey: Bool = false,
        memoryPolicy: EndpointMemoryPolicy? = nil,
        review: TrainedAdapterEndpointReview? = nil
    ) async {
        guard beginUserOperation() else { return }
        defer { activeUserOperations -= 1 }
        guard allowUnverified else {
            lastError = "This adapter does not inherit the base model's quality verdict. Save it only with the unverified override."
            return
        }
        guard binding.isValid, (1...65535).contains(port) else {
            lastError = "Historical training receipts without a pinned base identity cannot be saved as endpoints."
            return
        }
        let usesJIT = loadOnRequest || requireAPIKey
        if usesJIT && adapterLaunch?.supportsJIT != true {
            lastError = "Load-on-request serving for trained adapters is unavailable in this runtime."
            return
        }
        var candidate = EndpointSlot(
            enabled: true,
            port: port,
            modelPath: binding.basePath,
            loadOnRequest: usesJIT,
            memoryPolicy: usesJIT ? (memoryPolicy ?? .automatic) : nil
        )
        candidate.trainingReceipt = binding.receiptPath
        do {
            var draft: (digest: String, created: String?)?
            if requireAPIKey {
                if let review {
                    // The reviewed plan used this Workbench digest; a key that appeared or changed since is drift.
                    let current = fleet.frontDoor?.apiKeySHA256
                    guard review.keySHA256 != nil, review.workbenchToken == nil ? current == review.keySHA256 : current == nil else {
                        throw WorkflowEvidenceError.invalid("The Workbench key changed. Review the endpoint again.")
                    }
                    draft = (review.keySHA256 ?? "", review.workbenchToken)
                } else {
                    draft = try await draftWorkbenchKey()
                }
                candidate.apiKeySHA256 = draft?.digest
            }
            guard validate(candidate, isNew: true) else { return }
            if let review {
                let current = try await reviewTrainedAdapter(candidate)
                guard current.hash == review.hash, current.binding == binding, review.port == port,
                      review.requireAPIKey == requireAPIKey, review.loadOnRequest == usesJIT else {
                    throw WorkflowEvidenceError.invalid("The trained adapter plan changed. Review the endpoint again.")
                }
            }
            guard validate(candidate, isNew: true), try commit(adding: candidate, key: draft) else { return }
        } catch {
            lastError = AppHost.render(error)
            return
        }
        await reconcile(userRequestedSlotID: candidate.id)
    }

    /// Reviews the adapter endpoint as it will be saved, with the Workbench key digest in the plan. Nothing is saved.
    func reviewTrainedAdapterEndpoint(binding: TrainedAdapterBinding, port: Int, loadOnRequest: Bool, requireAPIKey: Bool, memoryPolicy: EndpointMemoryPolicy? = nil) async throws -> TrainedAdapterEndpointReview {
        guard binding.isValid, (1...65535).contains(port) else {
            throw WorkflowEvidenceError.invalid("Historical training receipts without a pinned base identity cannot be saved as endpoints.")
        }
        let usesJIT = loadOnRequest || requireAPIKey
        var candidate = EndpointSlot(enabled: true, port: port, modelPath: binding.basePath, loadOnRequest: usesJIT,
                                     memoryPolicy: usesJIT ? (memoryPolicy ?? .automatic) : nil)
        candidate.trainingReceipt = binding.receiptPath
        let draft = requireAPIKey ? try await draftWorkbenchKey() : nil
        candidate.apiKeySHA256 = draft?.digest
        let reviewed = try await reviewTrainedAdapter(candidate)
        guard reviewed.binding == binding else { throw WorkflowEvidenceError.invalid("The training receipt no longer matches this endpoint. Review it again.") }
        return TrainedAdapterEndpointReview(binding: binding, port: port, hash: reviewed.hash, loadOnRequest: usesJIT,
                                            requireAPIKey: requireAPIKey, keySHA256: draft?.digest, workbenchToken: draft?.created)
    }

    /// Change a slot's model/port/role without toggling its enabled flag.
    func updateSlot(id: UUID, modelPath: String, port: Int, role: ServingRole?) async {
        guard beginUserOperation() else { return }
        defer { activeUserOperations -= 1 }
        guard let old = fleet.slots.first(where: { $0.id == id }) else { return }
        lastError = nil
        var candidate = old
        if candidate.splashPresetName != nil && candidate.port != port {
            lastError = "Review the Splash preset again before changing this endpoint port."; return
        }
        if candidate.isTrainedAdapter && candidate.modelPath != modelPath {
            lastError = "A trained adapter endpoint stays on its pinned base. Remove it before choosing another model."
            return
        }
        if candidate.modelPath != modelPath {
            candidate.runtime = nil
            candidate.servingProfile = nil; candidate.splashPresetName = nil; candidate.profilePreviewHash = nil
            candidate.acceleration = nil; candidate.accelerationPreviewHash = nil
        } else if candidate.port != port {
            candidate.profilePreviewHash = nil; candidate.accelerationPreviewHash = nil
        }
        candidate.modelPath = modelPath; candidate.port = port; candidate.role = role
        let selectionChanged = candidate.enabled && (old.modelPath != modelPath || old.port != port)
        guard validate(candidate, isNew: false), commit(replacing: candidate) else { return }
        if selectionChanged {
            pendingUserServeBySlot.removeValue(forKey: id)
            slotAttemptTimestamps[id] = []
            setSlotRestartAttempts(0, for: id)
            setSlotLastError(nil, for: id)
            guard await stopServing(old) else { syncShim(); return }
        }
        await reconcile(userRequestedSlotID: selectionChanged ? id : nil)
    }

    static let supportedSlotRuntimes = ["auto", "splash", "mlx_lm", "mlx-vlm", "strata"]

    /// Selects or clears an explicit runtime (`nil` / `"auto"`, `"splash"`, `"strata"`, `"mlx_lm"`, `"mlx-vlm"`) on a slot and restarts if enabled.
    @discardableResult
    func updateSlotRuntime(id: UUID, runtime: String?, enableIfDisabled: Bool = false) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        guard let old = fleet.slots.first(where: { $0.id == id }) else { return false }
        lastError = nil
        guard !old.isTrainedAdapter else {
            lastError = "Trained adapter endpoints use their own runtime."
            return false
        }
        let normalized = runtime?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedRuntime = (normalized == nil || normalized == "auto" || normalized?.isEmpty == true) ? nil : normalized
        if let storedRuntime, !Self.supportedSlotRuntimes.contains(storedRuntime) {
            lastError = "Unsupported runtime selection: \(storedRuntime)."
            return false
        }
        if let profile = old.servingProfile, let storedRuntime, storedRuntime != profile.effectiveRuntime {
            lastError = "The reviewed serving profile fixes the runtime. Clear the profile before choosing another runtime."
            return false
        }
        var candidate = old
        candidate.runtime = storedRuntime
        if storedRuntime != "splash" {
            candidate.splashPresetName = nil
        }
        let runtimeChanged = old.runtime != candidate.runtime || old.splashPresetName != candidate.splashPresetName
        if runtimeChanged && candidate.servingProfile == nil && candidate.splashPresetName == nil {
            candidate.profilePreviewHash = nil
            candidate.accelerationPreviewHash = nil
        }
        if enableIfDisabled && !candidate.enabled { candidate.enabled = true }
        guard validate(candidate, isNew: false) else { return false }
        var stopped = false
        if old.enabled && runtimeChanged {
            do {
                let servers = try await statusProvider()
                if servers.contains(where: { $0.port == old.port && $0.state?.lowercased() == "running" }) {
                    try await stopIdleRunning([old], purpose: "changing endpoint runtime")
                    stopped = true
                }
            } catch {
                lastError = AppHost.render(error)
                return false
            }
        }
        guard commit(replacing: candidate) else {
            let saveError = lastError
            if stopped { await restartSavedSlots([old]) }
            lastError = saveError
            return false
        }
        pendingUserServeBySlot.removeValue(forKey: id)
        slotAttemptTimestamps[id] = []
        setSlotRestartAttempts(0, for: id)
        setSlotLastError(nil, for: id)
        if candidate.enabled {
            await reconcile(userRequestedSlotID: id)
        } else {
            syncShim()
        }
        lastError = lastError ?? slotLastErrors[id]
        return lastError == nil
    }

    /// Stops any live idle server matching an enabled endpoint (via occupancy and idle checks), verifies the destination port
    /// is unused, saves the new port while clearing port-dependent preview hashes, and reconciles the endpoint back up.
    func changeSlotPortRestart(id: UUID, to port: Int) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        do {
            guard let old = fleet.slots.first(where: { $0.id == id }) else {
                throw WorkflowEvidenceError.invalid("Endpoint no longer exists.")
            }
            guard old.splashPresetName == nil else {
                throw WorkflowEvidenceError.invalid("Review the Splash preset again before changing this endpoint port.")
            }
            guard old.port != port else { return true }
            var candidate = old
            candidate.port = port
            candidate.profilePreviewHash = nil
            candidate.accelerationPreviewHash = nil
            guard validate(candidate, isNew: false) else {
                throw WorkflowEvidenceError.invalid(lastError ?? "Endpoint port is invalid.")
            }
            let liveBefore = try await statusProvider()
            guard !liveBefore.contains(where: { $0.port == port && $0.state?.lowercased() == "running" }) else {
                throw WorkflowEvidenceError.invalid("Port \(port) is already running another server. Stop it or choose another port.")
            }
            let wasRunning = liveBefore.contains { $0.port == old.port && $0.state?.lowercased() == "running" }
            do {
                if wasRunning {
                    try await stopIdleRunning([old], purpose: "changing endpoint port")
                } else if let mayStopSlot, !mayStopSlot(old) {
                    throw WorkflowEvidenceError.invalid("Finish the operation using :\(old.port) before changing endpoint port.")
                }
                guard commit(replacing: candidate) else {
                    throw WorkflowEvidenceError.invalid(lastError ?? "Endpoint settings could not be saved.")
                }
            } catch {
                if wasRunning { await restartSavedSlots([old]) }
                throw error
            }
            if candidate.enabled {
                pendingUserServeBySlot.removeValue(forKey: candidate.id)
                slotAttemptTimestamps[candidate.id] = []
                await reconcile(userRequestedSlotID: candidate.id)
                let liveAfter = (try? await statusProvider()) ?? []
                guard liveAfter.contains(where: { $0.port == candidate.port && $0.state?.lowercased() == "running" }) else {
                    throw WorkflowEvidenceError.invalid("Endpoint port updated, but :\(candidate.port) did not restart.")
                }
            }
            lastError = nil
            return true
        } catch {
            lastError = AppHost.render(error)
            return false
        }
    }

    @discardableResult
    func setSlotEnabled(id: UUID, _ enabled: Bool) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        guard var slot = fleet.slots.first(where: { $0.id == id }) else { return false }
        slot.enabled = enabled
        guard commit(replacing: slot) else { return false }
        pendingUserServeBySlot.removeValue(forKey: id)
        if enabled {
            slotAttemptTimestamps[id] = []
            setSlotRestartAttempts(0, for: id)
            setSlotLastError(nil, for: id)
            await reconcile(userRequestedSlotID: id)
        } else {
            guard await stopServing(slot) else { syncShim(); return false }
            setSlotState(.disabled, for: id)
            syncShim()
        }
        return true
    }

    /// Swap one slot's model on its stable port (same discipline as the
    /// single-slot swap).
    func swapSlot(id: UUID, to modelPath: String, allowUnverified: Bool = false) async {
        guard beginUserOperation() else { return }
        defer { activeUserOperations -= 1 }
        guard let old = fleet.slots.first(where: { $0.id == id }) else { return }
        if old.isTrainedAdapter {
            lastError = "A trained adapter endpoint stays on its pinned base. Remove it before choosing another model."
            return
        }
        guard passesGate(modelPath: modelPath, allowUnverified: allowUnverified, action: "swap") else { return }
        var slot = old
        if slot.modelPath != modelPath { slot.acceleration = nil; slot.accelerationPreviewHash = nil; slot.overrides = [] }
        slot.modelPath = modelPath; slot.servingProfile = nil; slot.splashPresetName = nil; slot.profilePreviewHash = nil
        guard commit(replacing: slot) else { return }
        pendingUserServeBySlot.removeValue(forKey: id)
        slotAttemptTimestamps[id] = []
        setSlotRestartAttempts(0, for: id)
        setSlotLastError(nil, for: id)
        if old.enabled, !(await stopServing(old)) { syncShim(); return }
        await reconcile(userRequestedSlotID: slot.enabled ? id : nil)
    }

    /// Clears crash-loop counters and saved failure state, stops any lingering process, and starts the endpoint again.
    @discardableResult
    func restartSlot(id: UUID) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        guard var slot = fleet.slots.first(where: { $0.id == id }) else { return false }
        lastError = nil
        if slot.enabled, mayStopSlot?(effectiveSlot(slot)) == false {
            lastError = "Finish active work before restarting this endpoint."
            return false
        }
        pendingUserServeBySlot.removeValue(forKey: id)
        slotAttemptTimestamps[id] = []
        setSlotRestartAttempts(0, for: id)
        setSlotLastError(nil, for: id)
        if !slot.enabled {
            slot.enabled = true
            guard commit(replacing: slot) else { return false }
        } else {
            guard await stopServing(slot) else { syncShim(); return false }
        }
        await reconcile(userRequestedSlotID: id)
        switch slotStates[id] {
        case .degraded(let reason), .statusUnavailable(let reason):
            lastError = reason
            return false
        default:
            break
        }
        return lastError == nil
    }

    /// Picks a loopback port not reserved by any configured slot, the Workbench API, extra exclusions, or an active listener.
    func allocateFreeInternalPort(avoiding extraPorts: Set<Int> = []) async -> Int {
        var reserved = Set(fleet.slots.map(\.port)).union(extraPorts)
        if let frontDoorPort = fleet.frontDoor?.port {
            reserved.insert(frontDoorPort)
        }
        for candidate in 49152...60999 where !reserved.contains(candidate) {
            if !(await portInUse(candidate)) { return candidate }
        }
        for candidate in EndpointConfig.defaultPort...65535 where !reserved.contains(candidate) {
            if !(await portInUse(candidate)) { return candidate }
        }
        return EndpointConfig.defaultPort
    }

    /// Recovers a degraded or stopped slot: clears backoff, stops drifted live servers, or moves off an orphaned occupied port.
    @discardableResult
    func recoverSlot(id: UUID) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        guard var slot = fleet.slots.first(where: { $0.id == id }) else { return false }
        lastError = nil
        if slot.enabled, mayStopSlot?(effectiveSlot(slot)) == false {
            lastError = "Finish active work before restarting this endpoint."
            return false
        }
        pendingUserServeBySlot.removeValue(forKey: id)
        slotAttemptTimestamps[id] = []
        setSlotRestartAttempts(0, for: id)
        setSlotLastError(nil, for: id)
        let liveServers = (try? await statusProvider()) ?? []
        let runningOnPort = liveServers.first { $0.state?.lowercased() == "running" && $0.port == slot.port }
        if !slot.enabled {
            slot.enabled = true
            guard commit(replacing: slot) else { return false }
        } else if runningOnPort != nil {
            guard await stopServing(slot) else { syncShim(); return false }
        } else if slot.splashPresetName == nil, !slot.isTrainedAdapter, await portInUse(slot.port) {
            let occupiedPorts = Set(liveServers.compactMap(\.port) + [slot.port])
            let replacement = await allocateFreeInternalPort(avoiding: occupiedPorts)
            if replacement != slot.port {
                slot.port = replacement
                slot.profilePreviewHash = nil
                slot.accelerationPreviewHash = nil
                guard validate(slot, isNew: false), commit(replacing: slot) else { return false }
            }
        }
        await reconcile(userRequestedSlotID: id)
        switch slotStates[id] {
        case .degraded(let reason), .statusUnavailable(let reason):
            lastError = reason
            return false
        default:
            break
        }
        return lastError == nil
    }

    struct RolePromotionReview: Sendable {
        let previous: EndpointSlot
        let previousEffective: EndpointSlot
        let proposed: EndpointSlot
        let effective: EndpointSlot
        let previousServer: ServerInfo
        let hash: String
    }

    func previewRolePromotion(slotID: UUID, modelPath: String, allowUnverified: Bool) async throws -> RolePromotionReview {
        let reviewedFleet = fleet
        guard let index = reviewedFleet.slots.firstIndex(where: { $0.id == slotID }) else {
            throw WorkflowEvidenceError.invalid("The selected role no longer exists.")
        }
        let old = reviewedFleet.slots[index]
        guard old.enabled, old.role?.isChat == true, !old.isTrainedAdapter, pendingStops[slotID] == nil,
              !reviewedFleet.slots.contains(where: { HFRepoID.matches($0.modelPath, modelPath) }) else {
            throw WorkflowEvidenceError.invalid("Choose a running chat role that can switch to this model.")
        }
        guard mayStopSlot?(old) != false else {
            throw WorkflowEvidenceError.invalid("Finish work using the role's current model before switching it.")
        }
        guard passesGate(modelPath: modelPath, allowUnverified: allowUnverified, action: "promote") else {
            throw WorkflowEvidenceError.invalid(lastError ?? "Verify the comparison winner before switching.")
        }
        let previous = effectiveSlot(old)
        var proposal = old
        proposal.modelPath = modelPath
        proposal.loadOnRequest = previous.loadOnRequest
        proposal.memoryPolicy = previous.memoryPolicy
        proposal.overrides = [.loadOnRequest, .memoryPolicy]
        proposal.acceleration = nil; proposal.accelerationPreviewHash = nil
        proposal.servingProfile = nil; proposal.splashPresetName = nil; proposal.profilePreviewHash = nil
        let effective = effectiveSlot(proposal)
        var candidate = reviewedFleet
        candidate.slots[index] = effective
        try candidate.validated()
        let hash = try await accelerationPreviewHash(effective)
        let server = try await promotionServer(on: old.port)
        try requirePromotionFleet(reviewedFleet)
        guard !hash.isEmpty, effectiveSlot(old) == previous, effectiveSlot(proposal) == effective,
              let server, server.matchesModel(of: old), server.supportsChatCompletions,
              server.apiKeySHA256 == previous.apiKeySHA256, (server.jit == true) == previous.usesJIT,
              server.processStartedAt?.isEmpty == false, (server.pid ?? 0) > 0, (server.activeRequests ?? 0) == 0 else {
            throw WorkflowEvidenceError.invalid("The role's current process or launch settings changed. Refresh Serving and review again.")
        }
        return RolePromotionReview(previous: old, previousEffective: previous, proposed: proposal, effective: effective,
                                   previousServer: server, hash: hash)
    }

    func confirmRolePromotion(_ review: RolePromotionReview, allowUnverified: Bool,
                              authorize: () async throws -> Void, savePreference: () throws -> Void) async throws {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid(lastError ?? "Serving is busy.") }
        defer { activeUserOperations -= 1; servingChanged?() }
        let reviewedFleet = fleet
        let old = review.previous
        let current = try await previewRolePromotion(slotID: old.id, modelPath: review.proposed.modelPath,
                                                     allowUnverified: allowUnverified)
        guard current.previous == old, current.previousEffective == review.previousEffective,
              current.proposed == review.proposed, current.effective == review.effective,
              current.hash == review.hash, current.previousServer.sameProcess(as: review.previousServer) else {
            throw WorkflowEvidenceError.invalid("The role changed after review. Refresh Serving and review again.")
        }
        let target = current.effective
        let launch = try servingLifecycle(target)
        let start: @Sendable (String, Int, String) async throws -> ComparisonServerReceipt?
        if target.usesJIT {
            guard let jitStart = launch.jitStartWithReceipt else { throw WorkflowEvidenceError.invalid("Receipt-backed serving is unavailable.") }
            start = { try await jitStart($0, $1, $2, target.memoryPolicy) }
        } else {
            guard let startWithReceipt = launch.startWithReceipt else { throw WorkflowEvidenceError.invalid("Receipt-backed serving is unavailable.") }
            start = startWithReceipt
        }
        try await authorize()
        try requirePromotionFleet(reviewedFleet)
        guard mayStopSlot?(old) != false, effectiveSlot(old) == review.previousEffective,
              effectiveSlot(current.proposed) == target,
              let saved = stampedCandidate(current.proposed, hash: current.hash) else {
            throw WorkflowEvidenceError.invalid("The role's launch settings changed.")
        }
        try Task.checkCancellation()
        var committed = false
        var replacement: ComparisonServerReceipt?
        do {
            try await stopPromotionServer(current.previousServer)
            guard try await promotionServer(on: old.port) == nil else {
                throw WorkflowEvidenceError.invalid("The previous role server did not stop.")
            }
            setSlotState(.starting, for: old.id)
            replacement = try await start(target.modelPath, target.port, current.hash)
            try await authorize()
            guard let live = try await promotionServer(on: target.port), live.matchesModel(of: target),
                  live.supportsChatCompletions, replacement?.matches(live) == true,
                  live.apiKeySHA256 == target.apiKeySHA256, (live.jit == true) == target.usesJIT,
                  ServingProfile.matchesReceipt(live, previewHash: current.hash, startedAt: live.startedAt) else {
                throw WorkflowEvidenceError.invalid("The replacement server did not confirm the reviewed launch.")
            }
            try Task.checkCancellation()
            try requirePromotionFleet(reviewedFleet)
            guard effectiveSlot(current.proposed) == target,
                  passesGate(modelPath: target.modelPath, allowUnverified: allowUnverified, action: "promote"),
                  commit(replacing: saved) else {
                throw WorkflowEvidenceError.invalid(lastError ?? "The role's settings changed or could not be saved.")
            }
            committed = true
            try savePreference()
            setSlotState(.running(modelPath: target.modelPath, port: target.port), for: target.id)
            setSlotResidency(live.residencySummary, for: target.id)
            setSlotMemoryPolicy(live.memoryPolicy, for: target.id)
            setSlotLoadBlockedReason(live.loadBlockedReason, for: target.id)
            slotAttemptTimestamps[target.id] = []
            setSlotRestartAttempts(0, for: target.id)
            onUserServeStarted?(target.modelPath)
            syncShim()
        } catch {
            let reason = AppHost.render(error)
            let restored = !committed || commit(replacing: old)
            let servingAgain = if restored {
                await Task { await restorePromotionServer(current, replacement: replacement) }.value
            } else { false }
            let recovery: String
            if servingAgain { recovery = "The previous role is serving again." }
            else if !committed { recovery = "The switch was not saved. Check Serving for recovery." }
            else if restored { recovery = "Previous settings were restored. Check Serving for recovery." }
            else { recovery = "Previous settings could not be restored. Check Serving before retrying." }
            let message = reason + " " + recovery
            lastError = message
            throw WorkflowEvidenceError.invalid(message)
        }
    }

    private func requirePromotionFleet(_ expected: EndpointFleetConfig) throws {
        let persisted = loadPersistedFleet()
        guard fleet == expected, persisted.problem == nil, persisted.config == expected else {
            throw WorkflowEvidenceError.invalid("Saved endpoint settings changed or are unavailable. Refresh Serving and review again.")
        }
    }

    private func stopPromotionServer(_ server: ServerInfo) async throws {
        let stop = server.jit == true && server.runtime == "splash" ? lifecycle.stopObservedIfIdle : lifecycle.stopObserved
        guard let stop else { throw WorkflowEvidenceError.invalid("Identity-checked stop is unavailable.") }
        try await stop(server)
    }

    private func restorePromotionServer(_ review: RolePromotionReview, replacement: ComparisonServerReceipt?) async -> Bool {
        let old = review.previous
        do {
            try requirePromotionFleet(fleet)
            if let live = try await promotionServer(on: old.port), let replacement, replacement.matches(live),
               ServingProfile.matchesReceipt(live, previewHash: replacement.previewHash, startedAt: replacement.startedAt),
               (live.activeRequests ?? 0) == 0, mayStopSlot?(review.effective) != false {
                try await stopPromotionServer(live)
            }
            try requirePromotionFleet(fleet)
            slotAttemptTimestamps[old.id] = []
            await reconcile(userRequestedSlotID: old.id)
            guard let live = try await promotionServer(on: old.port) else { return false }
            return live.matchesModel(of: old) && live.apiKeySHA256 == review.previousEffective.apiKeySHA256
                && (live.jit == true) == review.previousEffective.usesJIT
        } catch {
            return false
        }
    }

    private func promotionServer(on port: Int) async throws -> ServerInfo? {
        let snapshot: ServingEngineSnapshot
        if let reconcileStatus { snapshot = try await reconcileStatus(true) }
        else { snapshot = ServingEngineSnapshot(servers: try await statusProvider()) }
        let candidates = snapshot.servers.filter { $0.port == port && $0.state != "stopped" }
        if let root = managedReceiptsDirectory {
            guard snapshot.supportsDiscovery, snapshot.problem(reading: root) == nil,
                  candidates.allSatisfy({ $0.receiptsDirectory == root }) else {
                throw WorkflowEvidenceError.invalid("The role's receipt location is unavailable or the port belongs to another service.")
            }
        }
        guard candidates.count <= 1, candidates.allSatisfy({ $0.state == "running" }) else {
            throw WorkflowEvidenceError.invalid("The process on :\(port) could not be identified.")
        }
        return candidates.first
    }

    /// Remove a slot entirely, stopping its server first when it is ours.
    func removeSlot(id: UUID) async {
        guard beginUserOperation() else { return }
        defer { activeUserOperations -= 1; servingChanged?() }
        guard var slot = fleet.slots.first(where: { $0.id == id }) else { return }
        if pendingStops[id] != nil && slot.removalStopPending != true {
            lastError = "Retry the pending server stop before removing this endpoint."
            return
        }
        // Preserve the saved endpoint until its owned server has stopped. Persist
        // the disabled state first so reconciliation cannot restart it on retry.
        if slot.enabled {
            slot.enabled = false
            slot.removalStopPending = true
            guard commit(replacing: slot) else { return }
            pendingStops[id] = slot
            pendingUserServeBySlot.removeValue(forKey: id)
        }
        if slot.removalStopPending == true, !(await stopForRemoval(slot)) { syncShim(); return }
        finishRemoving(slot)
    }

    private func stopForRemoval(_ slot: EndpointSlot) async -> Bool {
        let saved = loadPersistedFleet()
        guard saved.problem == nil, saved.config.slots.contains(slot) else {
            lastError = "Saved endpoint settings changed. Reopen Workbench before retrying removal."
            return false
        }
        guard mayStopSlot?(slot) != false else {
            lastError = "Finish the operation using this model before removing its endpoint."
            return false
        }
        return await stopServing(slot)
    }

    private func finishRemoving(_ slot: EndpointSlot) {
        let id = slot.id
        var candidate = fleet
        candidate.slots.removeAll { $0.id == id }
        guard commit(candidate) else {
            if slot.removalStopPending == true { pendingStops[id] = slot }
            syncShim()
            return
        }
        pendingUserServeBySlot.removeValue(forKey: id)
        if let key = slot.apiKeySHA256, !keyInUse(key) {
            do { try removeAPIKey(key) } catch { lastError = AppHost.render(error) }
        }
        slotStates.removeValue(forKey: id)
        slotRestartAttempts.removeValue(forKey: id)
        slotAttemptTimestamps.removeValue(forKey: id)
        syncShim()
    }

    // MARK: - Reconciliation

    /// Replace reviewed model slots on their existing ports. Failed launches keep
    /// the previous files and restore the captured desired state before returning.
    func replaceModelForUpdate(expected: [EndpointSlot], modelPath: String,
                               profileReplacements: [UUID: ServingProfile] = [:]) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        guard Set(expected.map(\.id)).count == expected.count, expected.allSatisfy({ fleet.slots.contains($0) }) else {
            lastError = "Endpoint settings changed. Review the model update again."
            return false
        }
        if expected.contains(where: \.isTrainedAdapter) {
            lastError = "A trained adapter endpoint stays on its pinned base. Remove it before switching that base."
            return false
        }
        if expected.isEmpty || expected.contains(where: { $0.servingProfile == nil }) {
            guard passesGate(modelPath: modelPath, allowUnverified: false, action: "update") else { return false }
        }
        if expected.isEmpty { return true }
        var next = fleet
        let oldProfileIDs = Set(expected.compactMap { $0.servingProfile?.id })
        var replacementIDs: [UUID: UUID] = [:]
        for old in expected {
            guard let index = next.slots.firstIndex(where: { $0.id == old.id }) else { return false }
            next.slots[index].modelPath = modelPath
            next.slots[index].splashPresetName = nil
            next.slots[index].acceleration = nil
            next.slots[index].accelerationPreviewHash = nil
            next.slots[index].profilePreviewHash = nil
            if let previous = old.servingProfile {
                guard previous.modelPath == old.modelPath, modelPath != old.modelPath,
                      let replacement = profileReplacements[previous.id], !oldProfileIDs.contains(replacement.id),
                      replacement.modelPath == modelPath, replacement.options == previous.options,
                      replacement.sourceRunID == nil, replacement.sourceLaneID == nil, replacement.hasPassedVerification,
                      replacement.verification != previous.verification,
                      !replacementIDs.contains(where: { $0.key != previous.id && $0.value == replacement.id }) else {
                    lastError = "Verify a new source-bound replacement for every serving profile before updating its endpoints."
                    return false
                }
                replacementIDs[previous.id] = replacement.id
                next.slots[index].servingProfile = replacement
                do {
                    let candidate = next.slots[index]
                    let selected = try servingLifecycle(candidate)
                    let hash: String
                    if candidate.usesJIT {
                        guard let preview = selected.jitPreview else { throw WorkflowEvidenceError.invalid("Profile JIT serving is unavailable.") }
                        hash = try await preview(modelPath, candidate.port, candidate.memoryPolicy)
                    } else { hash = try await selected.preview(modelPath, candidate.port) }
                    guard !hash.isEmpty else { throw ServeProbeError.servePreviewMissingHash }
                    guard expected.allSatisfy({ fleet.slots.contains($0) }) else {
                        throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review the model update again.")
                    }
                } catch { lastError = AppHost.render(error); return false }
            }
        }
        do {
            for old in expected where old.servingProfile != nil {
                guard let previous = old.servingProfile, let resolve = profileLifecycle,
                      let updated = next.slots.first(where: { $0.id == old.id }) else {
                    throw WorkflowEvidenceError.invalid("Serving profile is unavailable or changed.")
                }
                _ = try resolve(previous)
                _ = try servingLifecycle(updated)
            }
        } catch { lastError = AppHost.render(error); return false }
        if expected.contains(where: { $0.servingProfile == nil }),
           !passesGate(modelPath: modelPath, allowUnverified: false, action: "update") { return false }
        guard commit(next) else { return false }
        var problem: String?
        var replacementAttempted = false
        for old in expected where old.enabled {
            if !(await stopServing(old)) { problem = lastError ?? "The previous endpoint could not stop."; break }
        }
        if problem == nil {
            replacementAttempted = true
            for slot in next.slots where expected.contains(where: { $0.id == slot.id }) && slot.enabled {
                pendingUserServeBySlot[slot.id] = (slot.modelPath, slot.port)
                slotAttemptTimestamps[slot.id] = []
                setSlotRestartAttempts(0, for: slot.id)
                setSlotLastError(nil, for: slot.id)
            }
            await reconcile(userRequestedSlotID: nil)
            for slot in next.slots where expected.contains(where: { $0.id == slot.id }) && slot.enabled {
                let deadline = Date().addingTimeInterval(30)
                var ready = false
                repeat {
                    do {
                        let observed = try await statusProvider()
                        if let server = observed.first(where: { $0.port == slot.port && $0.state == "running" && $0.matchesUnadaptedModel(modelPath) && ($0.jit == true) == slot.usesJIT }) {
                            guard server.apiKeySHA256 == slot.apiKeySHA256 else {
                                problem = "The new endpoint does not match its reviewed authentication."
                                break
                            }
                            guard !slot.usesJIT || server.memoryPolicy == slot.memoryPolicy else {
                                problem = "The new endpoint does not match the reviewed memory policy."
                                break
                            }
                            guard slot.servingProfile == nil || ServingProfile.matchesReceipt(server,
                                previewHash: fleet.slots.first(where: { $0.id == slot.id })?.profilePreviewHash) else {
                                problem = "The new endpoint does not match the confirmed serving profile."
                                break
                            }
                            setSlotState(.running(modelPath: modelPath, port: slot.port), for: slot.id)
                            setSlotResidency(server.modelState, for: slot.id)
                            syncShim()
                            ready = true
                            break
                        }
                        if case .degraded(let reason) = slotStates[slot.id] { problem = reason; break }
                        try await Task.sleep(for: .milliseconds(250))
                    } catch { problem = AppHost.render(error); break }
                } while Date() < deadline
                guard ready else {
                    problem = problem ?? lastError ?? "The new endpoint did not become available."
                    break
                }
            }
        }
        if let problem {
            let attempted = fleet.slots.filter { slot in expected.contains { $0.id == slot.id } }
            var restored = fleet
            for old in expected {
                if let index = restored.slots.firstIndex(where: { $0.id == old.id }) { restored.slots[index] = old }
                slotAttemptTimestamps[old.id] = []
                setSlotRestartAttempts(0, for: old.id)
                setSlotLastError(nil, for: old.id)
                setSlotState(.disabled, for: old.id)
            }
            guard commit(restored) else {
                lastError = problem + " Previous files remain in place; endpoint settings could not be restored."
                return false
            }
            var cleanupFailed = false
            if replacementAttempted {
                do {
                    let observed = try await statusProvider()
                    for slot in attempted where slot.enabled &&
                        observed.contains(where: { $0.port == slot.port && $0.state == "running" && $0.matchesUnadaptedModel(modelPath) }) {
                        if !(await stopServing(slot)) { cleanupFailed = true }
                    }
                } catch { cleanupFailed = true }
            }
            if !cleanupFailed && pendingStops.isEmpty { await reconcile(userRequestedSlotID: nil) }
            lastError = problem + " Previous files were kept. Review endpoint status before retrying."
            return false
        }
        return true
    }

    func retryPendingStops() async {
        guard beginUserOperation() else { return }
        defer { activeUserOperations -= 1 }
        for slot in Array(pendingStops.values) {
            if slot.removalStopPending == true {
                if await stopForRemoval(slot) { finishRemoving(slot) }
            } else if await stopServing(slot), let desired = fleet.slots.first(where: { $0.id == slot.id && $0.enabled }) {
                pendingUserServeBySlot[desired.id] = (desired.modelPath, desired.port)
            }
        }
        if pendingStops.isEmpty {
            lastError = nil
            await reconcile(userRequestedSlotID: nil)
        }
        syncShim()
    }

    /// Persist the selected mode before restarting this endpoint. Existing
    /// fleets stay eager until the user changes their mode.
    func setSlotLoadOnRequest(id: UUID, _ enabled: Bool) async {
        guard !isUnloading, !reconcileInFlight, activeUserOperations == 0 else {
            lastError = "Serving is changing. Wait before changing load mode."
            return
        }
        guard let index = fleet.slots.firstIndex(where: { $0.id == id }),
              fleet.slots[index].usesJIT != enabled else { return }
        if fleet.slots[index].isTrainedAdapter {
            if enabled && adapterLaunch?.supportsJIT != true {
                lastError = "Load-on-request serving for trained adapters is unavailable in this runtime."
                return
            }
            if !enabled && fleet.slots[index].apiKeySHA256 != nil {
                lastError = "API-key protected endpoints require Load on request."
                return
            }
        }
        guard enabled || fleet.slots[index].splashPresetName == nil else {
            lastError = "Splash presets require Load on request."; return
        }
        isUnloading = true
        defer { isUnloading = false }
        do {
            let slot = fleet.slots[index]
            let current = try await statusProvider().first { $0.port == slot.port && $0.state?.lowercased() == "running" }
            if let current {
                if slot.isTrainedAdapter {
                    guard current.matchesModel(of: slot) else {
                        lastError = "A different model is serving on this port. Refresh before changing load mode."
                        return
                    }
                } else {
                    guard current.matchesUnadaptedModel(slot.modelPath) else {
                        lastError = "A different model is serving on this port. Refresh before changing load mode."
                        return
                    }
                    _ = try await confirmedAccelerationHash(current, slot: slot)
                }
                guard (current.activeRequests ?? 0) == 0 else {
                    lastError = "Finish active requests before changing load mode."
                    return
                }
            }
            var candidate = fleet
            candidate.slots[index].loadOnRequest = enabled
            candidate.slots[index].overrides?.insert(.loadOnRequest)
            if enabled, candidate.slots[index].memoryPolicy == nil { candidate.slots[index].memoryPolicy = .automatic; candidate.slots[index].overrides?.insert(.memoryPolicy) }
            if !enabled && candidate.slots[index].isTrainedAdapter { candidate.slots[index].memoryPolicy = nil }
            guard validate(candidate.slots[index], isNew: false), commit(candidate) else { return }
            if let current, (current.jit == true) != enabled {
                if let stop = lifecycle.stopObserved { try await stop(current) }
                else { try await lifecycle.stop(slot.port) }
                let after = try await statusProvider()
                guard !after.contains(where: { $0.port == slot.port && $0.state?.lowercased() == "running" }) else {
                    lastError = "Endpoint is still running in its previous mode. Disable and enable it to retry."
                    return
                }
            }
            isUnloading = false
            await reconcile()
        } catch {
            lastError = "Could not change endpoint load mode: \(AppHost.render(error))"
        }
    }

    func previewSlotProfile(slot: EndpointSlot, profile: ServingProfile?) async throws -> EndpointServingProfileReview {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        let candidate = try slotProfileCandidate(slot, profile: profile)
        try await requireStoppedForAuthentication(slot)
        let hash = try await accelerationPreviewHash(effectiveSlot(candidate))
        guard !hash.isEmpty, fleet.slots.contains(slot) else {
            throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review the profile again.")
        }
        try await requireStoppedForAuthentication(slot)
        return EndpointServingProfileReview(slot: slot, profile: profile, hash: hash)
    }

    private func slotProfileCandidate(_ slot: EndpointSlot, profile: ServingProfile?) throws -> EndpointSlot {
        guard fleet.slots.contains(slot), effectiveSlot(slot).splashPresetName == nil,
              profile.map({ $0.hasPassedVerification && $0.modelPath == slot.modelPath }) ?? true else {
            throw WorkflowEvidenceError.invalid("Endpoint or verified profile changed. Review it again.")
        }
        var candidate = slot
        candidate.servingProfile = profile
        candidate.overrides?.insert(.servingProfile)
        candidate.profilePreviewHash = nil
        candidate.accelerationPreviewHash = nil
        return candidate
    }

    func confirmSlotProfile(_ review: EndpointServingProfileReview) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        do {
            let candidate = try slotProfileCandidate(review.slot, profile: review.profile)
            try await requireStoppedForAuthentication(review.slot)
            let hash = try await accelerationPreviewHash(effectiveSlot(candidate))
            guard hash == review.hash, fleet.slots.contains(review.slot) else {
                throw WorkflowEvidenceError.invalid("Launch plan changed. Review the profile again.")
            }
            try await requireStoppedForAuthentication(review.slot)
            guard fleet.slots.contains(review.slot) else {
                throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review the profile again.")
            }
            guard let stamped = stampedCandidate(candidate, hash: hash), commit(replacing: stamped) else { return false }
            lastError = nil
            return true
        } catch { lastError = AppHost.render(error); return false }
    }

    /// Inference setting changes never stop a running endpoint. Disable it first,
    /// review a launch preview, then save the same source-bound configuration.
    func previewSlotInference(id: UUID, options: LocalInferenceOptions) async throws -> EndpointInferencePreview {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        guard let slot = fleet.slots.first(where: { $0.id == id }) else {
            throw WorkflowEvidenceError.invalid("Endpoint no longer exists.")
        }
        try await requireStoppedForInference(slot)
        var candidate = slot
        candidate.acceleration = options.requested ? options : nil
        if let current = slot.overrides {
            candidate.overrides = current.union(ServingSettings.changedKeys(from: effectiveSlot(slot).inferenceOptions, to: options))
        }
        let hash = try await accelerationPreviewHash(effectiveSlot(candidate))
        guard !hash.isEmpty, fleet.slots.contains(slot) else {
            throw WorkflowEvidenceError.invalid("Endpoint settings changed. Preview inference settings again.")
        }
        return EndpointInferencePreview(slot: slot, options: options, hash: hash, overrides: candidate.overrides)
    }

    /// Previews inference settings on an enabled endpoint whose running server will be restarted on confirmation.
    func previewSlotInferenceRestart(id: UUID, options: LocalInferenceOptions) async throws -> EndpointInferencePreview {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        guard let slot = fleet.slots.first(where: { $0.id == id }) else {
            throw WorkflowEvidenceError.invalid("Endpoint no longer exists.")
        }
        var candidate = slot
        candidate.acceleration = options.requested ? options : nil
        if let current = slot.overrides {
            candidate.overrides = current.union(ServingSettings.changedKeys(from: effectiveSlot(slot).inferenceOptions, to: options))
        }
        let hash = try await accelerationPreviewHash(effectiveSlot(candidate))
        guard !hash.isEmpty, fleet.slots.contains(slot) else {
            throw WorkflowEvidenceError.invalid("Endpoint settings changed. Preview inference settings again.")
        }
        return EndpointInferencePreview(
            slot: slot, options: options, hash: hash, overrides: candidate.overrides,
            restartsRunningEndpoint: slot.enabled
        )
    }

    // MARK: - Model defaults

    /// Looks up a model's saved defaults; nil without a store.
    func modelDefaults(for modelPath: String) -> ModelServingDefaults? { modelDefaultsStore?.defaults(for: modelPath) }

    /// The slot with model defaults applied; a slot with `overrides == nil` is returned unchanged.
    func effectiveSlot(_ slot: EndpointSlot) -> EndpointSlot {
        guard slot.overrides != nil else { return slot }
        return effectiveSlot(slot, defaults: modelDefaults(for: slot.modelPath))
    }

    func refreshDefaultsForDisplay() async {
        guard let modelDefaultsStore else { return }
        defaultsRead += 1
        let requested = defaultsRead
        guard let records = await modelDefaultsStore.records(), requested == defaultsRead, !Task.isCancelled,
              records != displayedDefaults else { return }
        displayedDefaults = records
    }

    func displayedModelDefaults(for modelPath: String) -> ModelServingDefaults? {
        let identity = HFRepoID.Identity(modelPath)
        return displayedDefaults.first { HFRepoID.Identity($0.modelPath).matches(identity) }?.defaults
    }

    func displayedSlot(_ slot: EndpointSlot) -> EndpointSlot {
        guard slot.overrides != nil else { return slot }
        return effectiveSlot(slot, defaults: displayedModelDefaults(for: slot.modelPath))
    }

    /// The one merge site: the slot resolved against the given defaults and the profile owner.
    func effectiveSlot(_ slot: EndpointSlot, defaults: ModelServingDefaults?) -> EndpointSlot {
        guard slot.overrides != nil else { return slot }
        let profile = defaults?.servingProfileID.flatMap { id in profileResolver?(id) ?? (slot.servingProfile?.id == id ? slot.servingProfile : nil) }
        return ServingSettings.effective(slot: slot, defaults: defaults, profile: profile)
    }

    func loginItemPlans(api: WorkbenchAPI) async throws -> [LoginItemPlan] {
        let slots = fleet.slots.filter(\.enabled)
        guard !slots.isEmpty else { throw WorkflowEvidenceError.invalid("Enable an endpoint before installing its login item.") }
        let inherited = Set(slots.filter { slot in
            slot.overrides.map { $0.count < ServingSettingKey.allCases.count } ?? false
        }.map(\.id))
        let url = inherited.isEmpty ? nil : modelDefaultsStore?.url
        let revision = try await WorkbenchIO.perform { Result { try url.map(LoginDefaultsRevision.init) } }.get()
        var plans: [LoginItemPlan] = []
        for slot in slots {
            let plan = try await api.loginItemPlan(slot: effectiveSlot(slot), fleetURL: fleetFileURL, storedSlot: slot,
                                                  defaultsRevision: inherited.contains(slot.id) ? revision : nil)
            plans.append(plan)
        }
        let after = try await WorkbenchIO.perform { Result { try url.map(LoginDefaultsRevision.init) } }.get()
        guard revision == after, slots == fleet.slots.filter(\.enabled),
              plans.allSatisfy({ effectiveSlot($0.slot) == $0.effectiveSlot }) else {
            throw WorkflowEvidenceError.invalid("Endpoint settings changed. Open the login preview again.")
        }
        return plans
    }

    /// Lists slots that follow the model's defaults. `restarting` are running ones whose launch plan changes, each with
    /// its post-change plan hash. Refused when the resulting fleet is not legal.
    func previewModelDefaultsChange(modelPath: String, to defaults: ModelServingDefaults?) async throws -> ModelDefaultsChangePreview {
        let following = fleet.slots.filter { $0.overrides != nil && HFRepoID.matches($0.modelPath, modelPath) }
        var resolved = fleet
        for index in resolved.slots.indices where following.contains(where: { $0.id == resolved.slots[index].id }) {
            resolved.slots[index] = effectiveSlot(resolved.slots[index], defaults: defaults)
        }
        try resolved.validated()
        var restarting: [EndpointSlot] = []
        var plans: [UUID: String] = [:]
        for slot in following {
            let before = effectiveSlot(slot), after = effectiveSlot(slot, defaults: defaults)
            guard Self.launchSettingsDiffer(before, after) else { continue }
            let running: Bool
            if slot.enabled, case .some(.running) = slotStates[slot.id] { running = true }
            else { running = false }
            guard running || before.splashPresetName != nil || after.splashPresetName != nil else { continue }
            let hash = try await accelerationPreviewHash(after)
            guard !hash.isEmpty else { throw ServeProbeError.servePreviewMissingHash }
            plans[slot.id] = hash
            if running { restarting.append(slot) }
        }
        return ModelDefaultsChangePreview(modelPath: modelPath, defaults: defaults, following: following, restarting: restarting, plans: plans)
    }

    private static func launchSettingsDiffer(_ before: EndpointSlot, _ after: EndpointSlot) -> Bool {
        before.inferenceOptions != after.inferenceOptions || before.memoryPolicy != after.memoryPolicy
            || before.loadOnRequest != after.loadOnRequest || before.splashPresetName != after.splashPresetName
            || before.servingProfile?.id != after.servingProfile?.id
    }

    /// Named settings profiles saved for a model.
    func settingsProfiles(for modelPath: String) -> [ServingSettingsProfile] { modelDefaultsStore?.profiles(for: modelPath) ?? [] }

    /// Saves the endpoint's effective settings under a name. Nothing is restarted.
    @discardableResult
    func saveSettingsProfile(name: String, fromSlot id: UUID) throws -> ServingSettingsProfile {
        guard let modelDefaultsStore else { throw WorkflowEvidenceError.invalid("Model defaults are unavailable.") }
        guard let slot = fleet.slots.first(where: { $0.id == id }) else { throw WorkflowEvidenceError.invalid("Endpoint no longer exists.") }
        let profile = ServingSettingsProfile(name: name, settings: ServingSettings.defaults(from: effectiveSlot(slot)))
        try modelDefaultsStore.saveProfile(profile, for: slot.modelPath)
        return profile
    }

    func renameSettingsProfile(_ profile: ServingSettingsProfile, to name: String, modelPath: String) throws {
        guard let modelDefaultsStore else { throw WorkflowEvidenceError.invalid("Model defaults are unavailable.") }
        var renamed = profile
        renamed.name = name
        try modelDefaultsStore.saveProfile(renamed, for: modelPath)
    }

    /// Updates a saved settings profile's inference settings while keeping its `id`, `name`, and other fields intact.
    @discardableResult
    func updateSettingsProfile(_ profile: ServingSettingsProfile, inference: LocalInferenceOptions, modelPath: String) throws -> ServingSettingsProfile {
        guard let modelDefaultsStore else { throw WorkflowEvidenceError.invalid("Model defaults are unavailable.") }
        var updated = profile
        updated.settings.inference = inference
        try modelDefaultsStore.saveProfile(updated, for: modelPath)
        return updated
    }

    func removeSettingsProfile(id: UUID, modelPath: String) throws {
        guard let modelDefaultsStore else { throw WorkflowEvidenceError.invalid("Model defaults are unavailable.") }
        try modelDefaultsStore.removeProfile(id: id, for: modelPath)
    }

    /// Previews writing a profile's values into one endpoint, listing it when a running server must restart. The change goes
    /// through `confirmModelDefaultsChange`.
    func previewApplyingProfile(slotID: UUID, profile: ServingSettingsProfile) async throws -> ModelDefaultsChangePreview {
        guard let slot = fleet.slots.first(where: { $0.id == slotID }) else { throw WorkflowEvidenceError.invalid("Endpoint no longer exists.") }
        func resolve(_ id: UUID?) -> ServingProfile? {
            id.flatMap { id in profileResolver?(id) ?? (slot.servingProfile?.id == id ? slot.servingProfile : nil) }
        }
        let defaults = modelDefaults(for: slot.modelPath)
        var servingProfile: ServingProfile?
        if let id = profile.settings.servingProfileID {
            servingProfile = resolve(id)
            guard servingProfile?.modelPath == slot.modelPath else {
                throw WorkflowEvidenceError.invalid("The serving profile saved in this profile is unavailable for this model.")
            }
        }
        let candidate = ServingSettings.applying(profile.settings, to: slot, servingProfile: servingProfile,
                                                 modelDefaults: defaults, defaultsServingProfile: resolve(defaults?.servingProfileID))
        if let message = candidate.inferenceOptions.validationError { throw WorkflowEvidenceError.invalid(message) }
        var resolved = fleet
        if let index = resolved.slots.firstIndex(where: { $0.id == slotID }) { resolved.slots[index] = effectiveSlot(candidate) }
        try resolved.validated()
        let after = effectiveSlot(candidate)
        let hash = try await accelerationPreviewHash(after)
        guard !hash.isEmpty else { throw ServeProbeError.servePreviewMissingHash }
        var restarting: [EndpointSlot] = []
        if slot.enabled, case .some(.running) = slotStates[slot.id], Self.launchSettingsDiffer(effectiveSlot(slot), after) {
            restarting.append(slot)
        }
        return ModelDefaultsChangePreview(modelPath: slot.modelPath, defaults: nil, following: [slot], restarting: restarting,
                                          plans: [slot.id: hash], appliedSlot: candidate, appliedProfile: profile)
    }

    /// Rechecks the preview, stops the listed running endpoints through the occupancy and idle checks, saves the defaults (or the
    /// profile-applied endpoint), then restarts them. Fails, naming the endpoint, when one does not come back.
    func confirmModelDefaultsChange(_ preview: ModelDefaultsChangePreview) async -> Bool {
        guard beginUserOperation() else { lastError = "Wait for the endpoint operation to finish."; return false }
        defer { activeUserOperations -= 1 }
        let applying = preview.appliedSlot != nil
        do {
            let current: ModelDefaultsChangePreview
            if let applied = preview.appliedSlot, let profile = preview.appliedProfile {
                current = try await previewApplyingProfile(slotID: applied.id, profile: profile)
            } else {
                current = try await previewModelDefaultsChange(modelPath: preview.modelPath, to: preview.defaults)
            }
            guard current == preview else {
                throw WorkflowEvidenceError.invalid(applying
                    ? "The endpoint or its launch plan changed. Review the profile again."
                    : "Endpoints or launch plans changed. Review the model defaults again.")
            }
            do {
                try await stopIdleRunning(preview.restarting, purpose: applying ? "applying a profile" : "changing its model defaults")
                if let applied = preview.appliedSlot {
                    guard let hash = preview.plans[applied.id],
                          let stamped = stampedCandidate(applied, hash: hash),
                          commit(replacing: stamped) else {
                        throw WorkflowEvidenceError.invalid(lastError ?? "Endpoint settings could not be saved.")
                    }
                } else {
                    try saveReviewedModelDefaults(preview)
                    await refreshDefaultsForDisplay()
                }
            } catch {
                await restartSavedSlots(preview.restarting)
                throw error
            }
            var failed: [Int] = []
            for slot in preview.restarting {
                pendingUserServeBySlot.removeValue(forKey: slot.id)
                slotAttemptTimestamps[slot.id] = []
                await reconcile(userRequestedSlotID: slot.id)
                let live = (try? await statusProvider()) ?? []
                if !live.contains(where: { $0.port == slot.port && $0.state?.lowercased() == "running" }) { failed.append(slot.port) }
            }
            guard failed.isEmpty else {
                throw WorkflowEvidenceError.invalid((applying ? "Profile applied, but did not restart: " : "Defaults saved, but did not restart: ") + failed.map { ":\($0)" }.joined(separator: ", "))
            }
            lastError = nil
            return true
        } catch { lastError = AppHost.render(error); return false }
    }

    private func saveReviewedModelDefaults(_ preview: ModelDefaultsChangePreview) throws {
        guard let modelDefaultsStore else { throw WorkflowEvidenceError.invalid("Model defaults are unavailable.") }
        let previousDefaults = modelDefaultsStore.defaults(for: preview.modelPath)
        var next = fleet
        for index in next.slots.indices {
            let slot = next.slots[index]
            guard let hash = preview.plans[slot.id] else { continue }
            let before = effectiveSlot(slot, defaults: previousDefaults)
            let after = effectiveSlot(slot, defaults: preview.defaults)
            guard before.splashPresetName != nil || after.splashPresetName != nil else { continue }
            next.slots[index].profilePreviewHash = after.splashPresetName != nil || after.servingProfile != nil ? hash : nil
        }
        try modelDefaultsStore.save(preview.defaults, for: preview.modelPath)
        if next != fleet, !commit(next) {
            let message = lastError ?? "Reviewed launch settings could not be saved."
            do { try modelDefaultsStore.save(previousDefaults, for: preview.modelPath) }
            catch {
                throw WorkflowEvidenceError.invalid("\(message) The previous model defaults could not be restored. \(AppHost.render(error))")
            }
            throw WorkflowEvidenceError.invalid(message)
        }
    }

    /// Stops the running servers of `slots` through the occupancy and idle checks, then confirms none is still running.
    /// Refuses before stopping anything when one is claimed, busy or not running.
    private func stopIdleRunning(_ slots: [EndpointSlot], purpose: String) async throws {
        guard !slots.isEmpty else { return }
        guard let stop = lifecycle.stopObservedIfIdle else {
            throw WorkflowEvidenceError.invalid("Idle-checked stop is unavailable in this runtime. No endpoint was changed.")
        }
        let live = try await statusProvider()
        var generations: [ServerInfo] = []
        for slot in slots {
            if let mayStopSlot, !mayStopSlot(slot) {
                throw WorkflowEvidenceError.invalid("Finish the operation using :\(slot.port) before \(purpose).")
            }
            guard let server = live.first(where: { $0.port == slot.port && $0.state?.lowercased() == "running" }),
                  server.matchesModel(of: slot), (server.activeRequests ?? 0) == 0 else {
                throw WorkflowEvidenceError.invalid("Confirm the saved model is running and idle on :\(slot.port) before \(purpose).")
            }
            generations.append(server)
        }
        for server in generations { try await stop(server) }
        let after = try await statusProvider()
        if let port = generations.compactMap(\.port).first(where: { port in after.contains { $0.port == port && $0.state?.lowercased() == "running" } }) {
            throw WorkflowEvidenceError.invalid("Endpoint :\(port) is still running. Nothing was saved.")
        }
    }

    /// Saves the slot's current values as its model's defaults, previewed like any other defaults change.
    func previewSavingAsModelDefault(id: UUID) async throws -> ModelDefaultsChangePreview {
        guard let slot = fleet.slots.first(where: { $0.id == id }) else { throw WorkflowEvidenceError.invalid("Endpoint no longer exists.") }
        return try await previewModelDefaultsChange(modelPath: slot.modelPath, to: ServingSettings.defaults(from: effectiveSlot(slot)))
    }

    /// Previews returning fields to the model's defaults; `confirmSlotInference` saves it. The endpoint must be stopped.
    func previewResettingOverrides(id: UUID, keys: Set<ServingSettingKey>) async throws -> EndpointInferencePreview {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        guard let slot = fleet.slots.first(where: { $0.id == id }), let current = slot.overrides else {
            throw WorkflowEvidenceError.invalid("Endpoint no longer exists.")
        }
        try await requireStoppedForInference(slot)
        var candidate = slot
        candidate.overrides = current.subtracting(keys)
        let resolved = effectiveSlot(candidate)
        candidate.acceleration = resolved.acceleration
        let hash = try await accelerationPreviewHash(resolved)
        guard !hash.isEmpty, fleet.slots.contains(slot) else {
            throw WorkflowEvidenceError.invalid("Endpoint settings changed. Preview again.")
        }
        return EndpointInferencePreview(slot: slot, options: resolved.inferenceOptions, hash: hash, overrides: candidate.overrides)
    }

    /// Previews resetting override keys to model defaults on an enabled endpoint that will restart on confirmation.
    func previewResettingOverridesRestart(id: UUID, keys: Set<ServingSettingKey>) async throws -> EndpointInferencePreview {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        guard let slot = fleet.slots.first(where: { $0.id == id }), let current = slot.overrides else {
            throw WorkflowEvidenceError.invalid("Endpoint no longer exists.")
        }
        var candidate = slot
        candidate.overrides = current.subtracting(keys)
        let resolved = effectiveSlot(candidate)
        candidate.acceleration = resolved.acceleration
        let hash = try await accelerationPreviewHash(resolved)
        guard !hash.isEmpty, fleet.slots.contains(slot) else {
            throw WorkflowEvidenceError.invalid("Endpoint settings changed. Preview again.")
        }
        return EndpointInferencePreview(
            slot: slot, options: resolved.inferenceOptions, hash: hash, overrides: candidate.overrides,
            restartsRunningEndpoint: slot.enabled
        )
    }

    /// Stops any live idle server matching `preview.slot` (via occupancy and idle checks), saves the updated inference settings,
    /// and reconciles the endpoint back up when `preview.slot.enabled`.
    func confirmSlotInferenceRestart(_ preview: EndpointInferencePreview) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        do {
            guard fleet.slots.contains(preview.slot) else {
                throw WorkflowEvidenceError.invalid("Endpoint settings changed. Preview inference settings again.")
            }
            var candidate = preview.slot
            candidate.acceleration = preview.options.requested ? preview.options : nil
            candidate.overrides = preview.overrides
            candidate.accelerationPreviewHash = nil
            let hash = try await accelerationPreviewHash(effectiveSlot(candidate))
            guard hash == preview.hash, fleet.slots.contains(preview.slot) else {
                throw WorkflowEvidenceError.invalid("Launch plan changed. Preview inference settings again.")
            }
            if candidate.splashPresetName != nil { candidate.profilePreviewHash = hash }
            let liveBefore = try await statusProvider()
            let wasRunning = liveBefore.contains { $0.port == preview.slot.port && $0.state?.lowercased() == "running" }
            do {
                if wasRunning {
                    try await stopIdleRunning([preview.slot], purpose: "changing inference settings")
                } else if let mayStopSlot, !mayStopSlot(preview.slot) {
                    throw WorkflowEvidenceError.invalid("Finish the operation using :\(preview.slot.port) before changing inference settings.")
                }
                guard commit(replacing: candidate) else {
                    throw WorkflowEvidenceError.invalid(lastError ?? "Endpoint settings could not be saved.")
                }
            } catch {
                if wasRunning { await restartSavedSlots([preview.slot]) }
                throw error
            }
            if candidate.enabled {
                pendingUserServeBySlot.removeValue(forKey: candidate.id)
                slotAttemptTimestamps[candidate.id] = []
                await reconcile(userRequestedSlotID: candidate.id)
                let liveAfter = (try? await statusProvider()) ?? []
                guard liveAfter.contains(where: { $0.port == candidate.port && $0.state?.lowercased() == "running" }) else {
                    throw WorkflowEvidenceError.invalid("Inference settings saved, but :\(candidate.port) did not restart.")
                }
            }
            lastError = nil
            return true
        } catch {
            lastError = AppHost.render(error)
            return false
        }
    }

    func confirmSlotInference(_ preview: EndpointInferencePreview) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        do {
            guard fleet.slots.contains(preview.slot) else {
                throw WorkflowEvidenceError.invalid("Endpoint settings changed. Preview inference settings again.")
            }
            try await requireStoppedForInference(preview.slot)
            var candidate = preview.slot
            candidate.acceleration = preview.options.requested ? preview.options : nil
            candidate.overrides = preview.overrides
            candidate.accelerationPreviewHash = nil
            let hash = try await accelerationPreviewHash(effectiveSlot(candidate))
            guard hash == preview.hash, fleet.slots.contains(preview.slot) else {
                throw WorkflowEvidenceError.invalid("Launch plan changed. Preview inference settings again.")
            }
            try await requireStoppedForInference(preview.slot)
            if candidate.splashPresetName != nil { candidate.profilePreviewHash = hash }
            guard commit(replacing: candidate) else { return false }
            lastError = nil
            return true
        } catch {
            lastError = AppHost.render(error)
            return false
        }
    }

    private func requireStoppedForInference(_ slot: EndpointSlot) async throws {
        guard !slot.enabled, pendingStops[slot.id] == nil else {
            throw WorkflowEvidenceError.invalid("Disable the endpoint and confirm it has stopped before changing inference settings.")
        }
        let servers = try await statusProvider()
        guard !servers.contains(where: { $0.port == slot.port && $0.state?.lowercased() == "running" }) else {
            throw WorkflowEvidenceError.invalid("A server is still using this port. Stop it before changing inference settings.")
        }
    }

    private func servingLifecycle(_ slot: EndpointSlot) throws -> ServeLifecycle {
        let selected = try unauthenticatedLifecycle(slot)
        guard let hash = slot.apiKeySHA256 else { return selected }
        guard slot.usesJIT, let authenticated = selected.authenticated else {
            throw WorkflowEvidenceError.invalid("API key authentication is unavailable for this endpoint. No unprotected endpoint was started.")
        }
        return authenticated(hash)
    }

    private func unauthenticatedLifecycle(_ slot: EndpointSlot) throws -> ServeLifecycle {
        _ = try ServeLaunch.saved(slot)
        if let name = slot.splashPresetName {
            guard let factory = splashLifecycle else { throw WorkflowEvidenceError.invalid("Splash preset is unavailable for this endpoint.") }
            let selected = try factory(name)
            guard slot.inferenceOptions.requested else { return selected }
            guard let configured = selected.configured else { throw WorkflowEvidenceError.invalid("Inference settings are unavailable for this preset.") }
            return configured(slot.inferenceOptions)
        }
        if let profile = slot.servingProfile {
            guard profile.modelPath == slot.modelPath,
                  let factory = profileLifecycle else { throw WorkflowEvidenceError.invalid("Serving profile is unavailable or changed.") }
            let selected = try factory(profile)
            guard slot.inferenceOptions.requested else { return selected }
            guard let configured = selected.configured else { throw WorkflowEvidenceError.invalid("Inference defaults are unavailable for this serving profile.") }
            return configured(slot.inferenceOptions)
        }
        if let runtime = slot.runtime, !runtime.isEmpty, runtime != "auto" {
            if let factory = runtimeLifecycle {
                return try factory(runtime, slot.inferenceOptions)
            }
        }
        if slot.inferenceOptions.requested {
            guard let factory = inferenceLifecycle else {
                throw WorkflowEvidenceError.invalid("Inference settings are unavailable for this endpoint.")
            }
            return try factory(slot.inferenceOptions)
        }
        return lifecycle
    }

    private func reviewedSplashPreset(slot: EndpointSlot, preset: SplashPreset) async throws -> SplashPresetReview {
        guard fleet.slots.contains(slot), slot.enabled, slot.usesJIT, slot.servingProfile == nil,
              pendingStops[slot.id] == nil, let lookup = splashPresetLookup,
              try await lookup(preset.name) == preset else {
            throw WorkflowEvidenceError.invalid("Endpoint or preset changed. Refresh and review it again.")
        }
        let servers = try await statusProvider()
        guard fleet.slots.contains(slot), let server = servers.first(where: { $0.port == slot.port && $0.state?.lowercased() == "running" }),
              server.runtime == "splash", server.matchesUnadaptedModel(slot.modelPath), server.apiKeySHA256 == slot.apiKeySHA256,
              server.pid != nil, server.processStartedAt != nil, server.receipt != nil else {
            throw WorkflowEvidenceError.invalid("The running Splash endpoint identity is unavailable or changed.")
        }
        guard server.activeRequests == 0 else {
            throw WorkflowEvidenceError.invalid("Wait for active requests to finish, then review this preset again.")
        }
        if slot.splashPresetName != nil || slot.servingProfile != nil {
            guard ServingProfile.matchesReceipt(server, previewHash: slot.profilePreviewHash) else {
                throw WorkflowEvidenceError.invalid("The running endpoint does not match its reviewed settings.")
            }
        } else { _ = try await confirmedAccelerationHash(server, slot: slot) }
        var candidate = slot
        candidate.splashPresetName = preset.name
        candidate.memoryPolicy = ServeLaunch.retainedMemoryPolicy(nil, jit: candidate.usesJIT, splashPresetName: preset.name)
        let hash = try await accelerationPreviewHash(candidate)
        guard !hash.isEmpty, fleet.slots.contains(slot) else { throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review again.") }
        return SplashPresetReview(slot: slot, preset: preset, server: server, previewHash: hash)
    }

    func previewSplashPreset(slot: EndpointSlot, preset: SplashPreset) async throws -> SplashPresetReview {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        return try await reviewedSplashPreset(slot: slot, preset: preset)
    }

    /// Sets or clears a Splash preset directly when clearing or updating a stopped/degraded endpoint;
    /// live running Splash handovers continue using `previewSplashPreset` + `confirmSplashPreset`.
    @discardableResult
    func setSlotSplashPreset(id: UUID, preset: SplashPreset?) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        guard let old = fleet.slots.first(where: { $0.id == id }) else { return false }
        lastError = nil
        guard !old.isTrainedAdapter else {
            lastError = "Trained adapter endpoints do not use Splash presets."
            return false
        }
        let previous = effectiveSlot(old)
        if let preset {
            guard previous.servingProfile == nil else {
                lastError = "Clear the serving profile before selecting a Splash preset."
                return false
            }
            if let lookup = splashPresetLookup {
                do {
                    guard try await lookup(preset.name) == preset else {
                        lastError = "The Splash preset changed. Refresh and try again."
                        return false
                    }
                } catch {
                    lastError = AppHost.render(error)
                    return false
                }
            }
        }
        var candidate = old
        if let preset {
            candidate.runtime = "splash"
            candidate.splashPresetName = preset.name
            candidate.loadOnRequest = true
            candidate.memoryPolicy = nil
            candidate.overrides?.formUnion([.splashPreset, .loadOnRequest, .memoryPolicy])
        } else {
            candidate.splashPresetName = nil
            if candidate.usesJIT, candidate.memoryPolicy == nil {
                candidate.memoryPolicy = .automatic
            }
            candidate.overrides?.insert(.splashPreset)
        }
        candidate.profilePreviewHash = nil
        candidate.accelerationPreviewHash = nil
        guard validate(candidate, isNew: false) else { return false }
        var stopped = false
        let next = effectiveSlot(candidate)
        if old.enabled && (previous.splashPresetName != next.splashPresetName || previous.runtime != next.runtime
                           || previous.usesJIT != next.usesJIT || previous.memoryPolicy != next.memoryPolicy) {
            do {
                let servers = try await statusProvider()
                if let server = servers.first(where: { $0.port == old.port && $0.state?.lowercased() == "running" }) {
                    if preset != nil && server.runtime == "splash" {
                        lastError = "Review the Splash preset before changing a running endpoint."
                        return false
                    }
                    try await stopIdleRunning([old], purpose: "changing Splash preset")
                    stopped = true
                }
            } catch {
                lastError = AppHost.render(error)
                return false
            }
        }
        guard commit(replacing: candidate) else {
            let saveError = lastError
            if stopped { await restartSavedSlots([old]) }
            lastError = saveError
            return false
        }
        pendingUserServeBySlot.removeValue(forKey: id)
        slotAttemptTimestamps[id] = []
        setSlotRestartAttempts(0, for: id)
        setSlotLastError(nil, for: id)
        if candidate.enabled {
            await reconcile(userRequestedSlotID: id)
        } else {
            syncShim()
        }
        lastError = lastError ?? slotLastErrors[id]
        return lastError == nil
    }

    func confirmSplashPreset(_ review: SplashPresetReview) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        var saved = false
        do {
            let fresh = try await reviewedSplashPreset(slot: review.slot, preset: review.preset)
            guard fresh.server.sameProcess(as: review.server), fresh.previewHash == review.previewHash,
                  let stop = lifecycle.stopObservedIfIdle else {
                throw WorkflowEvidenceError.invalid("Endpoint generation or launch plan changed. Review again.")
            }
            // The engine atomically checks idleness while stopping this exact generation.
            let latest = try await statusProvider()
            guard fleet.slots.contains(review.slot), let live = latest.first(where: { $0.sameProcess(as: review.server) }),
                  live.activeRequests == 0 else { throw WorkflowEvidenceError.invalid("Wait for active requests to finish, then review again.") }
            try await stop(live)
            guard !(try await statusProvider()).contains(where: { $0.port == review.slot.port && $0.state?.lowercased() == "running" }) else {
                throw WorkflowEvidenceError.invalid("The previous endpoint is still running.")
            }
            var candidate = review.slot
            candidate.splashPresetName = review.preset.name
            candidate.memoryPolicy = nil
            candidate.overrides?.formUnion([.splashPreset, .memoryPolicy])
            candidate.profilePreviewHash = review.previewHash
            guard commit(replacing: candidate) else { return false }
            saved = true
            let selected = try servingLifecycle(candidate)
            guard let start = selected.jitStart else { throw WorkflowEvidenceError.invalid("Splash JIT serving is unavailable.") }
            try await start(candidate.modelPath, candidate.port, review.previewHash, candidate.memoryPolicy)
            let started = try await statusProvider()
            guard let live = started.first(where: { $0.port == candidate.port && $0.state?.lowercased() == "running" }),
                  live.runtime == "splash", live.jit == true, live.matchesUnadaptedModel(candidate.modelPath),
                  live.apiKeySHA256 == candidate.apiKeySHA256, live.processStartedAt != nil,
                  ServingProfile.matchesReceipt(live, previewHash: review.previewHash) else {
                throw WorkflowEvidenceError.invalid("The new endpoint generation could not be verified. Refresh before retrying.")
            }
            slotResidencies[candidate.id] = live.residencySummary
            slotMemoryPolicies[candidate.id] = live.memoryPolicy
            slotStates[candidate.id] = .running(modelPath: candidate.modelPath, port: candidate.port)
            lastError = nil
            return true
        } catch {
            if saved, var candidate = fleet.slots.first(where: { $0.id == review.slot.id }) {
                candidate.enabled = false
                _ = commit(replacing: candidate)
            }
            lastError = saved ? "The endpoint stopped. Review and start it to retry: \(AppHost.render(error))" : "Could not apply the Splash preset: \(AppHost.render(error))"
            return false
        }
    }

    /// Keep the front door's port; its shared key is created once and kept while the fleet records it.
    func configureFrontDoor(port: Int) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        do {
            if let existing = fleet.frontDoor {
                var candidate = fleet
                candidate.frontDoor = FrontDoorSettings(port: port, apiKeySHA256: existing.apiKeySHA256)
                try candidate.validated()
                guard commit(candidate) else { return false }
            } else {
                try await saveWorkbenchKey(port: port, source: nil)
            }
        } catch { lastError = AppHost.render(error); return false }
        return true
    }

    /// First setup never replaces a shared key. Rotation has its own review.
    func ensureWorkbenchKey(from source: URL? = nil) async throws {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        try await saveWorkbenchKey(port: ServingRole.workbenchAPIDefaultPort, source: source)
    }

    private func saveWorkbenchKey(port: Int, source: URL?) async throws {
        let draft = try await draftWorkbenchKey(from: source)
        guard let created = draft.created else { return }
        var next = fleet
        next.frontDoor = FrontDoorSettings(port: port, apiKeySHA256: draft.digest)
        try next.validated()
        guard try commit(next, savingKey: created) else {
            throw WorkflowEvidenceError.invalid(lastError ?? "The Workbench key could not be saved.")
        }
    }

    /// Keep a new key in memory until the change that requested it is confirmed.
    private func draftWorkbenchKey(from source: URL? = nil) async throws -> (digest: String, created: String?) {
        if let existing = fleet.frontDoor {
            guard source == nil else { throw WorkflowEvidenceError.invalid("A Workbench key is already configured.") }
            return (existing.apiKeySHA256, nil)
        }
        let before = fleet
        let token = try await requestAPIKey(source)
        try Task.checkCancellation()
        guard fleet == before else { throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review the key again.") }
        return (EndpointCredentialStore.digest(token), token)
    }

    /// The key the launch plan needs: the pending key, or the saved one when the plan carries it (shared prefix cache).
    private func planKey(_ slot: EndpointSlot, pending: String?) throws -> String? {
        if let pending { return pending }
        guard slot.inferenceOptions.sharedPrefixCacheRequested, let digest = slot.apiKeySHA256 else { return nil }
        return try readAPIKey(digest)
    }

    /// Saves a key made by `draftWorkbenchKey` before committing, and removes it again if the commit fails.
    private func commit(_ candidate: EndpointFleetConfig, savingKey token: String?) throws -> Bool {
        if let token { try saveAPIKey(token) }
        guard commit(candidate) else {
            if let token { try? removeAPIKey(EndpointCredentialStore.digest(token)) }
            return false
        }
        return true
    }

    /// Commits a slot, and the Workbench API settings when its key was drafted in memory.
    private func commit(adding candidate: EndpointSlot, key draft: (digest: String, created: String?)?) throws -> Bool {
        var next = fleet
        if let index = next.slots.firstIndex(where: { $0.id == candidate.id }) { next.slots[index] = candidate }
        else { next.slots.append(candidate) }
        if let created = draft?.created {
            next.frontDoor = FrontDoorSettings(port: ServingRole.workbenchAPIDefaultPort, apiKeySHA256: EndpointCredentialStore.digest(created))
            try next.validated()
        }
        return try commit(next, savingKey: draft?.created)
    }

    /// Slots that keep their own key digest instead of the Workbench key.
    var slotsWithOwnKey: [EndpointSlot] {
        fleet.slots.filter { $0.apiKeySHA256 != nil && $0.apiKeySHA256 != fleet.frontDoor?.apiKeySHA256 }
    }

    /// Slots protected by the Workbench key, in restart order (ascending port).
    var protectedSlots: [EndpointSlot] {
        guard let digest = fleet.frontDoor?.apiKeySHA256 else { return [] }
        return fleet.slots.filter { $0.apiKeySHA256 == digest }.sorted { $0.port < $1.port }
    }

    private func keyInUse(_ digest: String) -> Bool {
        fleet.frontDoor?.apiKeySHA256 == digest || fleet.slots.contains { $0.apiKeySHA256 == digest }
    }

    /// The slot as saved with `digest`; a protected endpoint loads on request with its memory policy retained.
    private func authenticationCandidate(_ slot: EndpointSlot, digest: String?) -> EndpointSlot {
        var candidate = slot
        candidate.apiKeySHA256 = digest
        if digest != nil {
            let splash = effectiveSlot(slot).splashPresetName
            candidate.loadOnRequest = true
            candidate.overrides?.insert(.loadOnRequest)
            candidate.memoryPolicy = ServeLaunch.retainedMemoryPolicy(candidate.memoryPolicy ?? .automatic, jit: true, splashPresetName: splash)
            if splash != nil { candidate.overrides?.insert(.memoryPolicy) }
        }
        return candidate
    }

    private func authenticationPreviewHash(_ candidate: EndpointSlot, pendingKey: String? = nil) async throws -> String {
        let effective = effectiveSlot(candidate)
        return try await accelerationPreviewHash(effective, pendingKey: try planKey(effective, pending: pendingKey))
    }

    /// Lists the endpoints a batch protect restarts; nothing is saved.
    func previewProtectEndpoints(_ slots: [EndpointSlot]) async throws -> WorkbenchKeyProtectReview {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        guard let door = fleet.frontDoor else { throw WorkflowEvidenceError.invalid("Create the Workbench key first.") }
        guard !slots.isEmpty, slots.allSatisfy({ fleet.slots.contains($0) && $0.apiKeySHA256 != door.apiKeySHA256 }) else {
            throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review protection again.")
        }
        let live = try await statusProvider()
        var entries: [WorkbenchKeyProtectReview.Endpoint] = []
        for slot in slots.sorted(by: { $0.port < $1.port }) {
            let candidate = authenticationCandidate(slot, digest: door.apiKeySHA256)
            let hash = try await authenticationPreviewHash(candidate)
            guard !hash.isEmpty else { throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review protection again.") }
            let running = live.contains { $0.port == slot.port && $0.state?.lowercased() == "running" }
            entries.append(.init(slot: slot, previewHash: hash, restarts: running))
        }
        guard fleet.frontDoor == door, entries.allSatisfy({ fleet.slots.contains($0.slot) }) else {
            throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review protection again.")
        }
        return WorkbenchKeyProtectReview(workbenchDigest: door.apiKeySHA256, endpoints: entries)
    }

    /// Puts every reviewed endpoint on the Workbench key. Running ones stop through the idle gate and restart
    /// by ascending port; on any refusal nothing is saved. Previous own keys leave Keychain once unused.
    func confirmProtectEndpoints(_ review: WorkbenchKeyProtectReview) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        var next = fleet
        do {
            guard let door = fleet.frontDoor, door.apiKeySHA256 == review.workbenchDigest,
                  review.endpoints.allSatisfy({ fleet.slots.contains($0.slot) }) else {
                throw WorkflowEvidenceError.invalid("The Workbench key or its endpoints changed. Review protection again.")
            }
            for entry in review.endpoints {
                let candidate = authenticationCandidate(entry.slot, digest: review.workbenchDigest)
                let hash = try await authenticationPreviewHash(candidate)
                guard hash == entry.previewHash else { throw WorkflowEvidenceError.invalid("Launch plan changed. Review protection again.") }
                guard let stamped = stampedCandidate(candidate, hash: hash) else { return false }
                guard let index = next.slots.firstIndex(where: { $0.id == entry.slot.id }) else {
                    throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review protection again.")
                }
                next.slots[index] = stamped
            }
            guard fleet.frontDoor == door, review.endpoints.allSatisfy({ fleet.slots.contains($0.slot) }) else {
                throw WorkflowEvidenceError.invalid("The Workbench key or its endpoints changed. Review protection again.")
            }
            try next.validated()
        } catch { lastError = AppHost.render(error); return false }
        guard let failed = await stopCommitRestart(next, slots: review.endpoints.map(\.slot), savingKey: nil,
                                                    digest: review.workbenchDigest, purpose: "protecting endpoints") else { return false }
        guard failed.isEmpty else {
            lastError = "Endpoints were protected, but port \(failed.map(String.init).joined(separator: ", ")) did not restart. Previous keys stay in Keychain."
            return false
        }
        for old in Set(review.endpoints.compactMap(\.slot.apiKeySHA256)) where !keyInUse(old) {
            do { try removeAPIKey(old) }
            catch {
                lastError = "Endpoints were protected, but a previous unused key could not be removed from Keychain."
                return true
            }
        }
        lastError = nil
        return true
    }

    /// Moves all enabled unrouted slots onto the shared Workbench API key (with on-demand loading) and ensures the front door runs.
    @discardableResult
    func routeAllEndpointsThroughWorkbenchAPI() async -> Bool {
        do {
            if fleet.frontDoor == nil {
                try await ensureWorkbenchKey()
            }
            guard let door = fleet.frontDoor else {
                lastError = "Create the Workbench key first."
                return false
            }
            let unrouted = fleet.slots.filter { $0.enabled && $0.apiKeySHA256 != door.apiKeySHA256 }
            if !unrouted.isEmpty {
                let review = try await previewProtectEndpoints(unrouted)
                guard await confirmProtectEndpoints(review) else { return false }
            }
            if let restartWorkbenchAPI, !(await restartWorkbenchAPI(door)) {
                lastError = "The Workbench API did not restart on port \(door.port)."
                return false
            }
            await reconcile()
            lastError = nil
            return true
        } catch {
            lastError = AppHost.render(error)
            return false
        }
    }

    /// Stops the idle running servers of `slots`, saves `next`, then restarts them by ascending port and reads back
    /// that each runs on `digest`. Returns the ports that did not; nil (with `lastError`) when nothing was saved.
    private func stopCommitRestart(_ next: EndpointFleetConfig, slots: [EndpointSlot], savingKey token: String?,
                                   digest: String, purpose: String) async -> [Int]? {
        var running: [EndpointSlot] = []
        do {
            let live = try await statusProvider()
            running = slots.sorted { $0.port < $1.port }.filter { slot in live.contains { $0.port == slot.port && $0.state?.lowercased() == "running" } }
            try await stopIdleRunning(running, purpose: purpose)
        } catch {
            // Endpoints already stopped come back on their current key; nothing was saved.
            await restartSavedSlots(running)
            lastError = AppHost.render(error)
            return nil
        }
        do { guard try commit(next, savingKey: token) else { await restartSavedSlots(running); return nil } }
        catch { await restartSavedSlots(running); lastError = AppHost.render(error); return nil }
        var failed: [Int] = []
        for slot in running where fleet.slots.contains(where: { $0.id == slot.id && $0.enabled }) {
            await restartSavedSlots([slot])
            let live = (try? await statusProvider()) ?? []
            if !live.contains(where: { $0.port == slot.port && $0.state?.lowercased() == "running" && $0.apiKeySHA256 == digest }) {
                failed.append(slot.port)
            }
        }
        return failed
    }

    /// Protecting an endpoint uses the Workbench key digest; no per-endpoint key is created.
    func previewAuthentication(slot: EndpointSlot, required: Bool, allowRunning: Bool = false) async throws -> EndpointAuthenticationReview {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        if !allowRunning {
            try await requireStoppedForAuthentication(slot)
        }
        var digest: String?
        if required {
            guard let door = fleet.frontDoor else { throw WorkflowEvidenceError.invalid("Create the Workbench key first.") }
            digest = door.apiKeySHA256
        }
        let candidate = authenticationCandidate(slot, digest: digest)
        let hash = try await authenticationPreviewHash(candidate)
        guard fleet.slots.contains(slot), !hash.isEmpty else { throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review authentication again.") }
        return EndpointAuthenticationReview(
            slot: slot, keySHA256: candidate.apiKeySHA256, previewHash: hash,
            restartsRunningEndpoint: allowRunning && slot.enabled
        )
    }

    /// The candidate carrying its reviewed plan hash, or nil (with `lastError`) when it does not validate.
    private func stampedCandidate(_ candidate: EndpointSlot, hash: String) -> EndpointSlot? {
        var stamped = candidate
        let effective = effectiveSlot(candidate)
        stamped.accelerationPreviewHash = effective.inferenceOptions.requested ? hash : nil
        stamped.profilePreviewHash = effective.splashPresetName != nil || effective.servingProfile != nil ? hash : nil
        return validate(stamped, isNew: false) && validate(effective, isNew: false) ? stamped : nil
    }

    func confirmAuthentication(_ review: EndpointAuthenticationReview) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        do {
            if !review.restartsRunningEndpoint {
                try await requireStoppedForAuthentication(review.slot)
            }
            let candidate = authenticationCandidate(review.slot, digest: review.keySHA256)
            let hash = try await authenticationPreviewHash(candidate)
            guard hash == review.previewHash, fleet.slots.contains(review.slot) else {
                throw WorkflowEvidenceError.invalid("Launch plan changed. Review authentication again.")
            }
            if !review.restartsRunningEndpoint {
                try await requireStoppedForAuthentication(review.slot)
            }
            if let shared = review.keySHA256, fleet.frontDoor?.apiKeySHA256 != shared {
                throw WorkflowEvidenceError.invalid("The Workbench API key changed. Review authentication again.")
            }
            guard let stamped = stampedCandidate(candidate, hash: hash) else { return false }
            if review.restartsRunningEndpoint {
                let liveBefore = try await statusProvider()
                let wasRunning = liveBefore.contains { $0.port == review.slot.port && $0.state?.lowercased() == "running" }
                do {
                    if wasRunning {
                        try await stopIdleRunning([review.slot], purpose: "updating authentication")
                    } else if let mayStopSlot, !mayStopSlot(review.slot) {
                        throw WorkflowEvidenceError.invalid("Finish the operation using :\(review.slot.port) before updating authentication.")
                    }
                    guard try commit(adding: stamped, key: nil) else { return false }
                } catch {
                    if wasRunning { await restartSavedSlots([review.slot]) }
                    throw error
                }
                pendingUserServeBySlot.removeValue(forKey: stamped.id)
                slotAttemptTimestamps[stamped.id] = []
                await reconcile(userRequestedSlotID: stamped.id)
                let liveAfter = (try? await statusProvider()) ?? []
                guard liveAfter.contains(where: { $0.port == stamped.port && $0.state?.lowercased() == "running" }) else {
                    throw WorkflowEvidenceError.invalid("Authentication was saved, but :\(stamped.port) did not restart.")
                }
            } else {
                guard try commit(adding: stamped, key: nil) else { return false }
            }
            if let old = review.slot.apiKeySHA256, !keyInUse(old) {
                do { try removeAPIKey(old) }
                catch {
                    lastError = "Authentication was saved, but the previous unused key could not be removed from Keychain."
                    return true
                }
            }
            lastError = nil
            return true
        } catch { lastError = AppHost.render(error); return false }
    }

    /// Lists every endpoint on the Workbench key, then the Workbench API, in the order a reset restarts them.
    func resetWorkbenchKeyPreview() async throws -> WorkbenchKeyResetReview {
        guard beginUserOperation() else { throw WorkflowEvidenceError.invalid("Wait for the endpoint operation to finish.") }
        defer { activeUserOperations -= 1 }
        guard let door = fleet.frontDoor else { throw WorkflowEvidenceError.invalid("No Workbench key exists yet.") }
        let token = try await requestAPIKey(nil)
        try Task.checkCancellation()
        let digest = EndpointCredentialStore.digest(token)
        guard digest != door.apiKeySHA256 else { throw WorkflowEvidenceError.invalid("MLX Agent returned the existing key.") }
        var entries: [WorkbenchKeyResetReview.Endpoint] = []
        for slot in protectedSlots {
            var candidate = slot
            candidate.apiKeySHA256 = digest
            let hash = try await authenticationPreviewHash(candidate, pendingKey: token)
            guard !hash.isEmpty else { throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review the key reset again.") }
            entries.append(.init(slot: slot, previewHash: hash))
        }
        guard fleet.frontDoor == door, protectedSlots == entries.map(\.slot) else {
            throw WorkflowEvidenceError.invalid("Endpoint settings changed. Review the key reset again.")
        }
        return WorkbenchKeyResetReview(oldDigest: door.apiKeySHA256, newDigest: digest, token: token, workbenchAPIPort: door.port, endpoints: entries)
    }

    /// Saves the new key, restarts endpoints by ascending port, then the Workbench API. The old key leaves
    /// Keychain only after every restart succeeded; otherwise it stays and the failed ports are reported.
    func confirmWorkbenchKeyReset(_ review: WorkbenchKeyResetReview) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        guard EndpointCredentialStore.digest(review.token) == review.newDigest,
              let door = fleet.frontDoor, door.apiKeySHA256 == review.oldDigest,
              protectedSlots == review.endpoints.map(\.slot) else {
            lastError = "The Workbench key or its endpoints changed. Review the key reset again."
            return false
        }
        var next = fleet
        do {
            for entry in review.endpoints {
                var candidate = entry.slot
                candidate.apiKeySHA256 = review.newDigest
                guard try await authenticationPreviewHash(candidate, pendingKey: review.token) == entry.previewHash else {
                    throw WorkflowEvidenceError.invalid("Launch plan changed. Review the key reset again.")
                }
            }
            guard fleet.frontDoor == door, protectedSlots == review.endpoints.map(\.slot) else {
                throw WorkflowEvidenceError.invalid("The Workbench key or its endpoints changed. Review the key reset again.")
            }
            next.frontDoor = FrontDoorSettings(port: door.port, apiKeySHA256: review.newDigest)
            for entry in review.endpoints {
                guard let index = next.slots.firstIndex(where: { $0.id == entry.slot.id }) else { continue }
                next.slots[index].apiKeySHA256 = review.newDigest
                if next.slots[index].accelerationPreviewHash != nil { next.slots[index].accelerationPreviewHash = entry.previewHash }
                if next.slots[index].profilePreviewHash != nil { next.slots[index].profilePreviewHash = entry.previewHash }
            }
            try next.validated()
        } catch { lastError = AppHost.render(error); return false }
        guard var failed = await stopCommitRestart(next, slots: review.endpoints.map(\.slot), savingKey: review.token,
                                                    digest: review.newDigest, purpose: "resetting the Workbench key") else { return false }
        if let restart = restartWorkbenchAPI, !(await restart(FrontDoorSettings(port: door.port, apiKeySHA256: review.newDigest))) {
            failed.append(door.port)
        }
        guard failed.isEmpty else {
            lastError = "The Workbench key was reset, but port \(failed.map(String.init).joined(separator: ", ")) did not restart. The previous key stays in Keychain."
            return false
        }
        if !keyInUse(review.oldDigest) {
            do { try removeAPIKey(review.oldDigest) }
            catch {
                lastError = "The Workbench key was reset, but the previous key could not be removed from Keychain."
                return true
            }
        }
        lastError = nil
        return true
    }

    /// Starts the enabled slots again from the saved fleet, as a user-requested serve.
    private func restartSavedSlots(_ slots: [EndpointSlot]) async {
        for slot in slots where fleet.slots.contains(where: { $0.id == slot.id && $0.enabled }) {
            pendingUserServeBySlot.removeValue(forKey: slot.id)
            slotAttemptTimestamps[slot.id] = []
            await reconcile(userRequestedSlotID: slot.id)
        }
    }

    private func requireStoppedForAuthentication(_ slot: EndpointSlot) async throws {
        guard fleet.slots.contains(slot), !slot.enabled, pendingStops[slot.id] == nil else {
            throw WorkflowEvidenceError.invalid("Stop the endpoint before changing authentication or resetting its key.")
        }
        let servers = try await statusProvider()
        guard fleet.slots.contains(slot), !servers.contains(where: {
            $0.port == slot.port && ($0.state?.lowercased() == "running" || ($0.workerPid ?? 0) > 0 || ($0.activeRequests ?? 0) > 0)
        }) else {
            throw WorkflowEvidenceError.invalid("This port is still serving. Confirm it has stopped before changing authentication.")
        }
    }

    private func reviewTrainedAdapter(_ slot: EndpointSlot) async throws -> (hash: String, binding: TrainedAdapterBinding) {
        guard let receipt = slot.trainingReceipt, let launch = adapterLaunch else {
            throw WorkflowEvidenceError.invalid("Trained adapter serving is unavailable.")
        }
        let reviewed: (hash: String, binding: TrainedAdapterBinding)
        if slot.usesJIT || slot.apiKeySHA256 != nil {
            guard let preview = launch.jitPreview, launch.jitStart != nil else {
                throw WorkflowEvidenceError.invalid("Load-on-request serving for trained adapters is unavailable in this runtime.")
            }
            reviewed = try await preview(receipt, slot.modelPath, slot.port, slot.memoryPolicy, slot.apiKeySHA256)
        } else {
            reviewed = try await launch.preview(receipt, slot.modelPath, slot.port)
        }
        guard reviewed.binding.receiptPath == receipt, reviewed.binding.basePath == slot.modelPath,
              reviewed.binding.isValid, TrainedAdapterBinding.isHash(reviewed.hash) else {
            throw WorkflowEvidenceError.invalid("The training receipt no longer matches this endpoint. Review it again.")
        }
        return reviewed
    }

    private func accelerationPreviewHash(_ slot: EndpointSlot, pendingKey: String? = nil) async throws -> String {
        if slot.isTrainedAdapter { return try await reviewTrainedAdapter(slot).hash }
        let selected = try servingLifecycle(slot)
        if slot.inferenceOptions.sharedPrefixCacheRequested, let pendingKey {
            guard EndpointCredentialStore.digest(pendingKey) == slot.apiKeySHA256,
                  let preview = selected.jitPreviewWithKeyFile else {
                throw WorkflowEvidenceError.invalid("The shared prefix cache requires the reviewed endpoint key.")
            }
            let file = try EndpointCredentialStore.materializePrivateKeyFile(pendingKey)
            defer { if file.created { try? FileManager.default.removeItem(atPath: file.path) } }
            return try await preview(slot.modelPath, slot.port, slot.memoryPolicy, file.path)
        }
        if slot.usesJIT {
            guard let preview = selected.jitPreview else { throw WorkflowEvidenceError.invalid("JIT serving is unavailable in this runtime.") }
            return try await preview(slot.modelPath, slot.port, slot.memoryPolicy)
        }
        return try await selected.preview(slot.modelPath, slot.port)
    }

    /// Save desired policy before applying it to the receipt-owned gateway.
    /// Policy updates do not stop the endpoint or interrupt inference leases.
    func setSlotMemoryPolicy(id: UUID, _ policy: EndpointMemoryPolicy) async {
        guard !isUnloading, !reconcileInFlight, activeUserOperations == 0 else {
            lastError = "Serving is changing. Wait before changing memory management."
            return
        }
        guard let index = fleet.slots.firstIndex(where: { $0.id == id }), fleet.slots[index].usesJIT else { return }
        guard fleet.slots[index].splashPresetName == nil else {
            lastError = "Review a Splash preset to change this endpoint’s memory settings."; return
        }
        isUnloading = true
        defer { isUnloading = false }
        var saved = false
        do {
            let slot = fleet.slots[index]
            let current = try await statusProvider().first { $0.port == slot.port && $0.state?.lowercased() == "running" }
            if let current {
                guard current.matchesUnadaptedModel(slot.modelPath), current.jit == true,
                      let pid = current.pid, pid > 0 else {
                    throw WorkflowEvidenceError.invalid("Endpoint identity changed. Refresh before changing memory management.")
                }
                _ = try await confirmedAccelerationHash(current, slot: slot)
            }
            var candidate = fleet
            candidate.slots[index].memoryPolicy = policy
            candidate.slots[index].overrides?.insert(.memoryPolicy)
            guard commit(candidate) else { return }
            saved = true
            if let current, let pid = current.pid {
                guard let configure = lifecycle.configureMemory else {
                    throw WorkflowEvidenceError.invalid("Memory management is unavailable in this runtime.")
                }
                try await configure(slot.port, pid, policy)
                let readback = try await statusProvider()
                guard let fresh = readback.first(where: { $0.sameProcess(as: current) }), fresh.memoryPolicy == policy else {
                    throw WorkflowEvidenceError.invalid("The gateway did not report the reviewed policy. Refresh before another change.")
                }
                slotMemoryPolicies[id] = policy
            }
            lastError = nil
        } catch {
            lastError = "\(saved ? "Memory policy saved, but could not be applied" : "Could not save memory policy"): \(AppHost.render(error))"
        }
    }

    /// Persist disabled desired state before stopping an observed owned server.
    func stopObservedServer(_ expected: ServerInfo, stop: (ServerInfo) async throws -> Void) async -> Bool {
        guard !isUnloading, !reconcileInFlight, activeUserOperations == 0, let port = expected.port else {
            lastError = "Serving is changing. Wait for it to finish, then retry stop."
            return false
        }
        activeUserOperations += 1
        defer { activeUserOperations -= 1 }
        do {
            let current = try await statusProvider()
            guard current.contains(where: { $0.sameProcess(as: expected) && $0.state == "running" }) else {
                throw WorkflowEvidenceError.invalid("The serving process changed. Refresh before stopping it.")
            }
            var disabled = fleet
            for index in disabled.slots.indices where disabled.slots[index].port == port {
                disabled.slots[index].enabled = false
            }
            if disabled != fleet, !commit(disabled) { return false }
            for slot in disabled.slots where slot.port == port {
                pendingUserServeBySlot.removeValue(forKey: slot.id)
                setSlotState(.disabled, for: slot.id)
            }
            syncShim()
            try await stop(expected)
            let after = try await statusProvider()
            guard !after.contains(where: { $0.port == port && $0.state == "running" }) else {
                throw WorkflowEvidenceError.invalid("A server is still running on this port. Refresh before another action.")
            }
            lastError = nil
            return true
        } catch { lastError = AppHost.render(error); return false }
    }

    func unloadObservedServer(_ expected: ServerInfo, unload: (ServerInfo) async throws -> Void) async -> Bool {
        guard beginUserOperation() else { return false }
        defer { activeUserOperations -= 1 }
        do {
            let current = try await statusProvider()
            guard let server = current.first(where: { $0.sameProcess(as: expected) }), server.state == "running",
                  server.jit == true, server.activeRequests == 0 else {
                throw WorkflowEvidenceError.invalid("The model changed or has active requests. Refresh before unloading it.")
            }
            try await unload(expected)
            let after = try await statusProvider()
            guard after.contains(where: { $0.sameProcess(as: expected) && $0.modelState == "unloaded" }) else {
                throw WorkflowEvidenceError.invalid("Model unload could not be confirmed. Refresh serving status.")
            }
            for slot in fleet.slots where slot.port == expected.port { slotResidencies[slot.id] = "unloaded" }
            lastError = nil
            return true
        } catch { lastError = AppHost.render(error); return false }
    }

    /// Release a JIT worker while retaining its enabled gateway. Eager
    /// endpoints persist disabled desired state before their server stops.
    /// The agent's receipt/PID fence remains the authority for stopping it.
    func unloadServer(_ expected: ServerInfo) async -> Bool {
        guard !isUnloading, !reconcileInFlight, activeUserOperations == 0 else {
            lastError = "Serving is changing. Wait for it to finish, then retry unload."
            return false
        }
        guard let port = expected.port, expected.state?.lowercased() == "running" else {
            lastError = "This server is not running. Refresh serving status."
            return false
        }
        isUnloading = true
        defer { isUnloading = false; servingChanged?() }
        do {
            let current = try await statusProvider()
            guard let selected = current.first(where: { $0.sameProcess(as: expected) && $0.state?.lowercased() == "running" }) else {
                lastError = "The serving process changed. Refresh before unloading."
                return false
            }
            if selected.jit == true {
                guard let pid = selected.pid, let unload = lifecycle.unload else {
                    lastError = "JIT unload is unavailable for this runtime."
                    return false
                }
                guard (selected.activeRequests ?? 0) == 0 else {
                    lastError = "Finish active requests before unloading this model."
                    return false
                }
                try await unload(port, pid)
                let after = try await statusProvider()
                guard let alive = after.first(where: { $0.sameProcess(as: selected) }),
                      alive.state?.lowercased() == "running", alive.modelState == "unloaded" else {
                    lastError = "Model unload could not be confirmed; refresh serving status."
                    return false
                }
                lastError = nil
                return true
            }
            var disabled = fleet
            for index in disabled.slots.indices where disabled.slots[index].port == port {
                disabled.slots[index].enabled = false
            }
            // A failed save must leave the process and desired state intact.
            if disabled != fleet {
                guard commit(disabled) else { return false }
            }
            for slot in disabled.slots where slot.port == port {
                pendingUserServeBySlot.removeValue(forKey: slot.id)
                setSlotState(.disabled, for: slot.id)
            }
            syncShim()
            try await lifecycle.stop(port)
            let after = try await statusProvider()
            guard !after.contains(where: { $0.port == port && $0.state?.lowercased() == "running" }) else {
                lastError = "The server is still running. Automatic restart is disabled; retry unload."
                return false
            }
            lastError = nil
            return true
        } catch {
            lastError = "Could not unload the serving model: \(AppHost.render(error))"
            return false
        }
    }

    /// Diff desired state against authoritative serve status. Safe to call
    /// repeatedly; only acts when reality diverges from desired. One status
    /// fetch per pass, then each enabled slot reconciles independently.
    func reconcile() async {
        guard activeUserOperations == 0 else { return }
        await reconcile(userRequestedSlotID: nil)
    }

    func reconcile(userRequestedSlotID: UUID?) async {
        if let id = userRequestedSlotID,
           let slot = fleet.slots.first(where: { $0.id == id && $0.enabled && !$0.modelPath.isEmpty }) {
            pendingUserServeBySlot[id] = (slot.modelPath, slot.port)
        }
        guard !isUnloading else { return }
        if reconcileInFlight {
            if let id = userRequestedSlotID, !queuedUserReconcileIDs.contains(id) {
                queuedUserReconcileIDs.append(id)
            }
            return
        }
        if userRequestedSlotID == nil,
           !fleet.slots.contains(where: { $0.enabled && !$0.modelPath.isEmpty }),
           !needsIdleSlotOrShimUpdate {
            return
        }
        reconcileInFlight = true
        if userRequestedSlotID != nil, !isReconciling { isReconciling = true }
        defer {
            reconcileInFlight = false
            if isReconciling { isReconciling = false }
        }

        var nextTarget: UUID? = userRequestedSlotID
        while true {
            if nextTarget != nil, !isReconciling { isReconciling = true }
            await performReconcilePass(userRequestedSlotID: nextTarget)
            guard !isUnloading, !queuedUserReconcileIDs.isEmpty else { break }
            nextTarget = queuedUserReconcileIDs.removeFirst()
        }
        if userRequestedSlotID != nil { servingChanged?() }
    }

    private var needsIdleSlotOrShimUpdate: Bool {
        for slot in fleet.slots where pendingStops[slot.id] == nil {
            if slotStates[slot.id] != .disabled { return true }
        }
        if let pending = pendingStops.values.sorted(by: { $0.port < $1.port }).first {
            let expected = slotStates[pending.id] ?? .degraded(reason: "Server stop has not been confirmed.")
            if state != expected { return true }
        } else if state != .disabled || restartAttempts != 0 {
            return true
        }
        return false
    }

    private func setSlotState(_ next: EndpointState, for id: UUID) {
        if slotStates[id] != next { slotStates[id] = next }
    }

    private func setSlotResidency(_ next: String?, for id: UUID) {
        if slotResidencies[id] != next { slotResidencies[id] = next }
    }

    private func setSlotMemoryPolicy(_ next: EndpointMemoryPolicy?, for id: UUID) {
        if slotMemoryPolicies[id] != next { slotMemoryPolicies[id] = next }
    }

    private func setSlotLoadBlockedReason(_ next: String?, for id: UUID) {
        if slotLoadBlockedReasons[id] != next { slotLoadBlockedReasons[id] = next }
    }

    private func setSlotRestartAttempts(_ next: Int?, for id: UUID) {
        if slotRestartAttempts[id] != next { slotRestartAttempts[id] = next }
    }

    private func setSlotLastError(_ next: String?, for id: UUID) {
        if slotLastErrors[id] != next { slotLastErrors[id] = next }
    }

    private func setSlotLastLogPath(_ next: String?, for id: UUID) {
        if slotLastLogPaths[id] != next { slotLastLogPaths[id] = next }
    }

    private func performReconcilePass(userRequestedSlotID: UUID?) async {
        let enabledSlots = fleet.slots.filter { $0.enabled && !$0.modelPath.isEmpty }
        guard !enabledSlots.isEmpty else {
            for slot in fleet.slots where pendingStops[slot.id] == nil { setSlotState(.disabled, for: slot.id) }
            syncShim()
            return
        }
        let snapshot: ServingEngineSnapshot
        do {
            if let reconcileStatus {
                snapshot = try await reconcileStatus(userRequestedSlotID != nil)
            } else {
                snapshot = ServingEngineSnapshot(servers: try await statusProvider())
            }
            if pendingStops.isEmpty, let pollError = lastReconcileError {
                lastReconcileError = nil
                if lastError == pollError { lastError = nil }
            }
        } catch {
            // Status is the authority; when it is unavailable, preserve the
            // last known state instead of guessing (mirrors the workflow
            // coordinator's rule).
            let message = "Serve status unavailable: \(AppHost.render(error))"
            lastReconcileError = message
            if lastError != message { lastError = message }
            if let userRequestedSlotID {
                pendingUserServeBySlot.removeValue(forKey: userRequestedSlotID)
            } else {
                let queued = Set(queuedUserReconcileIDs)
                pendingUserServeBySlot = pendingUserServeBySlot.filter { queued.contains($0.key) }
            }
            return
        }

        let targetSlots = enabledSlots.filter { slot in
            if let userRequestedSlotID, slot.id != userRequestedSlotID { return false }
            return fleet.slots.contains(slot)
        }
        if let problem = managedReceiptsDirectory.flatMap(snapshot.problem(reading:)) {
            let message = "Serving status unavailable: \(problem)"
            if lastError != message { lastError = message }
            for slot in targetSlots where pendingStops[slot.id] == nil {
                setSlotState(.statusUnavailable(reason: message), for: slot.id)
            }
            syncShim()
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
                setSlotLastLogPath(logPath, for: slot.id)
            }
            if active[slot.port]?.isEmpty ?? true,
               let errorText = matchingReceipts.compactMap(\.lastError).first(where: { !$0.isEmpty }) {
                setSlotLastError(errorText, for: slot.id)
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
        syncShim()
    }

    private func isManagedReceipt(_ server: ServerInfo) -> Bool {
        guard let managedReceiptsDirectory, let dir = server.receiptsDirectory else { return false }
        return URL(fileURLWithPath: dir).standardizedFileURL.path == managedReceiptsDirectory
    }

    private func staleManagedJITReceipts(for slot: EndpointSlot, in servers: [ServerInfo], activePorts: Set<Int>) -> [ServerInfo] {
        var seenPorts = Set<Int>()
        var result: [ServerInfo] = []
        for server in servers {
            guard server.state?.lowercased() == "stopped",
                  server.jit == true,
                  let port = server.port,
                  !activePorts.contains(port),
                  isManagedReceipt(server),
                  !fleet.slots.contains(where: { $0.id != slot.id && $0.port == port && $0.enabled }),
                  port == slot.port || (!slot.isTrainedAdapter && server.matchesUnadaptedModel(slot.modelPath)),
                  seenPorts.insert(port).inserted else { continue }
            result.append(server)
        }
        return result
    }

    private func cleanupStaleManagedJITReceipts(_ receipts: [ServerInfo]) async throws {
        guard !receipts.isEmpty else { return }
        guard let stop = lifecycle.stopStaleReceipt else {
            throw WorkflowEvidenceError.invalid("Identity-checked stale receipt cleanup is unavailable.")
        }
        for receipt in receipts {
            do {
                try await stop(receipt)
            } catch let error as BridgeError where error.code == "receipt_not_found" {
                continue
            }
        }
    }

    private func reconcileSlot(_ stored: EndpointSlot, observed: [ServerInfo], staleReceipts: [ServerInfo] = []) async {
        guard pendingStops[stored.id] == nil, fleet.slots.contains(stored) else { return }
        let slot = effectiveSlot(stored)
        if let profile = slot.servingProfile, !profile.isValid || profile.modelPath != slot.modelPath || !ServeLaunch.profileAllows(accelerationRequested: slot.inferenceOptions.accelerationRequested, thinkingOff: slot.inferenceOptions.thinkingOff, sharedPrefixCacheRequested: slot.inferenceOptions.sharedPrefixCacheRequested) {
            setSlotState(.degraded(reason: "The endpoint serving profile is invalid."), for: slot.id); return
        }
        if let ours = observed.first {
            guard observed.count == 1, ours.state?.lowercased() == "running" else {
                setSlotState(.statusUnavailable(reason: "The process on port \(slot.port) could not be identified."), for: slot.id)
                return
            }
            if let managedReceiptsDirectory,
               ours.receiptsDirectory.map({ URL(fileURLWithPath: $0).standardizedFileURL.path }) != managedReceiptsDirectory {
                setSlotState(.degraded(reason: "Port \(slot.port) belongs to another serving location."), for: slot.id)
                return
            }
            guard ours.apiKeySHA256 == slot.apiKeySHA256 else {
                setSlotState(.degraded(reason: "Endpoint authentication differs from its configuration. Stop it and review authentication before restarting."), for: slot.id)
                return
            }
            if slot.isTrainedAdapter {
                guard ours.matchesModel(of: slot) else {
                    pendingUserServeBySlot.removeValue(forKey: slot.id)
                    let name = ours.modelIdentity.isEmpty ? "unknown" : URL(fileURLWithPath: ours.modelIdentity).lastPathComponent
                    setSlotState(.modelMismatch(servedModel: ours.adapterSummary.map { name + " · " + $0 } ?? name, port: slot.port), for: slot.id)
                    return
                }
                setSlotResidency(ours.residencySummary, for: slot.id)
                setSlotMemoryPolicy(ours.memoryPolicy, for: slot.id)
                setSlotLoadBlockedReason(ours.loadBlockedReason, for: slot.id)
                guard (ours.jit == true) == slot.usesJIT else {
                    setSlotState(.degraded(reason: "Endpoint load mode differs. Disable and enable it to apply the selected mode."), for: slot.id)
                    return
                }
                if let expectedRuntime = slot.runtime, !expectedRuntime.isEmpty, expectedRuntime != "auto",
                   ours.runtime != expectedRuntime {
                    setSlotState(.degraded(reason: "Running runtime (\(ours.runtime ?? "unknown")) differs from \(expectedRuntime). Restart this endpoint to switch."), for: slot.id)
                    return
                }
                if slot.usesJIT, let policy = slot.memoryPolicy, ours.memoryPolicy != policy {
                    if !isReconciling { isReconciling = true }
                    do {
                        guard let configure = lifecycle.configureMemory, let pid = ours.pid, pid > 0 else {
                            throw WorkflowEvidenceError.invalid("Memory management is unavailable in this runtime.")
                        }
                        try await configure(slot.port, pid, policy)
                        setSlotMemoryPolicy(policy, for: slot.id)
                    } catch {
                        setSlotState(.degraded(reason: "Could not apply memory policy: \(AppHost.render(error))"), for: slot.id)
                        return
                    }
                }
                setSlotLastError(ours.modelState == "failed" ? ours.lastError : nil, for: slot.id)
                setSlotState(.running(modelPath: slot.modelPath, port: slot.port), for: slot.id)
                recordIntentionalServe(slot)
                return
            }
            if ours.matchesUnadaptedModel(slot.modelPath) {
                do {
                    if let hash = try await confirmedAccelerationHash(ours, slot: slot), hash != slot.accelerationPreviewHash {
                        guard fleet.slots.contains(stored), let index = fleet.slots.firstIndex(where: { $0.id == slot.id }) else { return }
                        if !isReconciling { isReconciling = true }
                        var candidate = fleet
                        candidate.slots[index].accelerationPreviewHash = hash
                        guard commit(candidate) else {
                            throw WorkflowEvidenceError.invalid(persistenceError ?? "Endpoint receipt identity could not be saved.")
                        }
                    }
                } catch {
                    setSlotState(.degraded(reason: AppHost.render(error)), for: slot.id)
                    return
                }
                if (slot.servingProfile != nil || slot.splashPresetName != nil) && !ServingProfile.matchesReceipt(ours, previewHash: slot.profilePreviewHash) {
                    setSlotState(.degraded(reason: "The running endpoint does not match the confirmed serving profile. Re-enable the profile."), for: slot.id); return
                }
                setSlotResidency(ours.residencySummary, for: slot.id)
                setSlotMemoryPolicy(ours.memoryPolicy, for: slot.id)
                setSlotLoadBlockedReason(ours.loadBlockedReason, for: slot.id)
                guard (ours.jit == true) == slot.usesJIT else {
                    setSlotState(.degraded(reason: "Endpoint load mode differs. Disable and enable it to apply the selected mode."), for: slot.id)
                    return
                }
                if let expectedRuntime = slot.runtime, !expectedRuntime.isEmpty, expectedRuntime != "auto",
                   ours.runtime != expectedRuntime {
                    setSlotState(.degraded(reason: "Running runtime (\(ours.runtime ?? "unknown")) differs from \(expectedRuntime). Restart this endpoint to switch."), for: slot.id)
                    return
                }
                if slot.usesJIT, let policy = slot.memoryPolicy, ours.memoryPolicy != policy {
                    if !isReconciling { isReconciling = true }
                    do {
                        guard let configure = lifecycle.configureMemory, let pid = ours.pid, pid > 0 else {
                            throw WorkflowEvidenceError.invalid("Memory management is unavailable in this runtime.")
                        }
                        try await configure(slot.port, pid, policy)
                        setSlotMemoryPolicy(policy, for: slot.id)
                    } catch {
                        setSlotState(.degraded(reason: "Could not apply memory policy: \(AppHost.render(error))"), for: slot.id)
                        return
                    }
                }
                setSlotLastError(ours.modelState == "failed" ? ours.lastError : nil, for: slot.id)
                setSlotState(.running(modelPath: slot.modelPath, port: slot.port), for: slot.id)
                recordIntentionalServe(slot)
            } else {
                pendingUserServeBySlot.removeValue(forKey: slot.id)
                let name = ours.modelIdentity.isEmpty ? "unknown" : URL(fileURLWithPath: ours.modelIdentity).lastPathComponent
                setSlotState(.modelMismatch(
                    servedModel: ours.adapterSummary.map { name + " · " + $0 } ?? name,
                    port: slot.port
                ), for: slot.id)
            }
            return
        }

        // Desired but not running: restart, with a per-slot crash-loop guard.
        let cutoff = now().addingTimeInterval(-restartWindow)
        var attempts = (slotAttemptTimestamps[slot.id] ?? []).filter { $0 > cutoff }
        if let latest = attempts.last, now().timeIntervalSince(latest) < Self.startGrace {
            switch slotStates[slot.id] {
            case .waitingForServer, .statusUnavailable, .degraded: return
            default: break
            }
        }
        guard attempts.count < maxRestarts else {
            pendingUserServeBySlot.removeValue(forKey: slot.id)
            slotAttemptTimestamps[slot.id] = attempts
            let summary = "server failed to stay up (\(maxRestarts) restarts in \(Int(restartWindow / 60)) min)"
            let reason = slotLastErrors[slot.id].flatMap { $0.isEmpty ? nil : "\(summary) — \($0)" } ?? summary
            setSlotState(.degraded(reason: reason), for: slot.id)
            return
        }

        if !isReconciling { isReconciling = true }
        setSlotState(.starting, for: slot.id)
        setSlotResidency(nil, for: slot.id)
        setSlotMemoryPolicy(nil, for: slot.id)
        setSlotLoadBlockedReason(nil, for: slot.id)
        attempts.append(now())
        slotAttemptTimestamps[slot.id] = attempts
        setSlotRestartAttempts(attempts.count, for: slot.id)
        var activeStored = stored
        var activeSlot = slot
        var reassignedOnPortConflict = false
        while true {
            do {
                if activeSlot.isTrainedAdapter {
                    guard let receipt = activeSlot.trainingReceipt, let launch = adapterLaunch else {
                        throw WorkflowEvidenceError.invalid("Trained adapter serving is unavailable.")
                    }
                    let reviewed = try await reviewTrainedAdapter(activeSlot)
                    guard fleet.slots.contains(activeStored) else {
                        throw WorkflowEvidenceError.invalid("The trained adapter endpoint changed. Review it again.")
                    }
                    if !staleReceipts.isEmpty { try await cleanupStaleManagedJITReceipts(staleReceipts) }
                    if activeSlot.usesJIT || activeSlot.apiKeySHA256 != nil {
                        guard let start = launch.jitStart else {
                            throw WorkflowEvidenceError.invalid("Load-on-request serving for trained adapters is unavailable in this runtime.")
                        }
                        try await start(receipt, activeSlot.port, reviewed.hash, activeSlot.memoryPolicy, activeSlot.apiKeySHA256)
                    } else {
                        try await launch.start(receipt, activeSlot.port, reviewed.hash)
                    }
                    setSlotState(.waitingForServer, for: activeSlot.id)
                    return
                }
                if activeStored.overrides != nil { try EndpointFleetConfig(slots: [activeSlot], installedAtLogin: false).validated() }
                let lifecycle = try servingLifecycle(activeSlot)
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
                guard fleet.slots.contains(activeStored) else { return }
                if activeSlot.splashPresetName != nil, let reviewed = activeSlot.profilePreviewHash, reviewed != hash {
                    throw WorkflowEvidenceError.invalid("The Splash preset changed. Review it before restarting.")
                }
                if (activeSlot.servingProfile != nil || activeSlot.splashPresetName != nil),
                   let index = fleet.slots.firstIndex(where: { $0.id == activeSlot.id }) {
                    var candidate = fleet
                    candidate.slots[index].profilePreviewHash = hash
                    guard commit(candidate) else {
                        setSlotState(.degraded(reason: persistenceError ?? "Endpoint settings could not be saved."), for: activeSlot.id)
                        return
                    }
                }
                if activeSlot.inferenceOptions.requested,
                   let index = fleet.slots.firstIndex(where: { $0.id == activeSlot.id }) {
                    var candidate = fleet
                    candidate.slots[index].accelerationPreviewHash = hash
                    guard commit(candidate) else {
                        setSlotState(.degraded(reason: persistenceError ?? "Endpoint settings could not be saved."), for: activeSlot.id)
                        return
                    }
                }
                if !staleReceipts.isEmpty { try await cleanupStaleManagedJITReceipts(staleReceipts) }
                try await start(activeSlot.modelPath, activeSlot.port, hash)
                setSlotState(.waitingForServer, for: activeSlot.id)
                return
            } catch {
                if !reassignedOnPortConflict,
                   Self.isPortInUseError(error),
                   activeSlot.splashPresetName == nil,
                   !activeSlot.isTrainedAdapter,
                   let index = fleet.slots.firstIndex(where: { $0.id == activeSlot.id }) {
                    reassignedOnPortConflict = true
                    let extraPorts = Set([activeSlot.port] + observed.compactMap(\.port))
                    let replacement = await allocateFreeInternalPort(avoiding: extraPorts)
                    if replacement != activeSlot.port {
                        var candidate = fleet
                        candidate.slots[index].port = replacement
                        candidate.slots[index].profilePreviewHash = nil
                        candidate.slots[index].accelerationPreviewHash = nil
                        if validate(candidate.slots[index], isNew: false), commit(candidate) {
                            setSlotLastError(nil, for: activeSlot.id)
                            activeStored = candidate.slots[index]
                            activeSlot = effectiveSlot(activeStored)
                            continue
                        }
                    }
                }
                pendingUserServeBySlot.removeValue(forKey: activeSlot.id)
                let message = AppHost.render(error)
                setSlotLastError(message, for: activeSlot.id)
                setSlotState(.degraded(reason: message), for: activeSlot.id)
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
        guard let intent = pendingUserServeBySlot[slot.id], intent.modelPath == slot.modelPath, intent.port == slot.port,
              fleet.slots.contains(where: { $0.id == slot.id && $0.enabled && $0.modelPath == slot.modelPath && $0.port == slot.port }) else { return }
        pendingUserServeBySlot.removeValue(forKey: slot.id)
        onUserServeStarted?(slot.modelPath)
    }

    // MARK: - Monitoring

    private(set) var isMonitoring = false

    /// Reconciles once now, then on every tick of `clock`. Idempotent.
    func startMonitoring(on clock: LiveStateClock) async {
        guard !isMonitoring else { return }
        isMonitoring = true
        clock.addConsumer { [weak self] in
            if self?.isMonitoring == true { await self?.reconcile() }
        }
        await reconcile()
    }

    func stopMonitoring() { isMonitoring = false }

    // MARK: - Internals

    /// Record whether the login LaunchAgent is installed (installed/removed
    /// via LaunchAgentManager from the Serve tab).
    func markLoginItemInstalled(_ installed: Bool) {
        // This synchronous metadata edit preserves slot identities during an in-flight stop.
        var candidate = fleet
        candidate.installedAtLogin = installed
        _ = commit(candidate)
    }

    private func passesGate(modelPath: String, allowUnverified: Bool, action: String) -> Bool {
        guard !modelPath.isEmpty else {
            lastError = "Choose a model before enabling the endpoint."
            return false
        }
        if !allowUnverified, let isVerified, !isVerified(modelPath) {
            lastError = action == "swap"
                ? "This model is not verified. Run verification first, or swap anyway."
                : "This model is not verified. Run verification from its details page, or enable anyway."
            return false
        }
        return true
    }

    /// Fleet-invariant check ahead of mutation; sets `lastError` on failure.
    private func validate(_ candidate: EndpointSlot, isNew: Bool) -> Bool {
        if isNew, fleet.slots.count >= EndpointFleetConfig.maxSlots {
            lastError = EndpointFleetValidation.tooManySlots(fleet.slots.count + 1).localizedDescription
            return false
        }
        do {
            var proposed = fleet.slots.filter { $0.id != candidate.id }
            proposed.append(candidate)
            try EndpointFleetConfig(slots: proposed, installedAtLogin: fleet.installedAtLogin, frontDoor: fleet.frontDoor).validated()
            return true
        } catch {
            lastError = AppHost.render(error)
            return false
        }
    }

    private func beginUserOperation() -> Bool {
        guard !isChanging, !reconcileInFlight else {
            lastError = "Serving is changing. Wait for the current operation to finish."
            return false
        }
        activeUserOperations += 1
        return true
    }

    private func commit(replacing slot: EndpointSlot) -> Bool {
        var candidate = fleet
        if let index = candidate.slots.firstIndex(where: { $0.id == slot.id }) { candidate.slots[index] = slot }
        else { candidate.slots.append(slot) }
        return commit(candidate)
    }

    private func loadPersistedFleet() -> EndpointFleetLoad {
        let fleetStamp = FleetFileStamp.capture(at: fleetStore.fleetStore.url)
        let legacyStamp = FleetFileStamp.capture(at: fleetStore.legacyStore.url)
        if let cached = cachedFleetLoad,
           cached.fleetStamp == fleetStamp,
           cached.legacyStamp == legacyStamp {
            return cached.load
        }
        let loaded = fleetStore.load()
        cachedFleetLoad = (
            FleetFileStamp.capture(at: fleetStore.fleetStore.url),
            FleetFileStamp.capture(at: fleetStore.legacyStore.url),
            loaded
        )
        return loaded
    }

    /// Publish desired state only after the durable configuration accepts it.
    private func commit(_ candidate: EndpointFleetConfig) -> Bool {
        for slot in fleet.slots where slot.removalStopPending == true {
            if let proposed = candidate.slots.first(where: { $0.id == slot.id }), proposed != slot {
                lastError = "Retry the pending server removal before changing this endpoint."
                return false
            }
        }
        do {
            let saved = loadPersistedFleet()
            guard saved.problem == nil, saved.config == fleet else {
                throw WorkflowEvidenceError.invalid("Saved endpoint settings changed or are unavailable. Reopen Workbench before editing them.")
            }
            try fleetStore.save(candidate)
            fleet = candidate
            persistenceError = nil
            lastError = nil
            cachedFleetLoad = (
                FleetFileStamp.capture(at: fleetStore.fleetStore.url),
                FleetFileStamp.capture(at: fleetStore.legacyStore.url),
                EndpointFleetLoad(config: candidate, problem: nil)
            )
            return true
        } catch {
            cachedFleetLoad = nil
            persistenceError = "Endpoint fleet could not be saved: \(AppHost.render(error))"
            lastError = persistenceError
            return false
        }
    }

    /// Keep the legacy single-slot published surface in sync with slot 0.
    private func syncShim() {
        let nextState: EndpointState
        let nextRestartAttempts: Int
        if let pending = pendingStops.values.sorted(by: { $0.port < $1.port }).first {
            nextState = slotStates[pending.id] ?? .degraded(reason: "Server stop has not been confirmed.")
            nextRestartAttempts = restartAttempts
        } else if let first = fleet.slots.first, first.enabled, !first.modelPath.isEmpty {
            nextState = slotStates[first.id] ?? state
            nextRestartAttempts = slotRestartAttempts[first.id] ?? 0
        } else {
            nextState = .disabled
            nextRestartAttempts = 0
        }
        if state != nextState { state = nextState }
        if restartAttempts != nextRestartAttempts { restartAttempts = nextRestartAttempts }
    }

    private func stopServing(_ slot: EndpointSlot) async -> Bool {
        do {
            let servers = try await statusProvider()
            if let current = servers.first(where: { $0.state?.lowercased() == "running" && $0.port == slot.port }) {
                let matches: Bool
                if slot.isTrainedAdapter {
                    matches = current.matchesModel(of: slot)
                } else if slot.servingProfile != nil || slot.splashPresetName != nil {
                    matches = ServingProfile.matchesReceipt(current, previewHash: slot.profilePreviewHash)
                } else {
                    matches = current.matchesUnadaptedModel(slot.modelPath)
                    if matches { _ = try await confirmedAccelerationHash(current, slot: slot) }
                }
                guard matches else {
                    throw WorkflowEvidenceError.invalid("A different model is running on port \(slot.port). Refresh before stopping it.")
                }
                if let stop = lifecycle.stopObserved { try await stop(current) }
                else { try await lifecycle.stop(slot.port) }
                let after = try await statusProvider()
                guard !after.contains(where: { $0.state?.lowercased() == "running" && $0.port == slot.port }) else {
                    throw WorkflowEvidenceError.invalid("The server is still running on port \(slot.port).")
                }
            } else if let stale = servers.first(where: {
                $0.state?.lowercased() == "stopped" && $0.jit == true && $0.port == slot.port
                    && isManagedReceipt($0) && $0.matchesModel(of: slot)
            }) {
                try await cleanupStaleManagedJITReceipts([stale])
            }
            pendingStops.removeValue(forKey: slot.id)
            setSlotState(.disabled, for: slot.id)
            return true
        } catch {
            pendingStops[slot.id] = slot
            let reason = "Server stop could not be confirmed on port \(slot.port): \(AppHost.render(error))"
            setSlotState(.degraded(reason: reason), for: slot.id)
            lastError = reason
            return false
        }
    }

    private func confirmedAccelerationHash(_ server: ServerInfo, slot: EndpointSlot) async throws -> String? {
        guard server.matchesAcceleration(slot.inferenceOptions) else {
            throw WorkflowEvidenceError.invalid("The running endpoint does not match its saved acceleration settings. Stop it and enable the endpoint again.")
        }
        guard slot.inferenceOptions.requested else { return nil }
        if let hash = slot.accelerationPreviewHash,
           ServingProfile.matchesReceipt(server, previewHash: hash, startedAt: server.startedAt) { return hash }
        // A reinstalled login command can launch a new, equally configured receipt
        // after policy or runtime updates. Require its exact fresh plan before adoption.
        let hash = try await accelerationPreviewHash(slot)
        guard !hash.isEmpty, ServingProfile.matchesReceipt(server, previewHash: hash, startedAt: server.startedAt) else {
            throw WorkflowEvidenceError.invalid("The running endpoint does not match the current launch preview. Stop it and enable the endpoint again.")
        }
        return hash
    }
}
