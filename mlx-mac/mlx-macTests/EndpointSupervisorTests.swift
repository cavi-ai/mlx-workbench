import Combine
import Foundation
import os
import XCTest

@testable import mlx_workbench

@MainActor
final class EndpointSupervisorTests: XCTestCase {
    func testLegacyFleetStillSavesAfterARefusedSave() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let world = FakeServeWorld()
        let id = UUID()
        let json = """
        [{"slots":[{"id":"\(id.uuidString)","enabled":false,"port":8925,"modelPath":"/Models/a"}],\
        "installedAtLogin":false,"roleDefaults":{"coding":"\(id.uuidString)"}}]
        """
        let fleetURL = home.appendingPathComponent("fleet.json")
        try Data(json.utf8).write(to: fleetURL)
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore(fileURL: home.appendingPathComponent("legacy.json")),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: fleetURL))
        await supervisor.addSlot(modelPath: "/Models/b", port: 8926)
        XCTAssertEqual(supervisor.fleet.slots.count, 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.path)
        await supervisor.addSlot(modelPath: "/Models/c", port: 8928)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        XCTAssertEqual(supervisor.fleet.slots.count, 2)
        XCTAssertNotNil(supervisor.persistenceError)
        await supervisor.addSlot(modelPath: "/Models/d", port: 8927)
        XCTAssertEqual(supervisor.fleet.slots.count, 3)
        XCTAssertEqual(supervisor.fleet.slots.last?.modelPath, "/Models/d")
    }

    func testRemovingARoleSlotFreesTheRoleAndWritesNoRoleDefaults() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let world = FakeServeWorld()
        let coding = UUID()
        let eager = UUID()
        let json = """
        [{"slots":[\
        {"id":"\(coding.uuidString)","enabled":false,"port":8925,"modelPath":"/Models/splash","loadOnRequest":true},\
        {"id":"\(eager.uuidString)","enabled":false,"port":8926,"modelPath":"/Models/eager","role":"general_chat"}],\
        "installedAtLogin":false,"roleDefaults":{"coding":"\(coding.uuidString)"}}]
        """
        let fleetURL = home.appendingPathComponent("fleet.json")
        try Data(json.utf8).write(to: fleetURL)
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore(fileURL: home.appendingPathComponent("legacy.json")),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: fleetURL))
        XCTAssertEqual(supervisor.fleet.slot(for: .coding)?.id, coding)
        await supervisor.removeSlot(id: coding)
        let reopened = try XCTUnwrap(JSONStore<EndpointFleetConfig>(fileURL: fleetURL).load().first)
        XCTAssertNil(reopened.slot(for: .coding))
        XCTAssertEqual(reopened.slot(for: .general)?.id, eager)
        XCTAssertNil(reopened.roleDefaults)
        XCTAssertFalse(try String(contentsOf: fleetURL, encoding: .utf8).contains("roleDefaults"))
    }
    func testSplashPresetRefusesBusyUnknownAndStaleGeneration() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let world = SplashPresetWorld(root: home)
        var slot = EndpointSlot(enabled: true, port: 8925, modelPath: "/Models/splash", loadOnRequest: true)
        slot.apiKeySHA256 = world.digest
        let store = JSONStore<EndpointFleetConfig>(fileURL: home.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { world.status() },
            store: JSONStore(fileURL: home.appendingPathComponent("legacy.json")), fleetStore: store)
        let preset = try XCTUnwrap(SplashPreset(name: "editing", settings: ["splash_max_memory_gb": 24.0,
            "min_headroom_gb": 4.0, "idle_timeout": 300, "keep_loaded": false, "unload_under_pressure": true]))
        supervisor.splashLifecycle = { _ in world.lifecycle }
        supervisor.splashPresetLookup = { _ in preset }
        for active: Int? in [nil, 1] {
            world.setActive(active)
            do { _ = try await supervisor.previewSplashPreset(slot: slot, preset: preset); XCTFail("Activity must block review") }
            catch { XCTAssertTrue(error.localizedDescription.contains("active requests")) }
        }
        world.setActive(0)
        let direct = await supervisor.setSlotSplashPreset(id: slot.id, preset: preset)
        XCTAssertFalse(direct)
        XCTAssertTrue(supervisor.lastError?.contains("Review the Splash preset") == true)
        XCTAssertEqual(world.stopCount, 0)
        XCTAssertEqual(supervisor.fleet.slots, [slot])

        let review = try await supervisor.previewSplashPreset(slot: slot, preset: preset)
        world.replaceGeneration()
        let accepted = await supervisor.confirmSplashPreset(review)
        XCTAssertFalse(accepted)
        XCTAssertEqual(world.stopCount, 0)
        XCTAssertEqual(supervisor.fleet.slots, [slot])
    }

    func testSplashPresetHandoverUsesIdleStopAndReviewedReceipt() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let world = SplashPresetWorld(root: home)
        var slot = EndpointSlot(enabled: true, port: 8925, modelPath: "/Models/splash", loadOnRequest: true)
        slot.apiKeySHA256 = world.digest
        let store = JSONStore<EndpointFleetConfig>(fileURL: home.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { world.status() },
            store: JSONStore(fileURL: home.appendingPathComponent("legacy.json")), fleetStore: store)
        let preset = try XCTUnwrap(SplashPreset(name: "editing", settings: ["splash_max_memory_gb": 24.0,
            "min_headroom_gb": 4.0, "idle_timeout": 300, "keep_loaded": false, "unload_under_pressure": true]))
        supervisor.splashLifecycle = { _ in world.lifecycle }
        supervisor.splashPresetLookup = { _ in preset }
        let review = try await supervisor.previewSplashPreset(slot: slot, preset: preset)
        let accepted = await supervisor.confirmSplashPreset(review)
        XCTAssertTrue(accepted)
        XCTAssertEqual(world.stopCount, 1); XCTAssertEqual(world.startCount, 1)
        XCTAssertEqual(supervisor.fleet.slots.first?.splashPresetName, "editing")
        XCTAssertEqual(supervisor.fleet.slots.first?.apiKeySHA256, world.digest)
        XCTAssertNil(supervisor.fleet.slots.first?.memoryPolicy)
        XCTAssertEqual(supervisor.fleet.slots.first?.profilePreviewHash, "splash-reviewed")
    }

    func testSetSlotSplashPresetAppliesStoppedAndClearsRunning() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let world = SplashPresetWorld(root: home)
        let stoppedSlot = EndpointSlot(enabled: false, port: 8925, modelPath: "/Models/splash", role: .general, loadOnRequest: true)
        let store = JSONStore<EndpointFleetConfig>(fileURL: home.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: [stoppedSlot], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { world.status() },
            store: JSONStore(fileURL: home.appendingPathComponent("legacy.json")), fleetStore: store)
        let preset = try XCTUnwrap(SplashPreset(name: "editing", settings: ["splash_max_memory_gb": 24.0,
            "min_headroom_gb": 4.0, "idle_timeout": 300, "keep_loaded": false, "unload_under_pressure": true]))
        supervisor.splashLifecycle = { _ in world.lifecycle }
        supervisor.splashPresetLookup = { _ in preset }

        let applied = await supervisor.setSlotSplashPreset(id: stoppedSlot.id, preset: preset)
        XCTAssertTrue(applied)
        XCTAssertEqual(supervisor.fleet.slots.first?.runtime, "splash")
        XCTAssertEqual(supervisor.fleet.slots.first?.splashPresetName, "editing")
        XCTAssertNil(supervisor.fleet.slots.first?.memoryPolicy)

        let cleared = await supervisor.setSlotSplashPreset(id: stoppedSlot.id, preset: nil)
        XCTAssertTrue(cleared)
        XCTAssertNil(supervisor.fleet.slots.first?.splashPresetName)
        XCTAssertNotNil(supervisor.fleet.slots.first?.memoryPolicy)
    }

    func testAddSlotPersistsExplicitRuntimeSelection() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let world = SplashPresetWorld(root: home)
        let store = JSONStore<EndpointFleetConfig>(fileURL: home.appendingPathComponent("fleet.json"))
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { [] },
            store: JSONStore(fileURL: home.appendingPathComponent("legacy.json")), fleetStore: store)
        let badID = await supervisor.addSlot(modelPath: "/Models/splash", port: 8926, runtime: "invalid-runtime")
        XCTAssertNil(badID)
        XCTAssertNotNil(supervisor.lastError)

        let addedID = await supervisor.addSlot(modelPath: "/Models/splash", port: 8926, runtime: "splash", loadOnRequest: true)
        XCTAssertNotNil(addedID)
        XCTAssertEqual(supervisor.fleet.slots.first?.runtime, "splash")
    }

    func testServingInferenceFlagsAndDecodingSurvivePersistence() throws {
        let input = Data(#"{"m5Prefill":false,"promptLookup":false,"visionCache":false,"thinkingOff":true,"maximumTokens":2048}"#.utf8)
        let options = try JSONDecoder().decode(LocalInferenceOptions.self, from: input)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(options)) as? [String: Any])
        XCTAssertEqual(encoded["thinkingOff"] as? Bool, true)
        XCTAssertEqual(encoded["maximumTokens"] as? Int, 2048)
        XCTAssertTrue(options.requested)
        let strata = try JSONDecoder().decode(StrataComparisonOptions.self, from: Data(#"{"speculation":false,"contextTokens":8192,"decoding":"lookup"}"#.utf8))
        XCTAssertTrue(strata.arguments.contains("--strata-decoding"))
        XCTAssertTrue(strata.arguments.contains("lookup"))
        XCTAssertFalse(strata.arguments.contains("--strata-speculation"))
        XCTAssertFalse(strata.isDefault)
    }

    func testInferenceOptionBoundsAndLegacyFleetDecoding() throws {
        let legacy = try JSONDecoder().decode(LocalInferenceOptions.self, from: Data(#"{"promptLookup":true}"#.utf8))
        XCTAssertTrue(legacy.promptLookup); XCTAssertFalse(legacy.thinkingOff); XCTAssertNil(legacy.maximumTokens)
        for value in [255, 1_048_577] { XCTAssertNotNil(LocalInferenceOptions(maximumTokens: value).validationError) }
        XCTAssertNotNil(LocalInferenceOptions(visionCache: true, thinkingOff: true).validationError)
        XCTAssertNil(LocalInferenceOptions(thinkingOff: true, maximumTokens: 2048).validationError)
    }

    func testNewStrataProfileStaysUnverifiedUntilExplicitVerification() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = JSONStore<ServingProfile>(fileURL: home.appendingPathComponent("profiles.json"))
        let coordinator = ServingProfileCoordinator(store: store, probe: { _ in
            XCTFail("Saving configuration must not load or verify a model")
            return ServeProbe(lifecycle: .init(preview: { _, _ in "reviewed" }, start: { _, _, _ in }, stop: { _ in }), prober: OpenAIEndpointProber())
        })
        let profile = try XCTUnwrap(coordinator.createProfile(name: "Prompt reuse", modelPath: "/Models/strata", options: .init(contextTokens: 8192, decoding: "lookup")))
        XCTAssertFalse(profile.hasPassedVerification)
        XCTAssertNil(profile.verification)
        XCTAssertEqual(try store.load().first?.options.decoding, "lookup")
        XCTAssertNil(coordinator.createProfile(name: "Invalid", modelPath: "/Models/strata", options: .init(decoding: "unknown")))
        XCTAssertEqual(try store.load().count, 1)
    }

    func testNewEndpointPreviewsInferenceBeforeSavingAndRejectsInvalidProfiles() async throws {
        let (supervisor, world) = makeSupervisor()
        let options = LocalInferenceOptions(thinkingOff: true, maximumTokens: 2048)
        var previewed = false
        supervisor.inferenceLifecycle = { requested in
            XCTAssertEqual(requested, options)
            var lifecycle = world.lifecycle
            lifecycle.preview = { _, _ in
                previewed = true
                return "reviewed-inference"
            }
            return lifecycle
        }
        await supervisor.addSlot(modelPath: "/Models/chat", port: 8927, loadOnRequest: false, inference: options)
        XCTAssertTrue(previewed)
        XCTAssertEqual(supervisor.fleet.slots.first?.inferenceOptions, options)
        XCTAssertEqual(supervisor.fleet.slots.first?.accelerationPreviewHash, "reviewed-inference")
        let before = supervisor.fleet
        await supervisor.addSlot(modelPath: "/Models/chat", port: 8928, loadOnRequest: false, inference: .init(maximumTokens: 255))
        XCTAssertEqual(supervisor.fleet, before)
        let profile = ServingProfile(id: UUID(), name: "Unverified", modelPath: "/Models/strata", options: .init(decoding: "lookup"))
        await supervisor.addSlot(modelPath: profile.modelPath, port: 8929, loadOnRequest: false, profile: profile)
        XCTAssertEqual(supervisor.fleet, before)
        XCTAssertTrue(supervisor.lastError?.contains("Verify") == true)
    }

    nonisolated private static func authenticationLifecycle(_ digest: String? = nil) -> ServeLifecycle {
        ServeLifecycle(preview: { _, _ in digest ?? "plain" }, start: { _, _, _ in }, stop: { _ in },
            jitPreview: { _, _, _ in digest ?? "plain" }, jitStart: { _, _, _, _ in },
            authenticated: { Self.authenticationLifecycle($0) })
    }

    func testAuthenticationPreviewSavesOnlyAfterConfirmationAndRejectsDrift() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = EndpointSlot(enabled: false, port: 8920, modelPath: "/Models/auth", loadOnRequest: true)
        let store = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: Self.authenticationLifecycle(), statusProvider: { [] },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: store)
        let token = "mlxw_" + String(repeating: "c", count: 64)
        var saved: [String] = []
        supervisor.requestAPIKey = { _ in token }
        supervisor.saveAPIKey = { saved.append($0) }
        supervisor.removeAPIKey = { _ in }
        do {
            _ = try await supervisor.previewAuthentication(slot: slot, required: true)
            XCTFail("Protecting needs an existing Workbench key")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Create the Workbench key")) }
        XCTAssertTrue(saved.isEmpty)
        XCTAssertNil(supervisor.fleet.frontDoor)
        XCTAssertEqual(supervisor.fleet.slots, [slot])
        try await supervisor.ensureWorkbenchKey()
        let review = try await supervisor.previewAuthentication(slot: slot, required: true)
        XCTAssertNil(supervisor.fleet.slots[0].apiKeySHA256)
        let confirmed = await supervisor.confirmAuthentication(review)
        XCTAssertTrue(confirmed, supervisor.lastError ?? "")
        XCTAssertEqual(saved, [token])
        XCTAssertEqual(supervisor.fleet.slots[0].apiKeySHA256, EndpointCredentialStore.digest(token))
        XCTAssertEqual(supervisor.fleet.frontDoor?.apiKeySHA256, EndpointCredentialStore.digest(token))
        XCTAssertFalse(supervisor.fleet.slots[0].enabled)
        XCTAssertFalse(try String(contentsOf: store.url, encoding: .utf8).contains(token))
        let repeated = await supervisor.confirmAuthentication(review)
        XCTAssertFalse(repeated)
        XCTAssertEqual(saved.count, 1)
    }

    func testProtectingStoppedEndpointOverridesEagerModelDefault() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        var slot = EndpointSlot(enabled: false, port: 8920, modelPath: "/Models/auth", loadOnRequest: false)
        slot.overrides = []
        let digest = EndpointCredentialStore.digest("mlxw_" + String(repeating: "c", count: 64))
        let store = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false,
                                                  frontDoor: FrontDoorSettings(port: 8939, apiKeySHA256: digest))])
        let supervisor = EndpointSupervisor(lifecycle: Self.authenticationLifecycle(), statusProvider: { [] },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: store)
        let defaults = ModelDefaultsStore(store: JSONStore(fileURL: root.appendingPathComponent("defaults.json")))
        try defaults.save(.init(loadOnRequest: false), for: slot.modelPath)
        supervisor.modelDefaultsStore = defaults

        let review = try await supervisor.previewAuthentication(slot: slot, required: true)
        let confirmed = await supervisor.confirmAuthentication(review)
        XCTAssertTrue(confirmed, supervisor.lastError ?? "")
        let saved = try XCTUnwrap(store.load().first?.slots.first)
        let effective = supervisor.effectiveSlot(saved)
        XCTAssertEqual(effective.apiKeySHA256, digest)
        XCTAssertTrue(effective.usesJIT)
        XCTAssertNoThrow(try EndpointFleetConfig(slots: [effective], installedAtLogin: false).validated())
    }

    func testSharedPrefixEndpointAndLoginItemUseTheReviewedPrivateKeyFile() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let token = UUID().uuidString
        let digest = EndpointCredentialStore.digest(token)
        let saved = OSAllocatedUnfairLock(initialState: false)
        let commands = OSAllocatedUnfairLock(initialState: [[String]]())
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", receiptDirectory: root.path,
            command: { _, argv, _, _ in
                guard let keyIndex = argv.firstIndex(of: "--api-key-file"), keyIndex + 1 < argv.count else {
                    throw WorkflowEvidenceError.invalid("No engine key file was supplied.")
                }
                let file = URL(fileURLWithPath: argv[keyIndex + 1])
                let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
                XCTAssertEqual(mode?.intValue, 0o600)
                XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), token + "\n")
                XCTAssertFalse(argv.contains("--api-key-sha256"))
                commands.withLock { $0.append(argv) }
                return ["plan": ["preview_hash": "review", "runtime": "mlx_lm", "shared_prefix_cache": ["mib": 256]]]
            },
            endpointKeyFile: { requestedDigest in
                guard requestedDigest == digest, saved.withLock({ $0 }) else {
                    throw WorkflowEvidenceError.invalid("The key has not been saved.")
                }
                return try EndpointCredentialStore.materializePrivateKeyFile(token).path
            }
        )
        let fleetURL = root.appendingPathComponent("fleet.json")
        let supervisor = EndpointSupervisor(lifecycle: .live(api: api), statusProvider: { [] },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")),
            fleetStore: JSONStore(fileURL: fleetURL))
        supervisor.inferenceLifecycle = { .live(api: api, acceleration: $0) }
        supervisor.requestAPIKey = { _ in token }
        supervisor.saveAPIKey = { key in
            XCTAssertEqual(key, token)
            saved.withLock { $0 = true }
        }
        let slotID = await supervisor.addSlot(modelPath: "/Models/prefix", port: 8920, loadOnRequest: true,
            requireAPIKey: true, inference: LocalInferenceOptions(sharedPrefixCacheMiB: 256))
        let id = try XCTUnwrap(slotID, supervisor.lastError ?? "")
        let slot = try XCTUnwrap(supervisor.fleet.slots.first)
        XCTAssertEqual(supervisor.slotStates[id], .waitingForServer)
        XCTAssertEqual(slot.apiKeySHA256, digest)
        let command = try await api.loginItemPlan(slot: slot, fleetURL: fleetURL)
        let observed = commands.withLock { $0 }
        let launch = try XCTUnwrap(observed.first(where: { $0.contains("--confirm") }))
        let loginPreview = try XCTUnwrap(observed.last)
        let confirm = try XCTUnwrap(command.arguments.firstIndex(of: "--confirm"))
        XCTAssertEqual(Array(command.arguments[..<confirm]), loginPreview)
        XCTAssertEqual(command.arguments, launch)
    }

    func testFrontDoorKeyIsCreatedOnceSharedByEndpointsAndKeptWhenTheyLeave() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = EndpointSlot(enabled: false, port: 8930, modelPath: "/Models/a", loadOnRequest: true)
        let second = EndpointSlot(enabled: false, port: 8931, modelPath: "/Models/b", loadOnRequest: true)
        let store = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: [first, second], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: Self.authenticationLifecycle(), statusProvider: { [] },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: store)
        let token = "mlxw_" + String(repeating: "e", count: 64)
        let digest = EndpointCredentialStore.digest(token)
        var saved: [String] = [], removed: [String] = []
        supervisor.requestAPIKey = { _ in token }
        supervisor.saveAPIKey = { saved.append($0) }
        supervisor.removeAPIKey = { removed.append($0) }

        let created = await supervisor.configureFrontDoor(port: 8939)
        XCTAssertTrue(created, supervisor.lastError ?? "")
        XCTAssertEqual(supervisor.fleet.frontDoor, FrontDoorSettings(port: 8939, apiKeySHA256: digest))
        supervisor.requestAPIKey = { _ in XCTFail("The front door key is created once"); return "" }
        let moved = await supervisor.configureFrontDoor(port: 8938)
        XCTAssertTrue(moved, supervisor.lastError ?? "")
        let taken = await supervisor.configureFrontDoor(port: 8930)
        XCTAssertFalse(taken)
        XCTAssertEqual(supervisor.fleet.frontDoor, FrontDoorSettings(port: 8938, apiKeySHA256: digest))
        XCTAssertEqual(saved, [token])

        for id in [first.id, second.id] {
            let slot = try XCTUnwrap(supervisor.fleet.slots.first { $0.id == id })
            let review = try await supervisor.previewAuthentication(slot: slot, required: true)
            XCTAssertEqual(review.keySHA256, digest)
            let confirmed = await supervisor.confirmAuthentication(review)
            XCTAssertTrue(confirmed, supervisor.lastError ?? "")
        }
        XCTAssertEqual(supervisor.fleet.slots.map(\.apiKeySHA256), [digest, digest])
        for id in [first.id, second.id] {
            let slot = try XCTUnwrap(supervisor.fleet.slots.first { $0.id == id })
            let review = try await supervisor.previewAuthentication(slot: slot, required: false)
            let confirmed = await supervisor.confirmAuthentication(review)
            XCTAssertTrue(confirmed, supervisor.lastError ?? "")
        }
        XCTAssertEqual(supervisor.fleet.slots.map(\.apiKeySHA256), [nil, nil])
        XCTAssertEqual(saved, [token])
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(try store.load().first?.frontDoor, FrontDoorSettings(port: 8938, apiKeySHA256: digest))
    }

    func testAuthenticationChangesRefuseAnEnabledEndpoint() async throws {
        let (supervisor, _) = makeSupervisor()
        await supervisor.enable(modelPath: "/Models/old", port: 8921, loadOnRequest: false)
        let slot = try XCTUnwrap(supervisor.fleet.slots.first)
        supervisor.requestAPIKey = { _ in XCTFail("A running endpoint must not create credentials"); return "" }
        do {
            _ = try await supervisor.previewAuthentication(slot: slot, required: true)
            XCTFail("Authentication must not change while the endpoint is enabled")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Stop the endpoint")) }
        XCTAssertEqual(supervisor.fleet.slots.first, slot)
    }

    func testSelectedFileIsUsedOnceAndSetupCannotReplaceAnExistingKey() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("router.key")
        let token = UUID().uuidString
        let supervisor = EndpointSupervisor(lifecycle: Self.authenticationLifecycle(), statusProvider: { [] },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")))
        var requests = 0, saves = 0
        supervisor.requestAPIKey = { [unowned supervisor] file in
            requests += 1
            XCTAssertEqual(source, file)
            XCTAssertTrue(supervisor.isChanging)
            if requests == 1 { await assertAsyncThrows(try await supervisor.ensureWorkbenchKey()) }
            return token
        }
        supervisor.saveAPIKey = { _ in saves += 1 }
        try await supervisor.ensureWorkbenchKey(from: source)
        try await supervisor.ensureWorkbenchKey()
        await assertAsyncThrows(try await supervisor.ensureWorkbenchKey(from: source))
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(saves, 1)
        XCTAssertFalse(supervisor.isChanging)
        XCTAssertEqual(supervisor.fleet.frontDoor?.apiKeySHA256, EndpointCredentialStore.digest(token))
        let settings = try String(contentsOf: supervisor.fleetFileURL, encoding: .utf8)
        XCTAssertFalse(settings.contains(token))
        XCTAssertFalse(settings.contains(source.path))
    }

    func testCredentialSaveFailureKeepsAuthenticationConfigurationUnchanged() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = EndpointSlot(enabled: false, port: 8922, modelPath: "/Models/auth", loadOnRequest: true)
        let store = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: Self.authenticationLifecycle(), statusProvider: { [] },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: store)
        supervisor.requestAPIKey = { _ in "mlxw_" + String(repeating: "d", count: 64) }
        supervisor.saveAPIKey = { _ in throw WorkflowEvidenceError.invalid("Credential store unavailable") }
        do {
            try await supervisor.ensureWorkbenchKey()
            XCTFail("An unsaved key must not configure the front door")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Credential store unavailable")) }
        XCTAssertEqual(supervisor.fleet.slots, [slot])
        XCTAssertNil(supervisor.fleet.frontDoor)
        XCTAssertEqual(try store.load().first?.slots, [slot])
    }

    func testResetPreviewListsEveryProtectedEndpointAndConfirmRotatesThenRevokes() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = "mlxw_" + String(repeating: "1", count: 64), new = "mlxw_" + String(repeating: "2", count: 64)
        let oldDigest = EndpointCredentialStore.digest(old), newDigest = EndpointCredentialStore.digest(new)
        var a = EndpointSlot(enabled: false, port: 8931, modelPath: "/Models/a", loadOnRequest: true)
        var b = EndpointSlot(enabled: false, port: 8930, modelPath: "/Models/b", loadOnRequest: true)
        var own = EndpointSlot(enabled: false, port: 8932, modelPath: "/Models/c", loadOnRequest: true)
        let plain = EndpointSlot(enabled: false, port: 8933, modelPath: "/Models/d", loadOnRequest: true)
        a.apiKeySHA256 = oldDigest; b.apiKeySHA256 = oldDigest
        let ownDigest = EndpointCredentialStore.digest("mlxw_" + String(repeating: "3", count: 64))
        own.apiKeySHA256 = ownDigest
        let store = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: [a, b, own, plain], installedAtLogin: false,
                                                  frontDoor: FrontDoorSettings(port: 8939, apiKeySHA256: oldDigest))])
        let supervisor = EndpointSupervisor(lifecycle: Self.authenticationLifecycle(), statusProvider: { [] },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: store)
        var saved: [String] = [], removed: [String] = [], restarted: [FrontDoorSettings] = []
        supervisor.requestAPIKey = { _ in new }
        supervisor.saveAPIKey = { saved.append($0) }
        supervisor.removeAPIKey = { removed.append($0) }
        supervisor.restartWorkbenchAPI = { restarted.append($0); return true }
        XCTAssertEqual(supervisor.slotsWithOwnKey.map(\.id), [own.id])

        let review = try await supervisor.resetWorkbenchKeyPreview()
        XCTAssertEqual(review.endpoints.map(\.slot.port), [8930, 8931])
        XCTAssertEqual(review.workbenchAPIPort, 8939)
        XCTAssertTrue(saved.isEmpty)
        let confirmed = await supervisor.confirmWorkbenchKeyReset(review)
        XCTAssertTrue(confirmed, supervisor.lastError ?? "")
        XCTAssertEqual(saved, [new])
        XCTAssertEqual(removed, [oldDigest])
        XCTAssertEqual(restarted, [FrontDoorSettings(port: 8939, apiKeySHA256: newDigest)])
        XCTAssertEqual(supervisor.fleet.slots.map(\.apiKeySHA256), [newDigest, newDigest, ownDigest, nil])
        XCTAssertEqual(supervisor.fleet.frontDoor?.apiKeySHA256, newDigest)

        let again = await supervisor.confirmWorkbenchKeyReset(review)
        XCTAssertFalse(again)
    }

    func testResetKeepsTheOldKeyWhenTheWorkbenchAPIDoesNotRestart() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let oldDigest = EndpointCredentialStore.digest("mlxw_" + String(repeating: "1", count: 64))
        var slot = EndpointSlot(enabled: false, port: 8930, modelPath: "/Models/a", loadOnRequest: true)
        slot.apiKeySHA256 = oldDigest
        let store = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false,
                                                  frontDoor: FrontDoorSettings(port: 8939, apiKeySHA256: oldDigest))])
        let supervisor = EndpointSupervisor(lifecycle: Self.authenticationLifecycle(), statusProvider: { [] },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: store)
        var removed: [String] = []
        supervisor.requestAPIKey = { _ in "mlxw_" + String(repeating: "2", count: 64) }
        supervisor.saveAPIKey = { _ in }
        supervisor.removeAPIKey = { removed.append($0) }
        supervisor.restartWorkbenchAPI = { _ in false }
        let review = try await supervisor.resetWorkbenchKeyPreview()
        let confirmed = await supervisor.confirmWorkbenchKeyReset(review)
        XCTAssertFalse(confirmed)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertTrue(supervisor.lastError?.contains("8939") == true)
        XCTAssertEqual(supervisor.fleet.frontDoor?.apiKeySHA256, review.newDigest)
    }

    func testResetRefusesClaimedBusyAndUnstoppableEndpointsThenRestartsOnTheNewKey() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = "mlxw_" + String(repeating: "1", count: 64), new = "mlxw_" + String(repeating: "2", count: 64)
        let oldDigest = EndpointCredentialStore.digest(old), newDigest = EndpointCredentialStore.digest(new)
        var slots: [EndpointSlot] = []
        for (port, model) in [(8930, "/Models/a"), (8931, "/Models/b")] {
            var slot = EndpointSlot(enabled: true, port: port, modelPath: model, loadOnRequest: true)
            slot.apiKeySHA256 = oldDigest
            slots.append(slot)
        }
        let world = KeyedServeWorld(servers: slots.map { slot in
            ServerInfo(repo: slot.modelPath, runtime: "mlx", port: slot.port, pid: 1, state: "running", logPath: nil, startedAt: nil,
                       receipt: "r", jit: true, apiKeySHA256: oldDigest)
        })
        let store = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: slots, installedAtLogin: false,
                                                  frontDoor: FrontDoorSettings(port: 8939, apiKeySHA256: oldDigest))])
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle(digest: nil), statusProvider: { world.status() },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: store)
        var saved: [String] = [], removed: [String] = []
        supervisor.requestAPIKey = { _ in new }
        supervisor.saveAPIKey = { saved.append($0) }
        supervisor.removeAPIKey = { removed.append($0) }
        supervisor.restartWorkbenchAPI = { _ in true }
        await supervisor.reconcile()
        let review = try await supervisor.resetWorkbenchKeyPreview()
        XCTAssertEqual(review.endpoints.map(\.slot.port), [8930, 8931])

        func assertUnchanged(_ message: String) {
            XCTAssertTrue(saved.isEmpty, message)
            XCTAssertEqual(supervisor.fleet.frontDoor?.apiKeySHA256, oldDigest, message)
            XCTAssertEqual(supervisor.fleet.slots.map(\.apiKeySHA256), [oldDigest, oldDigest], message)
            XCTAssertEqual(world.status().map(\.apiKeySHA256), [oldDigest, oldDigest], message)
        }
        supervisor.mayStopSlot = { $0.port != 8931 }
        let claimed = await supervisor.confirmWorkbenchKeyReset(review)
        XCTAssertFalse(claimed)
        XCTAssertEqual(world.stopped, [])
        assertUnchanged("claimed")
        supervisor.mayStopSlot = nil

        world.setActiveRequests(port: 8931, 2)
        let busy = await supervisor.confirmWorkbenchKeyReset(review)
        XCTAssertFalse(busy)
        XCTAssertEqual(world.stopped, [])
        assertUnchanged("busy")
        world.setActiveRequests(port: 8931, 0)

        world.failStopPort = 8931
        let failed = await supervisor.confirmWorkbenchKeyReset(review)
        XCTAssertFalse(failed)
        XCTAssertEqual(world.stopped, [8930], "the first endpoint stopped before the second refused")
        assertUnchanged("stop failure restarts the stopped endpoint on the old key")
        world.failStopPort = nil

        let done = await supervisor.confirmWorkbenchKeyReset(review)
        XCTAssertTrue(done, supervisor.lastError ?? "")
        XCTAssertEqual(saved, [new])
        XCTAssertEqual(removed, [oldDigest])
        XCTAssertEqual(supervisor.fleet.slots.map(\.apiKeySHA256), [newDigest, newDigest])
        XCTAssertEqual(world.status().map(\.apiKeySHA256), [newDigest, newDigest])
    }

    private func protectFixture(root: URL, ownDigest: String, doorDigest: String) throws -> (supervisor: EndpointSupervisor, world: KeyedServeWorld, slots: [EndpointSlot]) {
        let running = EndpointSlot(enabled: true, port: 8931, modelPath: "/Models/b", loadOnRequest: true)
        let stopped = EndpointSlot(enabled: false, port: 8930, modelPath: "/Models/a", loadOnRequest: true)
        var own = EndpointSlot(enabled: false, port: 8932, modelPath: "/Models/c", loadOnRequest: true)
        own.apiKeySHA256 = ownDigest
        let slots = [running, stopped, own]
        let world = KeyedServeWorld(servers: [ServerInfo(repo: running.modelPath, runtime: "mlx", port: running.port, pid: 1, state: "running",
            logPath: nil, startedAt: nil, receipt: "r", jit: true, apiKeySHA256: nil)])
        let store = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: slots, installedAtLogin: false,
                                                  frontDoor: FrontDoorSettings(port: 8939, apiKeySHA256: doorDigest))])
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle(digest: nil), statusProvider: { world.status() },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: store)
        return (supervisor, world, slots)
    }

    func testProtectEndpointsPutsEveryCheckedEndpointOnTheWorkbenchKeyAndRestartsTheRunningOne() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let doorDigest = EndpointCredentialStore.digest("mlxw_" + String(repeating: "1", count: 64))
        let ownDigest = EndpointCredentialStore.digest("mlxw_" + String(repeating: "3", count: 64))
        let (supervisor, world, slots) = try protectFixture(root: root, ownDigest: ownDigest, doorDigest: doorDigest)
        var removed: [String] = [], saved: [String] = []
        supervisor.removeAPIKey = { removed.append($0) }
        supervisor.saveAPIKey = { saved.append($0) }
        await supervisor.reconcile()

        let review = try await supervisor.previewProtectEndpoints(slots)
        XCTAssertEqual(review.endpoints.map(\.slot.port), [8930, 8931, 8932])
        XCTAssertEqual(review.endpoints.map(\.restarts), [false, true, false])
        XCTAssertEqual(supervisor.fleet.slots.map(\.apiKeySHA256), [nil, nil, ownDigest], "preview saves nothing")

        let confirmed = await supervisor.confirmProtectEndpoints(review)
        XCTAssertTrue(confirmed, supervisor.lastError ?? "")
        XCTAssertEqual(supervisor.fleet.slots.map(\.apiKeySHA256), [doorDigest, doorDigest, doorDigest])
        XCTAssertEqual(world.stopped, [8931])
        XCTAssertEqual(world.status().map(\.apiKeySHA256), [doorDigest])
        XCTAssertEqual(removed, [ownDigest])
        XCTAssertTrue(saved.isEmpty)
        XCTAssertTrue(supervisor.protectedSlots.count == 3)
    }

    func testProtectEndpointsRefusesAnInUseEndpointAndChangesNothing() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let doorDigest = EndpointCredentialStore.digest("mlxw_" + String(repeating: "1", count: 64))
        let ownDigest = EndpointCredentialStore.digest("mlxw_" + String(repeating: "3", count: 64))
        let (supervisor, world, slots) = try protectFixture(root: root, ownDigest: ownDigest, doorDigest: doorDigest)
        var removed: [String] = []
        supervisor.removeAPIKey = { removed.append($0) }
        await supervisor.reconcile()
        let review = try await supervisor.previewProtectEndpoints(slots)

        world.setActiveRequests(port: 8931, 2)
        let busy = await supervisor.confirmProtectEndpoints(review)
        XCTAssertFalse(busy)
        XCTAssertEqual(world.stopped, [])
        XCTAssertEqual(supervisor.fleet.slots.map(\.apiKeySHA256), [nil, nil, ownDigest])
        XCTAssertEqual(world.status().map(\.apiKeySHA256), [nil])
        XCTAssertTrue(removed.isEmpty)
        XCTAssertNotNil(supervisor.lastError)

        world.setActiveRequests(port: 8931, 0)
        supervisor.mayStopSlot = { $0.port != 8931 }
        let claimed = await supervisor.confirmProtectEndpoints(review)
        XCTAssertFalse(claimed)
        XCTAssertEqual(supervisor.fleet.slots.map(\.apiKeySHA256), [nil, nil, ownDigest])
        XCTAssertTrue(removed.isEmpty)
    }

    func testObservedStopCarriesTheReviewedIdentityAfterDisablingRestart() async throws {
        let (supervisor, world) = makeSupervisor()
        await supervisor.enable(modelPath: "/Models/old", port: 8910, loadOnRequest: false)
        let expected = try XCTUnwrap(try world.status().first)
        var received: ServerInfo?
        let stopped = await supervisor.stopObservedServer(expected) { selected in
            received = selected
            XCTAssertFalse(supervisor.fleet.slots[0].enabled)
            try await world.lifecycle.stop(try XCTUnwrap(selected.port))
        }
        XCTAssertTrue(stopped, supervisor.lastError ?? "")
        XCTAssertEqual(received, expected)
        await supervisor.reconcile()
        XCTAssertTrue(try world.status().isEmpty)
    }

    func testRevisionUpdateWaitsForReadbackAndPreservesPortsAndPolicy() async throws {
        let (supervisor, world) = makeSupervisor()
        await supervisor.addSlot(modelPath: "/Models/old", port: 8911, role: .coding, loadOnRequest: false)
        let expected = supervisor.fleet.slots
        XCTAssertEqual(try world.status().first?.modelIdentity, "/Models/old")
        let changed = await supervisor.replaceModelForUpdate(expected: expected, modelPath: "/Models/new")
        XCTAssertTrue(changed, supervisor.lastError ?? "")
        XCTAssertEqual(supervisor.fleet.slots.first?.port, 8911)
        XCTAssertEqual(supervisor.fleet.slots.first?.role, .coding)
        XCTAssertEqual(supervisor.fleet.slots.first?.memoryPolicy, expected.first?.memoryPolicy)
        XCTAssertEqual(try world.status().first?.modelIdentity, "/Models/new")
        XCTAssertEqual(supervisor.slotStates[expected[0].id], .running(modelPath: "/Models/new", port: 8911))
    }

    func testRevisionUpdateRejectsEndpointDriftBeforeStop() async throws {
        let (supervisor, world) = makeSupervisor()
        await supervisor.addSlot(modelPath: "/Models/old", port: 8912, loadOnRequest: false)
        let expected = supervisor.fleet.slots
        await supervisor.updateSlot(id: expected[0].id, modelPath: "/Models/old", port: 8913, role: nil)
        let changed = await supervisor.replaceModelForUpdate(expected: expected, modelPath: "/Models/new")
        XCTAssertFalse(changed)
        XCTAssertEqual(try world.status().first?.modelIdentity, "/Models/old")
        XCTAssertEqual(supervisor.fleet.slots.first?.port, 8913)
    }

    func testRevisionUpdateFencesTheSelectedProcessWhenThePortIsReusedDuringStop() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = EndpointSlot(enabled: true, port: 8914, modelPath: "/Models/old", loadOnRequest: false)
        let original = ServerInfo(path: slot.modelPath, runtime: "mlx", port: slot.port, pid: 41,
            state: "running", startedAt: "receipt-original", receipt: "/receipts/8914.json", processStartedAt: "process-original")
        let replacement = ServerInfo(path: slot.modelPath, runtime: "mlx", port: slot.port, pid: 42,
            state: "running", startedAt: "receipt-replacement", receipt: "/receipts/8914.json", processStartedAt: "process-replacement")
        let world = RevisionStopFenceWorld(original: original, replacement: replacement)
        let fleet = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try fleet.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { world.status() },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: fleet)
        supervisor.isVerified = { _ in true }

        let changed = await supervisor.replaceModelForUpdate(expected: [slot], modelPath: "/Models/new")

        XCTAssertFalse(changed)
        XCTAssertEqual(world.observedStops, [original], "The engine must receive the PID and start identity selected by status")
        XCTAssertEqual(world.observedStops.first?.pid, 41)
        XCTAssertEqual(world.observedStops.first?.processStartedAt, "process-original")
        XCTAssertTrue(world.portOnlyStops.isEmpty, "A failed identity fence must never fall back to stopping the reused port")
        XCTAssertEqual(world.status(), [replacement], "The newly observed process must remain untouched")
        XCTAssertEqual(supervisor.fleet.slots, [slot])
        XCTAssertEqual(try fleet.load().first?.slots, [slot])
        XCTAssertEqual(supervisor.pendingStops[slot.id], slot)
        XCTAssertNotNil(supervisor.lastError)
    }

    func testJITRevisionUpdateRestoresOldDesiredSlotsWhenReadbackDropsMemoryPolicy() async throws {
        try await assertRevisionPolicyReadbackRefused(nil)
    }

    func testJITRevisionUpdateRestoresOldDesiredSlotsWhenReadbackChangesMemoryPolicy() async throws {
        try await assertRevisionPolicyReadbackRefused(.automatic)
    }

    private func assertRevisionPolicyReadbackRefused(_ reported: EndpointMemoryPolicy?,
                                                    file: StaticString = #filePath, line: UInt = #line) async throws {
        for useProfile in [false, true] {
            let root = try makeHome()
            defer { try? FileManager.default.removeItem(at: root) }
            let original = revisionProfile(path: "/Models/old", fingerprint: "old")
            let replacement = revisionProfile(path: "/Models/new", fingerprint: "new")
            let policy = EndpointMemoryPolicy(idleTimeoutSeconds: 77, keepLoaded: false, minimumHeadroomGB: 3,
                unloadUnderPressure: true, contextTokens: 8192)
            var slot = EndpointSlot(enabled: true, port: 8915, modelPath: original.modelPath, role: .coding,
                loadOnRequest: true, memoryPolicy: policy)
            if useProfile {
                slot.servingProfile = original
                slot.profilePreviewHash = ProfileRevisionServeWorld.hash(original, port: slot.port)
            }
            let (supervisor, world, _) = try revisionSupervisor(root: root, slots: [slot], profiles: [original, replacement])
            supervisor.isVerified = { _ in true }
            try world.preload(slot)
            world.memoryPolicyOverride = (replacement.modelPath, reported)

            let changed = await supervisor.replaceModelForUpdate(expected: [slot], modelPath: replacement.modelPath,
                profileReplacements: useProfile ? [original.id: replacement] : [:])

            XCTAssertFalse(changed, "JIT readback must retain the reviewed policy (profile: \(useProfile))", file: file, line: line)
            XCTAssertEqual(supervisor.fleet.slots, [slot], file: file, line: line)
            let persisted = try JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json")).load()
            XCTAssertEqual(persisted.first?.slots, [slot], file: file, line: line)
            let restored = try XCTUnwrap(try world.status().first, file: file, line: line)
            XCTAssertEqual(restored.modelIdentity, original.modelPath, file: file, line: line)
            XCTAssertEqual(restored.memoryPolicy, policy, file: file, line: line)
            XCTAssertEqual(restored.jit, true, file: file, line: line)
            XCTAssertTrue(supervisor.pendingStops.isEmpty, file: file, line: line)
            XCTAssertTrue(supervisor.lastError?.contains("reviewed memory policy") == true, file: file, line: line)
            XCTAssertEqual(world.events, ["stop:/Models/old:8915", "start:/Models/new:8915",
                "stop:/Models/new:8915", "start:/Models/old:8915"], file: file, line: line)
        }
    }

    func testProfileRevisionUpdatePreservesFleetSettingsAndUsesFreshProof() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = revisionProfile(path: "/Models/old", fingerprint: "old")
        let replacement = revisionProfile(path: "/Models/new", fingerprint: "new")
        var active = EndpointSlot(enabled: true, port: 8920, modelPath: original.modelPath, role: .coding,
            loadOnRequest: true, memoryPolicy: .automatic)
        active.servingProfile = original; active.acceleration = .init()
        active.profilePreviewHash = ProfileRevisionServeWorld.hash(original, port: active.port)
        var inactive = EndpointSlot(enabled: false, port: 8921, modelPath: original.modelPath, role: .general,
            loadOnRequest: false, memoryPolicy: .legacy)
        inactive.servingProfile = original; inactive.profilePreviewHash = "previous-disabled-preview"
        let expected = [active, inactive]
        let (supervisor, world, _) = try revisionSupervisor(root: root, slots: expected, profiles: [original, replacement])
        try world.preload(active)
        let changed = await supervisor.replaceModelForUpdate(expected: expected, modelPath: replacement.modelPath,
            profileReplacements: [original.id: replacement])
        XCTAssertTrue(changed, supervisor.lastError ?? "")
        for old in expected {
            let updated = try XCTUnwrap(supervisor.fleet.slots.first { $0.id == old.id })
            XCTAssertEqual(updated.modelPath, replacement.modelPath)
            XCTAssertEqual(updated.servingProfile, replacement)
            XCTAssertEqual(updated.port, old.port); XCTAssertEqual(updated.role, old.role)
            XCTAssertEqual(updated.enabled, old.enabled); XCTAssertEqual(updated.loadOnRequest, old.loadOnRequest)
            XCTAssertEqual(updated.memoryPolicy, old.memoryPolicy)
            XCTAssertNil(updated.acceleration); XCTAssertNil(updated.accelerationPreviewHash)
            if old.enabled {
                XCTAssertEqual(updated.profilePreviewHash, ProfileRevisionServeWorld.hash(replacement, port: old.port))
            } else { XCTAssertNil(updated.profilePreviewHash) }
        }
        let current = try XCTUnwrap(try world.status().first)
        XCTAssertEqual(current.modelIdentity, replacement.modelPath)
        XCTAssertEqual(current.jit, true); XCTAssertEqual(current.memoryPolicy, .automatic)
        XCTAssertTrue(ServingProfile.matchesReceipt(current, previewHash: supervisor.fleet.slots[0].profilePreviewHash))
    }

    func testProfileRevisionUpdateRefusesMissingUnverifiedReusedOrChangedReplacements() async throws {
        let original = revisionProfile(path: "/Models/old", fingerprint: "old")
        let fresh = revisionProfile(path: "/Models/new", fingerprint: "new")
        var unverified = fresh; unverified.verification = nil
        var reused = fresh; reused.verification = original.verification
        var differentOptions = fresh
        differentOptions.options.contextTokens = 32768
        differentOptions.verification = revisionProof(options: differentOptions.options, fingerprint: "new")
        let sameIdentity = ServingProfile(id: original.id, name: original.name, modelPath: fresh.modelPath,
            options: original.options, verification: fresh.verification)
        let wrongSource = revisionProfile(path: "/Models/other", fingerprint: "other")
        for replacement in [nil, unverified, reused, differentOptions, sameIdentity, wrongSource] as [ServingProfile?] {
            let root = try makeHome()
            defer { try? FileManager.default.removeItem(at: root) }
            var slot = EndpointSlot(enabled: true, port: 8922, modelPath: original.modelPath, loadOnRequest: false)
            slot.servingProfile = original; slot.profilePreviewHash = ProfileRevisionServeWorld.hash(original, port: slot.port)
            let (supervisor, world, _) = try revisionSupervisor(root: root, slots: [slot], profiles: [original, fresh])
            try world.preload(slot)
            let mappings = replacement.map { [original.id: $0] } ?? [:]
            let changed = await supervisor.replaceModelForUpdate(expected: [slot], modelPath: fresh.modelPath, profileReplacements: mappings)
            XCTAssertFalse(changed)
            XCTAssertEqual(supervisor.fleet.slots, [slot])
            XCTAssertTrue(world.events.isEmpty, "Invalid replacement proof must not stop or start a server")
            XCTAssertEqual(try world.status().first?.modelIdentity, original.modelPath)
        }
    }

    func testProfileRevisionUpdateChecksCurrentResolverBeforeStoppingOldEndpoint() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = revisionProfile(path: "/Models/old", fingerprint: "old")
        let replacement = revisionProfile(path: "/Models/new", fingerprint: "new")
        var slot = EndpointSlot(enabled: true, port: 8923, modelPath: original.modelPath, loadOnRequest: false)
        slot.servingProfile = original; slot.profilePreviewHash = ProfileRevisionServeWorld.hash(original, port: slot.port)
        let (supervisor, world, profiles) = try revisionSupervisor(root: root, slots: [slot], profiles: [original, replacement])
        try world.preload(slot)
        var changed = replacement; changed.options.contextTokens = 32768
        try profiles.upsert(changed, id: \.id)
        let updated = await supervisor.replaceModelForUpdate(expected: [slot], modelPath: replacement.modelPath,
            profileReplacements: [original.id: replacement])
        XCTAssertFalse(updated)
        XCTAssertEqual(supervisor.fleet.slots, [slot])
        XCTAssertTrue(world.events.isEmpty)
        XCTAssertNotNil(supervisor.lastError)
    }

    func testMixedRevisionUpdateRetainsTheStandardVerificationGateForPlainSlots() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = revisionProfile(path: "/Models/old", fingerprint: "old")
        let replacement = revisionProfile(path: "/Models/new", fingerprint: "new")
        var profiled = EndpointSlot(enabled: true, port: 8924, modelPath: original.modelPath, loadOnRequest: false)
        profiled.servingProfile = original; profiled.profilePreviewHash = ProfileRevisionServeWorld.hash(original, port: profiled.port)
        let plain = EndpointSlot(enabled: false, port: 8925, modelPath: original.modelPath, loadOnRequest: false)
        let expected = [profiled, plain]
        let (supervisor, world, _) = try revisionSupervisor(root: root, slots: expected, profiles: [original, replacement])
        try world.preload(profiled)
        let changed = await supervisor.replaceModelForUpdate(expected: expected, modelPath: replacement.modelPath,
            profileReplacements: [original.id: replacement])
        XCTAssertFalse(changed)
        XCTAssertEqual(supervisor.fleet.slots, expected)
        XCTAssertTrue(world.events.isEmpty)
        XCTAssertTrue(supervisor.lastError?.contains("not verified") == true)
    }

    func testProfileRevisionUpdateRefusesSourceOrReplacementDriftDuringPreview() async throws {
        for changeSource in [false, true] {
            let root = try makeHome()
            defer { try? FileManager.default.removeItem(at: root) }
            let original = revisionProfile(path: "/Models/old", fingerprint: "old")
            let replacement = revisionProfile(path: "/Models/new", fingerprint: "new")
            var slot = EndpointSlot(enabled: true, port: 8929, modelPath: original.modelPath, loadOnRequest: false)
            slot.servingProfile = original; slot.profilePreviewHash = ProfileRevisionServeWorld.hash(original, port: slot.port)
            let (supervisor, world, profiles) = try revisionSupervisor(root: root, slots: [slot], profiles: [original, replacement])
            try world.preload(slot)
            let currentResolver = try XCTUnwrap(supervisor.profileLifecycle)
            supervisor.profileLifecycle = { profile in
                var lifecycle = try currentResolver(profile)
                if profile.id == replacement.id {
                    lifecycle.preview = { _, port in
                        var changed = changeSource ? original : replacement
                        changed.options.contextTokens = 32768
                        try profiles.upsert(changed, id: \.id)
                        return ProfileRevisionServeWorld.hash(replacement, port: port)
                    }
                }
                return lifecycle
            }
            let changed = await supervisor.replaceModelForUpdate(expected: [slot], modelPath: replacement.modelPath,
                profileReplacements: [original.id: replacement])
            XCTAssertFalse(changed)
            XCTAssertEqual(supervisor.fleet.slots, [slot])
            XCTAssertTrue(world.events.isEmpty)
            XCTAssertNotNil(supervisor.lastError)
        }
    }

    func testProfileRevisionLaunchFailureRestoresOldProfilesAndCleansOnlyConfirmedNewServers() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = revisionProfile(path: "/Models/old", fingerprint: "old")
        let replacement = revisionProfile(path: "/Models/new", fingerprint: "new")
        let expected = [8926, 8927].map { port -> EndpointSlot in
            var slot = EndpointSlot(enabled: true, port: port, modelPath: original.modelPath, loadOnRequest: false)
            slot.servingProfile = original; slot.profilePreviewHash = ProfileRevisionServeWorld.hash(original, port: port)
            return slot
        }
        let (supervisor, world, _) = try revisionSupervisor(root: root, slots: expected, profiles: [original, replacement])
        for slot in expected { try world.preload(slot) }
        world.failStart = (replacement.modelPath, 8927)
        let changed = await supervisor.replaceModelForUpdate(expected: expected, modelPath: replacement.modelPath,
            profileReplacements: [original.id: replacement])
        XCTAssertFalse(changed)
        XCTAssertEqual(supervisor.fleet.slots, expected)
        XCTAssertEqual(try world.status().map(\.modelIdentity), [original.modelPath, original.modelPath])
        XCTAssertTrue(world.events.contains("stop:\(replacement.modelPath):8926"), "Cleanup must use the new server's confirmed profile hash")
        XCTAssertTrue(supervisor.pendingStops.isEmpty)
        XCTAssertTrue(supervisor.lastError?.contains("Previous files were kept") == true)
    }

    func testProfileRevisionUpdateKeepsForeignReceiptUntouchedDuringRollback() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = revisionProfile(path: "/Models/old", fingerprint: "old")
        let replacement = revisionProfile(path: "/Models/new", fingerprint: "new")
        var slot = EndpointSlot(enabled: true, port: 8928, modelPath: original.modelPath, loadOnRequest: false)
        slot.servingProfile = original; slot.profilePreviewHash = "unowned-preview"
        let (supervisor, world, _) = try revisionSupervisor(root: root, slots: [slot], profiles: [original, replacement])
        try world.preload(slot, hash: "different-preview")
        let changed = await supervisor.replaceModelForUpdate(expected: [slot], modelPath: replacement.modelPath,
            profileReplacements: [original.id: replacement])
        XCTAssertFalse(changed)
        XCTAssertEqual(supervisor.fleet.slots, [slot])
        XCTAssertEqual(try world.status().first?.modelIdentity, original.modelPath)
        XCTAssertTrue(world.events.isEmpty)
        XCTAssertEqual(supervisor.pendingStops[slot.id], slot)
    }

    private func revisionProof(options: StrataComparisonOptions, fingerprint: String) -> ServingProfileVerification {
        ServingProfileVerification(options: options, modelFingerprint: fingerprint, runtimeFingerprint: "runtime",
            suiteVersion: CanarySuite.version, canaries: CanarySuite.cases.map {
                CanaryResult(id: $0.id, title: $0.title, passed: true, failureReason: nil, responseExcerpt: "fixture",
                    tokensPerSecond: nil, timeToFirstTokenSeconds: nil)
            }, verifiedAt: Date())
    }

    private func revisionProfile(path: String, fingerprint: String) -> ServingProfile {
        let options = StrataComparisonOptions(expertMemoryGB: 2, contextTokens: 8192)
        return ServingProfile(id: UUID(), name: "Paged", modelPath: path, options: options,
            verification: revisionProof(options: options, fingerprint: fingerprint))
    }

    private func revisionSupervisor(root: URL, slots: [EndpointSlot], profiles: [ServingProfile]) throws
        -> (EndpointSupervisor, ProfileRevisionServeWorld, JSONStore<ServingProfile>) {
        let world = ProfileRevisionServeWorld(root: root)
        let savedProfiles = JSONStore<ServingProfile>(fileURL: root.appendingPathComponent("profiles.json"))
        try savedProfiles.replaceAll(profiles)
        let coordinator = ServingProfileCoordinator(store: savedProfiles, probe: { _ in
            ServeProbe(lifecycle: ServeLifecycle(preview: { _, _ in throw WorkflowEvidenceError.invalid("Unexpected verification") },
                start: { _, _, _ in XCTFail("Endpoint replacement must not invoke profile verification") }, stop: { _ in }),
                prober: OpenAIEndpointProber())
        })
        let store = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        try store.replaceAll([EndpointFleetConfig(slots: slots, installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle(), statusProvider: { try world.status() },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: store)
        supervisor.profileLifecycle = { profile in world.lifecycle(try coordinator.resolve(profile)) }
        supervisor.isVerified = { _ in false }
        return (supervisor, world, savedProfiles)
    }

    func testFreshConfirmedLoginReceiptIsAdoptedAndPersisted() async throws {
        let hash = String(repeating: "b", count: 64)
        var slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/a")
        slot.acceleration = .init(promptLookup: true)
        slot.accelerationPreviewHash = String(repeating: "a", count: 64)
        let receipt = temporaryURL("new-login-receipt.json")
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["pid": 1, "port": slot.port, "path": slot.modelPath,
            "preview_hash": hash]).write(to: receipt)
        let world = FakeServeWorld()
        world.preload(repo: slot.modelPath, port: slot.port, receipt: receipt.path,
            decodeProfile: .object(["name": .string("prompt-lookup-v1"), "fingerprint": .string(hash)]))
        let fleet = JSONStore<EndpointFleetConfig>(fileURL: temporaryURL("login-fleet.json"))
        try fleet.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: true)])
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL), fleetStore: fleet)
        supervisor.inferenceLifecycle = { _ in
            var selected = world.lifecycle
            selected.preview = { _, _ in hash }
            return selected
        }
        await supervisor.reconcile()
        XCTAssertEqual(supervisor.state, .running(modelPath: slot.modelPath, port: slot.port))
        XCTAssertEqual(try fleet.load().first?.slots.first?.accelerationPreviewHash, hash)
        await supervisor.disable()
        XCTAssertNil(supervisor.lastError)
        XCTAssertTrue(try world.status().isEmpty)
    }

    func testLocalAcceleratedEndpointLifecycleWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["MLX_WORKBENCH_ENDPOINT_ACCELERATION_MANIFEST"] else {
            throw XCTSkip("Set MLX_WORKBENCH_ENDPOINT_ACCELERATION_MANIFEST for local accelerated endpoint acceptance.")
        }
        struct Manifest: Decodable {
            let agentPath: String; let model: String; let evidenceRoot: String
            let port: Int; let prompt: String; let expectedText: String
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let evidenceRoot = URL(fileURLWithPath: manifest.evidenceRoot)
        let root = evidenceRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: manifest.agentPath, receiptDirectory: root.path)
        let legacy = JSONStore<EndpointConfig>(fileURL: root.appendingPathComponent("legacy.json"))
        let fleet = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
        func supervisor() -> EndpointSupervisor {
            let owner = EndpointSupervisor(lifecycle: .live(api: api), statusProvider: { try await api.serveStatus() },
                store: legacy, fleetStore: fleet)
            owner.inferenceLifecycle = { .live(api: api, acceleration: $0) }
            return owner
        }
        func current() async throws -> ServerInfo {
            for _ in 0..<20 {
                if let server = try await api.serveStatus().first(where: { $0.port == manifest.port && $0.state == "running" }),
                   (server.activeRequests ?? 0) == 0 { return server }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw WorkflowEvidenceError.invalid("Endpoint did not become idle.")
        }
        func clientRequest() async throws -> String {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(manifest.port)/v1/chat/completions")!, timeoutInterval: 180)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": "default_model", "temperature": 0,
                "max_tokens": 768, "messages": [["role": "system", "content": "You are a precise Python code editor."],
                                                ["role": "user", "content": manifest.prompt]]])
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let choices = try XCTUnwrap(object["choices"] as? [[String: Any]])
            let message = try XCTUnwrap(choices.first?["message"] as? [String: Any])
            return try XCTUnwrap(message["content"] as? String)
        }
        let owner = supervisor()
        var owned: ServerInfo?
        func readOwnedReceipt(expectedHash: String? = nil) throws -> ServerInfo {
            let url = root.appendingPathComponent(".mlx-agent-receipts/serve/\(manifest.port).json")
            var receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            receipt["receipt"] = url.path
            receipt["state"] = "running"
            let server = try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [receipt]])?.first)
            guard server.matchesUnadaptedModel(manifest.model), let pid = server.pid, pid > 0,
                  expectedHash == nil || receipt["preview_hash"] as? String == expectedHash else {
                throw WorkflowEvidenceError.invalid("Acceptance receipt does not identify its own launch.")
            }
            return server
        }
        func stopOwned() async throws {
            guard let expected = owned else { return }
            let live = try await api.serveStatus().first { $0.port == expected.port }
            guard let live, live.sameProcess(as: expected) else {
                throw WorkflowEvidenceError.invalid("Acceptance endpoint ownership changed; no process was stopped.")
            }
            _ = try await api.serveStop(port: manifest.port)
            owned = nil
        }
        do {
            await owner.enable(modelPath: manifest.model, port: manifest.port, allowUnverified: true, loadOnRequest: true)
            let id = try XCTUnwrap(owner.fleet.slots.first?.id)
            owned = try readOwnedReceipt()
            await owner.disable()
            let stopped = try await api.serveStatus()
            guard stopped.isEmpty else { throw WorkflowEvidenceError.invalid("Acceptance endpoint did not stop.") }
            owned = nil
            let options = LocalInferenceOptions(m5Prefill: true, promptLookup: true)
            let preview = try await owner.previewSlotInference(id: id, options: options)
            let saved = await owner.confirmSlotInference(preview)
            XCTAssertTrue(saved, owner.lastError ?? "Acceleration settings were not saved")
            await owner.setSlotEnabled(id: id, true)
            owned = try readOwnedReceipt(expectedHash: owner.fleet.slots.first?.accelerationPreviewHash)
            let first = try await clientRequest()
            XCTAssertEqual(first, manifest.expectedText)
            let loaded = try await current()
            XCTAssertTrue(loaded.matchesAcceleration(options))
            XCTAssertEqual(loaded.prefillKernel?.object?["adapter_enabled"], .boolean(true))
            XCTAssertEqual(loaded.decodeProfile?.object?["adapter_enabled"], .boolean(true))
            let unloaded = await owner.unloadServer(loaded)
            XCTAssertTrue(unloaded, owner.lastError ?? "JIT unload failed")
            let idle = try await current()
            XCTAssertEqual(idle.modelState, "unloaded")
            let reloaded = try await clientRequest()
            XCTAssertEqual(reloaded, first)
            let restored = supervisor()
            await restored.reconcile()
            XCTAssertEqual(restored.state, .running(modelPath: manifest.model, port: manifest.port))
            let policy = EndpointMemoryPolicy(idleTimeoutSeconds: 300, keepLoaded: false, minimumHeadroomGB: 2)
            await restored.setSlotMemoryPolicy(id: id, policy)
            XCTAssertNil(restored.lastError)
            let slot = try XCTUnwrap(restored.fleet.slots.first)
            let plan = try await api.loginItemPlan(slot: slot, fleetURL: fleet.url)
            let manager = LaunchAgentManager(home: root, run: { _, _ in throw WorkflowEvidenceError.invalid("Acceptance never installs launchd items.") })
            let plist = try manager.plistPreview(plan: plan)
            let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil) as? [String: Any])
            let arguments = try XCTUnwrap(fields["ProgramArguments"] as? [String])
            try await stopOwned()
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
            let launchEnvironment = environment
            let startup = try await WorkbenchIO.perform {
                Result { try BoundedProcessCapture.run(executable: URL(fileURLWithPath: arguments[0]),
                    arguments: Array(arguments.dropFirst()), environment: launchEnvironment, timeout: 90) }
            }.get()
            try Data(startup.stdout.utf8).write(to: root.appendingPathComponent("startup.json"))
            let hashIndex = try XCTUnwrap(plan.arguments.firstIndex(of: "--preview-hash")) + 1
            owned = try? readOwnedReceipt(expectedHash: plan.arguments[hashIndex])
            guard startup.status == 0 else {
                throw WorkflowEvidenceError.invalid("Reviewed login command failed: " + startup.stdout + startup.stderr)
            }
            owned = try readOwnedReceipt(expectedHash: plan.arguments[hashIndex])
            let startupReply = try await clientRequest()
            XCTAssertEqual(startupReply, first)
            let server = try await current()
            XCTAssertTrue(server.matchesAcceleration(options))
            let loginOwner = supervisor()
            await loginOwner.reconcile()
            XCTAssertEqual(loginOwner.state, .running(modelPath: manifest.model, port: manifest.port))
            XCTAssertNotEqual(loginOwner.fleet.slots.first?.accelerationPreviewHash, slot.accelerationPreviewHash)
            try JSONSerialization.data(withJSONObject: ["jit_reload_matches_native": reloaded == manifest.expectedText,
                "login_command_matches_native": startupReply == manifest.expectedText,
                "prefill_kernel": server.prefillKernel?.jsonText ?? "", "decode_profile": server.decodeProfile?.jsonText ?? ""],
                options: [.prettyPrinted, .sortedKeys]).write(to: evidenceRoot.appendingPathComponent("acceptance.json"))
            await loginOwner.disable()
            XCTAssertNil(loginOwner.lastError)
            let final = try await api.serveStatus()
            guard final.isEmpty else { throw WorkflowEvidenceError.invalid("Acceptance endpoint did not stop.") }
            owned = nil
        } catch {
            try? await stopOwned()
            throw error
        }
    }

    func testAccelerationAdoptionRequiresBothRequestedOptionsAndConfirmedReceipt() async throws {
        for matchingReceipt in [false, true] {
            let world = FakeServeWorld()
            let hash = String(repeating: "a", count: 64)
            var slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/a")
            slot.acceleration = .init(m5Prefill: true, promptLookup: true)
            slot.accelerationPreviewHash = hash
            let receipt = temporaryURL("receipt-\(matchingReceipt).json")
            try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["pid": 1, "port": 8766, "path": "/Models/a",
                "preview_hash": matchingReceipt ? hash : "changed"]).write(to: receipt)
            func metadata(_ name: String) -> LabValue { .object(["name": .string(name), "fingerprint": .string(hash)]) }
            world.preload(repo: "/Models/a", port: 8766, receipt: receipt.path,
                prefillKernel: metadata("m5-q4-prefill-v1"), decodeProfile: metadata("prompt-lookup-v1"))
            let fleet = JSONStore<EndpointFleetConfig>(fileURL: temporaryURL("accelerated-\(matchingReceipt).json"))
            try fleet.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
            let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
                store: JSONStore<EndpointConfig>(fileURL: storeURL), fleetStore: fleet)
            await supervisor.reconcile()
            if matchingReceipt {
                XCTAssertEqual(supervisor.slotStates[slot.id], .running(modelPath: slot.modelPath, port: slot.port))
            } else {
                guard case .degraded? = supervisor.slotStates[slot.id] else { return XCTFail("Changed receipt must be refused") }
            }
            world.kill(port: slot.port)
            world.preload(repo: slot.modelPath, port: slot.port)
            await supervisor.reconcile()
            guard case .degraded? = supervisor.slotStates[slot.id] else { return XCTFail("Native server cannot replace accelerated endpoint") }
        }
    }

    func testProfileReviewSavesVerifiedProfileAndRejectsOccupiedPort() async throws {
        let world = FakeServeWorld()
        let recorder = LifecycleRecorder()
        world.recorder = recorder
        let slot = EndpointSlot(enabled: false, port: 8766, modelPath: "/Models/a")
        let profile = revisionProfile(path: slot.modelPath, fingerprint: "model")
        let url = temporaryURL("profile-review.json")
        let store = JSONStore<EndpointFleetConfig>(fileURL: url)
        try store.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL), fleetStore: store)
        supervisor.profileLifecycle = { _ in world.lifecycle }
        let review = try await supervisor.previewSlotProfile(slot: slot, profile: profile)
        world.preload(repo: "/Models/other", port: slot.port)
        let occupied = await supervisor.confirmSlotProfile(review)
        XCTAssertFalse(occupied)
        XCTAssertEqual(supervisor.fleet.slots, [slot])
        world.kill(port: slot.port)
        let fresh = try await supervisor.previewSlotProfile(slot: slot, profile: profile)
        let saved = await supervisor.confirmSlotProfile(fresh)
        XCTAssertTrue(saved)
        var expected = slot
        expected.servingProfile = profile
        expected.profilePreviewHash = "hash-1"
        XCTAssertEqual(supervisor.fleet.slots, [expected])
        XCTAssertEqual(try store.load().first?.slots, [expected])
        XCTAssertFalse(expected.enabled)
        XCTAssertFalse(recorder.events.contains { $0.hasPrefix("start:") || $0.hasPrefix("stop:") })
        XCTAssertTrue(try world.status().isEmpty)
    }

    func testStoppedProfileReviewKeepsSelectionAndClearOverModelDefault() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        var slot = EndpointSlot(enabled: false, port: 8766, modelPath: "/Models/a")
        slot.overrides = []
        let inherited = revisionProfile(path: slot.modelPath, fingerprint: "inherited")
        let selected = revisionProfile(path: slot.modelPath, fingerprint: "selected")
        let (supervisor, world, profiles) = try revisionSupervisor(root: root, slots: [slot], profiles: [inherited, selected])
        supervisor.profileResolver = { id in (try? profiles.load())?.first { $0.id == id } }
        let defaults = ModelDefaultsStore(store: JSONStore(fileURL: root.appendingPathComponent("defaults.json")))
        try defaults.save(.init(servingProfileID: inherited.id), for: slot.modelPath)
        supervisor.modelDefaultsStore = defaults
        XCTAssertEqual(supervisor.effectiveSlot(slot).servingProfile, inherited)

        let review = try await supervisor.previewSlotProfile(slot: slot, profile: selected)
        XCTAssertEqual(review.hash, ProfileRevisionServeWorld.hash(selected, port: slot.port))
        let saved = await supervisor.confirmSlotProfile(review)
        XCTAssertTrue(saved, supervisor.lastError ?? "")
        let updated = try XCTUnwrap(supervisor.fleet.slots.first)
        XCTAssertEqual(supervisor.effectiveSlot(updated).servingProfile, selected)

        let clear = try await supervisor.previewSlotProfile(slot: updated, profile: nil)
        let cleared = await supervisor.confirmSlotProfile(clear)
        XCTAssertTrue(cleared, supervisor.lastError ?? "")
        XCTAssertNil(supervisor.effectiveSlot(try XCTUnwrap(supervisor.fleet.slots.first)).servingProfile)
        XCTAssertTrue(try world.status().isEmpty)
    }

    func testAccelerationSaveFailureKeepsPersistedSettings() async throws {
        let world = FakeServeWorld()
        let slot = EndpointSlot(enabled: false, port: 8766, modelPath: "/Models/a")
        let url = temporaryURL("acceleration-save.json")
        let original = EndpointFleetConfig(slots: [slot], installedAtLogin: false)
        try JSONStore<EndpointFleetConfig>(fileURL: url).replaceAll([original])
        let store = JSONStore<EndpointFleetConfig>(fileURL: url, replaceItem: { _, _ in throw StubError.offline })
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL), fleetStore: store)
        supervisor.inferenceLifecycle = { _ in world.lifecycle }
        let preview = try await supervisor.previewSlotInference(id: slot.id, options: .init(promptLookup: true))
        let saved = await supervisor.confirmSlotInference(preview)
        XCTAssertFalse(saved)
        XCTAssertEqual(supervisor.fleet, original)
        XCTAssertEqual(try JSONStore<EndpointFleetConfig>(fileURL: url).load(), [original])
        XCTAssertTrue(try world.status().isEmpty)
    }

    func testAccelerationRequiresDisabledEndpointAndReviewedUnchangedOptions() async throws {
        let world = FakeServeWorld()
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        supervisor.inferenceLifecycle = { _ in world.lifecycle }
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        let id = try XCTUnwrap(supervisor.fleet.slots.first?.id)
        let options = LocalInferenceOptions(m5Prefill: true, promptLookup: true)
        do {
            _ = try await supervisor.previewSlotInference(id: id, options: options)
            XCTFail("Running endpoint must be disabled first")
        } catch {}
        await supervisor.disable()
        let preview = try await supervisor.previewSlotInference(id: id, options: options)
        let saved = await supervisor.confirmSlotInference(preview)
        XCTAssertTrue(saved)
        XCTAssertEqual(supervisor.fleet.slots.first?.acceleration, options)
        let persisted = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        XCTAssertEqual(persisted.fleet.slots.first?.acceleration, options)
        await supervisor.updateSlot(id: id, modelPath: "/Models/b", port: 8766, role: nil)
        let rejected = await supervisor.confirmSlotInference(preview)
        XCTAssertFalse(rejected)
        XCTAssertNil(supervisor.fleet.slots.first?.acceleration)
    }

    func testAccelerationPreviewDriftOrOccupiedPortDoesNotSaveSettings() async throws {
        let world = FakeServeWorld()
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        supervisor.inferenceLifecycle = { _ in world.lifecycle }
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        await supervisor.disable()
        let id = try XCTUnwrap(supervisor.fleet.slots.first?.id)
        let preview = try await supervisor.previewSlotInference(id: id,
            options: LocalInferenceOptions(promptLookup: true))
        var changed = world.lifecycle
        changed.preview = { _, _ in "different-runtime-hash" }
        supervisor.inferenceLifecycle = { _ in changed }
        let driftRejected = await supervisor.confirmSlotInference(preview)
        XCTAssertFalse(driftRejected)
        XCTAssertNil(supervisor.fleet.slots.first?.acceleration)
        supervisor.inferenceLifecycle = { _ in world.lifecycle }
        world.preload(repo: "/Models/other", port: 8766)
        let occupiedRejected = await supervisor.confirmSlotInference(preview)
        XCTAssertFalse(occupiedRejected)
        XCTAssertNil(supervisor.fleet.slots.first?.acceleration)
    }

    func testLegacyEndpointsDefaultToNativeAccelerationAndMalformedMetadataIsRefused() throws {
        let slot = EndpointSlot(enabled: false, port: 8766, modelPath: "/Models/a")
        let restored = try JSONDecoder().decode(EndpointSlot.self, from: JSONEncoder().encode(slot))
        XCTAssertFalse(restored.inferenceOptions.requested)
        let native = ServerInfo(repo: "/Models/a")
        XCTAssertTrue(native.matchesAcceleration(.init()))
        let malformed = try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [["repo": "/Models/a", "decode_profile": "invalid"]]])?.first)
        XCTAssertFalse(malformed.matchesAcceleration(.init()))
        XCTAssertFalse(malformed.matchesAcceleration(.init(promptLookup: true)))
    }

    func testRunningEndpointSupportsSaveAndRestartForInferenceAndAuthentication() async throws {
        let world = FakeServeWorld()
        var lifecycle = world.lifecycle
        lifecycle.preview = { _, port in "hash-for-\(port)" }
        if lifecycle.jitPreview != nil { lifecycle.jitPreview = { _, port, _ in "hash-for-\(port)" } }
        lifecycle.stopObservedIfIdle = { server in world.kill(port: server.port ?? -1) }
        let supervisor = EndpointSupervisor(
            lifecycle: lifecycle,
            statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL)
        )
        supervisor.inferenceLifecycle = { _ in lifecycle }
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        let id = try XCTUnwrap(supervisor.fleet.slots.first?.id)

        let options = LocalInferenceOptions(m5Prefill: true, promptLookup: true)
        let preview = try await supervisor.previewSlotInferenceRestart(id: id, options: options)
        XCTAssertTrue(preview.restartsRunningEndpoint)

        supervisor.mayStopSlot = { _ in false }
        let blocked = await supervisor.confirmSlotInferenceRestart(preview)
        XCTAssertFalse(blocked)
        XCTAssertNil(supervisor.fleet.slots.first?.acceleration)

        supervisor.mayStopSlot = { _ in true }
        let saved = await supervisor.confirmSlotInferenceRestart(preview)
        XCTAssertTrue(saved)
        XCTAssertEqual(supervisor.fleet.slots.first?.acceleration, options)
        XCTAssertTrue(try world.status().contains(where: { $0.port == 8766 && $0.state == "running" }))

        let slot = try XCTUnwrap(supervisor.fleet.slots.first)
        let authPreview = try await supervisor.previewAuthentication(slot: slot, required: false, allowRunning: true)
        XCTAssertTrue(authPreview.restartsRunningEndpoint)
        let authSaved = await supervisor.confirmAuthentication(authPreview)
        XCTAssertTrue(authSaved)
        XCTAssertTrue(try world.status().contains(where: { $0.port == 8766 && $0.state == "running" }))

        world.preload(repo: "/Models/external", port: 8799)
        let occupiedRejected = await supervisor.changeSlotPortRestart(id: id, to: 8799)
        XCTAssertFalse(occupiedRejected)
        XCTAssertEqual(supervisor.fleet.slots.first?.port, 8766)

        supervisor.mayStopSlot = { _ in false }
        let busyRejected = await supervisor.changeSlotPortRestart(id: id, to: 8798)
        XCTAssertFalse(busyRejected)
        XCTAssertEqual(supervisor.fleet.slots.first?.port, 8766)

        supervisor.mayStopSlot = { _ in true }
        let hashBeforePortChange = supervisor.fleet.slots.first?.accelerationPreviewHash
        XCTAssertEqual(hashBeforePortChange, "hash-for-8766")
        let portChanged = await supervisor.changeSlotPortRestart(id: id, to: 8798)
        XCTAssertTrue(portChanged)
        XCTAssertEqual(supervisor.fleet.slots.first?.port, 8798)
        XCTAssertNil(supervisor.fleet.slots.first?.profilePreviewHash)
        XCTAssertEqual(supervisor.fleet.slots.first?.accelerationPreviewHash, "hash-for-8798")
        XCTAssertFalse(try world.status().contains(where: { $0.port == 8766 && $0.state == "running" }))
        XCTAssertTrue(try world.status().contains(where: { $0.port == 8798 && $0.state == "running" }))
    }

    func testRetriedModelSwapRecordsTheSelectedModelAsUsed() async throws {
        let world = FakeServeWorld()
        let operations = world.lifecycle
        let gate = RetryableEndpointStop(stop: operations.stop)
        let supervisor = EndpointSupervisor(lifecycle: ServeLifecycle(preview: operations.preview, start: operations.start,
            stop: { try await gate.stop($0) }), statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        var observed: [String] = []
        supervisor.onUserServeStarted = { observed.append($0) }
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        await supervisor.reconcile()
        observed = []
        await supervisor.swap(to: "/Models/b")
        XCTAssertEqual(try world.status().first?.modelIdentity, "/Models/a")
        await gate.allowStop()
        await supervisor.retryPendingStops()
        await supervisor.reconcile()
        XCTAssertEqual(try world.status().first?.modelIdentity, "/Models/b")
        XCTAssertEqual(observed, ["/Models/b"])
    }

    func testFailedDisableToggleAndRemovalRemainRetryable() async throws {
        for action in ["disable", "toggle", "remove"] {
            let world = FakeServeWorld()
            let live = world.lifecycle
            let gate = RetryableEndpointStop(stop: live.stop)
            let store = JSONStore<EndpointConfig>(fileURL: temporaryURL("\(action).json"))
            let lifecycle = ServeLifecycle(preview: live.preview, start: live.start, stop: { try await gate.stop($0) })
            var supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { try world.status() }, store: store)
            await supervisor.enable(modelPath: "/Models/a", port: 8766)
            let id = try XCTUnwrap(supervisor.fleet.slots.first?.id)
            switch action {
            case "disable": await supervisor.disable()
            case "toggle": await supervisor.setSlotEnabled(id: id, false)
            default: await supervisor.removeSlot(id: id)
            }
            XCTAssertEqual(try world.status().count, 1, action)
            XCTAssertEqual(supervisor.pendingStops[id]?.port, 8766, action)
            XCTAssertNotNil(supervisor.lastError, action)
            if action == "remove" {
                supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { try world.status() }, store: store)
                let retained = try XCTUnwrap(supervisor.fleet.slots.first { $0.id == id })
                XCTAssertFalse(retained.enabled)
                XCTAssertEqual(retained.removalStopPending, true)
                XCTAssertEqual(supervisor.pendingStops[id], retained)
                let reenabled = await supervisor.setSlotEnabled(id: id, true)
                XCTAssertFalse(reenabled)
                world.preload(repo: "/Models/unrelated", port: 8767)
            }
            await supervisor.reconcile()
            XCTAssertNotEqual(supervisor.state, .disabled, action)
            await gate.allowStop()
            await supervisor.retryPendingStops()
            if action == "remove" {
                XCTAssertTrue(supervisor.fleet.slots.isEmpty)
                XCTAssertEqual(try world.status().map(\.port), [8767])
                XCTAssertEqual(try JSONStore<EndpointFleetConfig>(fileURL: supervisor.fleetFileURL).load().first?.slots, [])
            } else { XCTAssertTrue(try world.status().isEmpty, action) }
            XCTAssertTrue(supervisor.pendingStops.isEmpty, action)
            XCTAssertNil(supervisor.lastError, action)
            XCTAssertEqual(supervisor.state, .disabled, action)
        }
    }

    func testStopReadbackMustConfirmThatTheServerExited() async throws {
        let world = FakeServeWorld()
        let lifecycle = world.lifecycle
        let supervisor = EndpointSupervisor(lifecycle: ServeLifecycle(preview: lifecycle.preview, start: lifecycle.start,
            stop: { _ in }), statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        await supervisor.disable()
        XCTAssertEqual(supervisor.pendingStops.count, 1)
        XCTAssertNotNil(supervisor.lastError)
        XCTAssertNotEqual(supervisor.state, .disabled)
    }

    func testDisableReportsStopFailureAndRetainsObservedServerState() async throws {
        let world = FakeServeWorld()
        let live = world.lifecycle
        let supervisor = EndpointSupervisor(lifecycle: ServeLifecycle(preview: live.preview, start: live.start,
            stop: { _ in throw StubError.offline }), statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        await supervisor.disable()
        XCTAssertFalse(supervisor.config.enabled)
        XCTAssertEqual(try world.status().count, 1)
        XCTAssertNotNil(supervisor.lastError)
        XCTAssertNotEqual(supervisor.state, .disabled)
    }
    func testFailedFleetWritesPreserveDesiredStateAndRunningServers() async throws {
        for action in ["enable", "add", "disable", "toggle", "swap", "update", "remove"] {
            let fleetURL = temporaryURL("fleet.json")
            let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/a")
            let original = EndpointFleetConfig(slots: [slot], installedAtLogin: false)
            try JSONStore<EndpointFleetConfig>(fileURL: fleetURL).replaceAll([original])
            let world = FakeServeWorld()
            world.preload(repo: "/Models/a", port: 8766)
            let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
                store: JSONStore<EndpointConfig>(fileURL: storeURL),
                fleetStore: JSONStore(fileURL: fleetURL, replaceItem: { _, _ in throw StubError.offline }))
            switch action {
            case "enable": await supervisor.enable(modelPath: "/Models/b", port: 8766)
            case "add": await supervisor.addSlot(modelPath: "/Models/b", port: 8767)
            case "disable": await supervisor.disable()
            case "toggle": await supervisor.setSlotEnabled(id: slot.id, false)
            case "swap": await supervisor.swapSlot(id: slot.id, to: "/Models/b")
            case "update": await supervisor.updateSlot(id: slot.id, modelPath: "/Models/b", port: 8766, role: nil)
            default: await supervisor.removeSlot(id: slot.id)
            }
            XCTAssertEqual(supervisor.fleet, original, action)
            XCTAssertEqual(try world.status().map(\.modelIdentity), ["/Models/a"], action)
            XCTAssertEqual(try JSONStore<EndpointFleetConfig>(fileURL: fleetURL).load(), [original], action)
            XCTAssertNotNil(supervisor.persistenceError, action)
        }
    }

    func testOverlappingFleetMutationIsRejectedWhileServerStopIsPending() async throws {
        let fleetURL = temporaryURL("fleet.json")
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/a")
        try JSONStore<EndpointFleetConfig>(fileURL: fleetURL).replaceAll([
            EndpointFleetConfig(slots: [slot], installedAtLogin: false)
        ])
        let entered = expectation(description: "Server stop entered")
        let gate = EndpointStopGate()
        let world = FakeServeWorld()
        world.preload(repo: "/Models/a", port: 8766)
        var lifecycle = world.lifecycle
        let stop = lifecycle.stop
        lifecycle.stop = { port in
            entered.fulfill()
            await gate.wait()
            try await stop(port)
        }
        let supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL), fleetStore: JSONStore(fileURL: fleetURL))
        let removal = Task { await supervisor.removeSlot(id: slot.id) }
        await fulfillment(of: [entered], timeout: 5)
        await supervisor.updateSlot(id: slot.id, modelPath: "/Models/a", port: 8766, role: .coding)
        XCTAssertNotNil(supervisor.lastError, "A concurrent action must explain why it was refused")
        XCTAssertFalse(supervisor.fleet.slots.contains { $0.role == .coding })
        supervisor.markLoginItemInstalled(true)
        XCTAssertTrue(supervisor.fleet.installedAtLogin, "An installed login item must retain its durable flag during the pending stop")
        XCTAssertEqual(try JSONStore<EndpointFleetConfig>(fileURL: fleetURL).load().first?.installedAtLogin, true)
        XCTAssertTrue(supervisor.isChanging)
        await gate.release()
        await removal.value
        XCTAssertFalse(supervisor.isChanging)
        XCTAssertTrue(supervisor.fleet.slots.isEmpty)
        XCTAssertTrue(supervisor.fleet.installedAtLogin)
        XCTAssertTrue(try world.status().isEmpty)
    }

    func testUnreadableFleetCannotBeReplacedByEnablingAnEndpoint() async throws {
        let fleetURL = temporaryURL("fleet.json")
        try FileManager.default.createDirectory(at: fleetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("damaged fleet".utf8)
        try original.write(to: fleetURL)
        let world = FakeServeWorld()
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL), fleetStore: JSONStore(fileURL: fleetURL))
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        XCTAssertTrue(supervisor.fleet.slots.isEmpty)
        XCTAssertTrue(try world.status().isEmpty)
        XCTAssertEqual(try Data(contentsOf: fleetURL), original)
        XCTAssertNotNil(supervisor.persistenceError)
    }

    func testAdapterStatusCannotMatchAnUnadaptedModelAndProcessIdentityRetainsItsContents() throws {
        let source: [String: Any] = ["repo": "org/base", "port": 8766, "pid": 42, "state": "running",
            "adapter_path": "/adapters/tuned", "adapter_identity": ["adapters.safetensors": ["sha256": "first", "bytes": 4]]]
        let server = try JSONDecoder().decode(ServerInfo.self, from: JSONSerialization.data(withJSONObject: source))
        let bridged = try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [source]])?.first)
        XCTAssertEqual(bridged.adapterPath, server.adapterPath)
        XCTAssertEqual(bridged.adapterIdentity, server.adapterIdentity)
        XCTAssertFalse(bridged.matchesUnadaptedModel("org/base"))
        XCTAssertEqual(server.adapterPath, "/adapters/tuned")
        XCTAssertFalse(server.matchesUnadaptedModel("org/base"))
        var changed = source
        changed["adapter_identity"] = ["adapters.safetensors": ["sha256": "second", "bytes": 4]]
        let replacement = try JSONDecoder().decode(ServerInfo.self, from: JSONSerialization.data(withJSONObject: changed))
        XCTAssertFalse(server.sameProcess(as: replacement))
        XCTAssertFalse(ClientWiringSelection.sameServer(server, replacement))
        XCTAssertTrue(ClientWiringSelection.matchingServers(request: .init(modelPath: "org/base", preferredPort: nil), servers: [server]).isEmpty)
        let unknown = ServerInfo(repo: "org/base", state: "running", adapterStatus: "unknown")
        XCTAssertFalse(unknown.matchesUnadaptedModel("org/base"))
        XCTAssertTrue(ServerInfo(repo: "org/base", state: "running").matchesUnadaptedModel("org/base"))
        let malformed = try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [["repo": "org/base", "adapter_path": 42]]])?.first)
        XCTAssertFalse(malformed.matchesUnadaptedModel("org/base"))
    }

    func testBaseEndpointDoesNotAdoptOrConfigureAnAdapterServerOnItsPort() async throws {
        let world = FakeServeWorld(), recorder = LifecycleRecorder()
        world.recorder = recorder
        let adapter = ServerInfo(path: "/Models/a", port: 8766, pid: 42, state: "running", jit: true,
            modelState: "loaded", adapterPath: "/adapters/tuned")
        var lifecycle = world.lifecycle
        lifecycle.configureMemory = { _, _, _ in XCTFail("A base endpoint must not configure an adapter server") }
        let supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { [adapter] },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        await supervisor.enable(modelPath: "/Models/a", port: 8766, loadOnRequest: true)
        let id = try XCTUnwrap(supervisor.fleet.slots.first?.id)
        guard case .modelMismatch(let name, _)? = supervisor.slotStates[id] else { return XCTFail("Adapter server must not be adopted as the base") }
        XCTAssertTrue(name.contains("Adapter: tuned"))
        XCTAssertTrue(recorder.events.isEmpty)
        await supervisor.setSlotMemoryPolicy(id: id, .init(idleTimeoutSeconds: 60, keepLoaded: true, minimumHeadroomGB: 4))
        XCTAssertNotNil(supervisor.lastError)
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testNewEndpointDefaultsToJITWithoutEagerStart() async throws {
        let world = FakeServeWorld()
        let recorder = LifecycleRecorder()
        world.recorder = recorder
        var lifecycle = world.lifecycle
        lifecycle.jitPreview = { _, _, policy in
            XCTAssertEqual(policy, .automatic)
            return "jit-hash"
        }
        lifecycle.jitStart = { model, port, hash, policy in
            XCTAssertEqual(hash, "jit-hash")
            XCTAssertEqual(policy, .automatic)
            world.preload(repo: model, port: port, jit: true, modelState: "unloaded", memoryPolicy: policy)
        }
        let supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        await supervisor.reconcile()
        XCTAssertTrue(try XCTUnwrap(supervisor.fleet.slots.first).usesJIT)
        XCTAssertEqual(supervisor.fleet.slots.first?.memoryPolicy, .automatic)
        XCTAssertEqual(try world.status().first?.modelState, "unloaded")
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testPolicyChangesApplyToLoadedGatewayWithoutStoppingIt() async throws {
        let world = FakeServeWorld()
        let recorder = LifecycleRecorder()
        world.recorder = recorder
        world.preload(repo: "/Models/a", port: 8766, jit: true, modelState: "loaded", activeRequests: 1)
        var lifecycle = world.lifecycle
        lifecycle.configureMemory = { port, pid, policy in
            XCTAssertEqual(pid, 1)
            world.configureMemory(port: port, policy: policy)
        }
        let supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        await supervisor.enable(modelPath: "/Models/a", port: 8766, loadOnRequest: true)
        let id = try XCTUnwrap(supervisor.fleet.slots.first?.id)
        let policy = EndpointMemoryPolicy(idleTimeoutSeconds: 60, keepLoaded: true, minimumHeadroomGB: 4)
        await supervisor.setSlotMemoryPolicy(id: id, policy)
        XCTAssertNil(supervisor.lastError)
        XCTAssertEqual(try world.status().first?.memoryPolicy, policy)
        XCTAssertEqual(try world.status().first?.modelState, "loaded")
        XCTAssertEqual(try world.status().first?.activeRequests, 1)
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testPolicySaveFailureDoesNotChangeGateway() async throws {
        let world = FakeServeWorld()
        world.preload(repo: "/Models/a", port: 8766, jit: true, modelState: "loaded")
        let recorder = LifecycleRecorder()
        var lifecycle = world.lifecycle
        lifecycle.configureMemory = { _, _, _ in recorder.record("configure") }
        let fleetURL = temporaryURL("fleet.json")
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/a", loadOnRequest: true)
        try JSONStore<EndpointFleetConfig>(fileURL: fleetURL).replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: fleetURL, replaceItem: { _, _ in throw StubError.offline }))
        await supervisor.setSlotMemoryPolicy(id: slot.id, .automatic)
        XCTAssertNotNil(supervisor.lastError)
        XCTAssertNil(supervisor.fleet.slots.first?.memoryPolicy)
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testJITUnloadKeepsDesiredEndpointAndDoesNotStartWorkerAgain() async throws {
        let world = FakeServeWorld()
        world.preload(repo: "/Models/a", port: 8766, jit: true, modelState: "loaded")
        var lifecycle = world.lifecycle
        lifecycle.unload = { port, _ in world.unloadModel(port: port) }
        let supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        await supervisor.enable(modelPath: "/Models/a", port: 8766, loadOnRequest: true)
        let before = try XCTUnwrap(try world.status().first)
        let unloaded = await supervisor.unloadServer(before)
        XCTAssertTrue(unloaded)
        XCTAssertTrue(supervisor.config.enabled)
        await supervisor.reconcile()
        let after = try XCTUnwrap(try world.status().first)
        XCTAssertEqual(after.pid, before.pid)
        XCTAssertEqual(after.state, "running")
        XCTAssertEqual(after.modelState, "unloaded")
    }

    func testFailedJITUnloadKeepsDesiredStateAndReportsLoadedModel() async throws {
        let world = FakeServeWorld()
        world.preload(repo: "/Models/a", port: 8766, jit: true, modelState: "loaded")
        var lifecycle = world.lifecycle
        lifecycle.unload = { _, _ in throw StubError.offline }
        let supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        await supervisor.enable(modelPath: "/Models/a", port: 8766, loadOnRequest: true)
        let server = try XCTUnwrap(try world.status().first)
        let unloaded = await supervisor.unloadServer(server)
        XCTAssertFalse(unloaded)
        XCTAssertTrue(supervisor.config.enabled)
        XCTAssertEqual(try world.status().first?.modelState, "loaded")
        XCTAssertNotNil(supervisor.lastError)
    }

    func testUnloadStandaloneServerAndPreservesOtherPorts() async throws {
        let world = FakeServeWorld()
        let fleetURL = temporaryURL("fleet.json")
        try FileManager.default.createDirectory(at: fleetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let damaged = Data("damaged fleet".utf8)
        try damaged.write(to: fleetURL)
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: fleetURL))
        world.preload(repo: "/Models/a", port: 8766)
        world.preload(repo: "/Models/b", port: 8767)
        let server = try XCTUnwrap(try world.status().first)
        let unloaded = await supervisor.unloadServer(server)
        XCTAssertTrue(unloaded)
        XCTAssertEqual(try world.status().map(\.port), [8767])
        XCTAssertEqual(try Data(contentsOf: fleetURL), damaged)
        XCTAssertNotNil(supervisor.persistenceError)
    }

    func testUnloadSaveFailureDoesNotStopOrDisableServer() async throws {
        let world = FakeServeWorld()
        let fleetURL = temporaryURL("fleet.json")
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: fleetURL, replaceItem: { _, _ in throw StubError.offline }))
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        let server = try XCTUnwrap(try world.status().first)
        let unloaded = await supervisor.unloadServer(server)
        XCTAssertFalse(unloaded)
        XCTAssertTrue(supervisor.config.enabled)
        XCTAssertEqual(try world.status(), [server])
        XCTAssertNotNil(supervisor.lastError)
    }

    func testUnloadStopFailureLeavesRestartDisabledAndReportsRunningServer() async throws {
        let world = FakeServeWorld()
        let live = world.lifecycle
        let supervisor = EndpointSupervisor(lifecycle: ServeLifecycle(preview: live.preview, start: live.start,
            stop: { _ in throw StubError.offline }), statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        let server = try XCTUnwrap(try world.status().first)
        let unloaded = await supervisor.unloadServer(server)
        XCTAssertFalse(unloaded)
        XCTAssertFalse(supervisor.config.enabled)
        XCTAssertEqual(try world.status(), [server])
        XCTAssertNotNil(supervisor.lastError)
    }

    func testUnloadRefusesChangedServerIdentityAndDoesNotDisableEndpoint() async throws {
        let (supervisor, world) = makeSupervisor()
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        let server = try XCTUnwrap(try world.status().first)
        world.kill(port: 8766)
        world.preload(repo: "/Models/b", port: 8766)
        let unloaded = await supervisor.unloadServer(server)
        XCTAssertFalse(unloaded)
        XCTAssertTrue(supervisor.config.enabled)
        XCTAssertEqual(try world.status().first?.modelIdentity, "/Models/b")
    }

    func testUnloadDisablesDesiredEndpointAndDoesNotRestartIt() async throws {
        let (supervisor, world) = makeSupervisor()
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        let server = try XCTUnwrap(try world.status().first)
        let unloaded = await supervisor.unloadServer(server)
        XCTAssertTrue(unloaded)
        XCTAssertFalse(supervisor.config.enabled)
        await supervisor.reconcile()
        XCTAssertFalse(try world.status().contains { $0.state == "running" })
    }

    func testIntentionalEnableSwapAndAddRecordServedButAutomaticRestartsDoNot() async throws {
        let (supervisor, world) = makeSupervisor()
        let tracker = UsageTracker(store: JSONStore<UsageStamp>(fileURL: temporaryURL("usage.json")))
        var served: [String] = []
        supervisor.onUserServeStarted = { path in served.append(path); tracker.recordServed(path) }

        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        await supervisor.reconcile()
        await supervisor.swap(to: "/Models/b")
        await supervisor.reconcile()
        await supervisor.addSlot(modelPath: "/Models/c", port: 8767)
        await supervisor.reconcile()
        XCTAssertEqual(served, ["/Models/a", "/Models/b", "/Models/c"])
        await tracker.waitForPersistence()
        XCTAssertNotNil(tracker.lastServedByPath["/Models/c"])
        let stamps = tracker.lastServedByPath

        world.kill(port: 8766)
        await supervisor.reconcile()
        await supervisor.reconcile()
        XCTAssertEqual(served, ["/Models/a", "/Models/b", "/Models/c"])
        XCTAssertEqual(tracker.lastServedByPath, stamps)
    }

    func testUserEnableExistingMatchingServerRecordsIntentionalSelection() async {
        let (supervisor, world) = makeSupervisor()
        world.preload(repo: "/Models/a", port: 8766)
        var served: [String] = []
        supervisor.onUserServeStarted = { served.append($0) }
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        XCTAssertEqual(served, ["/Models/a"])
        await supervisor.reconcile()
        XCTAssertEqual(served, ["/Models/a"])
    }

    func testDisabledSlotEditsAndRoleOnlyChangesDoNotRecordServing() async throws {
        let (supervisor, _) = makeSupervisor()
        var served: [String] = []
        supervisor.onUserServeStarted = { served.append($0) }
        await supervisor.addSlot(modelPath: "/Models/a", port: 8766)
        await supervisor.reconcile()
        let id = try XCTUnwrap(supervisor.fleet.slots.first?.id)
        served = []
        await supervisor.updateSlot(id: id, modelPath: "/Models/a", port: 8766, role: .coding)
        XCTAssertTrue(served.isEmpty)
        await supervisor.setSlotEnabled(id: id, false)
        await supervisor.swapSlot(id: id, to: "/Models/b")
        await supervisor.updateSlot(id: id, modelPath: "/Models/c", port: 8766, role: .coding)
        XCTAssertTrue(served.isEmpty)
        await supervisor.setSlotEnabled(id: id, true)
        await supervisor.reconcile()
        XCTAssertEqual(served, ["/Models/c"])
        await supervisor.swapSlot(id: id, to: "/Models/d")
        await supervisor.reconcile()
        XCTAssertEqual(served, ["/Models/c", "/Models/d"])
        await supervisor.updateSlot(id: id, modelPath: "/Models/e", port: 8766, role: .coding)
        await supervisor.reconcile()
        XCTAssertEqual(served, ["/Models/c", "/Models/d", "/Models/e"])
    }

    func testFailedStartAndRejectedUserOperationsDoNotRecordServing() async {
        let failing = EndpointSupervisor(lifecycle: ServeLifecycle(preview: { _, _ in "hash" }, start: { _, _, _ in throw StubError.offline }, stop: { _ in }), statusProvider: { [] }, store: JSONStore<EndpointConfig>(fileURL: storeURL))
        var served: [String] = []
        failing.onUserServeStarted = { served.append($0) }
        await failing.enable(modelPath: "/Models/a", port: 8766)
        await failing.swap(to: "/Models/b")
        await failing.addSlot(modelPath: "/Models/c", port: 8767)
        XCTAssertTrue(served.isEmpty)

        let (supervisor, world) = makeSupervisor()
        supervisor.onUserServeStarted = { served.append($0) }
        supervisor.isVerified = { _ in false }
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        XCTAssertTrue(served.isEmpty)
        supervisor.isVerified = nil
        world.statusError = StubError.offline
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        XCTAssertTrue(served.isEmpty)
        world.statusError = nil
        world.preload(repo: "/Models/other", port: 8766)
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        XCTAssertTrue(served.isEmpty)
    }

    func testUnrelatedAutomaticFleetRestartDuringUserAddDoesNotRecordOldModel() async {
        let (supervisor, world) = makeSupervisor()
        var served: [String] = []
        supervisor.onUserServeStarted = { served.append($0) }
        await supervisor.addSlot(modelPath: "/Models/a", port: 8766)
        await supervisor.reconcile()
        served = []
        world.kill(port: 8766)
        await supervisor.addSlot(modelPath: "/Models/b", port: 8767)
        await supervisor.reconcile()
        XCTAssertEqual(served, ["/Models/b"])
    }

    func testAcceptedStartWaitsForAuthoritativeRunningAndRecordsOnce() async {
        let (supervisor, world) = makeSupervisor()
        world.survives = false
        var served: [String] = []
        supervisor.onUserServeStarted = { served.append($0) }
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        XCTAssertEqual(supervisor.state, .waitingForServer)
        XCTAssertTrue(served.isEmpty)
        await supervisor.reconcile()
        XCTAssertTrue(served.isEmpty)
        world.preload(repo: "/Models/a", port: 8766)
        await supervisor.reconcile()
        XCTAssertEqual(served, ["/Models/a"])
        await supervisor.reconcile()
        XCTAssertEqual(served, ["/Models/a"])
    }

    func testPendingIntentClearsAfterStatusFailureOrDisable() async {
        let (supervisor, world) = makeSupervisor()
        world.survives = false
        var served: [String] = []
        supervisor.onUserServeStarted = { served.append($0) }
        await supervisor.enable(modelPath: "/Models/a", port: 8766)
        world.statusError = StubError.offline
        await supervisor.reconcile()
        world.statusError = nil
        world.preload(repo: "/Models/a", port: 8766)
        await supervisor.reconcile()
        XCTAssertTrue(served.isEmpty)

        world.kill(port: 8766)
        await supervisor.enable(modelPath: "/Models/b", port: 8766)
        await supervisor.disable()
        world.preload(repo: "/Models/b", port: 8766)
        await supervisor.reconcile()
        XCTAssertTrue(served.isEmpty)
    }

    // MARK: - Reconcile matrix

    func testDisabledConfigStaysDisabledAndNeverStarts() async {
        let lifecycle = LifecycleRecorder()
        let (supervisor, _) = makeSupervisor(lifecycle: lifecycle)

        await supervisor.reconcile()

        XCTAssertEqual(supervisor.state, .disabled)
        XCTAssertTrue(lifecycle.events.isEmpty)
    }

    func testEnabledWithRunningMatchingServerReportsRunning() async {
        let world = FakeServeWorld()
        world.preload(repo: "/Models/q4", port: 8766)
        let (supervisor, _) = makeSupervisor(world: world)
        await supervisor.enable(modelPath: "/Models/q4", port: 8766)

        XCTAssertEqual(supervisor.state, .running(modelPath: "/Models/q4", port: 8766))
    }

    // MARK: - Port text validation (no silent coercion)

    func testNonNumericPortTextIsRefusedWithoutEnabling() async {
        let lifecycle = LifecycleRecorder()
        let (supervisor, _) = makeSupervisor(lifecycle: lifecycle)

        await supervisor.enable(modelPath: "/Models/q4", portText: "8o80")

        XCTAssertEqual(supervisor.state, .disabled)
        XCTAssertFalse(supervisor.config.enabled)
        XCTAssertEqual(supervisor.lastError, "Port must be a number between 1 and 65535.")
        XCTAssertTrue(lifecycle.events.isEmpty)
    }

    func testOutOfRangePortTextIsRefused() async {
        let (supervisor, _) = makeSupervisor()

        await supervisor.enable(modelPath: "/Models/q4", portText: "99999")

        XCTAssertEqual(supervisor.state, .disabled)
        XCTAssertFalse(supervisor.config.enabled)
        XCTAssertEqual(supervisor.lastError, "Port must be a number between 1 and 65535.")
    }

    func testEmptyPortTextUsesTheDefaultPort() async {
        let lifecycle = LifecycleRecorder()
        let (supervisor, _) = makeSupervisor(lifecycle: lifecycle)

        await supervisor.enable(modelPath: "/Models/q4", portText: "  ")

        XCTAssertEqual(supervisor.config.port, EndpointConfig.defaultPort)
        XCTAssertEqual(supervisor.state, .waitingForServer)
        XCTAssertNil(supervisor.lastError)
    }

    func testEnabledWithoutServerStartsViaPreviewHashFlow() async {
        let lifecycle = LifecycleRecorder()
        let (supervisor, _) = makeSupervisor(lifecycle: lifecycle)
        await supervisor.enable(modelPath: "/Models/q4", port: 8766)

        XCTAssertEqual(supervisor.state, .waitingForServer)
        XCTAssertEqual(lifecycle.events, [
            "preview:/Models/q4:8766",
            "start:/Models/q4:8766:hash-1",
        ])

        // The next reconcile sees the authoritative running server.
        await supervisor.reconcile()
        XCTAssertEqual(supervisor.state, .running(modelPath: "/Models/q4", port: 8766))
    }

    func testRunningDifferentModelOnConfiguredPortIsMismatchNotRestart() async {
        let lifecycle = LifecycleRecorder()
        let world = FakeServeWorld()
        world.preload(repo: "/Models/other", port: 8766)
        let (supervisor, _) = makeSupervisor(world: world, lifecycle: lifecycle)
        await supervisor.enable(modelPath: "/Models/q4", port: 8766)

        XCTAssertEqual(supervisor.state, .modelMismatch(servedModel: "other", port: 8766))
        XCTAssertTrue(lifecycle.events.isEmpty)
    }

    private final class OffsetBox: @unchecked Sendable { var seconds: TimeInterval = 0 }

    func testCrashLoopGuardStopsRestartingAfterLimit() async {
        let lifecycle = LifecycleRecorder()
        let world = FakeServeWorld()
        world.survives = false
        let offset = OffsetBox()
        let (supervisor, _) = makeSupervisor(world: world, lifecycle: lifecycle,
            now: { Date(timeIntervalSince1970: 1_000_000 + offset.seconds) })
        await supervisor.enable(modelPath: "/Models/q4", port: 8766)
        offset.seconds += 31
        await supervisor.reconcile()
        offset.seconds += 31
        await supervisor.reconcile()

        XCTAssertEqual(lifecycle.events.filter { $0.hasPrefix("start") }.count, 3)

        offset.seconds += 31
        await supervisor.reconcile()

        if case .degraded = supervisor.state {} else {
            XCTFail("expected degraded, got \(supervisor.state)")
        }
        XCTAssertEqual(lifecycle.events.filter { $0.hasPrefix("start") }.count, 3)
    }

    func testStatusUnavailablePreservesLastKnownState() async {
        let world = FakeServeWorld()
        world.statusError = StubError.offline
        let (supervisor, _) = makeSupervisor(world: world)
        await supervisor.enable(modelPath: "/Models/q4", port: 8766)

        XCTAssertEqual(supervisor.state, .disabled)  // initial state preserved
        XCTAssertTrue(supervisor.lastError?.contains("unavailable") == true)
    }

    // MARK: - Verification gate

    func testEnableRefusesUnverifiedModelWithoutOverride() async {
        let lifecycle = LifecycleRecorder()
        let (supervisor, _) = makeSupervisor(lifecycle: lifecycle)
        supervisor.isVerified = { _ in false }

        await supervisor.enable(modelPath: "/Models/q4", port: 8766)

        XCTAssertFalse(supervisor.config.enabled)
        XCTAssertTrue(supervisor.lastError?.contains("not verified") == true)
        XCTAssertTrue(lifecycle.events.isEmpty)
    }

    func testEnableAllowsUnverifiedWithExplicitOverride() async {
        let lifecycle = LifecycleRecorder()
        let (supervisor, _) = makeSupervisor(lifecycle: lifecycle)
        supervisor.isVerified = { _ in false }

        await supervisor.enable(modelPath: "/Models/q4", port: 8766, allowUnverified: true)

        XCTAssertTrue(supervisor.config.enabled)
        XCTAssertFalse(lifecycle.events.isEmpty)
    }

    // MARK: - Swap and disable

    func testComparisonPromotionChangesOnlyTheChosenRoleAfterReadback() async throws {
        enum Scenario: CaseIterable {
            case confirmed, foreignReadback, preferenceWriteFailed, sourceReplaced, settingsEdited, stopReplyLost, startReplyLost, evidenceChanged
        }
        let first = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/general", role: .general)
        let target = EndpointSlot(enabled: true, port: 8767, modelPath: "/models/current", role: .coding)
        let winner = "/models/winner"
        for scenario in Scenario.allCases {
            let root = try makeHome()
            defer { try? FileManager.default.removeItem(at: root) }
            let fleet = JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json"))
            try fleet.replaceAll([EndpointFleetConfig(slots: [first, target], installedAtLogin: false)])
            let installed = OSAllocatedUnfairLock(initialState: [ServerInfo]())
            let stopped = OSAllocatedUnfairLock(initialState: [Int]())
            let put: @Sendable (String, Int, Int, String) throws -> ComparisonServerReceipt = { path, port, pid, hash in
                let receipt = root.appendingPathComponent("\(pid).json")
                let data: [String: Any] = ["path": path, "pid": pid, "port": port, "preview_hash": hash,
                                           "started_at": "receipt-\(pid)"]
                try JSONSerialization.data(withJSONObject: data).write(to: receipt)
                let server = ServerInfo(path: path, runtime: "mlx_lm", port: port, pid: pid, state: "running",
                    startedAt: "receipt-\(pid)", receipt: receipt.path, receiptsDirectory: root.path, processStartedAt: "process-\(pid)")
                installed.withLock { $0.removeAll { $0.port == port }; $0.append(server) }
                return .init(port: port, pid: pid, modelIdentity: path, previewHash: hash, startedAt: "receipt-\(pid)",
                             processStartedAt: "process-\(pid)")
            }
            _ = try put(first.modelPath, first.port, 10, "first")
            _ = try put(target.modelPath, target.port, 20, "original")
            let lifecycle = ServeLifecycle(preview: { _, _ in "reviewed" },
                start: { path, port, hash in _ = try put(path, port, 21, hash) },
                stop: { _ in XCTFail("A role must never stop by port alone") },
                stopObserved: { server in
                    stopped.withLock { $0.append(server.pid ?? -1) }
                    installed.withLock { $0.removeAll { $0.sameProcess(as: server) } }
                    if scenario == .stopReplyLost { throw StubError.offline }
                },
                startWithReceipt: { path, port, hash in
                    let launched = try put(path, port, 30, hash)
                    if scenario == .foreignReadback { _ = try put(path, port, 31, hash) }
                    if scenario == .startReplyLost { throw StubError.offline }
                    return launched
                })
            let supervisor = EndpointSupervisor(lifecycle: lifecycle, statusProvider: { installed.withLock { $0 } },
                store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")), fleetStore: fleet)
            supervisor.managedReceiptsDirectory = root.path
            let review = try await supervisor.previewRolePromotion(slotID: target.id, modelPath: winner, allowUnverified: true)
            if scenario == .sourceReplaced { _ = try put(target.modelPath, target.port, 22, "changed") }
            var persisted = EndpointFleetConfig(slots: [first, target], installedAtLogin: false)
            if scenario == .settingsEdited {
                persisted.slots[1].port = 8768
                try fleet.replaceAll([persisted])
            }
            let preferenceURL = root.appendingPathComponent("preferences.json")
            let preferences = JSONStore<RecommendationPreferences>(fileURL: preferenceURL)
            try preferences.replaceAll([.defaults])
            let failingStore = JSONStore<RecommendationPreferences>(fileURL: preferenceURL, replaceItem: { _, _ in throw StubError.offline })
            let host = AppHost(config: Config.defaults(), preferencesStore: scenario == .preferenceWriteFailed ? failingStore : preferences)
            var authorizationChecks = 0
            do {
                try await supervisor.confirmRolePromotion(review, allowUnverified: true, authorize: {
                    authorizationChecks += 1
                    if scenario == .evidenceChanged, authorizationChecks > 1 { throw StubError.offline }
                }, savePreference: {
                    XCTAssertTrue(installed.withLock { $0.contains { $0.pid == 30 } })
                    try host.savePreferredModel(winner, for: .coding)
                })
                XCTAssertEqual(scenario, .confirmed)
            } catch { XCTAssertNotEqual(scenario, .confirmed, AppHost.render(error)) }
            let preferred = scenario == .confirmed ? winner : nil
            XCTAssertEqual(host.recommendationPreferences.preferredModelIDs[.coding], preferred)
            XCTAssertEqual(try preferences.load().first?.preferredModelIDs[.coding], preferred)
            let savedFleet = try XCTUnwrap(fleet.load().first)
            XCTAssertEqual(savedFleet.slots.first, first)
            XCTAssertEqual(savedFleet.slots.last?.modelPath, scenario == .confirmed ? winner : target.modelPath)
            XCTAssertEqual(savedFleet.slots.last?.port, persisted.slots.last?.port)
            let expectedStops: [Int]
            let expectedPID: Int
            switch scenario {
            case .confirmed: expectedStops = [20]; expectedPID = 30
            case .foreignReadback: expectedStops = [20]; expectedPID = 31
            case .sourceReplaced: expectedStops = []; expectedPID = 22
            case .settingsEdited: expectedStops = []; expectedPID = 20
            case .startReplyLost: expectedStops = [20]; expectedPID = 30
            case .stopReplyLost: expectedStops = [20]; expectedPID = 21
            case .preferenceWriteFailed, .evidenceChanged: expectedStops = [20, 30]; expectedPID = 21
            }
            XCTAssertEqual(stopped.withLock { $0 }, expectedStops, "\(scenario)")
            XCTAssertEqual(installed.withLock { $0.sorted { ($0.port ?? 0) < ($1.port ?? 0) }.compactMap(\.pid) }, [10, expectedPID], "\(scenario)")
        }
    }

    func testSwapStopsCurrentAndStartsNewModelOnSamePort() async {
        let lifecycle = LifecycleRecorder()
        let world = FakeServeWorld()
        world.preload(repo: "/Models/q4", port: 8766)
        let (supervisor, _) = makeSupervisor(world: world, lifecycle: lifecycle)
        await supervisor.enable(modelPath: "/Models/q4", port: 8766)
        XCTAssertEqual(supervisor.state, .running(modelPath: "/Models/q4", port: 8766))

        await supervisor.swap(to: "/Models/q8")

        XCTAssertEqual(supervisor.config.modelPath, "/Models/q8")
        XCTAssertEqual(lifecycle.events, [
            "stop:8766",
            "preview:/Models/q8:8766",
            "start:/Models/q8:8766:hash-1",
        ])
    }

    func testDisableStopsOurServerAndPersists() async throws {
        let lifecycle = LifecycleRecorder()
        let world = FakeServeWorld()
        world.preload(repo: "/Models/q4", port: 8766)
        let (supervisor, _) = makeSupervisor(world: world, lifecycle: lifecycle)
        await supervisor.enable(modelPath: "/Models/q4", port: 8766)

        await supervisor.disable()

        XCTAssertEqual(supervisor.state, .disabled)
        XCTAssertEqual(lifecycle.events, ["stop:8766"])
        // Persistence moved to the fleet store in spec 09 P1; the legacy
        // endpoint-config.json is now a read-only migration source.
        let fleetURL = storeURL.deletingLastPathComponent()
            .appendingPathComponent("endpoint-fleet.json")
        let persisted = try JSONStore<EndpointFleetConfig>(fileURL: fleetURL).load()
        XCTAssertEqual(persisted.first?.slots.first?.enabled, false)
    }

    // MARK: - LaunchAgentManager

    func testPlistPreviewContainsLabelArgumentsAndRunAtLoad() throws {
        let home = try makeHome()
        let manager = LaunchAgentManager(home: home, run: { _, _ in "" }, uid: 501)
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/q4")
        let plan = LoginItemPlan(slot: slot, fleetURL: storeURL, agentPath: "/opt/mlx-agent", arguments: WorkbenchAPI.serveArguments(model: "/Models/q4", runtime: "auto", port: 8766, receipts: home.path, previewHash: "hash"))

        let plist = try manager.plistPreview(plan: plan)

        XCTAssertTrue(plist.contains("<string>\(LaunchAgentManager.label(for: slot.id))</string>"))
        XCTAssertTrue(plist.contains("<string>/opt/mlx-agent/scripts/mlx-agent</string>"))
        XCTAssertTrue(plist.contains("<string>--path</string>"))
        XCTAssertTrue(plist.contains("<string>/Models/q4</string>"))
        XCTAssertTrue(plist.contains("<string>8766</string>"))
        XCTAssertTrue(plist.contains("<key>RunAtLoad</key>"))
        XCTAssertTrue(plist.contains("<key>KeepAlive</key>"))
    }

    func testInstallWritesPlistAndBootstrapsViaLaunchctlArgv() throws {
        let home = try makeHome()
        let invocations = InvocationRecorder()
        let manager = LaunchAgentManager(home: home, run: { executable, argv in
            invocations.record(executable: executable, argv: argv)
            return ""
        }, uid: 501)
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/q4")
        let plan = LoginItemPlan(slot: slot, fleetURL: storeURL, agentPath: "/opt/mlx-agent", arguments: WorkbenchAPI.serveArguments(model: "/Models/q4", runtime: "auto", port: 8766, receipts: home.path, previewHash: "hash"))

        try manager.install(plan: plan)

        XCTAssertTrue(manager.isInstalled)
        let calls = invocations.values
        XCTAssertEqual(calls.last?.executable, "/bin/launchctl")
        XCTAssertEqual(calls.last?.argv, [
            "bootstrap", "gui/501",
            manager.plistURL(for: slot.id).path,
        ])
    }

    func testUninstallBootsOutAndRemovesPlist() throws {
        let home = try makeHome()
        let invocations = InvocationRecorder()
        let manager = LaunchAgentManager(home: home, run: { executable, argv in
            invocations.record(executable: executable, argv: argv)
            return ""
        }, uid: 501)
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/q4")
        let plan = LoginItemPlan(slot: slot, fleetURL: storeURL, agentPath: "/opt/mlx-agent", arguments: WorkbenchAPI.serveArguments(model: "/Models/q4", runtime: "auto", port: 8766, receipts: home.path, previewHash: "hash"))
        try manager.install(plan: plan)

        try manager.uninstall()

        XCTAssertFalse(manager.isInstalled)
        XCTAssertTrue(invocations.values.contains { $0.argv == ["bootout", "gui/501/\(LaunchAgentManager.label(for: slot.id))"] })
        XCTAssertTrue(invocations.values.contains { $0.argv == ["bootout", "gui/501/\(LaunchAgentManager.legacyLabel)"] })
    }

    func testTrainedAdapterEndpointDoesNotInheritTheBaseVerdict() async throws {
        let binding = try XCTUnwrap(TrainedAdapterBinding.decode(TrainedAdapterEndpointFixture.binding))
        let world = FakeServeWorld()
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        supervisor.isVerified = { _ in true }
        supervisor.adapterLaunch = AdapterEndpointLaunch(
            preview: { receipt, base, _ in
                XCTAssertEqual(receipt, binding.receiptPath)
                XCTAssertEqual(base, binding.basePath)
                return (TrainedAdapterEndpointFixture.hash, binding)
            },
            start: { receipt, port, hash in
                XCTAssertEqual(receipt, binding.receiptPath)
                XCTAssertEqual(port, 8766)
                XCTAssertEqual(hash, TrainedAdapterEndpointFixture.hash)
            }
        )
        await supervisor.addTrainedAdapterSlot(binding: binding, port: 8766, allowUnverified: false)
        XCTAssertTrue(supervisor.fleet.slots.isEmpty)
        XCTAssertEqual(supervisor.lastError, "This adapter does not inherit the base model's quality verdict. Save it only with the unverified override.")
        await supervisor.addTrainedAdapterSlot(binding: binding, port: 8766, allowUnverified: true)
        let slot = try XCTUnwrap(supervisor.fleet.slots.first)
        guard case .waitingForServer = supervisor.slotStates[slot.id] else {
            return XCTFail("Expected the adapter launch to be requested, got \(String(describing: supervisor.slotStates[slot.id])) \(supervisor.lastError ?? "")")
        }
        XCTAssertEqual(slot.trainingReceipt, binding.receiptPath)
        XCTAssertEqual(slot.modelPath, binding.basePath)
        XCTAssertFalse(slot.usesJIT)
        let kept = await supervisor.replaceModelForUpdate(expected: [slot], modelPath: "/Models/other")
        XCTAssertFalse(kept)
        XCTAssertEqual(supervisor.fleet.slots.first?.modelPath, binding.basePath)
        let invalid = TrainedAdapterBinding(receiptPath: "relative", receiptSHA256: "no", runID: nil, baseRepo: "",
            basePath: "relative", baseFingerprint: "no", adapterPath: "relative", adapterIdentity: .object([:]))
        await supervisor.addTrainedAdapterSlot(binding: invalid, port: 8767, allowUnverified: true)
        XCTAssertEqual(supervisor.fleet.slots.count, 1)
    }

    func testRunningAdapterIsTheEndpointAndABaseServerIsNot() async throws {
        let binding = try XCTUnwrap(TrainedAdapterBinding.decode(TrainedAdapterEndpointFixture.binding))
        let adapter = try TrainedAdapterEndpointFixture.server()
        let supervisor = EndpointSupervisor(lifecycle: FakeServeWorld().lifecycle, statusProvider: { [adapter] },
            store: JSONStore<EndpointConfig>(fileURL: storeURL))
        supervisor.adapterLaunch = AdapterEndpointLaunch(
            preview: { _, _, _ in XCTFail("A matching adapter server must be adopted"); return ("", binding) },
            start: { _, _, _ in XCTFail("A matching adapter server must be adopted") }
        )
        await supervisor.addTrainedAdapterSlot(binding: binding, port: 8766, allowUnverified: true)
        let slot = try XCTUnwrap(supervisor.fleet.slots.first)
        guard case .running = supervisor.slotStates[slot.id] else {
            return XCTFail("Expected the pinned adapter server, got \(String(describing: supervisor.slotStates[slot.id]))")
        }
        let snapshot = ServingInventorySnapshot.make(engine: [adapter], hosts: [], managedReceipts: "/managed", capturedAt: Date())
        let rows = ServingRows.build(slots: [slot], snapshot: snapshot)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(ServingWorkspacePresentation.server(try XCTUnwrap(rows.first)), adapter)

        let base = ServerInfo(path: slot.modelPath, runtime: "mlx_lm", port: slot.port, pid: 78, state: "running",
                              receiptsDirectory: "/managed")
        let replacement = ServingInventorySnapshot.make(engine: [base], hosts: [], managedReceipts: "/managed", capturedAt: Date())
        let replaced = ServingRows.build(slots: [slot], snapshot: replacement)
        XCTAssertEqual(replaced.count, 2)
        XCTAssertNil(ServingWorkspacePresentation.server(try XCTUnwrap(replaced.first)))
    }

    func testTrainedAdapterAuthenticationReviewsThePinnedReceipt() async throws {
        let binding = try XCTUnwrap(TrainedAdapterBinding.decode(TrainedAdapterEndpointFixture.binding))
        let token = UUID().uuidString
        let digest = EndpointCredentialStore.digest(token)
        let observed = OSAllocatedUnfairLock(initialState: [String]())
        var slot = EndpointSlot(enabled: false, port: 8766, modelPath: binding.basePath, loadOnRequest: false)
        slot.trainingReceipt = binding.receiptPath
        let fleet = JSONStore<EndpointFleetConfig>(fileURL: temporaryURL("fleet-adapter-auth.json"))
        try fleet.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let supervisor = EndpointSupervisor(lifecycle: Self.authenticationLifecycle(), statusProvider: { [] },
            store: JSONStore<EndpointConfig>(fileURL: storeURL), fleetStore: fleet)
        supervisor.requestAPIKey = { _ in token }
        var saved = [String]()
        supervisor.saveAPIKey = { saved.append($0) }
        supervisor.adapterLaunch = AdapterEndpointLaunch(
            preview: { _, _, _ in XCTFail("Expected a keyed JIT plan"); return ("", binding) },
            start: { _, _, _ in XCTFail("Authentication does not start an endpoint") },
            jitPreview: { receipt, base, port, _, key in
                XCTAssertEqual(receipt, binding.receiptPath)
                XCTAssertEqual(base, binding.basePath)
                XCTAssertEqual(port, 8766)
                observed.withLock { $0.append(key ?? "") }
                return (TrainedAdapterEndpointFixture.hash, binding)
            },
            jitStart: { _, _, _, _, _ in XCTFail("Authentication does not start an endpoint") }
        )
        try await supervisor.ensureWorkbenchKey()
        let review = try await supervisor.previewAuthentication(slot: slot, required: true)
        let confirmed = await supervisor.confirmAuthentication(review)
        XCTAssertTrue(confirmed, supervisor.lastError ?? "")
        XCTAssertEqual(observed.withLock { $0 }, [digest, digest])
        XCTAssertEqual(saved, [token])
        XCTAssertEqual(supervisor.fleet.slots.first?.apiKeySHA256, digest)
    }

    func testAdapterLoginItemStaysOnExplicitMLXLM() async throws {
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, _ in
            XCTAssertEqual(argv[argv.firstIndex(of: "--runtime")! + 1], "mlx_lm")
            XCTAssertEqual(argv[argv.firstIndex(of: "--training-receipt")! + 1], "/receipts/trained.json")
            XCTAssertFalse(argv.contains("auto"))
            return ["plan": TrainedAdapterEndpointFixture.plan]
        })
        var slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/base", loadOnRequest: false)
        slot.trainingReceipt = "/receipts/trained.json"
        let login = try await api.loginItemPlan(slot: slot, fleetURL: URL(fileURLWithPath: "/state/fleet.json"))
        XCTAssertEqual(login.arguments[login.arguments.firstIndex(of: "--runtime")! + 1], "mlx_lm")
        XCTAssertEqual(login.arguments[login.arguments.firstIndex(of: "--training-receipt")! + 1], "/receipts/trained.json")
        XCTAssertEqual(login.arguments[login.arguments.firstIndex(of: "--preview-hash")! + 1], TrainedAdapterEndpointFixture.hash)
        XCTAssertFalse(login.arguments.contains("--path"))
        XCTAssertFalse(login.arguments.contains("auto"))

        var protectedJITSlot = EndpointSlot(enabled: true, port: 8767, modelPath: "/models/base", loadOnRequest: true)
        protectedJITSlot.apiKeySHA256 = String(repeating: "a", count: 64)
        protectedJITSlot.trainingReceipt = "/receipts/trained.json"
        do {
            _ = try await api.loginItemPlan(slot: protectedJITSlot, fleetURL: URL(fileURLWithPath: "/state/fleet.json"))
            XCTFail("Expected loginItemPlan to fail closed for JIT/API-key trained adapter slot")
        } catch let error as WorkflowEvidenceError {
            XCTAssertTrue(error.localizedDescription.contains("Load on request or API key"))
        }
    }

    func testTrainedAdapterSupportsJITAndAPIKeyAndSetSlotLoadOnRequest() async throws {
        let binding = try XCTUnwrap(TrainedAdapterBinding.decode(TrainedAdapterEndpointFixture.binding))
        let world = FakeServeWorld()
        let fleetURL = temporaryURL("fleet-adapter-jit.json")
        let supervisor = EndpointSupervisor(lifecycle: world.lifecycle, statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: fleetURL))
        supervisor.saveAPIKey = { _ in }
        supervisor.removeAPIKey = { _ in }
        supervisor.requestAPIKey = { _ in UUID().uuidString }
        var recordedJITStarts: [(String, Int, String?)] = []
        supervisor.adapterLaunch = AdapterEndpointLaunch(
            preview: { _, _, _ in (TrainedAdapterEndpointFixture.hash, binding) },
            start: { _, _, _ in },
            jitPreview: { receipt, _, port, policy, _ in
                XCTAssertEqual(receipt, binding.receiptPath)
                XCTAssertTrue([8766, 8767].contains(port))
                return (TrainedAdapterEndpointFixture.hash, binding)
            },
            jitStart: { receipt, port, hash, _, _ in
                recordedJITStarts.append((receipt, port, hash))
            }
        )
        await supervisor.addTrainedAdapterSlot(binding: binding, port: 8766, allowUnverified: true, loadOnRequest: true, requireAPIKey: true, memoryPolicy: .automatic)
        XCTAssertNil(supervisor.lastError)
        let slot = try XCTUnwrap(supervisor.fleet.slots.first)
        XCTAssertTrue(slot.usesJIT)
        XCTAssertNotNil(slot.apiKeySHA256)
        XCTAssertEqual(slot.memoryPolicy, .automatic)
        XCTAssertEqual(recordedJITStarts.count, 1)
        XCTAssertEqual(recordedJITStarts.first?.0, binding.receiptPath)
        XCTAssertEqual(recordedJITStarts.first?.1, 8766)

        // Toggling loadOnRequest off while API-key-protected must refuse rather than strip auth
        await supervisor.setSlotLoadOnRequest(id: slot.id, false)
        XCTAssertTrue(try XCTUnwrap(supervisor.fleet.slots.first).usesJIT)
        XCTAssertNotNil(try XCTUnwrap(supervisor.fleet.slots.first).apiKeySHA256)

        // An eager unauthenticated trained-adapter slot can toggle loadOnRequest on and off
        await supervisor.addTrainedAdapterSlot(binding: binding, port: 8767, allowUnverified: true, loadOnRequest: false, requireAPIKey: false)
        let eagerSlot = try XCTUnwrap(supervisor.fleet.slots.last)
        XCTAssertFalse(eagerSlot.usesJIT)
        await supervisor.setSlotLoadOnRequest(id: eagerSlot.id, true)
        XCTAssertTrue(try XCTUnwrap(supervisor.fleet.slots.last).usesJIT)
        await supervisor.setSlotLoadOnRequest(id: eagerSlot.id, false)
        XCTAssertFalse(try XCTUnwrap(supervisor.fleet.slots.last).usesJIT)
    }

    func testReconcileStartsSixteenDownSlotsWithOneReadAndFourConcurrentLaunches() async throws {
        actor LaunchBarrier {
            private var inFlight = 0
            private var peak = 0
            private var waiters: [CheckedContinuation<Void, Never>] = []
            private var startedPorts: [Int] = []
            func enterPreview() async {
                inFlight += 1
                if inFlight > peak { peak = inFlight }
                if inFlight >= 4 {
                    let pending = waiters
                    waiters.removeAll()
                    pending.forEach { $0.resume() }
                } else {
                    await withCheckedContinuation { continuation in
                        waiters.append(continuation)
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            self.releaseAll()
                        }
                    }
                }
                inFlight -= 1
            }
            func releaseAll() {
                let pending = waiters
                waiters.removeAll()
                pending.forEach { $0.resume() }
            }
            func recordStart(_ port: Int) { startedPorts.append(port) }
            var peakConcurrency: Int { peak }
            var starts: [Int] { startedPorts }
        }

        let barrier = LaunchBarrier()
        let slots = (0..<16).map { EndpointSlot(enabled: true, port: 8766 + $0, modelPath: "/Models/test-\($0)", loadOnRequest: false) }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let fleetURL = temporaryURL("concurrent-fleet.json")
        let fleetStore = JSONStore<EndpointFleetConfig>(fileURL: fleetURL)
        try fleetStore.replaceAll([EndpointFleetConfig(slots: slots, installedAtLogin: false)])

        let lifecycle = ServeLifecycle(
            preview: { _, port in
                await barrier.enterPreview()
                return "preview-\(port)"
            },
            start: { _, port, _ in
                await barrier.recordStart(port)
            },
            stop: { _ in }
        )
        let supervisor = EndpointSupervisor(
            lifecycle: lifecycle,
            statusProvider: { reads.withLock { $0 += 1 }; return [] },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            fleetStore: fleetStore
        )

        await supervisor.reconcile()

        let peak = await barrier.peakConcurrency
        let starts = await barrier.starts
        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertEqual(peak, 4)
        XCTAssertEqual(starts.sorted(), slots.map(\.port))
        for slot in slots {
            XCTAssertEqual(supervisor.slotStates[slot.id], .waitingForServer)
            XCTAssertEqual(supervisor.slotRestartAttempts[slot.id], 1)
        }
    }

    func testPartialDiscoveryCannotRestartAManagedEndpointOrAdoptAForeignProcess() async throws {
        let root = "/receipts/workbench"
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/model", loadOnRequest: false)
        let fleetStore = JSONStore<EndpointFleetConfig>(fileURL: temporaryURL("partial-fleet.json"))
        try fleetStore.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let foreign = ServerInfo(path: slot.modelPath, port: slot.port, pid: 77, state: "running",
                                 receiptsDirectory: "/receipts/external")
        let coverage = OSAllocatedUnfairLock(initialState: true)
        let supervisor = EndpointSupervisor(lifecycle: ServeLifecycle(
            preview: { _, _ in XCTFail("Cannot preview a restart from this inventory"); return "" },
            start: { _, _, _ in XCTFail("Cannot start this endpoint") },
            stop: { _ in XCTFail("Cannot stop a foreign process") }
        ), statusProvider: { [] }, store: JSONStore<EndpointConfig>(fileURL: storeURL), fleetStore: fleetStore)
        supervisor.managedReceiptsDirectory = root
        supervisor.reconcileStatus = { _ in
            ServingEngineSnapshot(servers: [foreign], errors: coverage.withLock { partial in
                partial ? ["engine:" + root: "source unavailable"] : [:]
            })
        }

        await supervisor.reconcile()
        XCTAssertEqual(supervisor.slotStates[slot.id], .statusUnavailable(reason: "Serving status unavailable: source unavailable"))
        XCTAssertNil(supervisor.slotRestartAttempts[slot.id])

        coverage.withLock { $0 = false }
        await supervisor.reconcile(userRequestedSlotID: slot.id)
        XCTAssertEqual(supervisor.slotStates[slot.id], .degraded(reason: "Port 8766 belongs to another serving location."))
        XCTAssertNil(supervisor.slotRestartAttempts[slot.id])
    }

    func testDifferentDiscoverySourceFailureDoesNotHideManagedServer() async throws {
        let root = "/receipts/workbench"
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/model", loadOnRequest: false)
        let fleetStore = JSONStore<EndpointFleetConfig>(fileURL: temporaryURL("healthy-fleet.json"))
        try fleetStore.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])
        let owned = ServerInfo(path: slot.modelPath, port: slot.port, pid: 77, state: "running", receiptsDirectory: root)
        let supervisor = EndpointSupervisor(lifecycle: FakeServeWorld().lifecycle, statusProvider: { [] },
            store: JSONStore<EndpointConfig>(fileURL: storeURL), fleetStore: fleetStore)
        supervisor.managedReceiptsDirectory = root
        supervisor.reconcileStatus = { _ in ServingEngineSnapshot(servers: [owned], errors: ["engine:/receipts/other": "unavailable"]) }

        await supervisor.reconcile()
        XCTAssertEqual(supervisor.slotStates[slot.id], .running(modelPath: slot.modelPath, port: slot.port))
    }

    func testUserRequestedReconcileDuringActivePassQueuesAndRunsAfterActivePass() async throws {
        actor StatusGate {
            private var calls = 0
            private var firstEntered: CheckedContinuation<Void, Never>?
            private var firstRelease: CheckedContinuation<Void, Never>?
            private var firstStarted = false
            private var firstReleased = false
            private var slotBRunning = false

            func markSlotBRunning() { slotBRunning = true }
            func waitForFirstPass() async {
                if firstStarted { return }
                await withCheckedContinuation { firstEntered = $0 }
            }
            func releaseFirstPass() {
                firstReleased = true
                firstRelease?.resume()
                firstRelease = nil
            }
            func status(slotA: EndpointSlot, slotB: EndpointSlot) async -> [ServerInfo] {
                calls += 1
                if calls == 1 {
                    firstStarted = true
                    firstEntered?.resume()
                    firstEntered = nil
                    if !firstReleased {
                        await withCheckedContinuation { firstRelease = $0 }
                    }
                }
                var servers = [ServerInfo(path: slotA.modelPath, runtime: "mlx_lm", port: slotA.port, pid: 101, state: "running")]
                if slotBRunning {
                    servers.append(ServerInfo(path: slotB.modelPath, runtime: "mlx_lm", port: slotB.port, pid: 102, state: "running"))
                }
                return servers
            }
            var callCount: Int { calls }
        }

        let gate = StatusGate()
        let slotA = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/a", loadOnRequest: false)
        let slotB = EndpointSlot(enabled: true, port: 8767, modelPath: "/Models/b", loadOnRequest: false)
        let fleetURL = temporaryURL("queued-fleet.json")
        let fleetStore = JSONStore<EndpointFleetConfig>(fileURL: fleetURL)
        try fleetStore.replaceAll([EndpointFleetConfig(slots: [slotA, slotB], installedAtLogin: false)])

        let lifecycle = ServeLifecycle(
            preview: { _, port in "preview-\(port)" },
            start: { _, port, _ in
                if port == slotB.port { await gate.markSlotBRunning() }
            },
            stop: { _ in }
        )
        let supervisor = EndpointSupervisor(
            lifecycle: lifecycle,
            statusProvider: { await gate.status(slotA: slotA, slotB: slotB) },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            fleetStore: fleetStore
        )
        var intentionalModels: [String] = []
        supervisor.onUserServeStarted = { intentionalModels.append($0) }

        let timerPass = Task { await supervisor.reconcile() }
        await gate.waitForFirstPass()

        // Explicit user reconcile arrives while the timer pass is actively reconciling.
        await supervisor.reconcile(userRequestedSlotID: slotB.id)
        await gate.releaseFirstPass()
        await timerPass.value

        let statusCalls = await gate.callCount
        XCTAssertEqual(statusCalls, 2, "Queued userRequestedSlotID must trigger an immediate follow-up pass")
        XCTAssertEqual(supervisor.slotStates[slotB.id], .running(modelPath: slotB.modelPath, port: slotB.port))
        XCTAssertEqual(intentionalModels, [slotB.modelPath])
    }

    private final class PolicyResetGatewayWorld: @unchecked Sendable {
        private let lock = NSLock()
        private var policyDict: [String: Any] = [
            "idle_timeout_seconds": 0,
            "keep_loaded": false,
            "minimum_headroom_gb": 2,
            "release_after_request": true,
            "execution_wait_seconds": 60,
        ]
        private var invocations: [[String]] = []

        var recordedArguments: [[String]] { lock.withLock { invocations } }

        func status() -> [ServerInfo] {
            let current = lock.withLock { policyDict }
            let row: [String: Any] = [
                "path": "/Models/reset-policy",
                "runtime": "mlx_lm",
                "port": 8766,
                "pid": 42,
                "state": "running",
                "jit": true,
                "model_state": "loaded",
                "active_requests": 0,
                "memory_policy": current,
                "process_started_at": "birth-42",
                "started_at": "2026-11-26T00:00:00Z",
                "receipt": "/tmp/receipts/.mlx-agent-receipts/serve/8766.json",
            ]
            return WorkbenchAPI.servers(from: ["servers": [row]]) ?? []
        }

        func configure(_ policy: EndpointMemoryPolicy) {
            lock.withLock {
                invocations.append(policy.policyUpdateArguments)
                // Simulate memory_policy.py returning explicit 0 / false for cleared optional fields.
                policyDict = [
                    "idle_timeout_seconds": policy.idleTimeoutSeconds,
                    "keep_loaded": policy.keepLoaded,
                    "minimum_headroom_gb": policy.minimumHeadroomGB ?? NSNull(),
                    "release_after_request": policy.releaseAfterRequest ?? false,
                    "execution_wait_seconds": policy.executionWaitSeconds ?? 0,
                    "unload_under_pressure": policy.unloadUnderPressure ?? false,
                ]
            }
        }
    }

    func testPolicyResetCanonicalReadbackPreventsReconcileConfigureLoop() async throws {
        let initialPolicy = EndpointMemoryPolicy(
            idleTimeoutSeconds: 0, keepLoaded: false, minimumHeadroomGB: 2,
            releaseAfterRequest: true, executionWaitSeconds: 60
        )
        let gateway = PolicyResetGatewayWorld()

        let fleetURL = temporaryURL("policy-reset-fleet.json")
        let slot = EndpointSlot(
            enabled: true, port: 8766, modelPath: "/Models/reset-policy",
            loadOnRequest: true, memoryPolicy: initialPolicy
        )
        try JSONStore<EndpointFleetConfig>(fileURL: fleetURL)
            .replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])

        let lifecycle = ServeLifecycle(
            preview: { _, _ in "preview" },
            start: { _, _, _ in XCTFail("Resetting live policy must not restart the server") },
            stop: { _ in XCTFail("Resetting live policy must not stop the server") },
            configureMemory: { _, _, policy in gateway.configure(policy) }
        )
        let supervisor = EndpointSupervisor(
            lifecycle: lifecycle,
            statusProvider: { gateway.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: fleetURL)
        )

        // Reset both executionWaitSeconds (nil) and releaseAfterRequest (nil) back to automatic.
        await supervisor.setSlotMemoryPolicy(id: slot.id, .automatic)
        XCTAssertNil(supervisor.lastError)
        let recordedAfterSet = gateway.recordedArguments
        XCTAssertEqual(recordedAfterSet.count, 1)
        XCTAssertTrue(recordedAfterSet[0].contains("--no-release-after-request"))
        if let idx = recordedAfterSet[0].firstIndex(of: "--execution-wait"), idx + 1 < recordedAfterSet[0].count {
            XCTAssertEqual(recordedAfterSet[0][idx + 1], "0")
        } else {
            XCTFail("Expected --execution-wait 0 in policyUpdateArguments")
        }

        // Subsequent reconciles must treat gateway's 0 / false readback as canonically equal to nil and never retry.
        await supervisor.reconcile()
        await supervisor.reconcile()
        let recordedAfterReconcile = gateway.recordedArguments
        XCTAssertEqual(recordedAfterReconcile.count, 1, "reconcileSlot must perform zero redundant configureMemory retries")
        XCTAssertEqual(supervisor.slotStates[slot.id], .running(modelPath: slot.modelPath, port: slot.port))
    }

    func testServeLaunchStartNowAcceptsAutoRuntimeWithSharedPrefixCache() throws {
        let prefixOptions = LocalInferenceOptions(sharedPrefixCacheMiB: 256)
        XCTAssertNoThrow(try ServeLaunch.startNow(runtime: "auto", hasServingProfile: false, options: prefixOptions, jit: true, hasAPIKey: true))
        XCTAssertNoThrow(try ServeLaunch.startNow(runtime: "mlx_lm", hasServingProfile: false, options: prefixOptions, jit: true, hasAPIKey: true))
        XCTAssertThrowsError(try ServeLaunch.startNow(runtime: "mlx-vlm", hasServingProfile: false, options: prefixOptions, jit: true, hasAPIKey: true))
        XCTAssertThrowsError(try ServeLaunch.startNow(runtime: "splash", hasServingProfile: false, options: prefixOptions, jit: true, hasAPIKey: true))
        XCTAssertThrowsError(try ServeLaunch.startNow(runtime: "auto", hasServingProfile: false, options: prefixOptions, jit: true, hasAPIKey: false))
        XCTAssertThrowsError(try ServeLaunch.startNow(runtime: "auto", hasServingProfile: false, options: prefixOptions, jit: false, hasAPIKey: true))
        XCTAssertThrowsError(try ServeLaunch.startNow(runtime: "auto", hasServingProfile: false, options: LocalInferenceOptions(sharedPrefixCacheMiB: 15), jit: true, hasAPIKey: true))
        XCTAssertThrowsError(try ServeLaunch.startNow(runtime: "auto", hasServingProfile: false, options: LocalInferenceOptions(sharedPrefixCacheMiB: 2049), jit: true, hasAPIKey: true))
    }

    func testReconcileRejectsSharedPrefixCacheOnSplashPresetAndStrataProfileSlots() async throws {
        let digest = String(repeating: "a", count: 64)
        let prefixOptions = LocalInferenceOptions(sharedPrefixCacheMiB: 256)

        // 1. Splash preset slot with shared prefix cache must fail closed and never launch.
        var splashSlot = EndpointSlot(
            enabled: true, port: 8771, modelPath: "/Models/splash-conflict",
            loadOnRequest: true, memoryPolicy: nil
        )
        splashSlot.acceleration = prefixOptions
        splashSlot.apiKeySHA256 = digest
        splashSlot.splashPresetName = "fast"
        let splashFleetURL = temporaryURL("splash-prefix-conflict.json")
        try JSONStore<EndpointFleetConfig>(fileURL: splashFleetURL)
            .replaceAll([EndpointFleetConfig(slots: [splashSlot], installedAtLogin: false)])
        let splashRecorder = LifecycleRecorder()
        let baseLifecycle = ServeLifecycle(
            preview: { _, _ in "preview" },
            start: { _, _, _ in splashRecorder.record("start") },
            stop: { _ in },
            jitPreview: { _, _, _ in "preview" },
            jitStart: { _, _, _, _ in splashRecorder.record("jitStart") }
        )
        let splashSupervisor = EndpointSupervisor(
            lifecycle: baseLifecycle,
            statusProvider: { [] },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: splashFleetURL)
        )
        splashSupervisor.splashLifecycle = { _ in
            ServeLifecycle(
                preview: { _, _ in "splash" },
                start: { _, _, _ in splashRecorder.record("splashStart") },
                stop: { _ in },
                jitPreview: { _, _, _ in "splash" },
                jitStart: { _, _, _, _ in splashRecorder.record("splashJitStart") },
                authenticated: { _ in baseLifecycle },
                configured: { _ in baseLifecycle }
            )
        }
        await splashSupervisor.reconcile()
        XCTAssertTrue(splashRecorder.events.isEmpty, "Splash preset slot with sharedPrefixCacheRequested must not launch")
        if case .degraded = splashSupervisor.slotStates[splashSlot.id] {
            // Expected degraded state.
        } else {
            XCTFail("Expected Splash preset slot with sharedPrefixCacheRequested to degrade, got \(String(describing: splashSupervisor.slotStates[splashSlot.id]))")
        }

        // 2. Strata serving-profile slot with shared prefix cache must fail closed and never launch.
        let profile = ServingProfile(
            id: UUID(), name: "Strata Profile", modelPath: "/Models/strata-conflict",
            options: StrataComparisonOptions(expertMemoryGB: nil, contextTokens: 32768)
        )
        var strataSlot = EndpointSlot(
            enabled: true, port: 8772, modelPath: "/Models/strata-conflict",
            loadOnRequest: true, memoryPolicy: .automatic
        )
        strataSlot.acceleration = prefixOptions
        strataSlot.servingProfile = profile
        strataSlot.apiKeySHA256 = digest
        let strataFleetURL = temporaryURL("strata-prefix-conflict.json")
        try JSONStore<EndpointFleetConfig>(fileURL: strataFleetURL)
            .replaceAll([EndpointFleetConfig(slots: [strataSlot], installedAtLogin: false)])
        let strataRecorder = LifecycleRecorder()
        let strataBaseLifecycle = ServeLifecycle(
            preview: { _, _ in "preview" },
            start: { _, _, _ in strataRecorder.record("start") },
            stop: { _ in },
            jitPreview: { _, _, _ in "preview" },
            jitStart: { _, _, _, _ in strataRecorder.record("jitStart") }
        )
        let strataSupervisor = EndpointSupervisor(
            lifecycle: strataBaseLifecycle,
            statusProvider: { [] },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: strataFleetURL)
        )
        strataSupervisor.profileLifecycle = { _ in strataBaseLifecycle }
        await strataSupervisor.reconcile()
        XCTAssertTrue(strataRecorder.events.isEmpty, "Strata profile slot with sharedPrefixCacheRequested must not launch")
        XCTAssertEqual(strataSupervisor.slotStates[strataSlot.id], .degraded(reason: "The endpoint serving profile is invalid."))
    }

    func testServerInfoDecodesAndValidatesSharedPrefixCacheInMatchesAcceleration() throws {
        let validHash = String(repeating: "0123456789abcdef", count: 4)
        func decodeServer(sharedPrefixCache: Any?) throws -> ServerInfo {
            var row: [String: Any] = [
                "path": "/Models/prefix",
                "runtime": "mlx_lm",
                "port": 8766,
                "pid": 10,
                "state": "running",
                "jit": true,
            ]
            if let sharedPrefixCache { row["shared_prefix_cache"] = sharedPrefixCache }
            return try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [row]])?.first)
        }

        let valid = try decodeServer(sharedPrefixCache: ["mib": 256, "runtime": ["fingerprint": validHash, "version": "1"]])
        XCTAssertNotNil(valid.sharedPrefixCache)
        XCTAssertTrue(valid.matchesAcceleration(LocalInferenceOptions(sharedPrefixCacheMiB: 256)))
        XCTAssertFalse(valid.matchesAcceleration(LocalInferenceOptions(sharedPrefixCacheMiB: 512)))
        XCTAssertFalse(valid.matchesAcceleration(LocalInferenceOptions()), "Unexpected shared_prefix_cache must fail when unrequested")

        let missing = try decodeServer(sharedPrefixCache: nil)
        XCTAssertNil(missing.sharedPrefixCache)
        XCTAssertTrue(missing.matchesAcceleration(LocalInferenceOptions()))
        XCTAssertFalse(missing.matchesAcceleration(LocalInferenceOptions(sharedPrefixCacheMiB: 256)))

        // Invalid fingerprints, missing runtime, non-integer mib, and out-of-range mib must fail closed.
        let invalidPayloads: [Any] = [
            ["mib": 256, "runtime": ["fingerprint": validHash.uppercased()]],
            ["mib": 256, "runtime": ["fingerprint": String(validHash.dropLast())]],
            ["mib": 256, "runtime": ["fingerprint": validHash + "\n"]],
            ["mib": 256],
            ["mib": 256, "runtime": "not-an-object"],
            ["mib": 256.5, "runtime": ["fingerprint": validHash]],
            ["mib": "256", "runtime": ["fingerprint": validHash]],
            ["mib": true, "runtime": ["fingerprint": validHash]],
            ["mib": 15, "runtime": ["fingerprint": validHash]],
            ["mib": 2049, "runtime": ["fingerprint": validHash]],
            "corrupt-non-object",
        ]
        for payload in invalidPayloads {
            let server = try decodeServer(sharedPrefixCache: payload)
            XCTAssertFalse(server.matchesAcceleration(LocalInferenceOptions(sharedPrefixCacheMiB: 256)), "Should reject invalid payload: \(payload)")
            XCTAssertFalse(server.matchesAcceleration(LocalInferenceOptions(sharedPrefixCacheMiB: 15)), "Should reject out-of-range requested MiB")
            XCTAssertFalse(server.matchesAcceleration(LocalInferenceOptions()), "Should reject unexpected corrupt shared_prefix_cache when unrequested")
        }
    }

    // MARK: - Helpers

    private final class KeyedServeWorld: @unchecked Sendable {
        private let lock = NSLock()
        private var servers: [ServerInfo]
        private var stops: [Int] = []
        var failStopPort: Int?
        init(servers: [ServerInfo]) { self.servers = servers }
        var stopped: [Int] { lock.withLock { stops } }
        func status() -> [ServerInfo] { lock.withLock { servers.sorted { ($0.port ?? 0) < ($1.port ?? 0) } } }
        func setActiveRequests(port: Int, _ count: Int) {
            lock.withLock {
                servers = servers.map { old in
                    old.port == port ? ServerInfo(repo: old.repo, runtime: old.runtime, port: old.port, pid: old.pid, state: old.state,
                        logPath: nil, startedAt: nil, receipt: old.receipt, jit: true, activeRequests: count, apiKeySHA256: old.apiKeySHA256) : old
                }
            }
        }
        func lifecycle(digest: String?) -> ServeLifecycle {
            ServeLifecycle(
                preview: { _, _ in "plain" }, start: { _, _, _ in }, stop: { _ in },
                stopObservedIfIdle: { [self] server in
                    if failStopPort == server.port { throw WorkflowEvidenceError.invalid("Stop refused") }
                    lock.withLock { servers.removeAll { $0.port == server.port }; stops.append(server.port ?? 0) }
                },
                jitPreview: { _, _, _ in "plan" },
                jitStart: { [self] model, port, _, _ in
                    lock.withLock {
                        servers.append(ServerInfo(repo: model, runtime: "mlx", port: port, pid: 1, state: "running", logPath: nil,
                                                  startedAt: nil, receipt: "r", jit: true, apiKeySHA256: digest))
                    }
                },
                authenticated: { [self] in lifecycle(digest: $0) }
            )
        }
    }

    private enum TrainedAdapterEndpointFixture {
        static let hash = String(repeating: "e", count: 64)
        static let identity: [String: Any] = ["adapter_config.json": ["sha256": String(repeating: "a", count: 64), "bytes": 2],
            "adapters.safetensors": ["sha256": String(repeating: "b", count: 64), "bytes": 100]]
        static let binding: [String: Any] = ["training_receipt": "/receipts/trained.json", "training_receipt_sha256": String(repeating: "c", count: 64),
            "training_run_id": "run-a", "base_repo": "org/base", "base_path": "/models/base", "base_fingerprint": String(repeating: "d", count: 64),
            "adapter_path": "/adapters/tuned", "adapter_identity": identity]
        static var plan: [String: Any] { ["runtime": "mlx_lm", "port": 8766, "path": "/models/base", "adapter_path": "/adapters/tuned",
            "adapter_identity": identity, "training_binding": binding, "preview_hash": hash] }
        static func server() throws -> ServerInfo {
            let row = plan.merging(["state": "running", "pid": 77, "receipts_dir": "/managed"]) { _, new in new }
            return try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [row]])?.first)
        }
    }

    private var storeURL: URL!

    override func setUp() {
        super.setUp()
        storeURL = temporaryURL("endpoint-config.json")
    }

    private func makeSupervisor(
        world: FakeServeWorld? = nil,
        lifecycle: LifecycleRecorder? = nil,
        now: @escaping () -> Date = Date.init
    ) -> (EndpointSupervisor, FakeServeWorld) {
        let world = world ?? FakeServeWorld()
        let recorder = lifecycle ?? LifecycleRecorder()
        world.recorder = recorder
        let supervisor = EndpointSupervisor(
            lifecycle: world.lifecycle,
            statusProvider: { try world.status() },
            store: JSONStore<EndpointConfig>(fileURL: storeURL),
            now: now,
            maxRestarts: 3,
            restartWindow: 300
        )
        return (supervisor, world)
    }

    private func makeHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-endpoint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private nonisolated func temporaryURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-endpoint-store-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    private enum StubError: Error { case offline }

    func testIdleReconcileTicksWithZeroEnabledSlotsEmitZeroRedundantPublications() async throws {
        let root = try makeHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let disabledSlot = EndpointSlot(enabled: false, port: 8940, modelPath: "/Models/idle", loadOnRequest: true)
        let fleetURL = root.appendingPathComponent("fleet.json")
        try JSONStore<EndpointFleetConfig>(fileURL: fleetURL).replaceAll([
            EndpointFleetConfig(slots: [disabledSlot], installedAtLogin: false)
        ])
        var statusCalls = 0
        let supervisor = EndpointSupervisor(
            lifecycle: FakeServeWorld().lifecycle,
            statusProvider: {
                statusCalls += 1
                return []
            },
            store: JSONStore(fileURL: root.appendingPathComponent("legacy.json")),
            fleetStore: JSONStore(fileURL: fleetURL)
        )

        await supervisor.reconcile()
        XCTAssertEqual(supervisor.slotStates[disabledSlot.id], .disabled)
        XCTAssertEqual(supervisor.state, .disabled)
        XCTAssertEqual(statusCalls, 0)

        var objectChanges = 0
        var slotStatePublications = 0
        var statePublications = 0
        let subscriptions = [
            supervisor.objectWillChange.sink { _ in objectChanges += 1 },
            supervisor.$slotStates.dropFirst().sink { _ in slotStatePublications += 1 },
            supervisor.$state.dropFirst().sink { _ in statePublications += 1 }
        ]
        defer { subscriptions.forEach { $0.cancel() } }

        for _ in 0..<3 {
            await supervisor.reconcile()
        }

        XCTAssertEqual(objectChanges, 0)
        XCTAssertEqual(slotStatePublications, 0)
        XCTAssertEqual(statePublications, 0)
        XCTAssertEqual(statusCalls, 0)
    }

    func testSteadyRunningReconcileTicksEmitZeroSlotStatePublications() async throws {
        let (supervisor, world) = makeSupervisor()
        let addedSlotID = await supervisor.addSlot(modelPath: "/Models/steady", port: 8941, loadOnRequest: false)
        let slotID = try XCTUnwrap(addedSlotID)
        await supervisor.reconcile()
        XCTAssertEqual(supervisor.slotStates[slotID], .running(modelPath: "/Models/steady", port: 8941))
        XCTAssertEqual(try world.status().count, 1)

        var objectChanges = 0
        var slotStatePublications = 0
        var slotResidencyPublications = 0
        var statePublications = 0
        let subscriptions = [
            supervisor.objectWillChange.sink { _ in objectChanges += 1 },
            supervisor.$slotStates.dropFirst().sink { _ in slotStatePublications += 1 },
            supervisor.$slotResidencies.dropFirst().sink { _ in slotResidencyPublications += 1 },
            supervisor.$state.dropFirst().sink { _ in statePublications += 1 }
        ]
        defer { subscriptions.forEach { $0.cancel() } }

        for _ in 0..<3 {
            await supervisor.reconcile()
        }

        XCTAssertEqual(objectChanges, 0)
        XCTAssertFalse(supervisor.isChanging)
        XCTAssertEqual(slotStatePublications, 0)
        XCTAssertEqual(slotResidencyPublications, 0)
        XCTAssertEqual(statePublications, 0)
    }

    func testAllocateFreeInternalPortSkipsFrontDoorSlotsAndOccupiedSockets() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let digest = String(repeating: "a", count: 64)
        let fleetURL = home.appendingPathComponent("alloc-fleet.json")
        let fleetStore = JSONStore<EndpointFleetConfig>(fileURL: fleetURL)
        try fleetStore.replaceAll([
            EndpointFleetConfig(
                slots: [EndpointSlot(enabled: false, port: 49152, modelPath: "/Models/a")],
                installedAtLogin: false,
                frontDoor: FrontDoorSettings(port: 8090, apiKeySHA256: digest)
            )
        ])
        let supervisor = EndpointSupervisor(
            lifecycle: ServeLifecycle(preview: { _, _ in "hash" }, start: { _, _, _ in }, stop: { _ in }),
            statusProvider: { [] },
            store: JSONStore(fileURL: home.appendingPathComponent("legacy.json")),
            fleetStore: fleetStore
        )
        supervisor.portInUse = { $0 == 49153 }

        let picked = await supervisor.allocateFreeInternalPort(avoiding: [49154])
        XCTAssertEqual(picked, 49155)
    }

    func testReconcileAutoReassignsFreePortOnPortInUseWithoutBurningCrashLoopBudget() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/port-conflict", loadOnRequest: false)
        let fleetURL = home.appendingPathComponent("port-conflict-fleet.json")
        let fleetStore = JSONStore<EndpointFleetConfig>(fileURL: fleetURL)
        try fleetStore.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])

        let lifecycle = ServeLifecycle(
            preview: { _, port in "preview-\(port)" },
            start: { _, port, _ in
                if port == 8766 {
                    throw BridgeError.remote(code: "port_in_use", message: "Port 8766 is already in use.", remediation: "Choose another port.")
                }
            },
            stop: { _ in }
        )
        let supervisor = EndpointSupervisor(
            lifecycle: lifecycle,
            statusProvider: { [] },
            store: JSONStore(fileURL: home.appendingPathComponent("legacy.json")),
            fleetStore: fleetStore
        )
        supervisor.portInUse = { $0 == 8766 }

        await supervisor.reconcile()

        XCTAssertEqual(supervisor.fleet.slots.first?.port, 49152)
        XCTAssertEqual(supervisor.slotStates[slot.id], .waitingForServer)
        XCTAssertEqual(supervisor.slotRestartAttempts[slot.id], 1)
        XCTAssertNil(supervisor.lastError(for: slot.id))
    }

    func testRecoverSlotClearsDegradedBackoffAndReassignsOccupiedOrphanPort() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        var now = Date(timeIntervalSince1970: 1_000)
        var shouldFailStart = true
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/orphan-port", loadOnRequest: false)
        let fleetURL = home.appendingPathComponent("recover-orphan-fleet.json")
        let fleetStore = JSONStore<EndpointFleetConfig>(fileURL: fleetURL)
        try fleetStore.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])

        let lifecycle = ServeLifecycle(
            preview: { _, port in "preview-\(port)" },
            start: { _, port, _ in
                if shouldFailStart || port == 8766 {
                    throw WorkflowEvidenceError.invalid("Startup failed on \(port)")
                }
            },
            stop: { _ in }
        )
        let supervisor = EndpointSupervisor(
            lifecycle: lifecycle,
            statusProvider: { [] },
            store: JSONStore(fileURL: home.appendingPathComponent("legacy.json")),
            fleetStore: fleetStore,
            now: { now },
            maxRestarts: 2,
            restartWindow: 300
        )
        supervisor.portInUse = { $0 == 8766 }

        await supervisor.reconcile()
        now.addTimeInterval(35)
        await supervisor.reconcile()
        now.addTimeInterval(35)
        await supervisor.reconcile()

        guard case .degraded = supervisor.slotStates[slot.id] else {
            return XCTFail("Expected degraded state after repeated failures, got \(String(describing: supervisor.slotStates[slot.id]))")
        }

        shouldFailStart = false
        let ok = await supervisor.recoverSlot(id: slot.id)
        XCTAssertTrue(ok)
        XCTAssertEqual(supervisor.fleet.slots.first?.port, 49152)
        XCTAssertEqual(supervisor.slotRestartAttempts[slot.id], 1)
        XCTAssertEqual(supervisor.slotStates[slot.id], .waitingForServer)
    }
}

private actor EndpointStopGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class InvocationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(executable: String, argv: [String])] = []
    var values: [(executable: String, argv: [String])] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
    func record(executable: String, argv: [String]) {
        lock.lock()
        recorded.append((executable, argv))
        lock.unlock()
    }
}

private actor RetryableEndpointStop {
    private var allowed = false
    private let operation: @Sendable (Int) async throws -> Void
    init(stop: @escaping @Sendable (Int) async throws -> Void) { operation = stop }
    func allowStop() { allowed = true }
    func stop(_ port: Int) async throws {
        guard allowed else { throw CocoaError(.fileReadUnknown) }
        try await operation(port)
    }
}

private final class ProfileRevisionServeWorld: @unchecked Sendable {
    private let lock = NSLock()
    private let root: URL
    private var servers: [ServerInfo] = []
    private var recorded: [String] = []
    var failStart: (String, Int)?
    var memoryPolicyOverride: (path: String, policy: EndpointMemoryPolicy?)?

    init(root: URL) { self.root = root }

    var events: [String] { lock.withLock { recorded } }

    static func hash(_ profile: ServingProfile, port: Int) -> String { "profile-\(profile.id.uuidString)-\(port)" }

    func status() throws -> [ServerInfo] { lock.withLock { servers } }

    func preload(_ slot: EndpointSlot, hash: String? = nil) throws {
        try publish(path: slot.modelPath, port: slot.port,
            hash: hash ?? slot.servingProfile.map { Self.hash($0, port: slot.port) } ?? "plain",
            jit: slot.usesJIT, policy: slot.memoryPolicy)
    }

    func lifecycle(_ profile: ServingProfile? = nil) -> ServeLifecycle {
        let preview: @Sendable (String, Int) async throws -> String = { path, port in
            if let profile {
                guard profile.modelPath == path, profile.hasPassedVerification else {
                    throw WorkflowEvidenceError.invalid("Profile source changed")
                }
                return Self.hash(profile, port: port)
            }
            return "plain"
        }
        return ServeLifecycle(preview: preview, start: { path, port, hash in
            try self.start(path: path, port: port, hash: hash, jit: false, policy: nil)
        }, stop: { port in
            self.lock.withLock {
                if let server = self.servers.first(where: { $0.port == port }) {
                    self.recorded.append("stop:\(server.modelIdentity):\(port)")
                }
                self.servers.removeAll { $0.port == port }
            }
        }, jitPreview: { path, port, _ in try await preview(path, port) }, jitStart: { path, port, hash, policy in
            try self.start(path: path, port: port, hash: hash, jit: true, policy: policy)
        })
    }

    private func start(path: String, port: Int, hash: String, jit: Bool, policy: EndpointMemoryPolicy?) throws {
        try lock.withLock {
            recorded.append("start:\(path):\(port)")
            if let failStart, failStart.0 == path && failStart.1 == port {
                throw WorkflowEvidenceError.invalid("New profile launch failed")
            }
        }
        let reportedPolicy = lock.withLock {
            if let override = memoryPolicyOverride, override.path == path { return override.policy }
            return policy
        }
        try publish(path: path, port: port, hash: hash, jit: jit, policy: reportedPolicy)
    }

    private func publish(path: String, port: Int, hash: String, jit: Bool, policy: EndpointMemoryPolicy?) throws {
        try lock.withLock {
            let receipt = root.appendingPathComponent("receipt-\(port).json")
            try JSONSerialization.data(withJSONObject: ["pid": port, "port": port, "path": path, "preview_hash": hash])
                .write(to: receipt, options: .atomic)
            servers.removeAll { $0.port == port }
            servers.append(ServerInfo(path: path, runtime: "strata", port: port, pid: port, state: "running",
                receipt: receipt.path, jit: jit, modelState: jit ? "unloaded" : "loaded", activeRequests: 0, memoryPolicy: policy))
        }
    }
}

private final class RevisionStopFenceWorld: @unchecked Sendable {
    private let lock = NSLock()
    private let replacement: ServerInfo
    private var current: ServerInfo
    private var selectedStops: [ServerInfo] = []
    private var fallbackStops: [Int] = []

    init(original: ServerInfo, replacement: ServerInfo) {
        current = original; self.replacement = replacement
    }

    var observedStops: [ServerInfo] { lock.withLock { selectedStops } }
    var portOnlyStops: [Int] { lock.withLock { fallbackStops } }
    func status() -> [ServerInfo] { lock.withLock { [current] } }

    var lifecycle: ServeLifecycle {
        ServeLifecycle(preview: { _, _ in "new-preview" }, start: { _, _, _ in
            XCTFail("A refused process stop must prevent replacement launch")
        }, stop: { port in
            self.lock.withLock { self.fallbackStops.append(port) }
        }, stopObserved: { selected in
            try self.lock.withLock {
                self.selectedStops.append(selected)
                self.current = self.replacement
                guard selected.sameProcess(as: self.current) else {
                    throw WorkflowEvidenceError.invalid("The process changed after status was observed")
                }
                XCTFail("The reused port must not match the selected process")
            }
        })
    }
}

private final class SplashPresetWorld: @unchecked Sendable {
    let root: URL
    let digest = String(repeating: "a", count: 64)
    private let lock = NSLock()
    private var active: Int? = 0
    private var generation = 1
    private var running = true
    private var stops = 0
    private var starts = 0
    init(root: URL) { self.root = root }
    var stopCount: Int { lock.withLock { stops } }
    var startCount: Int { lock.withLock { starts } }
    func setActive(_ value: Int?) { lock.withLock { active = value } }
    func replaceGeneration() { lock.withLock { generation += 1 } }
    func status() -> [ServerInfo] {
        lock.withLock {
            guard running else { return [] }
            return [ServerInfo(path: "/Models/splash", runtime: "splash", port: 8925, pid: generation, state: "running",
                startedAt: "started", receipt: root.appendingPathComponent("receipt.json").path, jit: true,
                modelState: "loaded", activeRequests: active, processStartedAt: "birth-\(generation)", apiKeySHA256: digest)]
        }
    }
    var lifecycle: ServeLifecycle {
        ServeLifecycle(preview: { _, _ in "splash-reviewed" }, start: { _, _, _ in }, stop: { _ in XCTFail("Unsafe stop must not run") },
            stopObservedIfIdle: { expected in
                try self.lock.withLock {
                    guard self.running, self.generation == expected.pid, self.active == 0 else { throw WorkflowEvidenceError.invalid("busy") }
                    self.running = false; self.stops += 1
                }
            }, jitPreview: { _, _, _ in "splash-reviewed" }, jitStart: { path, port, hash, _ in
                try self.lock.withLock {
                    self.generation += 1; self.running = true; self.starts += 1
                    try JSONSerialization.data(withJSONObject: ["pid": self.generation, "port": port, "path": path, "preview_hash": hash])
                        .write(to: self.root.appendingPathComponent("receipt.json"))
                }
            }, authenticated: { _ in self.lifecycle })
    }
}
