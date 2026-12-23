import Foundation
import XCTest

@testable import mlx_workbench

private final class LockedRoots: @unchecked Sendable {
    private let lock = NSLock()
    private var roots: [String]?

    var value: [String]? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return roots
        }
        set {
            lock.lock()
            roots = newValue
            lock.unlock()
        }
    }
}

final class AppHostHealthTests: XCTestCase {
    @MainActor
    func testHostedStartLiveServicesRefusesLiveWork() {
        let app = AppHost(config: Config.defaults(ggufRoots: []), agentHealth: .notConfigured, runtimeReport: .checking)
        XCTAssertNil(app.startLiveServices(environment: ["XCTestConfigurationFilePath": "/tmp/session.xctestconfiguration"]))
        XCTAssertFalse(app.liveServicesStarted)
        XCTAssertFalse(app.watch.isMonitoring)
        XCTAssertFalse(app.endpoint.isMonitoring)
        XCTAssertFalse(app.resources.isMonitoring)
    }

    @MainActor
    func testManagedModelRecordRefreshPublishesStoreRecords() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("apphost-managed-records-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ManagedModelInstallStore(store: JSONStore(fileURL: root.appendingPathComponent("managed.json")))
        let install = ManagedModelInstall(
            repo: "owner/model",
            revision: String(repeating: "a", count: 40),
            path: root.appendingPathComponent("managed/owner/model").path,
            signature: "weights",
            installedAt: Date(timeIntervalSince1970: 10)
        )
        try await store.record(install)
        let app = AppHost(
            config: Config.defaults(ggufRoots: []),
            agentHealth: .notConfigured,
            runtimeReport: .checking,
            managedModels: store
        )
        XCTAssertEqual(app.managedModelRecords, [])
        await app.refreshManagedModelRecords()
        XCTAssertEqual(app.managedModelRecords, [install])
        XCTAssertEqual(app.managedModelRecordsCoordinator.records, [install])
    }

    @MainActor
    func testManagedStorageRemainsInTheReviewedCleanupScope() {
        var config = Config.defaults(ggufRoots: [])
        config.mlxRoots = ["/external/mlx"]
        config.outputDir = "/managed/models"
        let app = AppHost(config: config, agentHealth: .notConfigured, runtimeReport: .checking)
        XCTAssertEqual(app.config.ggufRoots, [])
        XCTAssertEqual(app.reclaim.ggufRoots(), ["/managed/models"])
        XCTAssertEqual(app.modelStorageRoots, ["/external/mlx", "/managed/models"])
        XCTAssertTrue(PrepareWorkflowPresentation.sourceCleanupIsPossible(
            sourceLocation: "/managed/models/managed/org/model/revision/source.gguf", roots: app.modelStorageRoots))
        XCTAssertFalse(PrepareWorkflowPresentation.sourceCleanupIsPossible(
            sourceLocation: "/unselected/model.gguf", roots: app.modelStorageRoots))
    }

    func testNormalizeAgentPathTrimsWhitespace() async {
        let result = await MainActor.run { AppHost.normalizeAgentPath("  /tmp/mlx ") }
        XCTAssertEqual(result, "/tmp/mlx")
    }

    func testCheckAgentHealthReturnsNotConfiguredForBlankPath() async {
        let result = await MainActor.run { AppHost.checkAgentHealth(path: " \n\t ", cli: CLIProcess()) }
        XCTAssertEqual(result, .notConfigured)
    }

    func testCheckAgentHealthAcceptsLeadingAndTrailingWhitespace() async throws {
        let tmp = try makeTempDirectory()
        defer { cleanup(tmp) }

        let scriptsPath = tmp.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptsPath, withIntermediateDirectories: true)
        let scriptPath = scriptsPath.appendingPathComponent("mlx-agent", isDirectory: false)
        FileManager.default.createFile(atPath: scriptPath.path, contents: Data("print('ok')".utf8))
        defer {
            try? FileManager.default.removeItem(atPath: scriptPath.path)
        }

        let result = await MainActor.run { AppHost.checkAgentHealth(path: "  \(tmp.path)  ", cli: CLIProcess()) }
        XCTAssertEqual(result, .ready(path: tmp.path, cli: scriptPath.path))
    }

    func testCheckAgentHealthRejectsDirectoryWhereScriptPathShouldBeFile() async throws {
        let tmp = try makeTempDirectory()
        defer { cleanup(tmp) }

        let scriptDir = tmp.appendingPathComponent("scripts/mlx-agent", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)

        let result = await MainActor.run { AppHost.checkAgentHealth(path: tmp.path, cli: CLIProcess()) }
        switch result {
        case .notFound(let path, let cliPath):
            XCTAssertEqual(path, tmp.path)
            XCTAssertEqual(cliPath, scriptDir.path)
        default:
            XCTFail("expected notFound when mlx-agent is a directory, got \(result)")
        }
    }

    func testCLIProcessNormalizesPathBeforeHealthCheck() async throws {
        let tmp = try makeTempDirectory()
        defer { cleanup(tmp) }

        let scriptsPath = tmp.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptsPath, withIntermediateDirectories: true)
        let scriptPath = scriptsPath.appendingPathComponent("mlx-agent", isDirectory: false)
        FileManager.default.createFile(atPath: scriptPath.path, contents: Data("print('ok')".utf8))
        defer {
            try? FileManager.default.removeItem(atPath: scriptPath.path)
        }

        let health = await MainActor.run { CLIProcess().agentHealth(agentPath: "  \(tmp.path)  ") }
        XCTAssertTrue(health.ok)
        XCTAssertEqual(health.path, tmp.path)
        XCTAssertEqual(health.cli, scriptPath.path)
    }

    func testCatalogRefreshFailurePreservesCorruptStateAndActualDetail() async throws {
        let root = try makeTempDirectory()
        defer { cleanup(root) }

        let store = CatalogStore(appSupportDirectory: { root })
        let cacheDirectory = store.cacheURL().deletingLastPathComponent()
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: store.cacheURL())

        let client = CatalogClient(
            provider: ThrowingCatalogProvider(error: .invalidPayload("fixture payload rejected"))
        )
        let host = await MainActor.run {
            AppHost(
                catalogStore: store,
                catalogClient: client,
                config: Config.defaults(),
                now: { Date(timeIntervalSinceReferenceDate: 100) }
            )
        }

        await host.refreshCatalog()

        let state = await MainActor.run { host.catalog }
        switch state {
        case .corrupt(let message):
            XCTAssertTrue(message.contains("Metadata validation failed: fixture payload rejected"))
            XCTAssertFalse(message.contains("(message)"))
        default:
            XCTFail("expected corrupt state with refresh detail, got \(state)")
        }
    }

    func testCatalogMissingCacheReflectsProviderConfiguration() async throws {
        let configuredRoot = try makeTempDirectory()
        let unconfiguredRoot = try makeTempDirectory()
        defer {
            cleanup(configuredRoot)
            cleanup(unconfiguredRoot)
        }

        let configuredHost = await MainActor.run {
            AppHost(
                catalogStore: CatalogStore(appSupportDirectory: { configuredRoot }),
                catalogClient: CatalogClient(provider: StaticCatalogProvider()),
                config: Config.defaults(),
                now: { Date(timeIntervalSinceReferenceDate: 100) }
            )
        }
        let unconfiguredHost = await MainActor.run {
            AppHost(
                catalogStore: CatalogStore(appSupportDirectory: { unconfiguredRoot }),
                catalogClient: CatalogClient(),
                config: Config.defaults(),
                now: { Date(timeIntervalSinceReferenceDate: 100) }
            )
        }

        let configuredState = await MainActor.run { configuredHost.catalog }
        let unconfiguredState = await MainActor.run { unconfiguredHost.catalog }

        XCTAssertEqual(configuredState, .missing)
        switch unconfiguredState {
        case .unavailable(let message):
            XCTAssertFalse(message.isEmpty)
        default:
            XCTFail("expected unavailable state without a provider, got \(unconfiguredState)")
        }
    }

    func testRefreshWithoutProviderAndCacheRemainsUnavailable() async throws {
        let root = try makeTempDirectory()
        defer { cleanup(root) }

        let host = await MainActor.run {
            AppHost(
                catalogStore: CatalogStore(appSupportDirectory: { root }),
                catalogClient: CatalogClient(),
                config: Config.defaults(),
                now: { Date(timeIntervalSinceReferenceDate: 100) }
            )
        }

        await host.refreshCatalog()

        let state = await MainActor.run { host.catalog }
        switch state {
        case .unavailable(let message):
            XCTAssertFalse(message.isEmpty)
        default:
            XCTFail("expected unavailable state after no-provider refresh, got \(state)")
        }
    }

    func testRefreshFailurePreservesCurrentAndStaleFreshness() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let currentRoot = try makeTempDirectory()
        let staleRoot = try makeTempDirectory()
        defer {
            cleanup(currentRoot)
            cleanup(staleRoot)
        }

        let currentStore = CatalogStore(appSupportDirectory: { currentRoot })
        try currentStore.save(makeSnapshot(fetchedAt: now.addingTimeInterval(-1)))
        let staleStore = CatalogStore(appSupportDirectory: { staleRoot })
        try staleStore.save(makeSnapshot(fetchedAt: now.addingTimeInterval(-CatalogFreshness.metadataTTL - 1)))

        let failingClient = CatalogClient(
            provider: ThrowingCatalogProvider(error: .unavailable("fixture provider offline"))
        )
        let currentHost = await MainActor.run {
            AppHost(
                catalogStore: currentStore,
                catalogClient: failingClient,
                config: Config.defaults(),
                now: { now }
            )
        }
        let staleHost = await MainActor.run {
            AppHost(
                catalogStore: staleStore,
                catalogClient: failingClient,
                config: Config.defaults(),
                now: { now }
            )
        }

        await currentHost.refreshCatalog()
        await staleHost.refreshCatalog()

        let currentState = await MainActor.run { currentHost.catalog }
        let staleState = await MainActor.run { staleHost.catalog }
        switch currentState {
        case .currentFailure(_, let message):
            XCTAssertTrue(message.contains("fixture provider offline"))
        default:
            XCTFail("expected current freshness after refresh failure, got \(currentState)")
        }
        switch staleState {
        case .staleFailure(_, let message):
            XCTAssertTrue(message.contains("fixture provider offline"))
        default:
            XCTFail("expected stale freshness after refresh failure, got \(staleState)")
        }
    }

    func testActivityPresentationRendersQueuedRunningCompletedAndFailedCards() {
        XCTAssertEqual(ActivityWorkflowCardPresentation(workflow: makeOperationalWorkflow(state: .queued), job: nil, snapshot: nil).stateTitle, "Queued")
        XCTAssertEqual(ActivityWorkflowCardPresentation(workflow: makeOperationalWorkflow(state: .running), job: nil, snapshot: nil).stateTitle, "Running")
        XCTAssertEqual(ActivityWorkflowCardPresentation(workflow: makeOperationalWorkflow(state: .completed), job: nil, snapshot: nil).stateTitle, "Completed")
        XCTAssertEqual(ActivityWorkflowCardPresentation(workflow: makeOperationalWorkflow(state: .failed, errorMessage: "converter exited 9"), job: nil, snapshot: nil).workflow.errorMessage, "converter exited 9")
    }

    func testActivityCompletedOutputRoutesToLibraryAndRun() {
        let model = makeOperationalModel(path: "/models/atlas-mlx", status: "ready")
        let workflow = makeOperationalWorkflow(state: .completed, completedModelPath: model.item.path)
        let card = ActivityWorkflowCardPresentation(workflow: workflow, job: nil, snapshot: makeOperationalSnapshot(models: [model]))
        XCTAssertEqual(card.actions, [.openInLibrary(model.item.path), .runModel(workflow)])
    }

    /// Completed speech models can open their inspector or preview a typed endpoint.
    func testActivityCompletedSpeechOutputOffersLibraryAndRun() {
        let speech = ModelTask(type: .speechToText, useCases: ["transcription"], source: "registry", confidence: "confirmed")
        let model = makeOperationalModel(path: "/models/asr-mlx", status: "ready", task: speech)
        let workflow = makeOperationalWorkflow(state: .completed, completedModelPath: model.item.path)
        let card = ActivityWorkflowCardPresentation(workflow: workflow, job: nil, snapshot: makeOperationalSnapshot(models: [model]))
        XCTAssertEqual(card.actions, [.openInLibrary(model.item.path), .runModel(workflow)])
    }

    func testActivityFailureOffersRetryPreview() {
        let workflow = makeOperationalWorkflow(state: .failed, errorMessage: "failed exactly")
        let source = makeOperationalModel(path: workflow.sourcePath, status: "pending").item
        let card = ActivityWorkflowCardPresentation(
            workflow: workflow,
            job: nil,
            snapshot: nil,
            sourceEvidence: source,
            agentReady: true,
            convertRuntimeReady: true
        )
        XCTAssertEqual(card.actions, [.retryPreview(workflow)])
    }

    func testActivityRetryRequiresCurrentUsableSourceAndPrerequisites() {
        let workflow = makeOperationalWorkflow(state: .failed, errorMessage: "historic failure")
        let source = makeOperationalModel(path: workflow.sourcePath, status: "pending").item

        XCTAssertFalse(ActivityWorkflowCardPresentation(workflow: workflow, job: nil, snapshot: nil).actions.contains(.retryPreview(workflow)))
        XCTAssertFalse(ActivityWorkflowCardPresentation(workflow: workflow, job: nil, snapshot: nil, sourceEvidence: source, agentReady: false, convertRuntimeReady: true).actions.contains(.retryPreview(workflow)))
        XCTAssertFalse(ActivityWorkflowCardPresentation(workflow: workflow, job: nil, snapshot: nil, sourceEvidence: source, agentReady: true, convertRuntimeReady: false).actions.contains(.retryPreview(workflow)))
    }

    func testRunPresentationShowsAuthoritativeActiveServer() {
        let model = makeOperationalModel(path: "/models/atlas-mlx", status: "ready")
        let server = ServerInfo(repo: model.item.path, runtime: "mlx_lm", port: 8766, pid: 412, state: "running", logPath: "/logs/serve.log", startedAt: "2026-08-25T12:00:00Z", receipt: "serve-receipt")
        let presentation = RunPresentation(workflow: makeOperationalWorkflow(state: .completed, serveState: .running, completedModelPath: model.item.path), model: model, servers: [server])
        XCTAssertEqual(presentation.modelPath, model.item.path)
        XCTAssertEqual(presentation.activeServer?.port, 8766)
        XCTAssertEqual(presentation.activeServer?.pid, 412)
        XCTAssertEqual(presentation.activeServer?.receipt, "serve-receipt")
        XCTAssertEqual(presentation.activeServer?.logPath, "/logs/serve.log")
    }

    func testRunRequiresRuntimeValidationThroughPreviewBeforeConfirmation() {
        let presentation = RunPresentation(workflow: makeOperationalWorkflow(state: .completed, completedModelPath: "/models/atlas-mlx"), model: makeOperationalModel(path: "/models/atlas-mlx", status: "ready"), servers: [])
        XCTAssertTrue(presentation.canPreview)
        XCTAssertFalse(presentation.canConfirm)
    }

    func testReadySelectionCannotReuseAnotherModelsConfirmation() {
        let selected = makeOperationalModel(path: "/models/arbitrary-mlx", status: "ready")
        let workflow = makeOperationalWorkflow(
            state: .completed,
            serveState: .readyToConfirm,
            completedModelPath: "/models/atlas-mlx"
        )
        let presentation = RunPresentation(
            workflow: workflow,
            model: selected,
            servers: []
        )

        XCTAssertNil(presentation.modelPath)
        XCTAssertTrue(presentation.canPreview)
        XCTAssertFalse(presentation.canConfirm)
        XCTAssertNil(presentation.selectionError)
    }

    func testRunPresentationMatchesOnlySelectedModelsServer() {
        let model = makeOperationalModel(path: "/models/atlas-mlx", status: "ready")
        let unrelated = ServerInfo(repo: "/models/other-mlx", runtime: "mlx_lm", port: 9001, pid: 1, state: "running", logPath: "/logs/other.log", startedAt: nil, receipt: "other")
        let selected = ServerInfo(repo: model.item.path, runtime: "mlx_lm", port: 9002, pid: 2, state: "running", logPath: "/logs/selected.log", startedAt: nil, receipt: "selected")
        let workflow = makeOperationalWorkflow(state: .completed, completedModelPath: model.item.path)

        let multiple = RunPresentation(workflow: workflow, model: model, servers: [unrelated, selected])
        XCTAssertEqual(multiple.activeServer, selected)
        XCTAssertFalse(multiple.canPreview)

        let unrelatedOnly = RunPresentation(workflow: workflow, model: model, servers: [unrelated])
        XCTAssertNil(unrelatedOnly.activeServer)
        XCTAssertTrue(unrelatedOnly.canPreview)
    }

    @MainActor
    func testCoordinatorStopsOnlySelectedModelsServer() async {
        let unrelated = ServerInfo(repo: "/models/other-mlx", runtime: "mlx_lm", port: 9001, pid: 1, state: "running", logPath: nil, startedAt: nil, receipt: "other")
        let selected = ServerInfo(repo: "/models/atlas-mlx", runtime: "mlx_lm", port: 9002, pid: 2, state: "running", logPath: nil, startedAt: nil, receipt: "selected")
        var stoppedPorts: [Int] = []
        let api = ModelWorkflowAPI(
            convertPreview: { _, _, _ in [:] },
            convertStart: { _, _, _, _ in [:] },
            convertStatus: { [] },
            servePreview: { _, _, _ in [:] },
            serveStart: { _, _, _, _ in [:] },
            serveStatus: { [unrelated, selected] },
            serveStop: { port in
                stoppedPorts.append(port)
                return [:]
            }
        )
        let coordinator = ModelWorkflowCoordinator(
            api: api,
            persistence: ModelWorkflowPersistence(load: { [] }, upsert: { _ in })
        )

        await coordinator.refreshOperationalStatus()
        await coordinator.stopServer(modelPath: "/models/atlas-mlx")

        XCTAssertEqual(stoppedPorts, [9002])
    }

    func testHomeNextActionForNoRootsIsConfiguration() {
        let action = makeHomeAction(rootsConfigured: false)
        XCTAssertEqual(action.kind, .configure)
        XCTAssertEqual(action.route, "settings")
    }

    func testHomeNextActionForNoScanIsLibraryScan() {
        let action = makeHomeAction(snapshot: nil)
        XCTAssertEqual(action.kind, .scan)
        XCTAssertEqual(action.route, "models")
    }

    func testHomeNextActionForActiveJobIsActivity() {
        let action = makeHomeAction(workflow: makeOperationalWorkflow(state: .running, receipt: "receipt"))
        XCTAssertEqual(action.kind, .activity)
        XCTAssertEqual(action.route, "jobs")
        XCTAssertEqual(action.reason, "A conversion is running; Activity has the authoritative receipt and live status.")
    }

    func testHomeNextActionForCompletedOutputIsRun() {
        let model = makeOperationalModel(path: "/models/atlas-mlx", status: "ready")
        let action = makeHomeAction(
            workflow: makeOperationalWorkflow(state: .completed, completedModelPath: model.item.path),
            snapshot: makeOperationalSnapshot(models: [model])
        )
        XCTAssertEqual(action.kind, .run("/models/atlas-mlx"))
        XCTAssertEqual(action.route, "serve")
    }

    func testHomeDoesNotRunArbitraryReadyLibraryModel() {
        let model = makeOperationalModel(path: "/models/arbitrary-mlx", status: "ready")
        let action = makeHomeAction(snapshot: makeOperationalSnapshot(models: [model]))
        XCTAssertEqual(action.kind, .library)
        XCTAssertEqual(action.route, "models")
    }

    func testHomeNextActionForFailureIsActivityWithExactReason() {
        let action = makeHomeAction(workflow: makeOperationalWorkflow(state: .failed, errorMessage: "receipt reported conversion failure"))
        XCTAssertEqual(action.kind, .activity)
        XCTAssertEqual(action.reason, "receipt reported conversion failure")
        XCTAssertEqual(action.route, "jobs")
    }

    func testDiscoverGgufRootsIncludesHiddenModelsDirectory() throws {
        let home = try makeTempDirectory()
        defer { cleanup(home) }
        let hiddenModels = home.appendingPathComponent(".models", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenModels, withIntermediateDirectories: true)

        XCTAssertEqual(Config.discoverGgufRoots(home: home), [hiddenModels.path])
    }

    func testDiscoverGgufRootsAppendsLMStudiosDownloadsFolderAfterItsOwnCandidates() throws {
        let home = try makeTempDirectory().standardizedFileURL
        defer { cleanup(home) }
        let hub = try makeDirectory(".cache/huggingface/hub", in: home)
        let models = try makeDirectory("models", in: home)
        let shelf = try makeDirectory("Volumes/External/lms", in: home)
        try writeLMStudioSettings(#"{"downloadsFolder": "\#(shelf.path)"}"#, in: home)

        XCTAssertEqual(Config.discoverGgufRoots(home: home), [hub.path, models.path, shelf.path])
    }

    func testDiscoverGgufRootsSkipsAnLMStudioFolderInsideADiscoveredRoot() throws {
        let home = try makeTempDirectory().standardizedFileURL
        defer { cleanup(home) }
        let hidden = try makeDirectory(".models", in: home)
        _ = try makeDirectory(".models/lmstudio", in: home)
        try writeLMStudioSettings(#"{"downloadsFolder": "~/.models/lmstudio"}"#, in: home)
        XCTAssertEqual(Config.discoverGgufRoots(home: home), [hidden.path])

        let models = try makeDirectory("models", in: home)
        _ = try makeDirectory("models/lms", in: home)
        try writeLMStudioSettings(#"{"downloadsFolder": "~/MODELS/lms"}"#, in: home)
        XCTAssertEqual(Config.discoverGgufRoots(home: home), [hidden.path, models.path], "a case-variant spelling is the same folder")
    }

    func testDiscoverGgufRootsSkipsAnLMStudioFolderSpelledThroughASymlinkIntoADiscoveredRoot() throws {
        let home = try makeTempDirectory().standardizedFileURL
        defer { cleanup(home) }
        let hidden = try makeDirectory(".models", in: home)
        let shelf = try makeDirectory(".models/lmstudio", in: home)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("lms"), withDestinationURL: shelf)
        try writeLMStudioSettings(#"{"downloadsFolder": "~/lms"}"#, in: home)
        XCTAssertEqual(Config.discoverGgufRoots(home: home), [hidden.path], "a symlink to a folder inside a discovered root")

        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("alias"), withDestinationURL: hidden)
        try writeLMStudioSettings(#"{"downloadsFolder": "~/alias/lmstudio"}"#, in: home)
        XCTAssertEqual(Config.discoverGgufRoots(home: home), [hidden.path], "a folder spelled through a symlink to a discovered root")
    }

    func testDiscoverGgufRootsKeepsAnLMStudioFolderTheRootsScanDoesNotReach() throws {
        let home = try makeTempDirectory().standardizedFileURL
        defer { cleanup(home) }
        let hidden = try makeDirectory(".models", in: home)
        let stashed = try makeDirectory(".models/.stash/lms", in: home)
        let link = home.appendingPathComponent("lms")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: stashed)
        try writeLMStudioSettings(#"{"downloadsFolder": "~/lms"}"#, in: home)
        XCTAssertEqual(Config.discoverGgufRoots(home: home), [hidden.path, link.path], "a symlink into a hidden folder below a discovered root")

        let drive = try makeDirectory("drive/lms", in: home)
        let linked = hidden.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: drive)
        try writeLMStudioSettings(#"{"downloadsFolder": "~/.models/linked"}"#, in: home)
        XCTAssertEqual(Config.discoverGgufRoots(home: home), [hidden.path, linked.path], "a symlinked folder below a discovered root")
    }

    func testDiscoverGgufRootsIgnoresAMissingOrOversizedLMStudioSetting() throws {
        let home = try makeTempDirectory().standardizedFileURL
        defer { cleanup(home) }
        let shelf = try makeDirectory("lms", in: home)
        try writeLMStudioSettings(#"{"downloadsFolder": "~/gone"}"#, in: home)
        XCTAssertEqual(Config.discoverGgufRoots(home: home), [])

        let padding = String(repeating: "x", count: LMStudioShelfResolver.settingsByteLimit)
        try writeLMStudioSettings(#"{"downloadsFolder": "\#(shelf.path)", "pad": ""# + padding + #""}"#, in: home)
        XCTAssertEqual(Config.discoverGgufRoots(home: home), [])
    }

    func testCoercionKeepsMissingOrInvalidGGUFRootsEmptyWithoutDiscovery() throws {
        let unexpected = { () -> [String] in
            XCTFail("coercing model locations must not discover folders")
            return []
        }
        XCTAssertEqual(coerce(["gguf_roots": ["/models/a"]], discoverGgufRoots: unexpected).ggufRoots, ["/models/a"])
        XCTAssertEqual(coerce(["gguf_roots": [String]()], discoverGgufRoots: unexpected).ggufRoots, [])
        XCTAssertEqual(coerce([:], discoverGgufRoots: unexpected).ggufRoots, [])
        XCTAssertEqual(coerce(["gguf_roots": 7], discoverGgufRoots: unexpected).ggufRoots, [])
        let tooMany = Array(repeating: "/r", count: Config.MAX_ROOTS + 1)
        XCTAssertEqual(coerce(["gguf_roots": tooMany], discoverGgufRoots: unexpected).ggufRoots, [])

        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("mlx-mac/Services/AppConfig.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(source.range(of: "func coerce("))
        let end = try XCTUnwrap(source.range(of: "private func encode("))
        XCTAssertFalse(source[start.lowerBound..<end.lowerBound].contains("Config.defaults()"))
    }

    func testDiscoverGgufRootsDoesNotOpenANonRegularLMStudioSettingsFile() throws {
        let home = try makeTempDirectory().standardizedFileURL
        defer { cleanup(home) }
        let settings = home.appendingPathComponent(".lmstudio/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(settings.path, 0o600), 0)
        defer {
            // Releases a reader blocked opening the pipe.
            let writer = open(settings.path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
        }

        let finished = expectation(description: "discovery returns")
        let roots = LockedRoots()
        DispatchQueue.global().async {
            roots.value = Config.discoverGgufRoots(home: home)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(roots.value, [])
    }

    func testDoctorDoesNotClaimCleanInventoryBeforeSuccessfulRun() {
        XCTAssertFalse(DoctorCheckState.notRun.isClean)
        XCTAssertFalse(DoctorCheckState.running.isClean)
        XCTAssertFalse(DoctorCheckState.failed("fixture request failed").isClean)
        XCTAssertTrue(DoctorCheckState.notRun.message.contains("has not been checked"))

        let result = DoctorResult(findings: [], prune_count: 0, preview_hash: nil, reclaimedBytes: nil, removed: nil)
        let state = DoctorCheckState.completed(result)
        XCTAssertTrue(state.isClean)
        XCTAssertTrue(state.message.contains("latest doctor run"))
    }

    func testDoctorPrunableItemsPreventCleanInventoryMessage() {
        let result = DoctorResult(findings: [], prune_count: 2, preview_hash: nil, reclaimedBytes: nil, removed: nil)
        let state = DoctorCheckState.completed(result)
        XCTAssertFalse(state.isClean)
        XCTAssertEqual(state.pruneCount, 2)
        XCTAssertTrue(state.message.contains("inventory issues"))
    }

    func testDoctorPendingFailedAndClearedStatesDoNotExposeEarlierFindings() {
        let finding = DoctorFinding(path: "/models/incomplete", kind: "incomplete", message: "missing weights", size: nil)
        var state = DoctorCheckState.completed(DoctorResult(findings: [finding], prune_count: 1, preview_hash: nil, reclaimedBytes: nil, removed: nil))
        XCTAssertEqual(state.findings, [finding])

        state = .running
        XCTAssertTrue(state.findings.isEmpty)
        XCTAssertEqual(state.pruneCount, 0)
        state = .failed("fixture request failed")
        XCTAssertTrue(state.findings.isEmpty)
        XCTAssertTrue(state.message.contains("fixture request failed"))
        state = .notRun
        XCTAssertFalse(state.isClean)
        XCTAssertEqual(state.pruneCount, 0)
    }

    func testDiscoveryEmptySuccessUsesFilterRecoveryInsteadOfFailure() {
        let empty = DiscoveryState.completed([])
        XCTAssertTrue(empty.message.contains("No candidates matched"))
        XCTAssertTrue(empty.message.contains("another role"))
        XCTAssertFalse(empty.message.contains("failed"))
        XCTAssertNotEqual(empty, .notRun)
        XCTAssertTrue(DiscoveryState.failed("fixture unavailable").message.contains("fixture unavailable"))
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cleanup(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeDirectory(_ relative: String, in home: URL) throws -> URL {
        let url = home.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeLMStudioSettings(_ json: String, in home: URL) throws {
        let url = home.appendingPathComponent(".lmstudio/settings.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    private func makeOperationalWorkflow(
        state: ConversionWorkflowState = .idle,
        serveState: ServeWorkflowState = .idle,
        receipt: String? = nil,
        completedModelPath: String? = nil,
        errorMessage: String? = nil
    ) -> ConversionWorkflow {
        let timestamp = Date(timeIntervalSince1970: 1_756_120_000)
        return ConversionWorkflow(
            id: UUID(), sourcePath: "/models/atlas.gguf", sourceModelKey: "atlas", sourceSignature: "signature",
            outputPath: "/models/atlas-mlx", previewHash: nil, jobReceipt: receipt, completedModelPath: completedModelPath,
            state: state, serveState: serveState, message: nil, errorMessage: errorMessage,
            createdAt: timestamp, updatedAt: timestamp, lastKnownAgentState: state.rawValue
        )
    }

    private func makeOperationalModel(path: String, status: String, task: ModelTask? = nil) -> LibraryModel {
        LibraryModel(
            item: ModelItem(
                path: path, name: "Atlas", bytes: 4_096, modifiedAt: 1_756_120_000, shard: nil,
                modelKey: "atlas", architecture: "llama", quantization: "4-bit", parameters: "7B",
                structure: nil, signature: "signature", companion: nil, readable: true, status: status,
                outputs: [], tensorCount: 32, error: nil, task: task
            ),
            normalizedFamilyKey: "atlas",
            displayName: "Atlas"
        )
    }

    private func makeOperationalSnapshot(models: [LibraryModel] = []) -> LibrarySnapshot {
        LibrarySnapshot(
            models: models,
            groups: [],
            hardware: HardwareProfile(chip: "M4", model: "Mac16,1", memoryBytes: 32_000_000_000, macOSVersion: "15.0"),
            generatedAt: Date(timeIntervalSince1970: 1_756_120_000)
        )
    }

    private func makeHomeAction(
        workflow: ConversionWorkflow? = nil,
        snapshot: LibrarySnapshot? = LibrarySnapshot(
            models: [], groups: [],
            hardware: HardwareProfile(chip: "M4", model: "Mac16,1", memoryBytes: 32_000_000_000, macOSVersion: "15.0"),
            generatedAt: Date(timeIntervalSince1970: 1_756_120_000)
        ),
        rootsConfigured: Bool = true
    ) -> HomeNextAction {
        HomeNextAction.derive(
            workflow: workflow ?? makeOperationalWorkflow(), snapshot: snapshot,
            rootsConfigured: rootsConfigured, isScanning: false, lastError: nil,
            agentReady: true, convertRuntimeReady: true, serveRuntimeReady: true
        )
    }

    private final class ProbeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() { lock.lock(); count += 1; lock.unlock() }
    }

    @MainActor
    func testSaveConfigSyncsAgentPathAndSplashProfilePreviewUsesSplashRuntime() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("apphost-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tempRoot) }

        let configURL = tempRoot.appendingPathComponent("config.json")
        let recordedArgvs = LockedRoots()
        let recordedAgentPaths = LockedRoots()
        let probeCount = ProbeCounter()
        let api = WorkbenchAPI(
            cli: CLIProcess(),
            agentPath: "/initial/agent",
            receiptDirectory: tempRoot.path,
            command: { agentPath, argv, _, _ in
                recordedAgentPaths.value = [agentPath]
                recordedArgvs.value = argv
                return ["plan": ["runtime": "splash", "preview_hash": "hash-splash"]]
            }
        )
        var initial = Config.defaults(ggufRoots: [])
        initial.mlxAgentPath = "/initial/agent"
        let host = AppHost(
            configModule: ConfigModule(pathOverride: configURL.path),
            config: initial,
            discoveredRoots: [],
            vendorAgentPath: "",
            agentHealth: .notConfigured,
            runtimeReport: .checking,
            workbenchAPI: api,
            runtimeProbe: {
                probeCount.increment()
                return .checking
            }
        )

        var updated = initial
        updated.mlxAgentPath = "/updated/agent"
        _ = await host.saveConfig(updated)
        for _ in 0..<50 {
            _ = try? await host.api.serveStatus()
            if recordedAgentPaths.value == ["/updated/agent"] { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(recordedAgentPaths.value, ["/updated/agent"])
        let countAfterSave = probeCount.value
        XCTAssertGreaterThanOrEqual(countAfterSave, 1)

        _ = await host.setAgentPath("/third/agent")
        _ = try? await host.api.serveStatus()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(recordedAgentPaths.value, ["/third/agent"])
        XCTAssertGreaterThan(probeCount.value, countAfterSave)

        let splashProfile = ServingProfile(
            id: UUID(),
            name: "Splash Fast",
            modelPath: "/models/qwen",
            options: StrataComparisonOptions(),
            runtime: "splash"
        )
        _ = try await host.servingProfiles.memoryPreview?(splashProfile)
        let argv = recordedArgvs.value ?? []
        guard let runtimeIndex = argv.firstIndex(of: "--runtime"), runtimeIndex + 1 < argv.count else {
            return XCTFail("Expected --runtime in servePreview argv: \(argv)")
        }
        XCTAssertEqual(argv[runtimeIndex + 1], "splash")
        XCTAssertFalse(argv.contains("--strata-speculation"))
    }

    private func makeSnapshot(fetchedAt: Date) -> CatalogSnapshot {
        CatalogSnapshot(
            provider: "fixture-provider",
            source: "fixtures/catalog.json",
            revision: "fixture-revision",
            fetchedAt: fetchedAt,
            metadataOnly: true,
            records: []
        )
    }

    private struct StaticCatalogProvider: CatalogMetadataProviding {
        func fetchCatalogMetadata() async throws -> CatalogSnapshot {
            CatalogSnapshot(
                provider: "fixture-provider",
                source: "fixtures/catalog.json",
                revision: "fixture-revision",
                fetchedAt: Date(timeIntervalSinceReferenceDate: 100),
                metadataOnly: true,
                records: []
            )
        }
    }

    private struct ThrowingCatalogProvider: CatalogMetadataProviding {
        let error: CatalogClientError

        func fetchCatalogMetadata() async throws -> CatalogSnapshot {
            throw error
        }
    }
}
