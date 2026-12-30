import Foundation
import XCTest

@testable import mlx_workbench

/// Decisions the Serving sections make, read from their models with every outside operation passed in.
@MainActor
final class ServeSectionModelTests: XCTestCase {
    private final class LoginCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var installs: [[LoginItemPlan]] = []
        private var text = "plist"

        var installed: [[LoginItemPlan]] { lock.withLock { installs } }
        var launchContext: String {
            get { lock.withLock { text } }
            set { lock.withLock { text = newValue } }
        }
        func install(_ plans: [LoginItemPlan]) { lock.withLock { installs.append(plans) } }
    }

    private let slots = [
        EndpointSlot(enabled: true, port: 8766, modelPath: "/models/Alder"),
        EndpointSlot(enabled: true, port: 8767, modelPath: "/models/Birch"),
    ]

    private func supervisor(_ slots: [EndpointSlot], frontDoor: FrontDoorSettings? = nil) throws -> EndpointSupervisor {
        let url = WorkbenchStatePaths.hostedTestRoot.appendingPathComponent("serve-sections-\(UUID().uuidString).json")
        let store = JSONStore<EndpointFleetConfig>(fileURL: url)
        var fleet = EndpointFleetConfig(slots: slots, installedAtLogin: false)
        fleet.frontDoor = frontDoor
        try store.replaceAll([fleet])
        let world = FakeServeWorld()
        return EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() }, fleetStore: store)
    }

    private func loginModel(_ endpoint: EndpointSupervisor, calls: LoginCalls, verdict: FitVerdict? = nil) -> LoginItemModel {
        LoginItemModel(
            supervisor: endpoint,
            agentRootPath: { "/opt/agent" },
            fleetVerdict: { verdict },
            loadPlans: {
                endpoint.fleet.slots.filter(\.enabled).map {
                    LoginItemPlan(slot: $0, fleetURL: endpoint.fleetFileURL, agentPath: "/opt/agent", arguments: ["serve", "start"])
                }
            },
            plistPreview: { "\(calls.launchContext) \($0.slot.port)" },
            installPlans: { calls.install($0) },
            uninstall: {}
        )
    }

    // MARK: Login item

    func testLoginPreviewIsRefusedAfterTheEnabledEndpointsChange() async throws {
        let endpoint = try supervisor(slots)
        let calls = LoginCalls()
        let model = loginModel(endpoint, calls: calls)
        await model.prepare()
        XCTAssertEqual(model.plans.map(\.slot), slots)
        XCTAssertTrue(model.canConfirm)

        await endpoint.setSlotEnabled(id: slots[1].id, false)
        XCTAssertEqual(endpoint.fleet.slots.filter(\.enabled).map(\.id), [slots[0].id])
        await model.install()?.value

        XCTAssertTrue(model.plans.isEmpty)
        XCTAssertTrue(model.messageIsError)
        XCTAssertEqual(model.message, "Endpoint settings changed. Open the login preview again.")
        XCTAssertTrue(calls.installed.isEmpty)
        XCTAssertFalse(endpoint.fleet.installedAtLogin)
    }

    func testLoginInstallNeedsAnOverrideWhenTheFleetDoesNotFit() async throws {
        let verdict = FitVerdict.wontFit(deficitGB: 12, suggestedMaxContext: nil)
        let endpoint = try supervisor(slots)
        let calls = LoginCalls()
        let model = loginModel(endpoint, calls: calls, verdict: verdict)
        model.openPreview()
        await model.prepare()
        let reviewed = model.plans
        XCTAssertEqual(model.fitRefusal, verdict.summary)
        XCTAssertFalse(model.canConfirm)
        XCTAssertTrue(model.canInstallAnyway)

        await model.install()?.value
        XCTAssertEqual(model.message, "Fleet memory: \(verdict.summary). Install anyway?")
        XCTAssertTrue(calls.installed.isEmpty)

        await model.install(fitOverride: true)?.value
        XCTAssertEqual(calls.installed, [reviewed])
        XCTAssertTrue(endpoint.fleet.installedAtLogin)
        XCTAssertFalse(model.showsPreview)
        XCTAssertFalse(model.messageIsError)
    }

    func testLoginInstallStopsWhenTheReviewedPlistChanged() async throws {
        let endpoint = try supervisor(slots)
        let calls = LoginCalls()
        let model = loginModel(endpoint, calls: calls)
        model.openPreview()
        await model.prepare()
        XCTAssertTrue(model.plist.contains("Endpoint 8766 · Alder\nplist 8766"))

        calls.launchContext = "changed"
        await model.install()?.value

        XCTAssertTrue(model.messageIsError)
        XCTAssertTrue(try XCTUnwrap(model.message).contains("The launch context changed. Open the login preview again."))
        XCTAssertTrue(calls.installed.isEmpty)
        XCTAssertFalse(endpoint.fleet.installedAtLogin)
        XCTAssertTrue(model.showsPreview)
        XCTAssertFalse(model.busy)
    }

    // MARK: Add endpoint

    private func startModel(_ app: AppHost, presets: [SplashPreset] = []) -> StartNowModel {
        StartNowModel(
            workflow: app.modelWorkflow,
            model: { app.selectedModelPath.flatMap { app.library.index.model(at: $0) } },
            chip: { nil },
            isVerifyingProfile: { false },
            loadPresetList: { presets }
        )
    }

    func testNewEndpointOffersOnlyFreeRolesTheModelCanFill() async throws {
        let holder = EndpointSlot(enabled: false, port: 9200, modelPath: "/models/Alder", role: .coding)
        let app = try await ServingWorld.host(populated: false, initialSlots: [holder])
        let model = AddEndpointModel(supervisor: app.endpoint, changes: EndpointChanges(appHost: app), freePort: { 50_000 })
        XCTAssertEqual(model.availableRoles(for: startModel(app).selectedModel), [.general, .reasoning])
        XCTAssertEqual(model.availableRoles(for: nil), [])
    }

    func testNewEndpointRejectsAnUnusablePortAndReviewsAFreeOne() async throws {
        let holder = EndpointSlot(enabled: false, port: 9200, modelPath: "/models/Alder")
        let app = try await ServingWorld.host(populated: false, initialSlots: [holder])
        let start = startModel(app)
        let model = AddEndpointModel(supervisor: app.endpoint, changes: EndpointChanges(appHost: app), freePort: { 50_000 })
        for port in ["80", "9200", "port"] {
            model.portText = port
            XCTAssertNil(model.prepare(start: start), port)
            XCTAssertEqual(model.portError, "Choose a port from 1024 to 65535 that no endpoint or server uses.", port)
        }
        model.portText = "9201"
        model.role = .coding
        let review = try XCTUnwrap(model.prepare(start: start))
        XCTAssertNil(model.portError)
        XCTAssertEqual(review.port, 9201)
        XCTAssertEqual(review.role, .coding)
        XCTAssertEqual(review.model?.item.path, ServingWorld.selectedModel)
        XCTAssertEqual(review.memoryPolicy, .automatic)
        XCTAssertTrue(review.loadOnRequest)
        XCTAssertEqual(app.endpoint.fleet.slots, [holder], "Reviewing saves nothing")
    }

    func testNewEndpointFormTakesTheFreePortUnlessThePortWasEdited() async throws {
        let app = try await ServingWorld.host(populated: false)
        let model = AddEndpointModel(supervisor: app.endpoint, changes: EndpointChanges(appHost: app), freePort: { 50_000 })
        let first = model.begin { true }
        XCTAssertEqual(model.portText, "49152")
        XCTAssertFalse(model.requireKey, "No Workbench key exists yet")
        await first.value
        XCTAssertEqual(model.portText, "50000")

        let edited = model.begin { true }
        model.portText = "9300"
        await edited.value
        XCTAssertEqual(model.portText, "9300")

        await model.begin { false }.value
        XCTAssertEqual(model.portText, "49152")
    }

    // MARK: Start now

    func testStartNowDropsLoadOnRequestOptionsAndBlocksAnInvalidPort() async throws {
        let app = try await ServingWorld.host(populated: false)
        let model = startModel(app)
        model.options.sharedPrefixCacheMiB = 256
        XCTAssertTrue(model.showsSharedPrefixCache(loadOnRequest: true, requireKey: true))
        XCTAssertFalse(model.showsSharedPrefixCache(loadOnRequest: true, requireKey: false))
        XCTAssertFalse(model.showsSharedPrefixCache(loadOnRequest: false, requireKey: true))

        model.mode = .startNow
        model.modeChanged(to: .startNow)
        XCTAssertNil(model.options.sharedPrefixCacheMiB)
        XCTAssertFalse(model.showsSharedPrefixCache(loadOnRequest: true, requireKey: true))

        XCTAssertFalse(model.isServeBlocked)
        model.portText = "0"
        XCTAssertTrue(model.isServeBlocked)
        model.portText = ""
        XCTAssertFalse(model.isServeBlocked)
    }

    func testSplashPresetIsOfferedOnlyWhenSavingAnEndpointThatRunsSplash() async throws {
        let preset = try splashPreset()
        let app = try await ServingWorld.host(populated: false)
        let model = startModel(app, presets: [preset])
        await model.loadPresets()
        XCTAssertFalse(model.showsPresetPicker)
        model.runtime = "splash"
        XCTAssertTrue(model.showsPresetPicker)
        model.selectedPresetName = preset.name
        XCTAssertEqual(model.selectedPreset, preset)
        model.mode = .startNow
        XCTAssertFalse(model.showsPresetPicker)

        model.modelChanged()
        XCTAssertNil(model.selectedPreset)
        XCTAssertEqual(model.runtime, "auto")
    }

    // MARK: Reviews

    func testPortReviewRefusesATakenPortAndRechecksLiveServers() async throws {
        let stopped = EndpointSlot(enabled: false, port: 9200, modelPath: "/models/Alder")
        let other = EndpointSlot(enabled: false, port: 9201, modelPath: "/models/Birch")
        let endpoint = try supervisor([stopped, other])
        var live: [ServerInfo] = []
        let model = EndpointReviewModel(supervisor: endpoint, mayStop: { _ in true }, liveServers: { live }, readKey: { _ in "" })
        XCTAssertNotNil(model.reviewPort(stopped, portText: "9201"))
        XCTAssertNotNil(model.reviewPort(stopped, portText: "port"))
        XCTAssertNil(model.port)

        XCTAssertNil(model.reviewPort(stopped, portText: "9202"))
        live = [ServingWorld.server("Cedar", port: 9202, pid: 103, managedByWorkbench: false)]
        var errors: [String?] = []
        await model.confirmPort(try XCTUnwrap(model.port)) { errors.append($0) }
        XCTAssertEqual(errors, ["Endpoint or port changed, or target port is in use. Review the port again."])
        XCTAssertNil(model.port)
        XCTAssertEqual(endpoint.fleet.slots, [stopped, other])

        live = []
        XCTAssertNil(model.reviewPort(stopped, portText: "9202"))
        await model.confirmPort(try XCTUnwrap(model.port)) { errors.append($0) }
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(endpoint.fleet.slots.first { $0.id == stopped.id }?.port, 9202)
    }

    func testKeyIsRequiredOnlyAfterTheWorkbenchKeyExists() throws {
        let key = String(repeating: "a", count: 64)
        let without = EndpointReviewModel(supervisor: try supervisor([]), mayStop: { _ in true }, liveServers: { [] }, readKey: { _ in "" })
        XCTAssertTrue(without.needsKeySetup(required: true))
        XCTAssertFalse(without.needsKeySetup(required: false))
        let with = EndpointReviewModel(supervisor: try supervisor([], frontDoor: FrontDoorSettings(port: 8090, apiKeySHA256: key)),
                                       mayStop: { _ in true }, liveServers: { [] }, readKey: { _ in "" })
        XCTAssertFalse(with.needsKeySetup(required: true))
    }

    // MARK: Selected endpoint

    func testTurningTheMemoryCheckOffClearsItsLimits() throws {
        let model = ResidencyModel(supervisor: try supervisor([]))
        var policy = EndpointMemoryPolicy.automatic
        policy.unloadUnderPressure = true
        policy.contextTokens = 8192
        policy.modelMemoryBudgetGB = 12
        policy.executionWaitSeconds = 60
        let off = model.checkingMemory(false, in: policy)
        XCTAssertNil(off.minimumHeadroomGB)
        XCTAssertNil(off.unloadUnderPressure)
        XCTAssertNil(off.contextTokens)
        XCTAssertNil(off.modelMemoryBudgetGB)
        XCTAssertEqual(off.executionWaitSeconds, 60)
        XCTAssertEqual(model.checkingMemory(true, in: off).minimumHeadroomGB, 2)
        XCTAssertNil(model.waiting(0, in: policy).executionWaitSeconds)

        var preset = slots[0]
        preset.splashPresetName = "Balanced"
        XCTAssertTrue(model.isLocked(preset))
        XCTAssertFalse(model.isLocked(slots[0]))
    }

    func testFleetMemoryCountsAnUnloadedEndpointAsDormant() async throws {
        let app = try await ServingWorld.host(populated: false)
        let idle = EndpointSlot(enabled: true, port: 9200, modelPath: "/models/Alder", loadOnRequest: true)
        let memory = MemorySnapshot(totalBytes: 64_000_000_000, availableBytes: 32_000_000_000)
        func summary(_ slots: [EndpointSlot], memory: MemorySnapshot?) throws -> FleetFitAdvisor.BudgetSummary? {
            FleetMemoryModel(supervisor: try supervisor(slots), loadAgentBudget: { nil })
                .summary(modelIndex: app.library.index, snapshot: .empty, presets: [], memory: memory, contextTokens: 8192, reserveGB: 4)
        }
        let result = try XCTUnwrap(summary([idle], memory: memory))
        XCTAssertGreaterThanOrEqual(result.dormantBytes, 4_000_000_000)
        XCTAssertLessThan(result.knownNeededBytes, 4_000_000_000)
        XCTAssertNil(try summary([idle], memory: nil))
        XCTAssertNil(try summary([EndpointSlot(enabled: false, port: 9200, modelPath: "/models/Alder")], memory: memory))
    }

    func testARunningSplashServerNeedsAReviewBeforeItsPresetChanges() async throws {
        let preset = try splashPreset()
        let slot = EndpointSlot(enabled: true, port: 9200, modelPath: "/models/Alder", loadOnRequest: true)
        let endpoint = try supervisor([slot])
        endpoint.setSlotState(.running(modelPath: slot.modelPath, port: slot.port), for: slot.id)
        let server = ServerInfo(path: slot.modelPath, runtime: "splash", port: slot.port, pid: 101, state: "running", jit: true)
        let model = EndpointLoadModel(supervisor: endpoint)
        var reviews = 0
        var errors: [String?] = []
        model.choosePreset("", for: slot, server: server, presets: [preset], report: { errors.append($0) }) { reviews += 1 }
        XCTAssertEqual(errors.count, 0, "The current choice changes nothing")
        model.choosePreset(preset.name, for: slot, server: server, presets: [preset], report: { errors.append($0) }) { reviews += 1 }
        XCTAssertEqual(reviews, 1)
        XCTAssertEqual(errors, [nil])
        XCTAssertEqual(endpoint.fleet.slots, [slot])
    }

    func testKeyCommandsFollowTheWorkbenchKey() throws {
        let shared = String(repeating: "a", count: 64)
        var slot = EndpointSlot(enabled: true, port: 9200, modelPath: "/models/Alder", loadOnRequest: true)
        let endpoint = try supervisor([slot], frontDoor: FrontDoorSettings(port: 8090, apiKeySHA256: shared))
        let access = EndpointAccessModel(supervisor: endpoint)
        let menu = SlotMenuModel(supervisor: endpoint)
        let server = ServingWorld.server("Alder", port: 9200, pid: 101, managedByWorkbench: true)
        XCTAssertNil(access.keyRoute(slot))
        XCTAssertFalse(menu.usesWorkbenchKey(slot))
        XCTAssertNil(menu.modelID(slot, server: server), "An open endpoint names its model only while connected")

        slot.apiKeySHA256 = String(repeating: "b", count: 64)
        XCTAssertEqual(access.keyRoute(slot), .separate)
        XCTAssertFalse(menu.usesWorkbenchKey(slot))
        XCTAssertEqual(menu.modelID(slot, server: server), server.modelIdentity)

        slot.apiKeySHA256 = shared
        XCTAssertEqual(access.keyRoute(slot), .shared(port: 8090))
        XCTAssertTrue(menu.usesWorkbenchKey(slot))
    }

    func testStatusOffersFreeRolesAndReportsEffectiveContext() async throws {
        let app = try await ServingWorld.host(populated: false)
        let slot = EndpointSlot(enabled: true, port: 9200, modelPath: "/models/Alder", role: .general)
        let other = EndpointSlot(enabled: true, port: 9201, modelPath: "/models/Dune", role: .coding)
        let endpoint = try supervisor([slot, other])
        let model = EndpointStatusModel(supervisor: endpoint)
        XCTAssertEqual(model.assignableRoles(slot, model: app.library.index.model(at: slot.modelPath)), [.general, .reasoning])

        var server = ServerInfo(path: slot.modelPath, runtime: "splash", port: slot.port, pid: 101, state: "running", jit: true)
        server.splashConfiguredContextTokens = 512
        server.splashEffectiveContextTokens = 256
        XCTAssertEqual(model.badges(slot: slot, server: server, presets: []), ["Context 256 / 512"])
        server.splashEffectiveContextTokens = nil
        XCTAssertEqual(model.badges(slot: slot, server: server, presets: []), ["Context 512 configured"])
        XCTAssertEqual(model.badges(slot: slot, server: nil, presets: []), [])
    }

    func testConnectionBarOffersRestartOnlyForAFailedEndpoint() throws {
        var slot = EndpointSlot(enabled: true, port: 9200, modelPath: "/models/Alder")
        let endpoint = try supervisor([slot])
        let model = ConnectionBarModel(supervisor: endpoint)
        XCTAssertFalse(model.isDegraded(slot))
        endpoint.setSlotState(.degraded(reason: "The server stopped."), for: slot.id)
        XCTAssertTrue(model.isDegraded(slot))
        XCTAssertEqual([1000, 920, 919, 560, 559].map { model.arrangement(width: $0) }, [.row, .row, .twoRows, .twoRows, .stacked])

        XCTAssertTrue(model.canChangeModel(slot))
        slot.removalStopPending = true
        XCTAssertFalse(model.canChangeModel(slot))
    }

    private func splashPreset() throws -> SplashPreset {
        try XCTUnwrap(SplashPreset(name: "Balanced", settings: [
            "splash_max_memory_gb": 12, "min_headroom_gb": 2, "idle_timeout": 300, "keep_loaded": false, "unload_under_pressure": true,
        ]))
    }
}
