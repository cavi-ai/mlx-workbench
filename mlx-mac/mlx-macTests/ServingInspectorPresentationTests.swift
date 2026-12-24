import XCTest
@testable import mlx_workbench

final class ServingInspectorPresentationTests: XCTestCase {
    func testDegradedSlotKeepsRecoveryActionsWithEmptyReason() {
        let slot = EndpointSlot(enabled: true, port: 8100, modelPath: "/models/a")
        let reason = ServingWorkspacePresentation.attentionReason(
            .endpoint(slot: slot, server: nil, service: nil),
            states: [slot.id: .degraded(reason: "")]
        )
        XCTAssertEqual(
            ServingInspectorPresentation.recoveryActions(slot: slot, reason: reason, logPath: "/tmp/serve.log"),
            [.restart, .disable, .revealLog, .remove]
        )
    }

    func testFailedSlotRecoveryActionsStayAvailable() {
        var slot = EndpointSlot(enabled: true, port: 8100, modelPath: "/models/a")
        XCTAssertEqual(
            ServingInspectorPresentation.recoveryActions(slot: slot, reason: "server failed to stay up", logPath: "/tmp/serve.log"),
            [.restart, .disable, .revealLog, .remove]
        )
        XCTAssertEqual(
            ServingInspectorPresentation.recoveryActions(slot: slot, reason: "unsupported architecture", logPath: nil),
            [.switchToSplash, .restart, .disable, .openHealth, .remove]
        )
        slot.enabled = false
        slot.runtime = "splash"
        XCTAssertEqual(
            ServingInspectorPresentation.recoveryActions(slot: slot, reason: "backend failed", logPath: "/tmp/serve.log"),
            [.restart, .revealLog, .openHealth, .remove]
        )
        XCTAssertEqual(ServingInspectorPresentation.recoveryActions(slot: slot, reason: nil, logPath: "/tmp/serve.log"), [])
    }

    func testAdvertisedContextRequiresOneMatchingModelWithConsistentLimits() throws {
        let response = Data(#"{"data":[{"id":"model-a","context_length":65536,"max_model_len":65536},{"id":"model-b","max_model_len":32768},{"id":"model-c","context_length":32,"max_model_len":16},{"id":"model-d","max_model_len":0},{"id":"duplicate","max_model_len":128},{"id":"duplicate","max_model_len":256}]}"#.utf8)
        let inventory = try JSONDecoder().decode(AdvertisedModelContext.self, from: response)
        XCTAssertEqual(inventory.tokens(for: "model-a"), 65_536)
        XCTAssertEqual(inventory.tokens(for: "model-b"), 32_768)
        XCTAssertNil(inventory.tokens(for: "model-c"))
        XCTAssertNil(inventory.tokens(for: "model-d"))
        XCTAssertNil(inventory.tokens(for: "duplicate"))
        XCTAssertNil(inventory.tokens(for: "missing"))
    }

    func testValidationAcceptsBoundsAndRejectsJustOutside() {
        let bounds = LocalInferenceBounds.self
        XCTAssertNil(LocalInferenceOptions(maximumTokens: bounds.maximumTokens.lowerBound).validationError)
        XCTAssertNil(LocalInferenceOptions(maximumTokens: bounds.maximumTokens.upperBound).validationError)
        XCTAssertNotNil(LocalInferenceOptions(maximumTokens: bounds.maximumTokens.lowerBound - 1).validationError)
        XCTAssertNotNil(LocalInferenceOptions(maximumTokens: bounds.maximumTokens.upperBound + 1).validationError)
        XCTAssertNil(LocalInferenceOptions(temperature: bounds.temperature.lowerBound).validationError)
        XCTAssertNil(LocalInferenceOptions(temperature: bounds.temperature.upperBound).validationError)
        XCTAssertNotNil(LocalInferenceOptions(temperature: bounds.temperature.upperBound + 0.01).validationError)
        XCTAssertNotNil(LocalInferenceOptions(temperature: bounds.temperature.lowerBound - 0.01).validationError)
        XCTAssertNil(LocalInferenceOptions(topP: bounds.topP.upperBound).validationError)
        XCTAssertNotNil(LocalInferenceOptions(topP: bounds.topP.upperBound + 0.01).validationError)
        XCTAssertNil(LocalInferenceOptions(sharedPrefixCacheMiB: bounds.sharedPrefixCacheMiB.lowerBound).validationError)
        XCTAssertNil(LocalInferenceOptions(sharedPrefixCacheMiB: bounds.sharedPrefixCacheMiB.upperBound).validationError)
        XCTAssertNotNil(LocalInferenceOptions(sharedPrefixCacheMiB: bounds.sharedPrefixCacheMiB.lowerBound - 1).validationError)
        XCTAssertNotNil(LocalInferenceOptions(sharedPrefixCacheMiB: bounds.sharedPrefixCacheMiB.upperBound + 1).validationError)
        XCTAssertNil(LocalInferenceOptions(systemPrompt: String(repeating: "a", count: bounds.systemPromptBytes)).validationError)
        XCTAssertNotNil(LocalInferenceOptions(systemPrompt: String(repeating: "a", count: bounds.systemPromptBytes + 1)).validationError)
    }

    func testResidencyChoiceWritesOneConsistentMemoryPolicy() {
        let base = EndpointMemoryPolicy(idleTimeoutSeconds: 300, keepLoaded: false, minimumHeadroomGB: 4,
                                        unloadUnderPressure: true, executionWaitSeconds: 30)

        let release = EndpointResidency.releaseAfterRequest.applied(to: base)
        XCTAssertEqual(release.releaseAfterRequest, true)
        XCTAssertFalse(release.keepLoaded)
        XCTAssertEqual(release.idleTimeoutSeconds, 0)
        XCTAssertEqual(release.minimumHeadroomGB, 4)
        XCTAssertEqual(release.executionWaitSeconds, 30)
        XCTAssertTrue(release.isValid)
        XCTAssertEqual(EndpointResidency(release), .releaseAfterRequest)

        let keep = EndpointResidency.keepLoaded.applied(to: release)
        XCTAssertTrue(keep.keepLoaded)
        XCTAssertEqual(keep.releaseAfterRequest, false)
        XCTAssertNil(keep.unloadUnderPressure)
        XCTAssertTrue(keep.isValid)
        XCTAssertEqual(EndpointResidency(keep), .keepLoaded)

        let idle = EndpointResidency(.unloadAfterIdle, from: release).applied(to: release)
        XCTAssertEqual(idle.idleTimeoutSeconds, EndpointResidency.defaultIdleSeconds)
        XCTAssertFalse(idle.keepLoaded)
        XCTAssertEqual(idle.releaseAfterRequest, false)
        XCTAssertTrue(idle.isValid)
        XCTAssertEqual(EndpointResidency(.unloadAfterIdle, from: base), .unloadAfterIdle(seconds: 300))
    }

    func testInferenceEditsCompareAgainstModelDefaultResolvedOptions() {
        var slot = EndpointSlot(enabled: false, port: 8100, modelPath: "/models/a", loadOnRequest: true)
        slot.overrides = []
        let effective = ServingSettings.effective(slot: slot, defaults: ModelServingDefaults(inference: LocalInferenceOptions(temperature: 0.7)))
        var options = effective.inferenceOptions

        XCTAssertFalse(ServingInspectorPresentation.hasUnsavedEdits(options, effective: effective))
        XCTAssertTrue(ServingInspectorPresentation.hasUnsavedEdits(options, effective: slot))
        options.temperature = 0.9
        XCTAssertTrue(ServingInspectorPresentation.hasUnsavedEdits(options, effective: effective))
        options.temperature = 0.7
        XCTAssertFalse(ServingInspectorPresentation.hasUnsavedEdits(options, effective: effective))
    }

    func testPresetListsOnlySettingsThatDifferFromModelDefault() {
        var slot = EndpointSlot(enabled: false, port: 8100, modelPath: "/models/a", loadOnRequest: true, memoryPolicy: .automatic)
        slot.overrides = [.temperature]
        slot.acceleration = LocalInferenceOptions(temperature: 0.2)
        let defaults = ModelServingDefaults(inference: LocalInferenceOptions(maximumTokens: 2048, temperature: 0.7),
                                            memoryPolicy: .automatic, loadOnRequest: true)
        var followed = slot
        followed.overrides = []

        let effective = ServingSettings.effective(slot: slot, defaults: defaults)
        let modelDefault = ServingSettings.effective(slot: followed, defaults: defaults)
        XCTAssertEqual(ServingInspectorPresentation.differences(effective, from: modelDefault), [.temperature])
        XCTAssertEqual(ServingInspectorPresentation.differences(modelDefault, from: modelDefault), [])
    }

    func testBalancedColumnsPlacesLoadAndServerOppositeInference() {
        let chatSections = ServingInspectorPresentation.sections(for: .coding, typedTasks: false)
        let stoppedPlan = ServingInspectorPresentation.balancedColumns(for: chatSections, isRunning: false)
        XCTAssertEqual(stoppedPlan.leading, [.load, .access])
        XCTAssertEqual(stoppedPlan.trailing, [.inference])

        let runningPlan = ServingInspectorPresentation.balancedColumns(for: chatSections, isRunning: true)
        XCTAssertEqual(runningPlan.leading, [.load, .access])
        XCTAssertEqual(runningPlan.trailing, [.inference])

        let typedSections = ServingInspectorPresentation.sections(for: .image, typedTasks: true)
        let typedPlan = ServingInspectorPresentation.balancedColumns(for: typedSections, isRunning: true)
        XCTAssertEqual(typedPlan.leading, [.load, .access])
        XCTAssertEqual(typedPlan.trailing, [.tasks])
    }

    func testServingWorkspaceModelIDStaysPortableAndSeparatesFilePath() {
        let hfSnapshot = "/Users/dev/.models/hf/hub/models--mlx-community--Qwen4-35B-A3B-4bit/snapshots/8f55c0174eea7d6ee46ccaefdc1b59b219800289"
        let hfSlot = EndpointSlot(enabled: true, port: 8095, modelPath: hfSnapshot, role: .coding)
        let hfRow = ServingRow.endpoint(slot: hfSlot, server: nil, service: nil)
        XCTAssertEqual(ServingWorkspacePresentation.modelID(hfRow), "mlx-community/Qwen4-35B-A3B-4bit")
        XCTAssertEqual(ServingWorkspacePresentation.modelPath(hfRow), hfSnapshot)

        let localFolder = "/Models/custom-local-qwen"
        let localSlot = EndpointSlot(enabled: false, port: 8096, modelPath: localFolder, role: .general)
        let localRow = ServingRow.endpoint(slot: localSlot, server: nil, service: nil)
        XCTAssertEqual(ServingWorkspacePresentation.modelID(localRow), "custom-local-qwen")
        XCTAssertEqual(ServingWorkspacePresentation.modelPath(localRow), localFolder)
    }

    @MainActor
    func testUpdateSettingsProfilePreservesIdentityAndPersistsInferenceEdits() throws {
        let dir = WorkbenchStatePaths.hostedTestRoot
            .appendingPathComponent("profile-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let world = FakeServeWorld()
        let defaultsStore = ModelDefaultsStore(store: JSONStore(fileURL: dir.appendingPathComponent("model-defaults.json")))
        let fleetStore = JSONStore<EndpointFleetConfig>(fileURL: dir.appendingPathComponent("fleet.json"))
        var slot = EndpointSlot(enabled: false, port: 8095, modelPath: "/Models/qwen4", loadOnRequest: true)
        slot.acceleration = LocalInferenceOptions(systemPrompt: "Be concise.", temperature: 0.6)
        try fleetStore.replaceAll([EndpointFleetConfig(slots: [slot], installedAtLogin: false)])

        let supervisor = EndpointSupervisor(
            lifecycle: world.lifecycle,
            statusProvider: { try world.status() },
            store: JSONStore(fileURL: dir.appendingPathComponent("legacy.json")),
            fleetStore: fleetStore
        )
        supervisor.modelDefaultsStore = defaultsStore

        let saved = try supervisor.saveSettingsProfile(name: "Coding crisp", fromSlot: slot.id)
        let updatedOptions = LocalInferenceOptions(systemPrompt: "Write Swift.", temperature: 0.2, topP: 0.9, topK: 40)
        let updated = try supervisor.updateSettingsProfile(saved, inference: updatedOptions, modelPath: slot.modelPath)

        XCTAssertEqual(updated.id, saved.id)
        XCTAssertEqual(updated.name, "Coding crisp")
        XCTAssertEqual(updated.settings.inference, updatedOptions)

        let persisted = defaultsStore.profiles(for: slot.modelPath)
        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted.first?.id, saved.id)
        XCTAssertEqual(persisted.first?.settings.inference, updatedOptions)
    }
}
