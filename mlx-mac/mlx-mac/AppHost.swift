import AppKit
import Combine
import Foundation
import Observation

// MARK: - AppHost

@MainActor
@Observable
class AppHost {
    private var conversionStatusReadOwner = false
    @ObservationIgnored private var conversionMonitoring: AnyCancellable?
    @ObservationIgnored private var conversionPoll: Task<Void, Never>?
    @ObservationIgnored private var frontDoorSyncMonitoring: AnyCancellable?
    @ObservationIgnored private var frontDoorFleetMonitoring: AnyCancellable?
    private(set) var conversionStatusError: String?

    var config: Config = Config.defaults(ggufRoots: [])
    var agentHealth: AgentHealth = .notConfigured
    var runtimeReport: RuntimeReport
    private(set) var isCheckingRuntime = false
    var discoveredRoots: [String] = []
    var vendorAgentPath: String = ""
    var configPath: String = ""
    var isScanning = false
    @ObservationIgnored private var rescanRequested = false
    var scanResult: ScanResult?
    private(set) var scanError: String?
    var librarySnapshot: LibrarySnapshot? {
        get { publishedLibrary }
        set {
            HFRepoID.forgetResolvedPaths()
            publishLibrary(newValue, index: LibraryModelIndex(models: newValue?.models ?? []))
        }
    }
    private var publishedLibrary: LibrarySnapshot?
    /// Setup guidance is scoped to one review and the scan requested by it.
    var setupScanVersion: UInt64?

    func scanAfterSetup() {
        setupScanVersion = librarySnapshotVersion
        requestRescan()
    }

    @ObservationIgnored private(set) var libraryRefreshTiming: LibraryRefreshTiming?

    func recordLibraryDraw(version: UInt64) {
        guard version == librarySnapshotVersion, let timing = libraryRefreshTiming else { return }
        timing.mark(.drawn)
        libraryRefreshTiming = nil
    }

    func beginLibraryRefreshTimingForTesting() {
        libraryRefreshTiming = LibraryRefreshTiming.testing()
    }

    private(set) var librarySnapshotVersion: UInt64 = 0
    private(set) var libraryIndex = LibraryModelIndex(models: [])

    private func publishLibrary(_ snapshot: LibrarySnapshot?, index: LibraryModelIndex,
                                timing: LibraryRefreshTiming? = nil) {
        libraryRefreshTiming?.mark(.cancelled)
        libraryRefreshTiming = timing
        libraryIndex = index
        librarySnapshotVersion &+= 1
        publishedLibrary = snapshot
        timing?.mark(.published)
    }
    /// The effective roots `librarySnapshot` was scanned from; nil until a scan succeeds.
    var scannedRoots: ScanRoots?
    var catalog: CatalogState {
        didSet { catalogVersion &+= 1 }
    }
    @ObservationIgnored private var catalogVersion: UInt64 = 0
    var isRefreshingCatalog = false
    var selectedModelPath: String?
    /// Cross-tab requests, applied by their destination route while it is active.
    var handoffs = RouteHandoffs()
    var benchmarkResults: [RecommendationBenchmarkResult] = [] {
        didSet { benchmarkResultsVersion &+= 1 }
    }
    @ObservationIgnored private var benchmarkResultsVersion: UInt64 = 0
    var recommendationPreferences: RecommendationPreferences = .defaults {
        didSet { recommendationPreferencesVersion &+= 1 }
    }
    @ObservationIgnored private var recommendationPreferencesVersion: UInt64 = 0
    @ObservationIgnored private var recommendationsCache: (key: RecommendationsCacheKey, byUseCase: [UseCase: [Recommendation]])?
    @ObservationIgnored private(set) var recommendationComputationsByUseCase: [UseCase: Int] = [:]
    @ObservationIgnored private(set) var recommendationComputationCount = 0
    @ObservationIgnored private var occupancyCache: (key: OccupancyCacheKey, value: ModelOccupancy)?
    var hardwareProfile: HardwareProfile
    var lastError: String?
    var modelWorkflow: ModelWorkflowCoordinator
    /// Conversion Quality Gate. Attached to the workflow by the app entry
    /// point via `verification.attach(to: modelWorkflow)`.
    let verification: VerificationCoordinator
    /// Measured Comparisons (prompt-set replay across variants).
    let comparison: ComparisonCoordinator
    let modelHosts: ModelHostsCoordinator
    let servingInventory: ServingInventoryCoordinator
    let hostedComparison: HostedComparisonCoordinator
    var compareHostedModels = false
    var hostedComparisonTargets: [HostedComparisonTarget] = []
    let servingProfiles: ServingProfileCoordinator
    let lab: LabCoordinator
    /// Cross-client wiring transactions (premium spec 02).
    let wiring: WiringCoordinator
    /// Always-on endpoint supervisor (premium spec 06).
    let endpoint: EndpointSupervisor
    let resources: SystemResourceMonitor
    /// Shared serving-discovery tick; see `LiveStateClock`.
    let liveClock: LiveStateClock
    @ObservationIgnored private var occlusionObserver: NSObjectProtocol?
    /// Usage evidence per model path (premium spec 04).
    let usage: UsageTracker
    let workflowEvidence: WorkflowEvidenceStore
    /// Disk Pressure Advisor apply surface (premium spec 04).
    let reclaim: ReclaimCoordinator
    let modelPurposes: ModelPurposeStore
    /// Watch & regression alerts (premium spec 08).
    let watch: WatchCoordinator
    /// Guided runtime setup (make install runner). Only actionable when a
    /// checkout is known; see WorkbenchPython.repoRoot().
    let runtimeInstaller: RuntimeInstaller
    /// Hugging Face intake sheet state (verdict, backend install, downloads).
    let intake: IntakeCoordinator
    let managedModels: ManagedModelInstallStore
    let managedModelRecordsCoordinator: ManagedModelRecordsCoordinator
    var managedModelRecords: [ManagedModelInstall] { managedModelRecordsCoordinator.records }
    let modelUpdates = ModelUpdateCoordinator(api: .unavailable)
    let modelUpdateCaptures = ModelUpdateCaptures()
    let trainedAdapters: TrainedAdapterServingCoordinator
    /// First-launch setup assistant state (persisted once completed).
    let setup: SetupCoordinator
    /// In-app updates (official tags or beta/main) for checkout-run installs.
    let updater: UpdateCoordinator

    let api: WorkbenchAPI
    let useWorkspace: UseWorkspaceCoordinator
    let servedTasks: ServedTaskSessions
    let inferenceTasks: InferenceTaskCoordinator
    let endpointTest: EndpointTestCoordinator
    let tailnetSharing: TailnetSharingCoordinator
    let frontDoor: FrontDoorCoordinator

    private let configModule: ConfigModule
    private let cli: CLIProcess
    private let catalogStore: CatalogStore
    private let catalogClient: any CatalogRefreshing
    private let catalogTTL: TimeInterval
    private let preferencesStore: JSONStore<RecommendationPreferences>
    private let now: @Sendable () -> Date
    private let scanOperation: @Sendable ([String], [String], Bool, Int?, Bool, [String]) async throws -> ScanResult
    private let libraryBuildOperation: @Sendable (ScanResult, HardwareProfile, Date) -> LibrarySnapshot
    private let runtimeProbe: (@Sendable () -> RuntimeReport)?
    @ObservationIgnored private var isSavingConfig = false
    private var runtimeCheckGeneration = UUID()
    private var runtimeCheckTask: Task<Void, Never>?
    private let runtimeCheckQueue = DispatchQueue(label: "runtime-checks", qos: .utility)
    @ObservationIgnored private var catalogLoadTask: Task<Void, Never>?

    init(
        configModule: ConfigModule = ConfigModule(),
        cli: CLIProcess = CLIProcess(),
        catalogStore: CatalogStore = CatalogStore(),
        catalogClient: any CatalogRefreshing = CatalogClient(),
        catalogTTL: TimeInterval = CatalogFreshness.metadataTTL,
        config: Config? = nil,
        discoveredRoots: [String]? = nil,
        vendorAgentPath: String? = nil,
        configPath: String? = nil,
        agentHealth: AgentHealth? = nil,
        runtimeReport: RuntimeReport? = nil,
        hardwareProfile: HardwareProfile = HardwareProfile.current(),
        now: @escaping @Sendable () -> Date = { Date() },
        scanOperation: (@Sendable ([String], [String], Bool, Int?, Bool, [String]) async throws -> ScanResult)? = nil,
        libraryBuildOperation: @escaping @Sendable (ScanResult, HardwareProfile, Date) -> LibrarySnapshot = {
            ModelLibraryBuilder.build(scan: $0, hardware: $1, now: $2)
        },
        modelWorkflowAPI: ModelWorkflowAPI? = nil,
        modelWorkflowPersistence: ModelWorkflowPersistence? = nil,
        verification: VerificationCoordinator? = nil,
        comparison: ComparisonCoordinator? = nil,
        modelHosts: ModelHostsCoordinator? = nil,
        servingInventory: ServingInventoryCoordinator? = nil,
        hostedComparison: HostedComparisonCoordinator? = nil,
        wiring: WiringCoordinator? = nil,
        endpoint: EndpointSupervisor? = nil,
        usage: UsageTracker? = nil,
        workflowEvidence: WorkflowEvidenceStore? = nil,
        reclaim: ReclaimCoordinator? = nil,
        modelPurposes: ModelPurposeStore? = nil,
        watch: WatchCoordinator? = nil,
        runtimeInstaller: RuntimeInstaller? = nil,
        setup: SetupCoordinator? = nil,
        updater: UpdateCoordinator? = nil,
        preferencesStore: JSONStore<RecommendationPreferences>? = nil,
        intakeAPI: IntakeAPI? = nil,
        workbenchAPI: WorkbenchAPI? = nil,
        managedModels: ManagedModelInstallStore? = nil,
        inferenceTasks: InferenceTaskCoordinator? = nil,
        endpointTest: EndpointTestCoordinator? = nil,
        frontDoor: FrontDoorCoordinator? = nil,
        resources: SystemResourceMonitor? = nil,
        runtimeProbe: (@Sendable () -> RuntimeReport)? = nil
    ) {
        self.configModule = configModule
        self.runtimeProbe = runtimeProbe
        self.cli = cli
        self.managedModels = managedModels ?? ManagedModelInstallStore()
        self.managedModelRecordsCoordinator = ManagedModelRecordsCoordinator(store: self.managedModels)
        self.catalogStore = catalogStore
        self.catalogClient = catalogClient
        self.catalogTTL = catalogTTL
        self.preferencesStore = preferencesStore ?? JSONStore<RecommendationPreferences>(
            fileURL: JSONStore<RecommendationPreferences>.defaultFileURL("recommendation-preferences.json")
        )
        if let stored = try? self.preferencesStore.load().first {
            recommendationPreferences = stored
        }
        let loadedConfig = config ?? configModule.load()
        self.config = loadedConfig
        let api = workbenchAPI ?? WorkbenchAPI(cli: cli, agentPath: loadedConfig.mlxAgentPath)
        self.api = api
        self.useWorkspace = UseWorkspaceCoordinator(client: .live(api: api))
        self.servedTasks = ServedTaskSessions(engine: api)
        self.inferenceTasks = inferenceTasks ?? InferenceTaskCoordinator(api: api, artifactRoot: api.taskArtifactsRoot)
        self.endpointTest = endpointTest ?? EndpointTestCoordinator(client: .live(api: api))
        self.tailnetSharing = TailnetSharingCoordinator(api: api)
        self.frontDoor = frontDoor ?? FrontDoorCoordinator(api: api)
        self.lab = LabCoordinator(api: api)
        let clock = LiveStateClock(fetch: { try await api.discoverServingServices() })
        self.liveClock = clock
        self.resources = resources ?? SystemResourceMonitor(
            statusProvider: { try await clock.snapshot().servers },
            memoryInterval: { clock.interval == LiveStateClock.visibleInterval ? .seconds(5) : LiveStateClock.hiddenInterval })
        let profiles = ServingProfileCoordinator(
            store: JSONStore(fileURL: JSONStore<ServingProfile>.defaultFileURL("serving-profiles.json")),
            probe: { options in
                ServeProbe(lifecycle: .live(api: api, runtime: "strata", strataOptions: options),
                    prober: OpenAIEndpointProber(requestTimeout: 900), readyTimeout: 900)
            },
            runtimeProbe: { profile in
                ServeProbe(
                    lifecycle: .live(api: api, runtime: profile.effectiveRuntime, strataOptions: profile.isStrata ? profile.options : nil),
                    prober: OpenAIEndpointProber(requestTimeout: 900),
                    readyTimeout: 900
                )
            }
        )
        self.servingProfiles = profiles
        profiles.memoryPreview = { profile in
            try await api.servePreview(
                repo: profile.modelPath,
                runtime: profile.effectiveRuntime,
                port: nil,
                strataOptions: profile.isStrata ? profile.options : nil,
                timeout: 30
            )
        }
        let workflow = ModelWorkflowCoordinator(
            api: modelWorkflowAPI ?? .live(api: api, resolveProfile: { try profiles.resolve($0) }),
            persistence: modelWorkflowPersistence ?? .live(store: ModelWorkflowStore(fileURL: ModelWorkflowStore.defaultFileURL()))
        )
        if modelWorkflowAPI == nil {
            workflow.serveObservations = { try await clock.servers() }
        }
        self.modelWorkflow = workflow
        self.verification = verification ?? VerificationCoordinator(
            probe: ServeProbe(
                // Canaries judge the answer path; reasoning is switched off where the template allows.
                lifecycle: .live(api: api, thinkingOff: true),
                prober: OpenAIEndpointProber()
            ),
            store: VerificationStore(fileURL: VerificationStore.defaultFileURL())
        )
        self.comparison = comparison ?? ComparisonCoordinator(
            probe: ServeProbe(
                lifecycle: .live(api: api),
                prober: OpenAIEndpointProber()
            ),
            runStore: JSONStore<ComparisonRun>(fileURL: JSONStore<ComparisonRun>.defaultFileURL("comparison-runs.json")),
            promptSetStore: JSONStore<PromptSet>(fileURL: JSONStore<PromptSet>.defaultFileURL("prompt-sets.json")),
            loadHistoryInBackground: true,
            indexedHistory: true,
            mediaRunner: LiveComparisonMediaRunner(api: api),
            outputStore: ComparisonOutputStore(),
            recoverCleanup: { try await api.recoverComparisonServer($0) },
            strataProbe: { options in ServeProbe(lifecycle: .live(api: api, runtime: "strata", strataOptions: options),
                prober: OpenAIEndpointProber(requestTimeout: 900)) },
            runtimeProbe: { runtime in ServeProbe(lifecycle: .live(api: api, runtime: runtime),
                prober: runtime == "splash" ? OpenAIEndpointProber(requestTimeout: 900) : OpenAIEndpointProber()) }
        )
        let hosts = modelHosts ?? ModelHostsCoordinator()
        self.modelHosts = hosts
        self.servingInventory = servingInventory ?? ServingInventoryCoordinator(
            managedReceipts: WorkbenchStatePaths.applicationSupport().path,
            initialHostRefreshDelay: .seconds(20),
            fetchEngine: { try await clock.snapshot() },
            fetchHosts: { await hosts.servingSnapshot(refreshLocal: $0) },
            fetchFreshEngine: { try await clock.fresh() })
        self.hostedComparison = hostedComparison ?? HostedComparisonCoordinator(
            nativeProbe: ServeProbe(lifecycle: .live(api: api), prober: OpenAIEndpointProber()),
            nativeDecide: { path, body in try await api.decide(path: path, requestBody: body) },
            readToken: { try hosts.token(for: $0) },
            recoverCleanup: { try await api.recoverComparisonServer($0) },
            loadHistoryInBackground: true, indexedHistory: true)
        self.wiring = wiring ?? WiringCoordinator(
            home: WorkbenchStatePaths.userHome(),
            locations: .live,
            store: JSONStore<WiringTransaction>(fileURL: JSONStore<WiringTransaction>.defaultFileURL("wiring-transactions.json"))
        )
        let supervised = endpoint ?? EndpointSupervisor(
            lifecycle: .live(api: api),
            statusProvider: { try await api.serveStatus() },
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: JSONStore<EndpointFleetConfig>.defaultFileURL("endpoint-fleet.json"))
        )
        if endpoint == nil {
            supervised.requestAPIKey = { try await api.servingKey(from: $0) }
            supervised.reconcileStatus = { fresh in
                if fresh { return try await clock.fresh() }
                return try await clock.snapshot()
            }
            supervised.managedReceiptsDirectory = URL(fileURLWithPath: api.receiptDirectory).standardizedFileURL.path
            supervised.modelDefaultsStore = ModelDefaultsStore()
            supervised.profileResolver = { [weak profiles] id in profiles?.profiles.first { $0.id == id } }
            supervised.adapterLaunch = AdapterEndpointLaunch(
                preview: { receipt, base, port in
                    let plan = try await api.trainedAdapterPreview(receipt: receipt, port: port, runtime: "mlx_lm")
                    guard let binding = TrainedAdapterBinding.decode(plan["training_binding"]),
                          binding.receiptPath == receipt, binding.basePath == base, binding.isValid,
                          let hash = plan["preview_hash"] as? String, TrainedAdapterBinding.isHash(hash) else {
                        throw WorkflowEvidenceError.invalid("The engine did not return this adapter's pinned MLX-LM plan.")
                    }
                    return (hash, binding)
                },
                start: { receipt, port, hash in
                    _ = try await api.trainedAdapterStart(receipt: receipt, port: port, hash: hash, runtime: "mlx_lm")
                },
                jitPreview: { receipt, base, port, policy, apiKeySHA256 in
                    let plan = try await api.trainedAdapterPreview(
                        receipt: receipt, port: port, runtime: "mlx_lm",
                        jit: true, memoryPolicy: policy, apiKeySHA256: apiKeySHA256
                    )
                    guard let binding = TrainedAdapterBinding.decode(plan["training_binding"]),
                          binding.receiptPath == receipt, binding.basePath == base, binding.isValid,
                          let hash = plan["preview_hash"] as? String, TrainedAdapterBinding.isHash(hash) else {
                        throw WorkflowEvidenceError.invalid("The engine did not return this adapter's pinned MLX-LM plan.")
                    }
                    return (hash, binding)
                },
                jitStart: { receipt, port, hash, policy, apiKeySHA256 in
                    _ = try await api.trainedAdapterStart(
                        receipt: receipt, port: port, hash: hash, runtime: "mlx_lm",
                        jit: true, memoryPolicy: policy, apiKeySHA256: apiKeySHA256
                    )
                }
            )
        }
        self.endpoint = supervised
        self.frontDoor.fleetFileURL = supervised.fleetFileURL
        self.usage = usage ?? UsageTracker(
            store: JSONStore<UsageStamp>(fileURL: JSONStore<UsageStamp>.defaultFileURL("usage-stamps.json"))
        )
        self.workflowEvidence = workflowEvidence ?? WorkflowEvidenceStore(store: JSONStore<WorkflowEvidence>(fileURL: JSONStore<WorkflowEvidence>.defaultFileURL("workflow-evidence.json")))
        self.reclaim = reclaim ?? ReclaimCoordinator()
        self.modelPurposes = modelPurposes ?? ModelPurposeStore()
        self.runtimeInstaller = runtimeInstaller ?? RuntimeInstaller(checkRuntime: {
            await Task.detached(priority: .utility) { RuntimeChecker.report() }.value
        }, checkPrerequisites: { root in await RuntimeInstaller.inspectPrerequisites(root: root) })
        self.intake = IntakeCoordinator(api: intakeAPI ?? .live(api: api))
        self.trainedAdapters = TrainedAdapterServingCoordinator(api: .live(api))
        self.setup = setup ?? SetupCoordinator()
        self.updater = updater ?? UpdateCoordinator(installed: .running())
        let verificationCoordinator = self.verification
        let watchStateDir = JSONStore<WatchState>.defaultFileURL("placeholder")
            .deletingLastPathComponent()
            .appendingPathComponent("watch-state", isDirectory: true)
            .path
        self.watch = watch ?? WatchCoordinator(
            watchDiff: { [] },
            watchSnapshot: {},
            fingerprint: {
                EnvironmentFingerprint.current(
                    hardware: hardwareProfile,
                    mlxLMVersion: WatchCoordinator.probeMLXLVersion
                )
            },
            verifiedReports: {
                verificationCoordinator.reports.filter { $0.outcome == .passed }
            },
            alertStore: JSONStore<WatchAlert>(fileURL: JSONStore<WatchAlert>.defaultFileURL("watch-alerts.json")),
            stateStore: JSONStore<WatchState>(fileURL: JSONStore<WatchState>.defaultFileURL("watch-state.json")),
            notify: AlertNotifier.post
        )
        self.discoveredRoots = discoveredRoots ?? []
        self.configPath = configPath ?? configModule.configPath()
        self.vendorAgentPath = vendorAgentPath ?? configModule.vendorAgentPath()
        self.agentHealth = agentHealth ?? Self.checkAgentHealth(path: loadedConfig.mlxAgentPath, cli: cli)
        self.runtimeReport = runtimeReport ?? .checking
        self.isCheckingRuntime = runtimeReport == nil
        self.hardwareProfile = hardwareProfile
        let initialNow = now()
        self.now = now
        self.libraryBuildOperation = libraryBuildOperation
        self.scanOperation = scanOperation ?? { ggufRoots, mlxRoots, signatures, limit, compareAssets, exclusions in
            try await api.scan(ggufRoots: ggufRoots, mlxRoots: mlxRoots, signatures: signatures,
                               limit: limit, compareAssets: compareAssets, assetExcludeRoots: exclusions)
        }
        if FileManager.default.fileExists(atPath: catalogStore.cacheURL().path) {
            self.catalog = catalogClient.isConfigured ? .missing : .unavailable(message: catalogClient.unavailableMessage)
            let initialCatalogVersion = catalogVersion
            catalogLoadTask = Task { [weak self] in
                let result = await WorkbenchIO.perform { catalogStore.load() }
                guard let self, self.catalogVersion == initialCatalogVersion else { return }
                self.catalog = Self.catalogState(
                    from: result,
                    client: catalogClient,
                    now: now(),
                    ttl: catalogTTL
                )
            }
        } else {
            self.catalog = Self.catalogState(
                from: .missing,
                client: catalogClient,
                now: initialNow,
                ttl: catalogTTL
            )
        }
        hosts.resourceUseBlocked = { [weak self] in
            guard let self else { return true }
            return self.hostedComparison.activeRunID != nil || self.comparison.activeRunID != nil
        }
        self.endpoint.mayStopSlot = { [weak self] slot in
            // The supervisor already owns the fleet mutation when it rechecks model use.
            self?.servedModelChange(identity: slot.modelPath, workbenchManaged: false).allowed ?? false
        }
        self.servingInventory.mayChange = { [weak self] service in
            self?.servedModelChange(identity: service.modelID, workbenchManaged: service.isWorkbenchManaged).allowed ?? false
        }
        self.servingInventory.mutate = { [weak self] service, action in
            guard let self, let server = service.server else {
                throw WorkflowEvidenceError.invalid("Review this model through its provider's memory controls.")
            }
            guard self.servedModelChange(identity: service.modelID, workbenchManaged: service.isWorkbenchManaged).allowed else {
                throw WorkflowEvidenceError.invalid("Finish work using this model before changing its server.")
            }
            if action == .releaseCache {
                try await api.changeDiscoveredService(server, action: action.rawValue)
            } else if service.isWorkbenchManaged {
                let changed: Bool
                if action == .unload {
                    changed = await self.endpoint.unloadObservedServer(server) { try await api.changeDiscoveredService($0, action: "unload") }
                } else {
                    changed = await self.endpoint.stopObservedServer(server) { try await api.changeDiscoveredService($0, action: "stop") }
                }
                guard changed else { throw WorkflowEvidenceError.invalid(self.endpoint.lastError ?? "The server could not be changed. Refresh and review it again.") }
            } else {
                try await api.changeDiscoveredService(server, action: action.rawValue)
            }
        }
        let applyMutation = self.servingInventory.mutate
        self.servingInventory.mutate = { service, action in
            do { try await applyMutation(service, action) } catch { await clock.tickNow(); throw error }
            await clock.tickNow()
        }
        self.endpoint.servingChanged = { Task { await clock.tickNow() } }
        self.hostedComparison.validateTarget = { [weak self] target, mode in
            guard let self, self.comparison.activeRunID == nil, !self.modelHosts.resourceBusy else {
                throw HostedIntegrationError.invalid("Finish the active comparison or host memory operation before starting hosted lanes.")
            }
            if let host = target.host {
                guard self.modelHosts.hosts.contains(host) else {
                    throw HostedIntegrationError.invalid("The host configuration changed. Refresh and select the model again.")
                }
            } else if let path = target.localPath {
                guard let model = self.librarySnapshot?.models.first(where: { $0.item.path == path }),
                      model.item.signature == target.localSignature,
                      ComparisonViewLogic.candidates(from: [model], mode: mode).count == 1 else {
                    throw HostedIntegrationError.invalid("The local model changed or is no longer ready. Scan and select it again.")
                }
            }
        }
        // Measured comparisons feed the RecommendationEngine: rehydrate
        // aggregates from completed runs, then append as new runs finish.
        benchmarkResults.append(contentsOf: self.comparison.aggregateBenchmarks())
        self.comparison.onBenchmarks = { [weak self] newBenchmarks in
            self?.benchmarkResults.append(contentsOf: newBenchmarks)
        }
        // Benchmarks carry the environment fingerprint so drifted evidence
        // is down-weighted instead of silently trusted.
        self.comparison.environmentFingerprint = { [weak self] in
            self?.watch.currentFingerprintDescription
        }
        // The always-on endpoint only serves verified models by default;
        // the quality gate's per-signature status is the verdict source.
        self.endpoint.profileLifecycle = { profile in .verifiedProfile(try profiles.resolve(profile), api: api) }
        self.endpoint.inferenceLifecycle = { options in .live(api: api, acceleration: options) }
        self.endpoint.runtimeLifecycle = { runtime, options in .live(api: api, runtime: runtime, acceleration: options) }
        self.endpoint.splashLifecycle = { name in .live(api: api, runtime: "splash", profileName: name) }
        self.endpoint.splashPresetLookup = { name in try await api.splashPreset(named: name) }
        profiles.suggestionSource = { [weak self] run in
            guard let comparison = self?.comparison else { throw WorkflowEvidenceError.invalid("Comparison results are unavailable.") }
            return try await comparison.requireCurrentSuggestion(run)
        }
        profiles.comparisonSource = { [weak self] id in
            guard let comparison = self?.comparison else { throw WorkflowEvidenceError.invalid("Comparison results are unavailable.") }
            return try await comparison.recordedRun(id: id)
        }
        profiles.measuredSource = { [weak self] run, laneID in
            guard let comparison = self?.comparison else { throw WorkflowEvidenceError.invalid("Comparison results are unavailable.") }
            return try await comparison.requireCurrentProfileLane(run, laneID: laneID)
        }
        profiles.removalGuard = { [weak self] id in
            guard let endpoint = self?.endpoint else { throw WorkflowEvidenceError.invalid("Endpoint configuration is unavailable.") }
            try endpoint.requireUnreferencedProfile(id)
        }
        self.endpoint.isVerified = { [weak self] path in
            self?.isModelVerified(path) ?? false
        }
        self.endpoint.restartWorkbenchAPI = { [weak self] settings in
            guard let door = self?.frontDoor else { return false }
            return await door.restart(settings)
        }
        self.frontDoor.updateCollisions(slots: self.endpoint.fleet.slots, frontDoorKeySHA256: self.endpoint.fleet.frontDoor?.apiKeySHA256)
        self.frontDoorFleetMonitoring = self.endpoint.$fleet
            .sink { [weak self] fleet in
                guard let self else { return }
                self.frontDoor.updateCollisions(slots: fleet.slots, frontDoorKeySHA256: fleet.frontDoor?.apiKeySHA256)
                if self.liveServicesStarted, let digest = fleet.frontDoor?.apiKeySHA256 {
                    do {
                        try EndpointCredentialStore.syncActiveAgentKeyFile(for: digest)
                    } catch {
                        self.frontDoor.reportKeyFileFailure(error, path: EndpointCredentialStore.activeAgentKeyFileURL.path)
                    }
                }
                if self.liveServicesStarted, let door = fleet.frontDoor,
                   !self.frontDoor.isRunning, !self.frontDoor.busy, self.frontDoor.error == nil {
                    Task { @MainActor [weak self] in
                        guard let self, self.liveServicesStarted, !self.frontDoor.isRunning, !self.frontDoor.busy else { return }
                        await self.frontDoor.start(door)
                    }
                }
            }
        self.frontDoorSyncMonitoring = self.endpoint.$slotStates
            .dropFirst()
            .removeDuplicates()
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.frontDoor.refreshAfterEndpointChange() }
        // Usage evidence: serve, verify, and measure all count as "used" for
        // the Disk Pressure Advisor's staleness detector.
        self.modelWorkflow.onServeStarted = { [weak self] path in self?.usage.recordServed(path) }
        self.endpoint.onUserServeStarted = { [weak self] path in self?.usage.recordServed(path) }
        self.modelWorkflow.onTerminalState = { [weak self] record in
            AlertNotifier.post(workflowOutcome: record)
            guard record.state == .verified, record.reclaimSourceAfterVerification == true else { return }
            Task { [weak self] in
                guard let self else { return }
                // A source outside the configured roots stays where it is; cleanup would only be refused.
                let isRepoSource = PrepareWorkflowPresentation(workflow: record).isRepoSource
                guard PrepareWorkflowPresentation.sourceCleanupIsPossible(
                    sourceLocation: record.localSourcePath ?? (isRepoSource ? nil : record.sourcePath),
                    roots: self.modelStorageRoots
                ) else { return }
                await self.reclaim.previewSource(record)
                guard let current = self.modelWorkflow.history.first(where: { $0.id == record.id }), current == record else { return }
                await self.reclaim.confirmSource(current)
                await self.rescan()
            }
        }
        self.endpointTest.canUseServer = { [weak self] server in
            guard let self else { return false }
            return self.comparison.hasLoadedHistory && !self.occupancy.blocksStop(server, excluding: .promptTest)
        }
        self.verification.onReport = { [weak self] report in self?.usage.record(report.modelPath) }
        self.comparison.onVariantMeasured = { [weak self] path in self?.usage.record(path) }
        self.modelPurposes.canEdit = { [weak self] in self?.reclaim.isApplying == false }
        self.reclaim.quarantineDir = { [weak self] in self?.config.quarantineDir ?? "" }
        self.reclaim.ggufRoots = { [weak self] in
            guard let self else { return [] }
            return Array(Set(self.config.ggufRoots + [self.config.outputDir].filter { !$0.isEmpty })).sorted()
        }
        self.reclaim.mlxRoots = { [weak self] in
            guard let self else { return [] }
            return Self.scanMLXRoots(self.config, ggufRoots: self.config.ggufRoots)
        }
        self.reclaim.protectedPaths = { [weak self] in
            guard let self else { return [] }
            return Array(self.reclaimOwnership().paths)
        }
        self.reclaim.ownershipRefusal = { [weak self] in self?.reclaimOwnership().refusal }
        self.reclaim.servingModelPaths = { [weak self] in
            guard let self else { throw ReclaimError.ownershipUnavailable("Serving inventory is unavailable.") }
            if let refusal = self.reclaimOwnership().refusal { throw ReclaimError.ownershipUnavailable(refusal) }
            return try await self.servingInventory.pathsForRemoval()
        }
        self.comparison.maxTokensCap = { [weak self] in self?.config.comparisonMaxTokens ?? 512 }
        // HF-cache reclaim rides the authoritative doctor prune flow.
        self.reclaim.doctorScan = { [weak self] in
            guard let self else { throw WorkflowEvidenceError.invalid("Model locations are unavailable.") }
            return try await self.runDoctor()
        }
        self.reclaim.doctorPrunePreview = { [weak self] in try await api.doctorPrunePreview(hfCache: self?.selectedHFCache) }
        self.reclaim.doctorPruneConfirm = { [weak self] hash in try await api.doctorPruneConfirm(previewHash: hash, hfCache: self?.selectedHFCache) }
        // Watch drift action: re-verify stale models one at a time via the coordinator queue,
        // preserving each model's file signature.
        self.watch.reverify = { [weak self] paths in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let targets = paths.map { path in
                    (path: path, signature: self.libraryIndex.model(at: path)?.item.signature)
                }
                self.verification.verifyBatch(targets)
            }
        }
        // Speech-to-text, vision-language, image, and classification models take their own canary.
        self.verification.taskType = { [weak self] path in
            self?.librarySnapshot?.models.first {
                HFRepoID.matches($0.item.path, path) || $0.outputPaths.contains { HFRepoID.matches($0, path) }
            }?.item.task?.type
        }
        if verification == nil {
            self.verification.visionProbe = ServeProbe(
                lifecycle: .live(api: api, thinkingOff: false),
                prober: OpenAIEndpointProber()
            )
            self.verification.runtimeProbe = { runtime in
                ServeProbe(
                    lifecycle: .live(api: api, runtime: runtime),
                    prober: OpenAIEndpointProber(requestTimeout: runtime == "splash" ? 900 : 180)
                )
            }
        }
        self.verification.preferredRuntime = { [weak self] path in
            guard let self else { return nil }
            let targetIdentity = HFRepoID.serveIdentity(for: path)
            if let matchingSlot = self.endpoint.fleet.slots.first(where: { slot in
                HFRepoID.serveIdentity(for: slot.modelPath) == targetIdentity
            }) {
                if matchingSlot.runtime == "splash" || matchingSlot.splashPresetName != nil {
                    return "splash"
                }
                if matchingSlot.servingProfile != nil {
                    return matchingSlot.servingProfile?.effectiveRuntime
                }
                if let explicit = matchingSlot.runtime, !explicit.isEmpty, explicit != "auto" {
                    return explicit
                }
            }
            if let model = self.libraryIndex.model(at: path), model.item.servingRuntime == "strata" {
                return "strata"
            }
            return nil
        }
        self.verification.speech = SpeechCanaryRunner(
            synthesize: { try await SpeechClipSynthesizer.make(phrase: $0) },
            transcribe: { path, clip, language in try await api.transcribe(path: path, audio: clip.path, language: language) }
        )
        self.verification.decide = { path, request in try await api.decide(path: path, request: request.path) }
        self.verification.render = { path, out, request in try await api.generate(path: path, out: out.path, request: request) }
        self.verification.agent = AgentHTTPProber()
        self.verification.onServerLifecycleChanged = { [weak self] in
            await self?.modelWorkflow.refreshServers()
            await self?.servingInventory.refresh(fresh: true)
        }
        // Record the environment fingerprint on every verification report.
        self.verification.environmentFingerprint = { [weak self] in
            self?.watch.currentFingerprintDescription
        }
        configureModelUpdates()
        if watch == nil {
            self.watch.configureUpstream(watchDiff: { [weak self] in
                guard let self else { throw CancellationError() }
                let scope = try await self.watchInventoryScope()
                let findings = try await api.watchDiff(stateDirectory: watchStateDir, scope: scope)
                guard try await self.watchInventoryScope() == scope else {
                    throw ModelUpdateError.invalid("Model locations changed during the Watch check. Check again to use the selected locations.")
                }
                return findings
            }, watchSnapshot: { [weak self] in
                guard let self else { throw CancellationError() }
                let scope = try await self.watchInventoryScope()
                try await api.watchSnapshot(stateDirectory: watchStateDir, scope: scope)
                guard try await self.watchInventoryScope() == scope else {
                    throw ModelUpdateError.invalid("Model locations changed during the Watch check. Check again to use the selected locations.")
                }
            })
        }
    }

    func watchInventoryScope() async throws -> WatchInventoryScope {
        let cache = selectedHFCache
        let selectedRoots = config.ggufRoots + config.mlxRoots
        let root = config.outputDir
        let records: [ManagedModelInstall]
        do { records = try await managedModels.records() }
        catch { throw ModelUpdateError.invalid("Watch cannot read managed model ownership. \(Self.render(error))") }
        let libraryRepos = (librarySnapshot?.models ?? [])
            .filter { $0.readiness == .ready }
            .compactMap { HFCacheFindingInspector.ownedRepo(for: $0, managedInstalls: records) }
        let repos = await WorkbenchIO.perform {
            var all = Set(records.filter { install in
                ManagedModelInstallStore.matchesManagedSourcePath(install, root: root) && FileManager.default.fileExists(atPath: install.path)
            }.map(\.repo))
            all.formUnion(libraryRepos)
            return all.sorted()
        }
        guard selectedRoots == config.ggufRoots + config.mlxRoots, root == config.outputDir, cache == selectedHFCache else {
            throw ModelUpdateError.invalid("Model locations changed during the Watch check. Check again to use the selected locations.")
        }
        return WatchInventoryScope(hfCache: cache, ownedRepos: repos)
    }

    /// Takes the pending Hosted models request once; a removed or edited connection must not select another host.
    func takeHostedModelsHost() throws -> ModelHost? {
        guard handoffs[.openHostedModels] != nil, let requested = handoffs.take(.openHostedModels)?.host else { return nil }
        guard modelHosts.hosts.contains(requested) else {
            throw HostedIntegrationError.invalid("The requested host connection changed or was removed. Select a host to continue.")
        }
        return requested
    }

    /// Window appearance and live service startup can race. Check inside the
    /// scheduled task so neither queues another discovery behind the first.
    @discardableResult
    func loadLibraryIfNeeded() -> Task<Void, Never> {
        Task {
            guard librarySnapshot == nil, !isScanning else { return }
            await rescan()
        }
    }

    func requestRescan() {
        if isScanning { rescanRequested = true; return }
        Task { await self.rescan() }
    }

    var selectedHFCache: String? {
        Self.selectedHFCache(roots: config.ggufRoots + config.mlxRoots,
            home: WorkbenchStatePaths.userHome(), environment: ProcessInfo.processInfo.environment)
    }

    var modelStorageRoots: [String] {
        Array(Set(config.ggufRoots + config.mlxRoots + [config.outputDir].filter { !$0.isEmpty })).sorted()
    }

    /// A default cache is eligible only inside a selected location. Custom hub
    /// folders are accepted explicitly, without searching parent directories.
    nonisolated static func selectedHFCache(roots: [String], home: URL, environment: [String: String]) -> String? {
        let path: String
        if let configured = environment["HF_HUB_CACHE"] ?? environment["HUGGINGFACE_HUB_CACHE"], !configured.isEmpty {
            path = configured
        } else if let configured = environment["HF_HOME"], !configured.isEmpty {
            path = URL(fileURLWithPath: configured).appendingPathComponent("hub").path
        } else {
            path = URL(fileURLWithPath: environment["XDG_CACHE_HOME"] ?? home.appendingPathComponent(".cache").path)
                .appendingPathComponent("huggingface/hub").path
        }
        let normalized = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath).standardizedFileURL.path
        for root in roots {
            let selected = URL(fileURLWithPath: NSString(string: root).expandingTildeInPath).standardizedFileURL
            if normalized == selected.path || normalized.hasPrefix(selected.path + "/") { return normalized }
            if selected.lastPathComponent == "hub" { return selected.path }
        }
        return nil
    }

    func runDoctor() async throws -> DoctorResult {
        let cache = selectedHFCache
        return try await api.doctor(wiredRoots: [], hfCache: cache, excludeHFCache: cache == nil)
    }

    func modelRuntimeRecoveryIsCurrent(_ request: ModelRuntimeRecoveryRequest, source: String) -> Bool {
        handoffs[.recoverModelRuntime]?.id == request.id && config.mlxAgentPath == source
            && librarySnapshot?.models.contains(where: request.matches) == true
    }

    /// Return only after an authoritative scan; never substitute another model or start it.
    func returnFromRuntimeRecovery(_ request: ModelRuntimeRecoveryRequest, source: String) async throws {
        func failure(_ message: String) -> NSError {
            NSError(domain: "ModelRuntimeRecovery", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard modelRuntimeRecoveryIsCurrent(request, source: source) else {
            throw failure("The model or engine changed. Select the model again in Library.")
        }
        guard !isScanning else { throw failure("A library scan is already running. Wait for it to finish, then return to the model.") }
        guard let snapshot = await scanLibrary(limit: nil) else {
            throw failure(lastError ?? "The model inventory could not be refreshed. Retry Return to model.")
        }
        guard config.mlxAgentPath == source, handoffs[.recoverModelRuntime]?.id == request.id,
              snapshot.models.contains(where: request.matches) else {
            throw failure("The original model is missing or changed in the refreshed library. Select it again in Library.")
        }
        selectedModelPath = request.modelPath
        handoffs.send(LibraryRevealRequest(modelPath: request.modelPath), as: .revealModel)
        handoffs.finish(request, as: .recoverModelRuntime)
    }

    func rescan(limit: Int? = nil) async {
        if isScanning { rescanRequested = true; return }
        await refreshManagedModelRecords()
        guard await scanLibrary(limit: limit) != nil else { return }
        await modelWorkflow.refreshOperationalStatus()
        await finishCompletionReconciliationIfNeeded()
    }

    func refreshManagedModelRecords() async {
        await managedModelRecordsCoordinator.refresh()
    }

    func refreshWorkflowStatus(jobs: [Job]? = nil) async {
        if let jobs {
            await modelWorkflow.reconcile(snapshot: librarySnapshot, jobs: jobs)
        } else {
            await modelWorkflow.refreshOperationalStatus()
        }
        await finishCompletionReconciliationIfNeeded()
    }

    /// One targeted status read shared by the monitor and explicit refresh.
    @discardableResult
    func refreshConversionStatus() async throws -> Bool {
        guard !conversionStatusReadOwner else { return false }
        conversionStatusReadOwner = true
        defer { conversionStatusReadOwner = false }
        do {
            let jobs = try await api.convertStatus(timeout: 30, cancellable: true)
            try Task.checkCancellation()
            if conversionStatusError != nil { conversionStatusError = nil }
            // Reconciliation owns completion scanning once a status read succeeds.
            await Task { await refreshWorkflowStatus(jobs: jobs) }.value
            return true
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                let message = "Live conversion status unavailable: \(Self.render(error)). Showing last known activity."
                if conversionStatusError != message { conversionStatusError = message }
            }
            throw error
        }
    }

    /// Keep owned conversions current even when neither Activity nor Prepare is open.
    func startConversionMonitoring(sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        guard conversionMonitoring == nil else { return }
        conversionMonitoring = modelWorkflow.$workflow.combineLatest(modelWorkflow.$history)
            .map { !ActivityPoll.inFlightIDs(workflow: $0, history: $1).isEmpty }
            .removeDuplicates()
            .sink { [weak self] active in
                self?.conversionPoll?.cancel()
                self?.conversionPoll = active ? Task { [weak self] in
                    var delay = ActivityPoll.interval
                    while !Task.isCancelled {
                        do { try await sleep(delay) } catch { return }
                        guard let self, !Task.isCancelled else { return }
                        _ = try? await refreshConversionStatus()
                        delay = conversionStatusError == nil ? ActivityPoll.interval : ActivityPoll.recoveryInterval
                    }
                } : nil
            }
    }

    /// New downloads share one managed root; existing provider caches stay in place.
    func intakeDownloadDirectory(for resolution: IntakeResolution) -> String? {
        ManagedModelInstallStore.directory(root: config.outputDir, source: resolution.source,
            file: resolution.verdict == .gguf ? intake.selectedGGUF : nil)
    }

    /// Hands a finished download to the existing flows; returns the route to show.
    func reuseIntake(_ resolution: IntakeResolution, qBits: Int? = nil) async -> AppRoute? {
        let targetBits = qBits ?? config.qBits
        await rescan()
        let ready = resolution.verdict == .gguf ? IntakeLibraryMatch.sourcePaths(in: librarySnapshot) : IntakeLibraryMatch.readyPaths(in: librarySnapshot)
        guard let path = IntakeCoordinator.existingModelPath(resolution, qBits: targetBits, history: modelWorkflow.history,
            readyPaths: ready, selectedFile: intake.selectedGGUF) else { return nil }
        selectedModelPath = path
        if resolution.verdict == .gguf, let model = librarySnapshot?.models.first(where: { $0.item.path == path }) {
            modelWorkflow.inspect(source: model.item, snapshot: librarySnapshot, qBits: targetBits)
            return .prepare
        }
        if resolution.verdict == .convertible {
            let conversion = IntakeCoordinator.existingConversion(resolution, qBits: targetBits, history: modelWorkflow.history, readyPaths: ready)
            modelWorkflow.inspect(intake: resolution, outputDirectory: URL(fileURLWithPath: path).deletingLastPathComponent().path,
                                  qBits: targetBits, snapshot: librarySnapshot,
                                  downloadedPath: IntakeCoordinator.reusableSource(conversion?.localSourcePath, for: resolution))
            return .prepare
        }
        handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
        return .library
    }

    func finishIntake(_ resolution: IntakeResolution, downloadedPath: String?, selectedFile: String?, qBits: Int? = nil) async -> AppRoute? {
        let targetBits = qBits ?? config.qBits
        switch resolution.verdict {
        case .convertible:
            let source = downloadedPath.map { path in resolution.source.subfolder.map { URL(fileURLWithPath: path).appendingPathComponent($0).path } ?? path }
            modelWorkflow.inspect(intake: resolution, outputDirectory: config.outputDir, qBits: targetBits, snapshot: librarySnapshot, downloadedPath: source)
            return .prepare
        case .alreadyMLX:
            let modelPath = downloadedPath.map { path in resolution.source.subfolder.map { URL(fileURLWithPath: path).appendingPathComponent($0).path } ?? path }
            await rescan()
            selectedModelPath = modelPath
            if let modelPath {
                do { try await recordManagedInstall(resolution, path: modelPath) }
                catch { lastError = Self.render(error) }
                await refreshManagedModelRecords()
                handoffs.send(LibraryRevealRequest(modelPath: modelPath), as: .revealModel)
            }
            return .library
        case .gguf:
            await rescan()
            guard let downloadedPath, let selectedFile else { return .library }
            let path = URL(fileURLWithPath: downloadedPath).appendingPathComponent(selectedFile).path
            selectedModelPath = path
            if let model = librarySnapshot?.models.first(where: { $0.item.path == path }) {
                modelWorkflow.inspect(source: model.item, snapshot: librarySnapshot, qBits: targetBits)
                return .prepare
            }
            handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
            return .library
        default:
            return nil
        }
    }

    /// Explicit MLX locations plus the managed destination, without widening to GGUF folders.
    nonisolated static func scanMLXRoots(_ config: Config, ggufRoots: [String], fileIdentity: (String) -> NSObject? = AppHost.fileIdentity) -> [String] {
        let output = config.outputDir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else { return config.mlxRoots }
        var roots = config.mlxRoots
        if !roots.contains(where: { isPath(output, within: $0, fileIdentity: fileIdentity) }) {
            roots.append(output)
        }
        return roots
    }

    /// True when the agent's walk of `root` reaches `path`: it lies at or under `root`
    /// (see `components(of:within:fileIdentity:)`) below no hidden or skipped folder.
    nonisolated static func isPath(_ path: String, within root: String, fileIdentity: (String) -> NSObject?) -> Bool {
        components(of: path, within: root, fileIdentity: fileIdentity).map { !LMStudioShelfResolver.isSkipped($0) } ?? false
    }

    /// Names from `root` down to where `path` resolves, or nil when that is not `root` or under it.
    /// Symlinks in `path` are followed, as the agent's walk never descends a symlinked folder;
    /// the root matches by file identity where it exists (a case-variant or symlinked spelling
    /// is that folder), by standardized path otherwise.
    nonisolated static func components(of path: String, within root: String, fileIdentity: (String) -> NSObject?) -> [String]? {
        let standardized = { (value: String) in URL(fileURLWithPath: NSString(string: value).expandingTildeInPath).standardizedFileURL }
        let rootURL = standardized(root)
        let rootPaths: Set<String> = [rootURL.path, resolvingSymlinks(rootURL).path]
        let rootIdentity = fileIdentity(rootURL.path)
        var names: [String] = []
        var candidate = resolvingSymlinks(standardized(path))
        while true {
            if rootPaths.contains(candidate.path) { return names }
            if let rootIdentity, let identity = fileIdentity(candidate.path), identity.isEqual(rootIdentity) { return names }
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { return nil }
            names.insert(candidate.lastPathComponent, at: 0)
            candidate = parent
        }
    }

    /// `url` with symlinks resolved through its deepest existing folder, keeping the missing names below it.
    private nonisolated static func resolvingSymlinks(_ url: URL) -> URL {
        var existing = url
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path) {
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { return url }
            missing.insert(existing.lastPathComponent, at: 0)
            existing = parent
        }
        return missing.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
    }

    /// Identity of the file `path` names after following symlinks; nil when there is none.
    nonisolated static func fileIdentity(_ path: String) -> NSObject? {
        (try? URL(fileURLWithPath: path).resolvingSymlinksInPath().resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject
    }

    func compareStoredAssets() async {
        _ = await scanLibrary(limit: nil, compareAssets: true)
    }

    // A foreground refresh should not queue behind utility work such as history migration.
    private static let libraryRootsQueue = DispatchQueue(label: "workbench.library.roots", qos: .userInitiated)

    private func scanLibrary(limit: Int?, compareAssets: Bool = false) async -> LibrarySnapshot? {
        guard !isScanning else { return nil }
        if let scanError, lastError == scanError { lastError = nil }
        scanError = nil
        isScanning = true
        var superseded = false
        let timing = LibraryRefreshTiming.begin()
        defer {
            if !superseded {
                isScanning = false
                if rescanRequested {
                    rescanRequested = false
                    requestRescan()
                }
            }
        }
        let scanConfig = config

        do {
            let (roots, mlxRoots) = await WorkbenchIO.perform(on: Self.libraryRootsQueue) {
                timing?.mark(.resolvingRoots)
                var roots = scanConfig.ggufRoots
                let managed = scanConfig.outputDir.trimmingCharacters(in: .whitespacesAndNewlines)
                if !managed.isEmpty, !roots.contains(where: { Self.isPath(managed, within: $0, fileIdentity: Self.fileIdentity) }) {
                    roots.append(managed)
                }
                let mlxRoots = Self.scanMLXRoots(scanConfig, ggufRoots: roots)
                timing?.mark(.resolvedRoots)
                return (roots, mlxRoots)
            }
            let exclusions = [scanConfig.quarantineDir].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            timing?.mark(.discovery)
            let scan = try await scanOperation(roots, mlxRoots, scanConfig.signatures, limit, compareAssets, exclusions)
            try Task.checkCancellation()
            timing?.mark(.received)
            let builder = libraryBuildOperation, hardware = hardwareProfile, capturedAt = now()
            let (snapshot, index) = try await WorkbenchIO.perform { Result {
                let reported = Set((scan.assetScan?.excludedRoots ?? []).map(Quarantine.resolve))
                guard exclusions.allSatisfy({ reported.contains(Quarantine.resolve($0)) }) else {
                    throw BridgeError.remote(code: "engine_update_required", message: "This engine did not confirm the quarantine exclusion.",
                                             remediation: "Update the engine in Health, then scan again.")
                }
                HFRepoID.forgetResolvedPaths()
                let snapshot = builder(scan, hardware, capturedAt)
                timing?.mark(.snapshot)
                let index = LibraryModelIndex(models: snapshot.models)
                timing?.mark(.indexed)
                return (snapshot, index)
            } }.get()
            try Task.checkCancellation()
            guard config == scanConfig else {
                timing?.mark(.cancelled)
                if compareAssets {
                    scanError = "Model folders changed. Compare files again using the current folders."
                    return nil
                }
                superseded = true
                isScanning = false
                rescanRequested = false
                return await scanLibrary(limit: limit)
            }
            scanResult = scan
            scanError = nil
            scannedRoots = ScanRoots(gguf: roots, mlx: mlxRoots)
            publishLibrary(snapshot, index: index, timing: timing)
            lastError = nil
            return snapshot
        } catch {
            timing?.mark(.cancelled)
            if !(error is CancellationError) && !Task.isCancelled {
                scanError = Self.render(error)
                lastError = Self.render(error)
            }
            return nil
        }
    }

    private func finishCompletionReconciliationIfNeeded() async {
        guard modelWorkflow.consumeCompletionRescanRequest() else { return }
        guard let freshSnapshot = await scanLibrary(limit: nil) else {
            modelWorkflow.deferCompletionRescan()
            return
        }
        await modelWorkflow.resolveCompletionAfterFreshScan(snapshot: freshSnapshot)
    }

    func saveConfig(_ newConfig: Config) async -> Config {
        _ = await persistConfig(newConfig, preserveConnection: false)
        return config
    }

    func saveSetupRoots(_ roots: [String]) async throws -> [String] {
        guard !isSavingConfig, config.ggufRoots.isEmpty || config.ggufRoots == roots else {
            throw WorkflowEvidenceError.invalid("Settings changed or are being saved. Review the configured folders.")
        }
        var next = config
        next.ggufRoots = roots
        if let failure = await writeConfig(next, preserveConnection: true, checkRoots: true) {
            throw failure
        }
        return config.ggufRoots
    }

    func saveSettingsConfig(_ newConfig: Config) async -> Bool {
        await persistConfig(newConfig, preserveConnection: true)
    }

    func registerModelRootAndRescan(_ path: String) async {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        var updated = config
        if !updated.ggufRoots.contains(where: { URL(fileURLWithPath: $0).standardizedFileURL.path == normalized }) {
            updated.ggufRoots.append(normalized)
        }
        if !updated.mlxRoots.contains(where: { URL(fileURLWithPath: $0).standardizedFileURL.path == normalized }) {
            updated.mlxRoots.append(normalized)
        }
        if await saveSettingsConfig(updated) {
            requestRescan()
        }
    }

    private func persistConfig(_ newConfig: Config, preserveConnection: Bool) async -> Bool {
        await writeConfig(newConfig, preserveConnection: preserveConnection) == nil
    }

    private func writeConfig(_ newConfig: Config, preserveConnection: Bool, checkRoots: Bool = false) async -> Error? {
        guard !isSavingConfig else { return WorkflowEvidenceError.invalid("A settings save is in progress.") }
        isSavingConfig = true
        defer { isSavingConfig = false }
        do {
            let normalized = try Self.normalizeAndValidateForSave(newConfig)
            guard normalized.mlxAgentPath == config.mlxAgentPath || !endpoint.isChanging else {
                throw WorkflowEvidenceError.invalid("Wait for the Serving operation to finish before changing the engine.")
            }
            let module = configModule
            let saved = try await WorkbenchIO.perform { Result {
                if checkRoots { return try module.saveSetupRoots(normalized) }
                return try preserveConnection ? module.saveSettings(normalized) : module.save(normalized)
            } }.get()
            let changed = saved.mlxAgentPath != config.mlxAgentPath
            if changed {
                await api.setAgentPath(saved.mlxAgentPath)
                liveClock.invalidate()
                servingInventory.invalidateEngine()
            }
            config = saved
            agentHealth = Self.checkAgentHealth(path: saved.mlxAgentPath, cli: cli)
            lastError = nil
            applyFeatureToggles()
            if changed {
                if liveServicesStarted { Task { [liveClock] in await liveClock.tickNow() } }
                await refreshRuntimeReport()?.value
            }
            return nil
        } catch {
            if !checkRoots { lastError = Self.render(error) }
            return error
        }
    }

    /// Re-probe the convert/serve runtime (e.g. after a guided install).
    @discardableResult
    func refreshRuntimeReport(_ checkedReport: RuntimeReport? = nil) -> Task<Void, Never>? {
        runtimeCheckTask?.cancel()
        let generation = UUID()
        runtimeCheckGeneration = generation
        if let checkedReport {
            WatchCoordinator.invalidateEnvironmentProbe()
            runtimeReport = checkedReport
            isCheckingRuntime = false
            runtimeCheckTask = nil
            return nil
        }
        WatchCoordinator.invalidateEnvironmentProbe(prewarm: false)
        isCheckingRuntime = true
        runtimeReport = .checking
        let probe = runtimeProbe
        let agentPath = config.mlxAgentPath
        let queue = runtimeCheckQueue, cancellation = CLIInvocationCancellation()
        let task = Task { [weak self] in
            let checked: RuntimeReport? = await withTaskCancellationHandler {
                await WorkbenchIO.perform(on: queue) {
                    guard !cancellation.isRequested else { return nil }
                    return probe?() ?? Self.coalescedRuntimeReport(agentPath: agentPath)
                }
            } onCancel: { cancellation.cancel() }
            guard let self, let checked, !Task.isCancelled, runtimeCheckGeneration == generation else { return }
            runtimeReport = checked
            isCheckingRuntime = false
            runtimeCheckTask = nil
            if !WatchCoordinator.hasProbedEnvironmentVersion {
                WatchCoordinator.prewarmEnvironmentProbe()
            }
        }
        runtimeCheckTask = task
        return task
    }

    private static let runtimeConvertModules = ["torch", "transformers", "gguf", "accelerate"]
    private static let runtimeConvertExecutables = ["mlx_lm.convert"]
    private static let runtimeServeExecutables = ["mlx_lm.server"]
    private static let runtimeInstallHint = "make install"

    private struct CoalescedRuntimeSnapshot: Decodable {
        let modules: [String: Bool]
        let executables: [String: Bool]
        let mlxLMVersion: String?

        enum CodingKeys: String, CodingKey {
            case modules, executables
            case mlxLMVersion = "mlx_lm_version"
        }
    }

    /// Parses the combined RuntimeChecker + mlx-lm version JSON payload into a RuntimeReport and optional version string.
    nonisolated static func parseCoalescedRuntimeProbe(_ data: Data, python: URL?) -> (report: RuntimeReport, mlxLMVersion: String?)? {
        guard let snapshot = try? JSONDecoder().decode(CoalescedRuntimeSnapshot.self, from: data),
              Set(snapshot.modules.keys) == Set(runtimeConvertModules),
              Set(snapshot.executables.keys) == Set(runtimeConvertExecutables + runtimeServeExecutables) else {
            return nil
        }
        let report = buildRuntimeReport(modules: snapshot.modules, executables: snapshot.executables, failure: nil, python: python)
        let trimmed = snapshot.mlxLMVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (trimmed?.isEmpty == false) ? trimmed : nil
        return (report, version)
    }

    /// Runs one Python probe for both RuntimeChecker capabilities and the WatchCoordinator mlx-lm version.
    private nonisolated static func coalescedRuntimeReport(
        agentPath: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = RuntimeChecker.defaultTimeout
    ) -> RuntimeReport {
        let repo = WorkbenchPython.repoRoot(agentPath: agentPath)
        guard let python = WorkbenchPython.preferredExecutable(environment: environment, repoRoot: repo) else {
            WatchCoordinator.seedEnvironmentProbe(nil)
            return RuntimeChecker.report(python: nil, environment: environment)
        }
        var probeEnv = environment
        probeEnv["PATH"] = python.deletingLastPathComponent().path + ":" +
            (probeEnv["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        let script = """
        import importlib.metadata as md, importlib.util, json, shutil, sys
        def present(name):
            try: return importlib.util.find_spec(name) is not None
            except Exception: return False
        modules, tools = map(json.loads, sys.argv[1:])
        try:
            mlx_lm_version = md.version('mlx-lm')
        except Exception:
            mlx_lm_version = None
        print(json.dumps({
            'modules': {n: present(n) for n in modules},
            'executables': {n: bool(shutil.which(n)) or present(n) for n in tools},
            'mlx_lm_version': mlx_lm_version,
        }))
        """
        var failure: String?
        do {
            let inputs = try [runtimeConvertModules, runtimeConvertExecutables + runtimeServeExecutables].map {
                String(decoding: try JSONEncoder().encode($0), as: UTF8.self)
            }
            let output = try BoundedProcessCapture.run(
                executable: python,
                arguments: ["-c", script] + inputs,
                environment: probeEnv,
                timeout: timeout,
                outputLimit: 16 * 1024
            )
            guard output.status == 0 else {
                let detail = sanitizedRuntimeDiagnostic(output.stderr)
                failure = detail.isEmpty
                    ? "The selected Python could not complete runtime checks (exit \(output.status)). Review its path and installed packages."
                    : "The selected Python could not complete runtime checks (exit \(output.status)): \(detail)"
                return buildRuntimeReport(modules: [:], executables: [:], failure: failure, python: python)
            }
            if let parsed = parseCoalescedRuntimeProbe(Data(output.stdout.utf8), python: python) {
                WatchCoordinator.seedEnvironmentProbe(parsed.mlxLMVersion)
                return parsed.report
            }
            let detail = sanitizedRuntimeDiagnostic(output.stderr)
            failure = detail.isEmpty
                ? "The selected Python could not complete runtime checks. Review its path and installed packages."
                : "The selected Python could not complete runtime checks: \(detail)"
        } catch BoundedProcessCapture.Failure.timedOut, RuntimeInstaller.InstallError.timedOut {
            failure = "Runtime check timed out. Check the selected Python interpreter before retrying."
        } catch BoundedProcessCapture.Failure.outputTooLarge, RuntimeInstaller.InstallError.outputTooLarge {
            failure = "Runtime check returned too much output. Check the selected Python interpreter before retrying."
        } catch {
            let detail = sanitizedRuntimeDiagnostic(error.localizedDescription)
            failure = detail.isEmpty
                ? "The selected Python could not complete runtime checks. Review its path and installed packages."
                : "The selected Python could not complete runtime checks: \(detail)"
        }
        return buildRuntimeReport(modules: [:], executables: [:], failure: failure, python: python)
    }

    private nonisolated static func sanitizedRuntimeDiagnostic(_ raw: String) -> String {
        let limit = 300
        let collapsed = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= limit { return collapsed }
        return "…" + String(collapsed.suffix(limit - 1))
    }

    private nonisolated static func buildRuntimeReport(
        modules foundModules: [String: Bool],
        executables foundExecutables: [String: Bool],
        failure: String?,
        python: URL?
    ) -> RuntimeReport {
        let modules = Dictionary(uniqueKeysWithValues: runtimeConvertModules.map { ($0, foundModules[$0] == true) })
        let convertExecs = Dictionary(uniqueKeysWithValues: runtimeConvertExecutables.map { ($0, foundExecutables[$0] == true) })
        let missingModules = runtimeConvertModules.filter { modules[$0] != true }
        let missingConvertExecs = runtimeConvertExecutables.filter { convertExecs[$0] != true }
        let convertOK = missingModules.isEmpty && missingConvertExecs.isEmpty
        var convertParts: [String] = []
        if !missingModules.isEmpty { convertParts.append("missing modules: \(missingModules.joined(separator: ", "))") }
        if !missingConvertExecs.isEmpty { convertParts.append("missing on PATH: \(missingConvertExecs.joined(separator: ", "))") }
        let convertMessage = convertOK
            ? "Convert dependencies ready."
            : failure ?? "\(convertParts.joined(separator: "; ")). On this Mac run `\(runtimeInstallHint)`."
        let convert = ConvertStatus(
            ok: convertOK,
            modules: modules,
            executables: convertExecs,
            missingModules: missingModules,
            missingExecutables: missingConvertExecs,
            install: runtimeInstallHint,
            message: convertMessage
        )

        let serveExecs = Dictionary(uniqueKeysWithValues: runtimeServeExecutables.map { ($0, foundExecutables[$0] == true) })
        let missingServeExecs = runtimeServeExecutables.filter { serveExecs[$0] != true }
        let serveOK = missingServeExecs.isEmpty
        let serveMessage = serveOK
            ? "Serve runtime ready."
            : failure ?? "missing on PATH: \(missingServeExecs.joined(separator: ", ")). On this Mac run `\(runtimeInstallHint)`."
        let serve = ServeStatus(
            ok: serveOK,
            executables: serveExecs,
            missingExecutables: missingServeExecs,
            install: runtimeInstallHint,
            message: serveMessage
        )
        return RuntimeReport(
            convert: convert,
            serve: serve,
            install: runtimeInstallHint,
            ok: convert.ok && serve.ok,
            python: python?.path
        )
    }

    var catalogRefreshUnavailableReason: String? {
        if !catalogClient.isConfigured { return catalogClient.unavailableMessage }
        return isRefreshingCatalog ? "Catalog metadata is being refreshed." : nil
    }

    func refreshCatalog() async {
        guard !isRefreshingCatalog else { return }
        isRefreshingCatalog = true
        defer { isRefreshingCatalog = false }
        await catalogLoadTask?.value
        catalogLoadTask = nil

        do {
            let snapshot = try await catalogClient.refresh()
            do {
                try catalogStore.save(snapshot)
                catalog = Self.catalogState(for: snapshot, now: now(), ttl: catalogTTL)
            } catch {
                catalog = Self.catalogFailureState(
                    current: catalog,
                    snapshot: snapshot,
                    message: "Metadata was fetched, but the catalog cache could not be saved: \(Self.render(error))",
                    now: now(),
                    ttl: catalogTTL
                )
            }
        } catch {
            catalog = Self.catalogFailureState(
                current: catalog,
                client: catalogClient,
                error: error,
                now: now(),
                ttl: catalogTTL
            )
        }
    }

    func setAgentPath(_ path: String) async -> Config {
        var updated = config
        updated.mlxAgentPath = Self.normalizeAgentPath(path)
        _ = await persistConfig(updated, preserveConnection: true)
        return config
    }

    static func checkAgentHealth(path: String, cli: CLIProcess) -> AgentHealth {
        let normalizedPath = normalizeAgentPath(path)
        guard !normalizedPath.isEmpty else { return .notConfigured }
        let root = Path.expandedURL(normalizedPath)
        let script = root.appendingPathComponent("scripts/mlx-agent")
        var isDirectory = ObjCBool(false)
        if !FileManager.default.fileExists(atPath: script.path, isDirectory: &isDirectory) || isDirectory.boolValue {
            return .notFound(path: root.path, cli: script.path)
        }
        if !FileManager.default.isReadableFile(atPath: script.path) {
            return .notUsable(path: root.path, cli: script.path, reason: "scripts/mlx-agent is not readable.")
        }
        return .ready(path: root.path, cli: script.path)
    }

    static func normalizeAgentPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        return Path.expandedURL(trimmed).path
    }

    private static func catalogState(
        from loadResult: CatalogStore.LoadResult,
        client: any CatalogRefreshing,
        now: Date,
        ttl: TimeInterval
    ) -> CatalogState {
        switch loadResult {
        case .missing:
            return client.isConfigured ? .missing : .unavailable(message: client.unavailableMessage)
        case .corrupt(let message):
            return .corrupt(message: message)
        case .snapshot(let snapshot):
            if client.isConfigured {
                return catalogState(for: snapshot, now: now, ttl: ttl)
            }
            return catalogFailureState(
                current: catalogState(for: snapshot, now: now, ttl: ttl),
                snapshot: snapshot,
                message: "Metadata provider unavailable: \(client.unavailableMessage)",
                now: now,
                ttl: ttl
            )
        }
    }

    private static func catalogState(
        for snapshot: CatalogSnapshot,
        now: Date,
        ttl: TimeInterval
    ) -> CatalogState {
        switch CatalogFreshness.classify(fetchedAt: snapshot.fetchedAt, now: now, ttl: ttl) {
        case .current:
            return .current(snapshot)
        case .stale:
            return .stale(snapshot)
        }
    }

    private static func catalogFailureState(
        current: CatalogState,
        client: any CatalogRefreshing,
        error: Error,
        now: Date,
        ttl: TimeInterval
    ) -> CatalogState {
        let message: String
        switch error {
        case CatalogClientError.unavailable(let detail):
            message = "Metadata provider unavailable: \(detail)"
        case CatalogClientError.invalidPayload(let detail):
            message = "Metadata validation failed: \(detail)"
        default:
            message = "Metadata refresh failed: \(render(error))"
        }
        return catalogFailureState(current: current, snapshot: current.snapshot, message: message, now: now, ttl: ttl)
    }

    private static func catalogFailureState(
        current: CatalogState,
        snapshot: CatalogSnapshot?,
        message: String,
        now: Date,
        ttl: TimeInterval
    ) -> CatalogState {
        guard let snapshot else {
            if case .corrupt(let existing) = current {
                return .corrupt(message: "\(existing) \(message)")
            }
            if case .unavailable(let existing) = current {
                return .unavailable(message: existing)
            }
            return .refreshFailed(snapshot: nil, message: message)
        }

        switch CatalogFreshness.classify(fetchedAt: snapshot.fetchedAt, now: now, ttl: ttl) {
        case .current:
            return .currentFailure(snapshot: snapshot, message: message)
        case .stale:
            return .staleFailure(snapshot: snapshot, message: message)
        }
    }

    private static func normalizeAndValidateForSave(_ config: Config) throws -> Config {
        let host = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Config.LOOPBACK_HOSTS.contains(host.isEmpty ? "127.0.0.1" : host) else {
            throw ConfigError.invalidHost(host)
        }
        guard (1...65535).contains(config.port) else {
            throw ConfigError.invalidPort(config.port)
        }
        var normalized = config
        normalized.host = host.isEmpty ? "127.0.0.1" : host
        return normalized
    }

    static func render(_ error: Error) -> String {
        if let bridge = error as? BridgeError {
            return bridge.errorDescription ?? "Unknown bridge error."
        }
        return error.localizedDescription
    }

    struct RecommendationsCacheKey: Equatable {
        let snapshotVersion: UInt64
        let snapshotGeneratedAt: Date?
        let snapshotModelCount: Int
        let catalogVersion: UInt64
        let benchmarkVersion: UInt64
        let benchmarkCount: Int
        let preferencesVersion: UInt64
        let environmentFingerprint: String?
        let agentReady: Bool
        let runtimeOK: Bool
    }

    var recommendationsKey: RecommendationsCacheKey? {
        guard let snapshot = librarySnapshot, case .ready = agentHealth, runtimeReport.ok else { return nil }
        return RecommendationsCacheKey(
            snapshotVersion: librarySnapshotVersion,
            snapshotGeneratedAt: snapshot.generatedAt,
            snapshotModelCount: snapshot.models.count,
            catalogVersion: catalogVersion,
            benchmarkVersion: benchmarkResultsVersion,
            benchmarkCount: benchmarkResults.count,
            preferencesVersion: recommendationPreferencesVersion,
            environmentFingerprint: watch.currentFingerprintDescription,
            agentReady: true,
            runtimeOK: true
        )
    }

    func recommendations(for useCase: UseCase) async -> [Recommendation] {
        guard let snapshot = librarySnapshot, let key = recommendationsKey else { return [] }
        if let cache = recommendationsCache, cache.key == key, let cached = cache.byUseCase[useCase] {
            return cached
        }
        recommendationComputationCount &+= 1
        recommendationComputationsByUseCase[useCase, default: 0] &+= 1
        let catalog = self.catalog, benchmarks = benchmarkResults, preferences = recommendationPreferences
        let computed = await WorkbenchIO.perform {
            RecommendationEngine.recommend(useCase: useCase, snapshot: snapshot, catalog: catalog,
                benchmarkResults: benchmarks, preferences: preferences, currentEnvironment: key.environmentFingerprint)
        }
        guard !Task.isCancelled, recommendationsKey == key else { return [] }
        var byUseCase = recommendationsCache?.key == key ? recommendationsCache?.byUseCase ?? [:] : [:]
        byUseCase[useCase] = computed
        recommendationsCache = (key: key, byUseCase: byUseCase)
        return computed
    }

    func model(for recommendation: Recommendation) -> LibraryModel? {
        librarySnapshot?.models.first(where: { $0.item.path == recommendation.modelID })
    }

    /// Whether the quality gate has verified this exact model file
    /// (path + signature).
    func isModelVerified(_ path: String) -> Bool {
        let signature = librarySnapshot?.models
            .first(where: { $0.item.path == path || $0.outputPaths.contains(path) })?
            .item.signature
        if case .verified = verification.status(for: path, signature: signature) {
            return true
        }
        return false
    }

    func setPreferredModel(_ path: String, for useCase: UseCase) {
        do { try savePreferredModel(path, for: useCase) }
        catch { lastError = Self.render(error) }
    }

    func savePreferredModel(_ path: String, for useCase: UseCase) throws {
        var preferred = recommendationPreferences.preferredModelIDs
        preferred[useCase] = path
        let updated = RecommendationPreferences(
            speedWeight: recommendationPreferences.speedWeight,
            qualityWeight: recommendationPreferences.qualityWeight,
            hiddenModelIDs: recommendationPreferences.hiddenModelIDs,
            preferredModelIDs: preferred
        )
        try preferencesStore.replaceAll([updated])
        recommendationPreferences = updated
    }

    func promotionCandidate(run: ComparisonRun, winner: VariantResult) throws -> LibraryModel {
        guard comparison.activeRunID == nil,
              let saved = comparison.runs.first(where: { $0.id == run.id }), saved.useCase == run.useCase,
              let currentWinner = saved.winner, currentWinner.id == winner.id, currentWinner.modelPath == winner.modelPath,
              let signature = winner.modelSignature, !signature.isEmpty,
              currentWinner.modelSignature == signature,
              let model = librarySnapshot?.models.first(where: {
                  $0.item.path == winner.modelPath && $0.item.signature == signature && $0.readiness == .ready
                      && ComparisonMode.chat.supports($0.item)
              }) else {
            throw WorkflowEvidenceError.invalid("This comparison or model changed. Scan the Library and rerun the comparison before promoting.")
        }
        return model
    }

    func checkPromotionFiles(run: ComparisonRun, winner: VariantResult, enginePath: String) async throws {
        let model = try promotionCandidate(run: run, winner: winner)
        guard try await comparison.recordedRun(id: run.id) == run else {
            throw WorkflowEvidenceError.invalid("The saved comparison changed. Reopen its results before promoting.")
        }
        let signature = await WorkbenchIO.perform { try? ManagedModelInstallStore.signature(path: model.item.path) }
        guard signature != nil, signature == winner.modelSignature else {
            throw WorkflowEvidenceError.invalid("The winner's model files changed. Scan the Library and rerun the comparison.")
        }
        guard !isSavingConfig, config.mlxAgentPath == enginePath else {
            throw WorkflowEvidenceError.invalid("The selected engine or configuration changed. Review the switch again.")
        }
        _ = try promotionCandidate(run: run, winner: winner)
    }

    /// Explicit actions refresh inventory and resource probes outside view evaluation.
    func reviewModelGuidance(evidence: AgentEvidenceExport, taskID: String, path: String) async throws -> ModelGuidanceReview {
        await WatchCoordinator.refreshEnvironmentProbe()
        guard let snapshot = await scanLibrary(limit: nil) else {
            throw WorkflowEvidenceError.invalid(lastError ?? "Library scan is already running; try again when it finishes.")
        }
        let capture = await Task.detached(priority: .utility) { (MemorySnapshot.probe(), Date()) }.value
        let fresh = ComparisonInsights.agentEvidence(models: snapshot.models, runs: comparison.runs,
            workflow: workflowEvidence.records, environment: watch.currentFingerprintDescription,
            hardware: hardwareProfile, memory: capture.0, capturedAt: capture.1, contextTokens: evidence.contextTokens,
            reserveGB: config.fitReserveGB, protected: occupancy.protectedPaths)
        let candidate = try ModelGuidanceAction.validate(original: evidence, fresh: fresh, taskID: taskID, path: path)
        guard let model = snapshot.models.first(where: { $0.item.path == path }),
              ModelTaskPresentation.isServable(model), !model.capabilities.isEmpty else {
            throw WorkflowEvidenceError.invalid("This model has no supported serving role. Use its task-specific panel instead.")
        }
        return ModelGuidanceReview(evidence: fresh, taskID: taskID, candidate: candidate,
            roles: UseCase.allCases.filter { model.capabilities.contains($0) },
            endpoint: endpoint.config, verified: isModelVerified(path))
    }

    func applyModelGuidance(_ review: ModelGuidanceReview, role: UseCase, enableEndpoint: Bool) async throws -> String {
        let fresh = try await reviewModelGuidance(evidence: review.evidence, taskID: review.taskID, path: review.candidate.modelPath)
        try ModelGuidanceAction.validateApplication(review: review, fresh: fresh, role: role,
            enableEndpoint: enableEndpoint, comparisonActive: comparison.activeRunID != nil)
        try savePreferredModel(fresh.candidate.modelPath, for: role)
        let saved = "Saved \(fresh.candidate.name) as preferred for \(role.title)."
        guard enableEndpoint else { return saved }
        if fresh.endpoint.enabled && fresh.endpoint.modelPath == fresh.candidate.modelPath {
            return "\(saved) Endpoint already configured for this model; check Run for its current status."
        }
        if fresh.endpoint.enabled { await endpoint.swap(to: fresh.candidate.modelPath) }
        else { await endpoint.enable(modelPath: fresh.candidate.modelPath, port: fresh.endpoint.port) }
        if let problem = endpoint.persistenceError ?? endpoint.lastError {
            throw WorkflowEvidenceError.invalid("\(saved) Endpoint needs attention: \(problem)")
        }
        if case .degraded(let reason) = endpoint.state {
            throw WorkflowEvidenceError.invalid("\(saved) Endpoint needs attention: \(reason)")
        }
        if case .running(let path, let port) = endpoint.state, path == fresh.candidate.modelPath {
            return "\(saved) Endpoint running on port \(port)."
        }
        return "\(saved) Endpoint requested; check Run for its current status."
    }

    /// Stop and unload permission for one served model. `workbenchManaged` waits for an in-flight fleet change.
    func servedModelChange(identity: String, workbenchManaged: Bool) -> ServedModelChange {
        ServedModelChange(
            historyLoaded: comparison.hasLoadedHistory,
            blockedByWork: occupancy.blocksStop(modelIdentity: identity),
            hostMemoryBusy: modelHosts.resourceBusy,
            endpointChanging: endpoint.isChanging,
            workbenchManaged: workbenchManaged)
    }

    /// Toolbar unload for a discovered server. Fleet slots stop through `EndpointChanges`.
    func unloadServing(_ server: ServerInfo) async -> Bool {
        guard servedModelChange(identity: server.modelIdentity, workbenchManaged: false).allowed else { return false }
        return await endpoint.unloadServer(server)
    }

    private struct OccupancyCacheKey: Equatable {
        let librarySnapshotVersion: UInt64
        let runningServers: [String]
        let endpointSlots: [String]
        let preferredModels: [UseCase: String]
        let retentionPaths: Set<String>
        let verificationPath: String?
        let servingProfilePath: String?
        let modelUpdatePaths: [String]
        let inferenceTaskPaths: Set<String>
        let servedTaskPaths: Set<String>
        let workSessionPaths: [String]
        let promptTestIdentity: String?
        let hostedComparisonPaths: [String]
        let comparisonVariants: [String]
        let conversionPaths: [String]
    }

    /// Every model active work holds: running and endpoint servers, preferences,
    /// verification, comparisons, Library tasks and the active conversion.
    var occupancy: ModelOccupancy {
        let runningServers = modelWorkflow.servers.filter { $0.state?.lowercased() == "running" }
            .flatMap { [$0.repo, $0.path].compactMap { $0 } }
            + servingInventory.snapshot.services.filter { $0.isLocal && ($0.server?.state == "running" || $0.residency == .loaded || $0.stale) }
            .flatMap { [$0.modelID] + [$0.modelPath].compactMap { $0 } }
        let endpointSlots = endpoint.fleet.slots.filter(\.enabled).map(\.modelPath)
        let preferredModels = recommendationPreferences.preferredModelIDs
        let retentionPaths = modelPurposes.protectedPaths
        let verificationPath = verification.activeModelPath
        let servingProfilePath = servingProfiles.activeID.flatMap { id in
            servingProfiles.profiles.first(where: { $0.id == id })?.modelPath
        }
        let modelUpdatePaths = modelUpdates.protectedPaths
        let inferenceTaskPaths = inferenceTasks.activeModelPaths
        let servedTaskPaths = servedTasks.activeModelPaths
        let workSessionPaths = [useWorkspace.activeServer?.path, useWorkspace.activeServer?.modelIdentity].compactMap { $0 }
        let promptTestIdentity = endpointTest.activeServer?.modelIdentity
        let hostedComparisonPaths = hostedComparison.activeRunID.flatMap { id in
            hostedComparison.records.first(where: { $0.id == id })?.targets.compactMap(\.localPath)
        } ?? []
        let comparisonVariants = comparison.activeRunID.flatMap { id in
            comparison.runs.first(where: { $0.id == id })?.variants
        } ?? []
        let conversionPaths = (modelWorkflow.workflow.state == .queued || modelWorkflow.workflow.state == .running)
            ? [modelWorkflow.workflow.outputPath, modelWorkflow.workflow.sourcePath]
            : []

        let key = OccupancyCacheKey(
            librarySnapshotVersion: librarySnapshotVersion,
            runningServers: runningServers,
            endpointSlots: endpointSlots,
            preferredModels: preferredModels,
            retentionPaths: retentionPaths,
            verificationPath: verificationPath,
            servingProfilePath: servingProfilePath,
            modelUpdatePaths: modelUpdatePaths,
            inferenceTaskPaths: inferenceTaskPaths,
            servedTaskPaths: servedTaskPaths,
            workSessionPaths: workSessionPaths,
            promptTestIdentity: promptTestIdentity,
            hostedComparisonPaths: hostedComparisonPaths,
            comparisonVariants: comparisonVariants,
            conversionPaths: conversionPaths
        )
        if let cached = occupancyCache, cached.key == key {
            return cached.value
        }

        var occupancy = ModelOccupancy(library: libraryIndex.occupancyPaths)
        occupancy.add(runningServers, for: .runningServer)
        occupancy.add(endpointSlots, for: .endpoint)
        occupancy.add(preferredModels.values, for: .preference)
        occupancy.add(retentionPaths, for: .retention)
        occupancy.add([verificationPath].compactMap { $0 }, for: .verification)
        occupancy.add([servingProfilePath].compactMap { $0 }, for: .verification)
        occupancy.add(modelUpdatePaths, for: .modelUpdate)
        occupancy.add(inferenceTaskPaths, for: .inferenceTask)
        occupancy.add(servedTaskPaths, for: .servedTask)
        occupancy.add(workSessionPaths, for: .workSession)
        occupancy.add([promptTestIdentity].compactMap { $0 }, for: .promptTest)
        occupancy.add(hostedComparisonPaths, for: .hostedComparison)
        occupancy.add(comparisonVariants, for: .comparison)
        occupancy.add(conversionPaths, for: .conversion)
        occupancyCache = (key: key, value: occupancy)
        return occupancy
    }

    /// Apply the premium feature toggles from the current config: attach or
    /// detach the quality gate, start or stop watch monitoring. Idempotent;
    /// called at app launch and after every config save.
    func applyFeatureToggles(startWatch: Bool = true) {
        // Prewarm the environment fingerprint probe off the main thread when
        // no coalesced runtime check is already in flight.
        if !isCheckingRuntime {
            WatchCoordinator.prewarmEnvironmentProbe()
        }
        if config.verificationEnabled {
            verification.attach(to: modelWorkflow)
        } else {
            verification.detach(from: modelWorkflow)
        }
        if config.watchEnabled {
            if startWatch {
                watch.startMonitoring()
            }
        } else {
            watch.stopMonitoring()
        }
    }

    /// Whether launch-time live work has started; views that fetch on their own wait for it.
    private(set) var liveServicesStarted = false

    /// Launch-time live work against the user's real config and state: the
    /// quality gate, watch and endpoint supervision, resource sampling, GGUF
    /// folder discovery, and the first scan with workflow reconciliation. Skipped
    /// in a hosted unit-test process so the suite never starts or stops real servers.
    @discardableResult
    func startLiveServices(environment: [String: String] = ProcessInfo.processInfo.environment) -> Task<Void, Never>? {
        guard !WorkbenchStatePaths.isHostedUnitTest(environment) else { return nil }
        guard !liveServicesStarted else { return nil }
        liveServicesStarted = true
        if isCheckingRuntime { refreshRuntimeReport() }
        applyFeatureToggles(startWatch: false)
        startConversionMonitoring()
        let startup = Task { [weak self] in
            guard let self else { return }
            async let defaults: Void = self.endpoint.refreshDefaultsForDisplay()
            await self.refreshManagedModelRecords()
            await self.comparison.waitForHistory()
            await self.endpoint.startMonitoring(on: self.liveClock)
            await self.frontDoor.startProtected(using: self.endpoint)
            if let digest = self.endpoint.fleet.frontDoor?.apiKeySHA256 {
                do {
                    try EndpointCredentialStore.syncActiveAgentKeyFile(for: digest)
                } catch {
                    self.frontDoor.reportKeyFileFailure(error, path: EndpointCredentialStore.activeAgentKeyFileURL.path)
                }
            }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            if self.config.watchEnabled {
                self.watch.startMonitoring()
            }
            self.inferenceTasks.beginActiveTaskRecovery()
            await self.useWorkspace.load()
            await self.servedTasks.refreshHistories()
            await self.refreshDiscoveredRoots()
            await defaults
        }
        resources.startMonitoring()
        liveClock.addConsumer { [servingInventory, liveClock] in
            await servingInventory.refreshForTick(elapsed: liveClock.interval)
        }
        liveClock.addConsumer { [resources] in await resources.refreshServers() }
        liveClock.addConsumer { [weak modelWorkflow] in await modelWorkflow?.refreshServers() }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeOcclusionStateNotification, object: nil, queue: .main) { [liveClock, resources] _ in
            Task { @MainActor in
                if liveClock.visibilityChanged() { resources.wake() }
            }
        }
        liveClock.start()
        loadLibraryIfNeeded()
        return startup
    }

    /// Default GGUF folders that Settings and Setup suggest, discovered off the main actor.
    func refreshDiscoveredRoots() async {
        discoveredRoots = await Task.detached(priority: .utility) { Config.discoverGgufRoots() }.value
    }

    /// Protected paths for advice, the disk table, and source cleanup. Unloaded history refuses.
    func reclaimOwnership() -> ReclaimOwnership {
        if !comparison.hasLoadedHistory {
            return ReclaimOwnership(paths: occupancy.protectedPaths, refusal: ReclaimOwnership.comparisonUnavailable)
        }
        if !modelPurposes.hasLoadedHistory || modelPurposes.isSaving {
            return ReclaimOwnership(paths: occupancy.protectedPaths, refusal: ReclaimOwnership.purposesUnavailable)
        }
        return ReclaimOwnership(paths: occupancy.protectedPaths, refusal: nil)
    }

    /// Recompute Disk Pressure Advisor opportunities from the latest
    /// snapshot, duplicate groups, usage evidence, and verification status.
    func analyzeReclaim() {
        let ownership = reclaimOwnership()
        guard ownership.ready else {
            reclaim.analyze(snapshot: nil, duplicates: [], lastUsedByPath: [:], isVerified: { _ in false }, occupiedPaths: ownership.paths)
            return
        }
        let protected = ownership.paths
        reclaim.analyze(
            snapshot: librarySnapshot,
            duplicates: scanResult?.duplicates ?? [],
            lastUsedByPath: usage.lastUsedByPath,
            isVerified: { [weak self] path in self?.isModelVerified(path) ?? false },
            occupiedPaths: protected,
            staleDays: config.reclaimStaleDays,
            measuredSuperseded: ComparisonInsights.superseded(models: librarySnapshot?.models ?? [], runs: comparison.runs, workflow: workflowEvidence.records, environment: watch.currentFingerprintDescription, protected: protected, promptSets: comparison.promptSets)
        )
    }

    /// Provenance timeline for one model, assembled read-only from the
    /// stores the app already keeps (premium spec 07).
    func lineage(for path: String) -> ModelLineage {
        Self.assembleLineage(
            path: path,
            models: librarySnapshot?.models ?? [],
            workflows: modelWorkflow.history,
            reports: verification.reports,
            runs: comparison.runs,
            lastUsedByPath: usage.lastUsedByPath,
            transactions: wiring.transactions,
            quarantineDir: config.quarantineDir
        )
    }

    /// Reads the quarantine ledger and assembles model lineage off the main actor.
    func lineageAsync(for path: String) async -> ModelLineage {
        let models = librarySnapshot?.models ?? []
        let workflows = modelWorkflow.history
        let reports = verification.reports
        let runs = comparison.runs
        let lastUsedByPath = usage.lastUsedByPath
        let transactions = wiring.transactions
        let quarantineDir = config.quarantineDir
        return await WorkbenchIO.perform {
            Self.assembleLineage(
                path: path,
                models: models,
                workflows: workflows,
                reports: reports,
                runs: runs,
                lastUsedByPath: lastUsedByPath,
                transactions: transactions,
                quarantineDir: quarantineDir
            )
        }
    }

    private nonisolated static func assembleLineage(
        path: String,
        models: [LibraryModel],
        workflows: [ConversionWorkflow],
        reports: [VerificationReport],
        runs: [ComparisonRun],
        lastUsedByPath: [String: Date],
        transactions: [WiringTransaction],
        quarantineDir: String
    ) -> ModelLineage {
        let canonicalPath = HFRepoID.serveIdentity(for: path)
        let item = models.first(where: {
            HFRepoID.serveIdentity(for: $0.item.path) == canonicalPath
                || $0.outputPaths.contains(where: { HFRepoID.serveIdentity(for: $0) == canonicalPath })
        })?.item
        return LineageIndexer.assemble(
            modelPath: path,
            item: item,
            workflows: workflows,
            reports: reports,
            runs: runs,
            lastUsedByPath: lastUsedByPath,
            transactions: transactions,
            quarantineRecords: Quarantine.ledger(quarantineDir: quarantineDir)
        )
    }
}
