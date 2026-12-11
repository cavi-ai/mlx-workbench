import AppKit
import Foundation
import XCTest

@testable import mlx_workbench

final class WorkbenchAPISubprocessTests: XCTestCase {
    func testTailnetModelListCommandRequiresCanonicalHTTPSURL() {
        let command = TailnetSharingWizard.modelListCommand(apiBase: "https://node.tailnet.ts.net:8443/v1")
        XCTAssertNotNil(command)
        XCTAssertTrue(command?.contains("curl --config -") == true)
        XCTAssertFalse(command?.contains("curl -H") == true)
        for invalid in ["http://node.tailnet.ts.net:8443/v1", "https://node.tailnet.ts.net/v1",
                        "https://node.tailnet.ts.net:8443/v1?x=1", "https://user@node.tailnet.ts.net:8443/v1",
                        "https://node.tailnet.ts.net:8443/v1/", "https://node.tailnet.ts.net:8443/v1;echo"] {
            XCTAssertNil(TailnetSharingWizard.modelListCommand(apiBase: invalid), invalid)
        }
    }

    func testTailnetArgumentsBindPreviewConfirmationAndStop() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            if argv.contains("--confirm") { return ["state": "sharing"] }
            if argv.contains("start") { return ["state": "ready", "preview_hash": "hash", "endpoint_port": 9000, "https_port": 8443] }
            return ["state": "off"]
        })
        _ = try await api.tailnetPreview(port: 9000, httpsPort: 8443, receipts: "/state/root")
        _ = try await api.tailnetStart(port: 9000, httpsPort: 8443, receipts: "/state/root", hash: "hash", shareID: "id")
        _ = try await api.tailnetStop(shareID: "id")
        XCTAssertEqual(recorder.values[0].argv, ["serve", "tailnet", "start", "--port", "9000", "--https-port", "8443", "--receipts-dir", "/state/root"])
        XCTAssertEqual(recorder.values[1].argv, recorder.values[0].argv + ["--confirm", "--preview-hash", "hash", "--share-id", "id", "--watch-parent"])
        XCTAssertEqual(recorder.values[1].timeout, .infinity)
        XCTAssertEqual(recorder.values[2].argv, ["serve", "tailnet", "stop", "--expected-share-id", "id"])
    }

    func testSplashAgentSessionsStartingPoint() {
        let tuning = SplashTuning.StartingPoint.agentSessions.tuning
        XCTAssertEqual(tuning.reasoningEffort, "none")
        XCTAssertEqual(tuning.thinkingBudget, 0)
        XCTAssertEqual(tuning.persistentCache, true)
        XCTAssertEqual(tuning.arguments, ["--splash-reasoning-effort", "none", "--splash-thinking-budget", "0", "--splash-persistent-cache"])
    }

    func testSplashTuningPresetIsListedAndSavedWithEveryTuningOption() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            guard argv.contains("list") else { return ["saved": true] }
            return ["profiles": ["agents": [
                "min_headroom_gb": 2.0, "idle_timeout": 300, "keep_loaded": false, "unload_under_pressure": true,
                "splash_verify_rows": "all", "splash_cached_states": "exact", "splash_kv_format": "bf16",
                "splash_reasoning_effort": "low", "splash_thinking_token_budget": 1024,
                "splash_persistent_cache": true, "splash_max_cache_disk_gb": 8.5,
            ] as [String: Any]]]
        })
        let presets = try await api.splashPresets()
        let preset = try XCTUnwrap(presets.first)
        XCTAssertEqual(preset.name, "agents")
        try await api.saveSplashPreset(preset, replace: true)
        let saved = try XCTUnwrap(recorder.values.last).argv
        XCTAssertEqual(Array(saved.prefix(4)), ["serve", "profile", "save", "agents"])
        for pair in [["--splash-verify-rows", "all"], ["--splash-cached-states", "exact"], ["--splash-kv-format", "bf16"],
                     ["--splash-reasoning-effort", "low"], ["--splash-thinking-budget", "1024"],
                     ["--splash-max-cache-disk-gb", "8.5"]] {
            XCTAssertNotNil(saved.firstRange(of: pair), pair.joined(separator: " "))
        }
        XCTAssertTrue(saved.contains("--splash-persistent-cache"))
        XCTAssertTrue(saved.contains("--replace"))
        XCTAssertFalse(saved.contains("--splash-max-memory-gb"))
    }

    @MainActor
    func testTailnetRequiresKeyBeforePreview() async {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            return ["state": "off"]
        })
        let coordinator = TailnetSharingCoordinator(api: api)
        await coordinator.check(server: ServerInfo(port: 9000), httpsPort: 8443)
        XCTAssertNil(coordinator.status)
        XCTAssertTrue(coordinator.error?.contains("does not require an API key") == true)
        XCTAssertEqual(recorder.values.map(\.argv), [["serve", "tailnet", "status"]])
    }

    @MainActor
    func testTailnetOtherSessionRemainsReadOnly() async {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            return ["state": "sharing", "endpoint_port": 9001, "share_id": "other"]
        })
        let coordinator = TailnetSharingCoordinator(api: api)
        await coordinator.check(server: ServerInfo(port: 9000, apiKeySHA256: "key"), httpsPort: 8443)
        XCTAssertFalse(coordinator.ownsSession)
        XCTAssertNotNil(coordinator.error)
        await coordinator.stop()
        XCTAssertEqual(recorder.values.map(\.argv), [["serve", "tailnet", "status"]])
    }

    @MainActor
    func testTailnetPreviewFailureOffersRetry() async {
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, _ in
            if argv.contains("status") { return ["state": "off"] }
            throw BridgeError.remote(code: "tailscale_dns_required", message: "MagicDNS required", remediation: "Enable MagicDNS")
        })
        let coordinator = TailnetSharingCoordinator(api: api)
        await coordinator.check(server: ServerInfo(port: 9000, apiKeySHA256: "key"), httpsPort: 8443)
        XCTAssertNil(coordinator.status)
        XCTAssertEqual(coordinator.errorCode, "tailscale_dns_required")
        XCTAssertTrue(coordinator.error?.contains("Enable MagicDNS") == true)
        XCTAssertFalse(coordinator.busy)
    }

    @MainActor
    func testTailnetStopAcceptsExpectedProcessExit() async {
        let fixture = TailnetStopFixture()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, _ in
            try fixture.call(argv)
        })
        let coordinator = TailnetSharingCoordinator(api: api)
        let server = ServerInfo(port: 9000, receiptsDirectory: "/state", apiKeySHA256: "key")
        await coordinator.check(server: server, httpsPort: 8443)
        await coordinator.start(server: server)
        XCTAssertTrue(coordinator.ownsSession)
        await coordinator.stop()
        XCTAssertEqual(coordinator.status?.state, "off")
        XCTAssertNil(coordinator.error)
        XCTAssertFalse(coordinator.ownsSession)
    }

    @MainActor
    func testTailnetSharedAddressFollowsTheOwnedSession() async {
        let fixture = TailnetStopFixture()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, _ in
            try fixture.call(argv)
        })
        let coordinator = TailnetSharingCoordinator(api: api)
        let server = ServerInfo(port: 9000, receiptsDirectory: "/state", apiKeySHA256: "key")
        await coordinator.check(server: server, httpsPort: 8443)
        XCTAssertNil(coordinator.sharedAddress(port: 9000))
        await coordinator.start(server: server)
        XCTAssertEqual(coordinator.sharedAddress(port: 9000), "https://node:8443/v1")
        XCTAssertNil(coordinator.sharedAddress(port: 9001))
        XCTAssertNil(coordinator.sharedAddress(port: nil))
        await coordinator.stop()
        XCTAssertNil(coordinator.sharedAddress(port: 9000))
    }

    func testAgentBudgetDecodesEnginePolicyAndPreservesTheMemoryUnits() async throws {
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, _ in
            XCTAssertEqual(argv, ["serve", "budget"])
            return ["agent_budget": ["limit_bytes": Int64(64_000_000_000),
                "reserve_bytes": Int64(8_000_000_000), "accounted_bytes": Int64(21_000_000_000),
                "within_budget": true]]
        })
        let current = try await api.agentMemoryBudget()
        let budget = try XCTUnwrap(current)
        XCTAssertEqual(budget.limitBytes, 64_000_000_000)
        XCTAssertEqual(budget.accountedBytes, 21_000_000_000)
    }

    func testInvalidAgentBudgetCannotInvokeTheEngine() async throws {
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, _, _, _ in
            XCTFail("Invalid settings must fail before any engine mutation")
            return [:]
        })
        do {
            _ = try await api.configureAgentMemoryBudget(limitGB: 64, reserveGB: 64)
            XCTFail("The transient reserve must be smaller than the limit")
        } catch {}
    }

    @MainActor
    func testDuplicationPolicyChangeIsPreviewedThenSavedByTheEngine() async throws {
        let engine = DuplicationPolicyFixture(saved: ["/models/a"])
        let coordinator = DuplicationPolicyCoordinator(api: WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture",
            command: { _, argv, _, _ in try engine.call(argv) }))
        await coordinator.load()
        XCTAssertEqual(coordinator.allowlist, ["/models/a"])

        await coordinator.propose(adding: "/link/b")
        let review = try XCTUnwrap(coordinator.review)
        XCTAssertEqual(review.current, ["/models/a"])
        XCTAssertEqual(review.proposed, ["/models/a", "/models/b"])
        XCTAssertEqual(engine.allowlist, ["/models/a"], "A preview saves nothing")
        XCTAssertEqual(DuplicationPolicyPresentation.reviewMessage(review, models: []),
            "Allow on more than one endpoint:\nb · /models/b\n\nApplies to endpoints started after this change. API keys and memory admission stay in effect.")

        await coordinator.confirm(review)
        XCTAssertEqual(engine.allowlist, ["/models/a", "/models/b"])
        XCTAssertEqual(coordinator.allowlist, ["/models/a", "/models/b"])
        XCTAssertNil(coordinator.review)
        XCTAssertNil(coordinator.error)
    }

    @MainActor
    func testDuplicationPolicyConfirmRefusesAPolicyChangedAfterReview() async throws {
        let engine = DuplicationPolicyFixture()
        let coordinator = DuplicationPolicyCoordinator(api: WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture",
            command: { _, argv, _, _ in try engine.call(argv) }))
        await coordinator.propose(adding: "/models/a")
        let review = try XCTUnwrap(coordinator.review)

        engine.replace(["/models/z"])
        await coordinator.confirm(review)
        XCTAssertEqual(engine.allowlist, ["/models/z"], "A stale review must not replace the policy")
        XCTAssertEqual(coordinator.allowlist, ["/models/z"])
        XCTAssertEqual(coordinator.error, "The policy changed after this review. Review the change again.")
    }

    @MainActor
    func testDuplicationPolicyRemovingTheLastModelClearsThePolicy() async throws {
        let engine = DuplicationPolicyFixture(saved: ["/models/a"])
        let coordinator = DuplicationPolicyCoordinator(api: WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture",
            command: { _, argv, _, _ in try engine.call(argv) }))
        await coordinator.propose(removing: "/models/a")
        let review = try XCTUnwrap(coordinator.review)
        XCTAssertEqual(review.removed, ["/models/a"])

        await coordinator.confirm(review)
        XCTAssertEqual(engine.allowlist, [])
        XCTAssertEqual(engine.calls.last, ["serve", "duplication-policy", "--clear", "--confirm"])
        XCTAssertEqual(coordinator.allowlist, [])
    }

    @MainActor
    func testDuplicationPolicyReportsAnAlreadyAllowedModelWithoutAReview() async {
        let engine = DuplicationPolicyFixture(saved: ["/models/a"])
        let coordinator = DuplicationPolicyCoordinator(api: WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture",
            command: { _, argv, _, _ in try engine.call(argv) }))
        await coordinator.propose(adding: "/link/a")
        XCTAssertNil(coordinator.review)
        XCTAssertEqual(coordinator.error, "The policy already matches this choice.")
        XCTAssertEqual(engine.allowlist, ["/models/a"])
    }

    func testDuplicationPolicyRejectsInexactModelsBeforeTheEngine() async {
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, _, _, _ in
            XCTFail("An inexact model must fail before any engine call")
            return [:]
        })
        for models in [["/models/*"], ["models/a"], ["/models/a", "/models/a"]] {
            do {
                _ = try await api.confirmDuplicationPolicy(models: models)
                XCTFail("\(models) is not a list of exact local models")
            } catch {}
        }
    }

    func testPreparedGGUFPreviewKeepsSourceProjectorAndFetchEvidenceAsArgvTokens() async throws {
        let recorder = AgentCallRecorder()
        let preparation = updatePreparation(kind: .gguf)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", receiptDirectory: "/state/workbench", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            if argv.prefix(2) == ["serve", "discover"] { return Self.preparationCapabilities }
            return ["plan": ["preview_hash": "fresh-preparation", "out": preparation.outputPath]]
        })
        let plan = try await api.modelUpdateConversionPreview(preparation, subfolder: nil)
        XCTAssertEqual(plan["preview_hash"] as? String, "fresh-preparation")
        let call = try XCTUnwrap(recorder.values.first { $0.argv.prefix(2) == ["convert", "start"] })
        XCTAssertEqual(call.argv, ["convert", "start", "--q-bits", "8", "--out", preparation.outputPath,
            "--fetch-receipt", preparation.fetchReceipt, "--require-completion", "--receipts-dir", "/state/workbench",
            "--gguf", preparation.sourcePath, "--downloads-dir", "/models/downloads", "--projector", preparation.projectorPath!,
            "--require-projector", "--dependency-fetch-receipt", "/state/base-fetch.json"])
        XCTAssertFalse(call.argv.contains("--confirm"))
        XCTAssertFalse(call.argv.contains("--repo"))
        XCTAssertFalse(call.argv.contains("--trust-remote-code"))
        XCTAssertEqual(call.timeout, 90)
        XCTAssertFalse(call.isScout)
    }

    func testPreparedRepositoryPreviewUsesTheCapturedLocalSourceAndBackend() async throws {
        let recorder = AgentCallRecorder()
        var preparation = updatePreparation(kind: .repository)
        preparation.projectorPath = nil; preparation.requireProjector = false
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", receiptDirectory: "/state/workbench", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            if argv.prefix(2) == ["serve", "discover"] { return Self.preparationCapabilities }
            return ["plan": ["preview_hash": "preparation"]]
        })
        _ = try await api.modelUpdateConversionPreview(preparation, subfolder: "multilingual")
        let argv = try XCTUnwrap(recorder.values.first { $0.argv.prefix(2) == ["convert", "start"] }?.argv)
        XCTAssertEqual(argv, ["convert", "start", "--q-bits", "8", "--out", preparation.outputPath,
            "--fetch-receipt", preparation.fetchReceipt, "--require-completion", "--receipts-dir", "/state/workbench",
            "--repo", preparation.repo, "--source-path", preparation.sourcePath, "--backend", "mlx-embeddings",
            "--model-type", "laya", "--subfolder", "multilingual", "--downloads-dir", "/models/downloads",
            "--dependency-fetch-receipt", "/state/base-fetch.json"])
        XCTAssertFalse(argv.contains("--hf-cache"))
        XCTAssertFalse(argv.contains("--gguf"))
    }

    func testPreparedUpdateCapabilityCannotSurviveAnEngineChange() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/new", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            return ["schema_version": 1, "services": [], "capabilities": ["model_update_preparation": path == "/new"]]
        })
        try await api.requireModelUpdatePreparation()
        await api.setAgentPath("/old")
        do {
            _ = try await api.modelUpdateConversionPreview(updatePreparation(kind: .gguf), subfolder: nil)
            XCTFail("An old engine must not prepare a source-bound revision update")
        } catch let error as BridgeError { XCTAssertEqual(error.code, "engine_update_required") }
        XCTAssertFalse(recorder.values.contains { $0.argv.prefix(2) == ["convert", "start"] })
    }

    func testLatePreparedUpdateDiscoveryCannotAuthorizeAnotherEngine() async throws {
        let recorder = AgentCallRecorder()
        let entered = expectation(description: "preparation discovery entered")
        let release = DispatchSemaphore(value: 0)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/new", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            if path == "/new", argv.prefix(2) == ["serve", "discover"] {
                entered.fulfill(); _ = release.wait(timeout: .now() + 5)
            }
            return ["schema_version": 1, "services": [], "capabilities": ["model_update_preparation": path == "/new"]]
        })
        let preparation = updatePreparation(kind: .gguf)
        let request = Task { try await api.modelUpdateConversionPreview(preparation, subfolder: nil) }
        await fulfillment(of: [entered], timeout: 2)
        await api.setAgentPath("/old")
        release.signal()
        do { _ = try await request.value; XCTFail("Changed engine must invalidate preparation discovery") }
        catch let error as BridgeError { XCTAssertEqual(error.code, "engine_changed") }
        do { try await api.requireModelUpdatePreparation(); XCTFail("Stale capability must not be retained") }
        catch let error as BridgeError { XCTAssertEqual(error.code, "engine_update_required") }
        XCTAssertFalse(recorder.values.contains { $0.argv.prefix(2) == ["convert", "start"] })
    }

    func testServingPreviewFromAnEarlierEngineGenerationIsRefused() async throws {
        let entered = expectation(description: "preview started")
        let release = DispatchSemaphore(value: 0)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/reviewed", command: { _, _, _, _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return ["plan": ["runtime": "mlx_lm", "preview_hash": "old"]]
        })
        let preview = Task { try await api.servePreview(repo: "/models/one", runtime: "auto", port: 8766) }
        await fulfillment(of: [entered], timeout: 2)
        await api.setAgentPath("/other")
        await api.setAgentPath("/reviewed")
        release.signal()
        do { _ = try await preview.value; XCTFail("Expected the old preview to be refused") }
        catch let error as BridgeError { XCTAssertEqual(error.code, "engine_changed") }
    }

    func testHeavySubmissionsShareALimitAndDoNotBlockDiscovery() async throws {
        let entered = expectation(description: "two heavy submissions started")
        entered.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            if argv.starts(with: ["serve", "discover"]) { return ["schema_version": 1, "services": []] }
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return [:]
        })
        let serve = Task { try await api.raw(["serve", "start", "--confirm"]) }
        let convert = Task { try await api.raw(["convert", "start", "--confirm"]) }
        defer { release.signal(); release.signal() }
        await fulfillment(of: [entered], timeout: 2)
        let waiting = Task { try await api.raw(["lora", "start", "--confirm"], cancellable: true) }
        _ = try await api.discoverServingServices()
        waiting.cancel()
        do { _ = try await waiting.value; XCTFail("Cancellation must remove a waiting launch") } catch is CancellationError {}
        XCTAssertEqual(recorder.values.count, 3)
        release.signal(); release.signal()
        _ = try await serve.value
        _ = try await convert.value
    }

    func testCompanionFetchPreviewAndConfirmationUseTheSamePinnedSelection() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", receiptDirectory: "/state/workbench", command: { path, argv, scout, timeout in
            if argv.prefix(2) == ["serve", "discover"] {
                return ["schema_version": 1, "services": [], "capabilities": ["model_storage_admission": true]]
            }
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            return ["plan": ["preview_hash": "pinned-fetch"]]
        })
        let revision = String(repeating: "b", count: 40)
        let request = IntakeFetchRequest(source: "org/model", revision: revision, file: "weights/main Q8.gguf",
            localDir: "/models/pinned download", additionalFiles: ["vision/mmproj.gguf", "weights/part-2.gguf"])
        _ = try await api.intakeFetchPreview(request)
        _ = try await api.intakeFetchStart(request, previewHash: "pinned-fetch")
        let prefix = ["intake", "fetch", "org/model", "--revision", revision, "--file", "weights/main Q8.gguf",
            "--additional-file", "vision/mmproj.gguf", "--additional-file", "weights/part-2.gguf", "--local-dir", "/models/pinned download"]
        XCTAssertEqual(recorder.values[0].argv, prefix + ["--receipts-dir", "/state/workbench"])
        XCTAssertEqual(recorder.values[1].argv, prefix + ["--confirm", "--preview-hash", "pinned-fetch", "--receipts-dir", "/state/workbench"])
    }

    func testModelStorageCapabilityCannotSurviveAnEngineChange() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/new", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            return ["schema_version": 1, "services": [], "capabilities": ["model_storage_admission": path == "/new"]]
        })
        try await api.requireModelStorageAdmission()
        await api.setAgentPath("/old")
        do {
            _ = try await api.intakeFetchPreview(.init(source: "org/model", revision: String(repeating: "a", count: 40), file: nil, localDir: "/models/model"))
            XCTFail("An engine without storage admission must not download managed weights")
        } catch let error as BridgeError { XCTAssertEqual(error.code, "engine_update_required") }
        XCTAssertFalse(recorder.values.contains { $0.argv.prefix(2) == ["intake", "fetch"] })
    }

    func testUnresolvedManagedDownloadCannotCallTheEngine() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/old", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            return [:]
        })
        let request = IntakeFetchRequest(source: "org/model", revision: "main", file: nil, localDir: "/models/new")
        do { _ = try await api.intakeFetchPreview(request); XCTFail("Unresolved sources must be refused") } catch {}
        do { _ = try await api.intakeFetchStart(request, previewHash: "old"); XCTFail("Unresolved sources must be refused") } catch {}
        XCTAssertTrue(recorder.values.isEmpty)
    }

    func testPreparedQueueRequestRetainsSourceDependenciesAndCompletionRequirement() async throws {
        let recorder = AgentCallRecorder()
        let preparation = updatePreparation(kind: .repository)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", receiptDirectory: "/state/workbench", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            let index = try XCTUnwrap(argv.firstIndex(of: "--request"))
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: argv[index + 1]))) as? [String: Any])
            XCTAssertEqual(request["operation"] as? String, "enqueue")
            XCTAssertEqual(request["kind"] as? String, "repo")
            XCTAssertEqual(request["source_path"] as? String, preparation.sourcePath)
            XCTAssertEqual(request["fetch_receipt"] as? String, preparation.fetchReceipt)
            XCTAssertEqual(request["projector"] as? String, preparation.projectorPath)
            XCTAssertEqual(request["require_projector"] as? Bool, true)
            XCTAssertEqual(request["require_completion"] as? Bool, true)
            XCTAssertEqual(request["dependency_fetch_receipts"] as? [String], preparation.dependencyFetchReceipts)
            XCTAssertEqual(request["downloads_dir"] as? String, preparation.downloadsDirectory)
            XCTAssertEqual(request["backend"] as? String, "mlx-embeddings")
            XCTAssertEqual(request["model_type"] as? String, "laya")
            return ["queue_path": "/state/workbench/convert-queue.json", "conversion_queue": ["schema_version": "1.2", "items": []]]
        })
        let response = try await api.conversionQueue(preparation.enqueueRequest)
        XCTAssertTrue(try response.snapshot().items.isEmpty)
        let call = try XCTUnwrap(recorder.values.first)
        XCTAssertEqual(Array(call.argv.prefix(4)), ["lab", "queue", "--receipts-dir", "/state/workbench"])
        XCTAssertEqual(call.timeout, 300)
        let requestIndex = try XCTUnwrap(call.argv.firstIndex(of: "--request"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: call.argv[requestIndex + 1]), "The transient request must be removed after the engine consumes it")
    }

    func testConversionStatusPreservesSourceRecipeAndObservedExitWithoutInferringSuccess() async throws {
        let details: [String: Any] = ["kind": "repo", "repo": "org/model", "path": "/models/pinned source", "signature": "source-signature",
            "origin": ["repo": "org/model", "revision": String(repeating: "b", count: 40), "file": NSNull(), "subfolder": "multilingual",
                "additional_files": ["vision/mmproj.gguf"]], "fetch_receipt": "/state/fetch.json",
            "projector": ["path": "/models/pinned source/mmproj.gguf", "signature": "projector-signature"],
            "recipe": ["base": "org/base", "base_revision": String(repeating: "c", count: 40)],
            "dependencies": [["fetch_receipt": "/state/base-fetch.json", "path": "/models/base", "signature": "base-signature"]]]
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, _, _, _ in
            ["jobs": [["state": "done", "source_details": details, "backend": "mlx-embeddings", "model_type": "laya",
                       "preview_hash": "prepared-plan", "completion_observed": true, "exit_code": 0, "processes_quiescent": true],
                      ["state": "done"], ["state": "failed", "completion_observed": true, "exit_code": 9, "processes_quiescent": false]]]
        })
        let jobs = try await api.convertStatus()
        XCTAssertEqual(jobs.count, 3)
        let source = try XCTUnwrap(jobs[0].sourceDetails)
        XCTAssertEqual(source.path, "/models/pinned source")
        XCTAssertEqual(source.signature, "source-signature")
        XCTAssertEqual(source.fetchReceipt, "/state/fetch.json")
        XCTAssertEqual(source.origin?.subfolder, "multilingual")
        XCTAssertEqual(source.origin?.additionalFiles, ["vision/mmproj.gguf"])
        XCTAssertEqual(source.projector?.signature, "projector-signature")
        XCTAssertEqual(source.recipe?.object?["base"]?.text, "org/base")
        XCTAssertEqual(source.dependencies?.first?.object?["fetch_receipt"]?.text, "/state/base-fetch.json")
        XCTAssertEqual(jobs[0].completionObserved, true); XCTAssertEqual(jobs[0].exitCode, 0)
        XCTAssertEqual(jobs[0].processesQuiescent, true)
        XCTAssertEqual(jobs[0].backend, "mlx-embeddings"); XCTAssertEqual(jobs[0].modelType, "laya")
        XCTAssertNil(jobs[1].sourceDetails); XCTAssertNil(jobs[1].completionObserved); XCTAssertNil(jobs[1].exitCode)
        XCTAssertNil(jobs[1].processesQuiescent)
        XCTAssertEqual(jobs[2].state, "failed"); XCTAssertEqual(jobs[2].exitCode, 9)
        XCTAssertEqual(jobs[2].processesQuiescent, false)
    }

    private static var preparationCapabilities: [String: Any] {
        ["schema_version": 1, "services": [], "errors": [], "capabilities": ["model_update_preparation": true]]
    }

    private func updatePreparation(kind: ModelUpdateConversionRecipe.Kind) -> ModelUpdatePreparationReview {
        ModelUpdatePreparationReview(id: UUID(), previewHash: "prepared-plan",
            recipe: .init(kind: kind, qBits: 8, backend: kind == .repository ? "mlx-embeddings" : nil,
                modelType: kind == .repository ? "laya" : nil), repo: "org/model", sourcePath: "/models/pinned source/main.gguf",
            outputPath: "/models/prepared output", fetchReceipt: "/state/source-fetch.json",
            sourceFiles: [.init(path: "/models/pinned source/main.gguf", signature: "source-signature")],
            projectorPath: "/models/pinned source/vision/mmproj.gguf", requireProjector: true,
            dependencyFetchReceipts: ["/state/base-fetch.json"], subfolder: kind == .repository ? "multilingual" : nil,
            downloadsDirectory: "/models/downloads")
    }

    func testDiscoveredStopPassesPidAndStartFencesToTheEngine() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            let stopped = recorder.values.contains { $0.argv.prefix(2) == ["serve", "stop"] }
            let service: [String: Any] = ["path": "/models/a", "runtime": "strata", "port": 19080, "pid": 22,
                "alive": true, "argv_match": true, "process_started_at": "process-start", "started_at": "receipt-start",
                "receipt": "/service/.mlx-agent-receipts/serve/19080.json", "receipts_dir": "/service"]
            return ["schema_version": 1, "services": stopped ? [] : [service], "errors": []]
        })
        let expected = ServerInfo(path: "/models/a", runtime: "strata", port: 19080, pid: 22, state: "running", startedAt: "receipt-start",
            receipt: "/service/.mlx-agent-receipts/serve/19080.json", receiptsDirectory: "/service", processStartedAt: "process-start")
        try await api.changeDiscoveredService(expected, action: "stop")
        let argv = try XCTUnwrap(recorder.values.first { $0.argv.prefix(2) == ["serve", "stop"] }?.argv)
        XCTAssertEqual(Array(argv.suffix(4)), ["--expected-pid", "22", "--expected-start", "process-start"])
    }

    func testWatchUsesOnlyExactClientFilesSelectedCacheAndManagedRepositories() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", receiptDirectory: "/state/workbench", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            if argv.prefix(2) == ["serve", "discover"] {
                return ["schema_version": 1, "services": [], "capabilities": ["scoped_watch": true]]
            }
            return ["findings": [["repo": "owner/model", "code": "updated_tracked_repo"]]]
        })
        let findings = try await api.watchDiff(stateDirectory: "/state/watch", scope: WatchInventoryScope(hfCache: nil, ownedRepos: ["owner/model"]))
        XCTAssertEqual(findings.first?["repo"] as? String, "owner/model")
        let call = try XCTUnwrap(recorder.values.first { $0.argv.prefix(2) == ["watch", "diff"] })
        XCTAssertTrue(call.argv.contains("--no-hf-cache"))
        XCTAssertFalse(call.argv.contains("--hf-cache"))
        XCTAssertTrue(call.argv.contains("/state/workbench"))
        XCTAssertTrue(call.argv.contains { $0.hasSuffix(".config/opencode/opencode.jsonc") })
        XCTAssertFalse(call.argv.contains("/"))
        XCTAssertEqual(Array(call.argv.suffix(2)), ["--owned-repo", "owner/model"])
        XCTAssertEqual(call.timeout, 30)
        try await api.watchSnapshot(stateDirectory: "/state/watch", scope: WatchInventoryScope(hfCache: "/chosen/hub", ownedRepos: []))
        let snapshot = try XCTUnwrap(recorder.values.first { $0.argv.prefix(2) == ["watch", "snapshot"] })
        XCTAssertTrue(snapshot.argv.contains("/chosen/hub"))
        XCTAssertFalse(snapshot.argv.contains("--no-hf-cache"))
    }

    func testLateDiscoveryCannotAuthorizeWatchForAnotherEngine() async throws {
        let recorder = AgentCallRecorder()
        let entered = expectation(description: "discovery started")
        let release = DispatchSemaphore(value: 0)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/new", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            if path == "/new" && argv.prefix(2) == ["serve", "discover"] {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            return ["schema_version": 1, "services": [], "capabilities": ["scoped_watch": path == "/new"]]
        })
        let check = Task { try await api.watchSnapshot(stateDirectory: "/state/watch", scope: WatchInventoryScope(hfCache: nil, ownedRepos: [])) }
        await fulfillment(of: [entered], timeout: 2)
        await api.setAgentPath("/old")
        release.signal()
        do { try await check.value; XCTFail("Expected engine drift to invalidate discovery") }
        catch let error as BridgeError { XCTAssertEqual(error.code, "engine_changed") }
        XCTAssertFalse(recorder.values.contains { $0.argv.first == "watch" })
        do {
            try await api.watchSnapshot(stateDirectory: "/state/watch", scope: WatchInventoryScope(hfCache: nil, ownedRepos: []))
            XCTFail("Old engine must remain scoped out")
        } catch let error as BridgeError { XCTAssertEqual(error.code, "engine_update_required") }
        XCTAssertFalse(recorder.values.contains { $0.argv.first == "watch" })
    }

    func testOldEngineCannotWidenWatchOrKeepCapabilityAfterEngineChange() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/new", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            return ["schema_version": 1, "services": [], "capabilities": ["scoped_watch": path == "/new"]]
        })
        try await api.watchSnapshot(stateDirectory: "/state/watch", scope: WatchInventoryScope(hfCache: nil, ownedRepos: []))
        await api.setAgentPath("/old")
        do {
            _ = try await api.watchDiff(stateDirectory: "/state/watch", scope: WatchInventoryScope(hfCache: nil, ownedRepos: []))
            XCTFail("Expected a scoped engine capability requirement")
        } catch let error as BridgeError { XCTAssertEqual(error.code, "engine_update_required") }
        XCTAssertFalse(recorder.values.contains { $0.path == "/old" && $0.argv.first == "watch" })
    }

    func testContainedDoctorExcludesAnUnselectedCacheWhenSupported() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", receiptDirectory: "/state/workbench", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            if argv.prefix(2) == ["serve", "discover"] {
                return ["schema_version": 1, "services": [], "errors": [], "capabilities": ["scoped_doctor": true]]
            }
            return ["findings": [], "summary": ["hf_cache_checked": false]]
        })
        let result = try await api.doctor(wiredRoots: [], hfCache: nil, excludeHFCache: true)
        XCTAssertEqual(result.summary?.hfCacheChecked, false)
        let doctor = try XCTUnwrap(recorder.values.first { $0.argv.prefix(2) == ["doctor", "models"] })
        XCTAssertTrue(doctor.argv.contains("--no-hf-cache"))
        XCTAssertFalse(doctor.argv.contains("--hf-cache"))
        XCTAssertFalse(doctor.argv.contains("/"))
    }

    func testOldEngineCannotWidenAContainedDoctorRequest() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            if argv.prefix(2) == ["serve", "discover"] {
                throw BridgeError.remote(code: "skill_output_unreadable", message: "invalid choice: discover", remediation: "")
            }
            return ["servers": []]
        })
        do {
            _ = try await api.doctor(wiredRoots: [], hfCache: nil, excludeHFCache: true)
            XCTFail("Expected a scoped engine capability requirement")
        } catch let error as BridgeError { XCTAssertEqual(error.code, "engine_update_required") }
        XCTAssertFalse(recorder.values.contains { $0.argv.first == "doctor" })
    }

    func testExternalServerProcessDriftRefusesStop() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            return ["schema_version": 1, "services": [["path": "/models/a", "port": 19080, "pid": 23,
                "alive": true, "argv_match": true, "process_started_at": "new", "receipts_dir": "/service"]], "errors": []]
        })
        let expected = ServerInfo(path: "/models/a", port: 19080, pid: 22, state: "running",
            receipt: "/service/.mlx-agent-receipts/serve/19080.json", receiptsDirectory: "/service", processStartedAt: "old")
        do {
            try await api.changeDiscoveredService(expected, action: "stop")
            XCTFail("Expected process drift to refuse the action")
        } catch { }
        XCTAssertFalse(recorder.values.contains { $0.argv.prefix(2) == ["serve", "stop"] })
    }

    func testDoctorUsesExplicitConfigFilesInsteadOfInheritedWorkingDirectory() async throws {
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", receiptDirectory: "/state/workbench", command: { path, argv, scout, timeout in
            recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
            return ["findings": []]
        })
        _ = try await api.doctor(wiredRoots: [], hfCache: "/selected/hub")
        let argv = try XCTUnwrap(recorder.values.first?.argv)
        XCTAssertTrue(argv.contains("--wired-root"))
        XCTAssertTrue(argv.contains("/state/workbench"))
        XCTAssertFalse(argv.contains("/"))
        XCTAssertTrue(argv.contains("/selected/hub"))
        XCTAssertTrue(argv.contains { $0.hasSuffix(".config/opencode/opencode.jsonc") })
    }

    func testScanTimeoutExplainsLibraryRecoveryAndRetainsErrorCode() async throws {
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, _, _, _ in
            throw BridgeError.skillTimeout
        })
        do {
            _ = try await api.scan(ggufRoots: ["/models"], mlxRoots: [], signatures: true)
            XCTFail("Expected a scan timeout")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, "skill_timeout")
            XCTAssertTrue(error.message.contains("Library"))
            XCTAssertTrue(error.remediation.contains("Settings"))
            XCTAssertTrue(error.remediation.contains("Retry"))
            XCTAssertFalse(error.remediation.contains("discover"))
        }
    }

    func testScanPreservesNonTimeoutFailures() async throws {
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, _, _, _ in
            throw BridgeError.skillUnavailable
        })
        do {
            _ = try await api.scan(ggufRoots: [], mlxRoots: ["/models"], signatures: false)
            XCTFail("Expected a launch failure")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, "skill_unavailable")
        }
    }

    private static var taskSummary: [String: Any] {
        ["schema": "task-run/1", "id": "11111111-1111-4111-8111-111111111111", "kind": "music_generation", "state": "starting",
         "model_path": "/Models/MiniMax Music", "created_at": "2026-10-17T12:00:00+00:00", "started_at": NSNull(), "completed_at": NSNull(),
         "cancel_requested": false, "identity": ["backend": "mlx-audio", "backend_version": "1.0.0", "engine_version": "0.7.0", "python_version": "3.12.0", "model_fingerprint": String(repeating: "a", count: 64)],
         "request": ["path": "/tasks/artifacts/11111111-1111-4111-8111-111111111111/request.json", "sha256": String(repeating: "a", count: 64), "bytes": 20],
         "result": NSNull(), "error": NSNull(), "supervisor": NSNull(), "execution": NSNull(), "execution_unresolved": false]
    }

    func testTaskAPIUsesTypedEnvelopesSafeStagingAndReadOnlyModelVerification() async throws {
        let state = URL(fileURLWithPath: "/isolated task state")
        let request = TaskRequest(kind: .musicGeneration, modelPath: "/Models/MiniMax Music", parameters: ["caption": .string("soft piano — रात")])
        let taskJSON = Self.taskSummary
        let recorder = AgentCallRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", taskEnvelopeCommand: { _, argv, _ in
            recorder.record(path: "/fixture", argv: argv, isScout: false, timeout: 300)
            XCTAssertTrue(argv.contains("--json"))
            if argv.contains("start") {
                let file = URL(fileURLWithPath: argv[argv.firstIndex(of: "--request")! + 1])
                XCTAssertEqual(try JSONDecoder().decode(TaskRequest.self, from: Data(contentsOf: file)), request)
                var info = stat(); XCTAssertEqual(stat(file.path, &info), 0)
                XCTAssertEqual(info.st_mode & 0o777, 0o600)
                return ["status": "ok", "data": ["task": taskJSON]]
            }
            if argv.contains("capabilities") {
                return ["status": "ok", "data": ["schema": "task-capabilities/1", "request_schema": "task-request/1", "run_schema": "task-run/1", "tasks": [["kind": "music_generation", "result_schema": "music-generation/1", "cancellation": true, "requires_local_model": true, "model_verification": true]]]]
            }
            if argv.contains("verify-model") {
                return ["status": "ok", "data": ["id": "11111111-1111-4111-8111-111111111111", "model_path": "/Models/MiniMax Music", "model_fingerprint": String(repeating: "a", count: 64), "matches": true]]
            }
            if argv.contains("list") { return ["status": "ok", "data": ["tasks": [taskJSON], "has_more": true]] }
            if argv.contains("result") { return ["status": "ok", "data": ["task": taskJSON, "artifact": ["path": "/tasks/artifacts/11111111-1111-4111-8111-111111111111/result.json", "sha256": String(repeating: "a", count: 64), "bytes": 20], "inline": false, "result": NSNull()]] }
            if argv.contains("cancel") { return ["status": "ok", "data": ["task": taskJSON]] }
            return ["status": "ok", "data": ["task": taskJSON]]
        }, taskStateDirectory: state)

        let capabilities = try await api.taskCapabilities()
        XCTAssertTrue(capabilities.tasks.first?.modelVerification == true)
        let started = try await api.taskStart(request)
        XCTAssertEqual(started.id, "11111111-1111-4111-8111-111111111111")
        let requestPath = recorder.values.first(where: { $0.argv.contains("start") })!.argv[recorder.values.first(where: { $0.argv.contains("start") })!.argv.firstIndex(of: "--request")! + 1]
        XCTAssertFalse(FileManager.default.fileExists(atPath: requestPath))
        let status = try await api.taskStatus(id: started.id)
        let page = try await api.taskList(limit: 40)
        let result = try await api.taskResult(id: started.id)
        let cancelled = try await api.taskCancel(id: started.id)
        let verification = try await api.taskVerifyModel(id: started.id)
        XCTAssertEqual(status.state, .starting)
        XCTAssertEqual(page.tasks.count, 1)
        XCTAssertFalse(result.inline)
        XCTAssertEqual(cancelled.id, started.id)
        XCTAssertTrue(verification.matches)
        XCTAssertTrue(recorder.values.filter { !$0.argv.contains("capabilities") }.allSatisfy { call in
            guard let index = call.argv.firstIndex(of: "--state-dir") else { return false }
            return call.argv[index + 1] == state.path
        })
        XCTAssertTrue(recorder.values.contains { $0.argv == ["task", "verify-model", "--id", started.id, "--state-dir", state.path, "--json"] })
    }

    func testTaskStartDistinguishesKnownEngineFailureUnknownResponseAndPrelaunchFailure() async throws {
        let request = TaskRequest(kind: .classification, modelPath: "/Models/laya", parameters: [
            "state": .string("refund request"),
            "questions": .object(["route": .object(["type": .string("choice"), "instructions": .string("Route this"), "criteria": .array([.string("billing"), .string("other")])])]),
        ])
        let knownFailure = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", taskEnvelopeCommand: { _, _, _ in
            ["status": "error", "data": ["task": Self.taskSummary], "error": ["code": "task_failed", "message": "No output", "remediation": "Inspect task status."]]
        })
        do { _ = try await knownFailure.taskStart(request); XCTFail("expected engine failure") }
        catch let error as TaskEngineError { XCTAssertEqual(error.task?.id, "11111111-1111-4111-8111-111111111111") }

        let lost = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", taskEnvelopeCommand: { _, _, _ in ["__mlx_cli_response_unreadable": true, "status": "error"] })
        do { _ = try await lost.taskStart(request); XCTFail("expected unknown outcome") }
        catch is TaskStartOutcomeUnknown { }

        let beforeLaunch = WorkbenchAPI(cli: CLIProcess(), agentPath: "/definitely/missing")
        do { _ = try await beforeLaunch.taskStart(request); XCTFail("expected prelaunch error") }
        catch is TaskStartOutcomeUnknown { XCTFail("prelaunch failure cannot have an unknown task outcome") }
        catch { }
    }

    func testTaskCLIInvocationPreservesEnvelopesAndChildLaunchProvenance() throws {
        let success = try FixtureAgent(envelope: ["status": "ok", "data": ["value": "spaces ' quotes ☃"]])
        defer { success.remove() }
        let cli = CLIProcess()
        XCTAssertEqual(try cli.run(agentPath: success.root.path, argv: ["task", "capabilities"])["value"] as? String, "spaces ' quotes ☃")
        var launched = false
        let envelope = try cli.run(agentPath: success.root.path, argv: ["task", "capabilities"], preserveEnvelope: true, onChildLaunched: { launched = true })
        XCTAssertTrue(launched)
        XCTAssertEqual(envelope["status"] as? String, "ok")
        XCTAssertEqual((envelope["data"] as? [String: Any])?["value"] as? String, "spaces ' quotes ☃")

        let failure = try FixtureAgent(envelope: ["status": "error", "data": ["task": ["id": "known"]], "error": ["code": "task_failed", "message": "failed", "remediation": "inspect"]])
        defer { failure.remove() }
        let errorEnvelope = try cli.run(agentPath: failure.root.path, argv: ["task", "start"], preserveEnvelope: true)
        XCTAssertEqual(errorEnvelope["status"] as? String, "error")
        XCTAssertNotNil((errorEnvelope["data"] as? [String: Any])?["task"])

        launched = false
        XCTAssertThrowsError(try cli.run(agentPath: "/missing-task-agent", argv: ["task", "start"], preserveEnvelope: true, onChildLaunched: { launched = true }))
        XCTAssertFalse(launched)
    }

    func testComparisonRecoveryChecksReceiptIdentityAndNeverStopsAReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("comparison-receipt-\(UUID().uuidString)")
        let receipt = root.appendingPathComponent(".mlx-agent-receipts/serve/9997.json")
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = ComparisonServerReceipt(port: 9997, pid: 131071, modelIdentity: "/Models/a", previewHash: "owned",
                                               startedAt: "original", processStartedAt: "original-birth")
        let original: [String: Any] = ["port": 9997, "pid": 131071, "path": "/Models/a", "preview_hash": "owned", "started_at": "original"]
        let base: [String: Any] = ["port": 9997, "pid": 131071, "path": "/Models/a", "started_at": "original",
            "receipt": receipt.path, "alive": true, "argv_match": true, "process_started_at": "original-birth"]
        for scenario in 0..<11 {
            var row = base, file = original
            if scenario == 1 { file["preview_hash"] = "different" }
            if scenario == 2 { row["started_at"] = "replacement" }
            if scenario == 6 { row["pid"] = 131072 }
            if scenario == 8 { file["started_at"] = "replacement" }
            if scenario == 9 { row["process_started_at"] = "replacement-birth" }
            if scenario == 10 { row.removeValue(forKey: "process_started_at") }
            try JSONSerialization.data(withJSONObject: file).write(to: receipt)
            let recorder = AgentCallRecorder()
            let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", receiptDirectory: root.path, command: { path, argv, scout, timeout in
                recorder.record(path: path, argv: argv, isScout: scout, timeout: timeout)
                if argv.contains("status") {
                    if scenario == 5 { return [:] }
                    return ["servers": scenario == 3 || scenario == 7 ? [] : [row]]
                }
                if scenario == 4 { throw BridgeError.skillOutputUnreadable }
                return ["status": "stopped"]
            })
            let expectFailure = [1, 2, 5, 7, 8, 9, 10].contains(scenario)
            do {
                try await api.recoverComparisonServer(expected, mayBeAlive: { _ in ![3, 4, 5, 6].contains(scenario) })
                XCTAssertFalse(expectFailure, "scenario \(scenario)")
            } catch { XCTAssertTrue(expectFailure, "scenario \(scenario): \(error)") }
            XCTAssertEqual(recorder.values.filter { $0.argv.contains("stop") }.count, [0, 4].contains(scenario) ? 1 : 0)
            XCTAssertEqual(recorder.values.first?.timeout, 5)
            if let stop = recorder.values.first(where: { $0.argv.contains("stop") }) {
                XCTAssertEqual(stop.argv, ["serve", "stop", "--port", "9997", "--receipts-dir", root.path,
                                           "--expected-pid", "131071", "--expected-start", "original-birth"])
                XCTAssertEqual(stop.timeout, 14)
            }
        }
    }
    func testCancelledInvocationDoesNotLaunchAndCleanupIgnoresTaskCancellation() async throws {
        let token = CLIInvocationCancellation(); token.cancel()
        XCTAssertThrowsError(try CLIProcess().run(agentPath: "/missing", argv: ["convert", "video"], cancellation: token)) {
            XCTAssertTrue($0 is CancellationError)
        }
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, _ in
            XCTAssertEqual(argv, ["serve", "stop"])
            return ["stopped": true]
        })
        let cleanup = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await api.raw(["serve", "stop"])["stopped"] as? Bool
        }
        let stopped = try await cleanup.value
        XCTAssertEqual(stopped, true)
    }
    func testCancelMediaRequestStopsItsAgentAndBackendWithoutStoppingAnotherProcess() async throws {
        try await assertCancellationStopsOwnedProcesses { api, _ in
            _ = try await api.describe(path: "/Models/test", prompt: "test", image: "/test.png", video: nil, maxTokens: 8)
        }
    }
    func testCancelRecommendationStopsItsAgentAndBackendWithoutStoppingAnotherProcess() async throws {
        try await assertCancellationStopsOwnedProcesses { api, state in
            _ = try await api.adoptStart(role: "coding", state: state, fast: true, offline: true)
        }
    }
    func testCancelDiscoveryStopsItsAgentAndBackendWithoutStoppingAnotherProcess() async throws {
        try await assertCancellationStopsOwnedProcesses { api, _ in
            _ = try await api.discover(role: "coding", limit: 3, fast: true, new: false)
        }
    }
    func testCancelTaskEnvelopeStopsItsAgentAndBackendWithoutStoppingAnotherProcess() async throws {
        try await assertCancellationStopsOwnedProcesses { api, _ in
            _ = try await api.taskStatus(id: "11111111-1111-4111-8111-111111111111")
        }
    }
    private func assertCancellationStopsOwnedProcesses(
        request: @escaping @Sendable (WorkbenchAPI, String) async throws -> Void
    ) async throws {
        let pids = FileManager.default.temporaryDirectory.appendingPathComponent("cancel-media-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: pids) }
        let agent = try FixtureAgent(spawningBackendRecordingPIDsTo: pids)
        defer { agent.remove() }
        let registry = CLIProcessRegistry(notificationCenter: NotificationCenter(), terminationGrace: 0.2)
        defer { registry.terminateAll(grace: 0.2) }
        let other = Process(); other.executableURL = URL(fileURLWithPath: "/bin/sleep"); other.arguments = ["60"]
        try other.run()
        defer {
            if other.isRunning { other.terminate() }
            XCTAssertTrue(processIsGone(other.processIdentifier))
        }
        let api = WorkbenchAPI(cli: CLIProcess(registry: registry, terminationGrace: 0.2), agentPath: agent.root.path)
        let finished = expectation(description: "cancelled invocation returned")
        let task = Task {
            do { try await request(api, pids.appendingPathExtension("state").path)
                XCTFail("Cancelled invocation must not return a result")
            } catch { XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)") }
            finished.fulfill()
        }
        var spawned: SpawnedAgent?
        for _ in 0..<500 where spawned == nil {
            spawned = SpawnedAgent(contentsOf: pids)
            if spawned == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let live = try XCTUnwrap(spawned)
        task.cancel()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertTrue(processIsGone(live.agent, within: 0.5))
        XCTAssertTrue(processIsGone(live.backend, within: 0.5))
        XCTAssertTrue(other.isRunning)
        registry.terminateAll(grace: 0.2)
        await task.value
    }
    func testAdoptStartCreatesParentAndStatusReusesTheStateFile() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-adopt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = folder.appendingPathComponent("adoption/\(UUID().uuidString).json")
        let record = folder.appendingPathComponent("argv.jsonl")
        let agent = try FixtureAgent(adoptionState: state, recordingTo: record)
        defer { agent.remove() }
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.deletingLastPathComponent().path))

        let started = try await api.adoptStart(role: "coding", state: state.path, fast: true, offline: true)
        XCTAssertEqual(started.state, state.path)
        XCTAssertEqual(started.workflowID, "fixture-adoption-workflow")
        XCTAssertNotEqual(started.state, started.workflowID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.path))

        let refreshed = try await api.adoptStatus(state: try XCTUnwrap(started.state))
        XCTAssertEqual(refreshed, started)
        let lines = try String(contentsOf: record, encoding: .utf8).split(separator: "\n")
        let argv = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String]) }
        XCTAssertEqual(argv, [
            ["adopt", "start", "--role", "coding", "--state", state.path, "--fast", "--offline", "--json"],
            ["adopt", "status", "--state", state.path, "--json"],
        ])
    }

    func testAdoptDecoderSeparatesStatePathFromWorkflowAndPreservesRecommendationEvidence() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json").path
        let result = WorkbenchAPI.adopt(from: ["state": [
            "workflow_id": "workflow-123", "status": "complete", "phase": "complete",
            "request": ["roles": ["coding"]],
            "recommendations": [
                ["repo": "org/recommended", "evidence_strength": "runtime_measured"],
                ["repo": "org/other", "evidence_strength": "heuristic_only"],
            ],
            "shortlist": [["repo": "org/candidate"]],
        ]], statePath: path)

        XCTAssertEqual(result.state, path)
        XCTAssertEqual(result.workflowID, "workflow-123")
        XCTAssertEqual(result.role, "coding")
        XCTAssertEqual(result.model, "org/recommended")
        XCTAssertEqual(result.status, "complete")
        XCTAssertEqual(result.phase, "complete")
        XCTAssertEqual(result.evidenceStrength, "runtime_measured")
        XCTAssertNil(result.manager)
        XCTAssertNil(result.message)
    }

    func testCompletedAdoptionWithoutRecommendationDoesNotPromoteTheShortlistOrFlatModel() {
        let result = WorkbenchAPI.adopt(from: [
            "model": "org/outer-model",
            "state": [
                "workflow_id": "workflow-empty", "status": "complete", "phase": "complete",
                "model": "org/nested-model", "recommendations": [],
                "shortlist": [["repo": "org/candidate", "evidence_strength": "runtime_measured"]],
            ],
        ])

        XCTAssertNil(result.state)
        XCTAssertNil(result.model)
        XCTAssertNil(result.evidenceStrength)
        XCTAssertEqual(result.workflowID, "workflow-empty")
        XCTAssertEqual(result.status, "complete")
        XCTAssertEqual(result.phase, "complete")
    }

    func testAdoptDecoderPreservesUnknownValuesAndLeavesMissingFieldsAbsent() {
        let unknown = WorkbenchAPI.adopt(from: ["state": [
            "workflow_id": "future-workflow", "status": "future-status", "phase": "future-phase",
            "recommendations": [["repo": "org/model", "evidence_strength": "future-evidence"]],
            "future_field": "ignored",
        ]])
        XCTAssertEqual(unknown.status, "future-status")
        XCTAssertEqual(unknown.phase, "future-phase")
        XCTAssertEqual(unknown.evidenceStrength, "future-evidence")
        XCTAssertNil(unknown.state)
        XCTAssertNil(unknown.role)

        let missing = WorkbenchAPI.adopt(from: ["state": [:], "model": "org/outer-model"])
        XCTAssertEqual(missing, AdoptResult(state: nil, role: nil, model: nil, status: nil, message: nil, manager: nil))
        let incompleteRecommendation = WorkbenchAPI.adopt(from: ["state": [
            "recommendations": [[:], ["repo": "org/second", "evidence_strength": "runtime_measured"]],
            "evidence_strength": "heuristic_only",
        ]])
        XCTAssertNil(incompleteRecommendation.model)
        XCTAssertNil(incompleteRecommendation.evidenceStrength)
    }

    func testAdoptDecoderSupportsLegacyFlatResultsAndExplicitPathTakesPrecedence() throws {
        let payload: [String: Any] = [
            "state": "legacy-state.json", "role": "general", "model": "org/legacy",
            "status": "complete", "message": "Reported message", "manager": "reported-manager",
        ]
        let legacy = WorkbenchAPI.adopt(from: payload)
        XCTAssertEqual(legacy, AdoptResult(
            state: "legacy-state.json", role: "general", model: "org/legacy", status: "complete",
            message: "Reported message", manager: "reported-manager"
        ))
        XCTAssertEqual(WorkbenchAPI.adopt(from: payload, statePath: "explicit-state.json").state, "explicit-state.json")
        let encodedLegacy = try JSONSerialization.data(withJSONObject: payload)
        XCTAssertEqual(try JSONDecoder().decode(AdoptResult.self, from: encodedLegacy), legacy)
        XCTAssertEqual(try JSONDecoder().decode(AdoptResult.self, from: JSONEncoder().encode(legacy)), legacy)
    }

    func testScanRunsFixtureAgentAndPreservesReportedBytes() async throws {
        let payload = try fixture(named: "convert-scan-valid")
        let agent = try FixtureAgent(scanPayload: payload)
        defer { agent.remove() }

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        let result = try await api.scan(
            ggufRoots: ["/fixtures/gguf"], mlxRoots: [], signatures: true
        )

        XCTAssertEqual(result.models[1].bytes, 29_047_084_448)
        XCTAssertEqual(result.totals.bytes, 29_950_538_400)
    }

    func testFleetRenderSendsAssignmentsAndPortMap() async throws {
        let agent = try FixtureAgent(fleetMode: ())
        defer { agent.remove() }
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        let assignments = [(role: "coding", repo: "pub/coder", port: 8766)]

        let render = try await api.fleetRender(path: "/tmp/router.yaml", assignments: assignments)
        XCTAssertEqual(render["config"] as? String, "rendered")

        let preview = try await api.fleetApplyPreview(path: "/tmp/router.yaml", assignments: assignments)
        let previewData = try XCTUnwrap(preview["preview"] as? [String: Any])
        XCTAssertEqual(previewData["preview_hash"] as? String, "fleet-hash")

        let applied = try await api.fleetApplyConfirm(
            path: "/tmp/router.yaml",
            assignments: assignments,
            previewHash: "fleet-hash"
        )
        let receipt = try XCTUnwrap(applied["receipt"] as? [String: Any])
        XCTAssertEqual(receipt["status"] as? String, "applied")
    }

    func testALongMediaCallDoesNotBlockOtherAgentCallsOnTheSameAPI() async throws {
        let marks = FileManager.default.temporaryDirectory.appendingPathComponent("api-blocking-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: marks, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: marks) }
        let started = marks.appendingPathComponent("started")
        let release = marks.appendingPathComponent("release")
        let progress = marks.appendingPathComponent("progress")
        let commandStarted = marks.appendingPathComponent("command-started")
        let agent = try FixtureAgent(blockingDescribeStarted: started, release: release, commandStarted: commandStarted, progress: progress)
        defer { agent.remove() }
        defer { try? Data().write(to: release) }
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)

        let description = Task {
            try await api.describe(path: "/m/vlm", prompt: "What?", image: "/i.png", video: nil, maxTokens: 16)
        }
        for _ in 0..<1000 where !FileManager.default.fileExists(atPath: started.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path), "the describe call reached the agent")

        let quickCall = Task {
            try Data("Awaiting serve status".utf8).write(to: progress)
            _ = try await api.raw(["serve", "status"])
            try Data("Serve status returned; awaiting health".utf8).write(to: progress)
            let health = await api.health()
            // The media fixture can finish successfully only after both calls return.
            // Its timeout bounds a serialized-actor regression, not subprocess speed.
            try Data().write(to: release)
            try Data("Quick calls returned and released media".utf8).write(to: progress)
            return health.ok
        }
        let healthy = try await quickCall.value
        let result = try await description.value

        XCTAssertTrue(healthy)
        XCTAssertEqual(result.text, "A red circle.", "the fixture captures the quick call's stage at timeout")
        XCTAssertEqual(result.generationTokens, 4)
    }

    func testABlockedWatchDiffDoesNotHoldServeStatus() async throws {
        let calls = AgentCallRecorder()
        let release = DispatchSemaphore(value: 0)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture/agent", receiptDirectory: "/fixture/receipts") { path, argv, isScout, timeout in
            calls.record(path: path, argv: argv, isScout: isScout, timeout: timeout)
            guard argv.first == "watch" else { return ["servers": []] }
            calls.mark(.started)
            _ = release.wait(timeout: .now() + 5)
            calls.mark(.finished)
            return ["findings": []]
        }
        defer { release.signal() }

        let watch = Task { try await api.raw(["watch", "diff", "--state-dir", "/fixture/watch"], isScout: true) }
        for _ in 0..<500 where !calls.has(.started) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(calls.has(.started), "watch diff reached the runner")

        let servers = try await api.serveStatus()
        XCTAssertFalse(calls.has(.finished), "serve status returned while watch diff was still blocked")
        XCTAssertTrue(servers.isEmpty)

        release.signal()
        let findings = try await watch.value
        XCTAssertNotNil(findings["findings"])
        XCTAssertEqual(calls.values.map(\.argv), [
            ["watch", "diff", "--state-dir", "/fixture/watch"],
            ["serve", "status", "--receipts-dir", "/fixture/receipts"],
        ])
        XCTAssertEqual(calls.values.map(\.isScout), [true, false])
        XCTAssertEqual(calls.values.map(\.timeout), [nil, nil])
        XCTAssertEqual(Set(calls.values.map(\.path)), ["/fixture/agent"])
    }

    func testConfiguredScanMatchesFilesystemBytesWhenEnabled() async throws {
#if !MLX_WORKBENCH_LIVE_SCAN
        throw XCTSkip("run make test-swift-live-scan to validate the configured local inventory")
#else

        var environment = ProcessInfo.processInfo.environment
        environment["XCTestConfigurationFilePath"] = nil
        let config = ConfigModule(pathOverride: ConfigModule().configPath(environment: environment)).load()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: config.mlxAgentPath)
        let result = try await api.scan(
            ggufRoots: ConfigModule().scanRoots(value: config, home: URL(fileURLWithPath: NSHomeDirectory())),
            mlxRoots: config.mlxRoots,
            signatures: config.signatures
        )
        if result.models.isEmpty {
            throw XCTSkip("no GGUF models exist in the configured scan roots")
        }

        let manager = FileManager.default
        var modelBytes: Int64 = 0
        for model in result.models {
            let attributes = try manager.attributesOfItem(atPath: model.path)
            let filesystemBytes = try XCTUnwrap(attributes[.size] as? NSNumber).int64Value
            XCTAssertGreaterThan(model.bytes, 0, model.path)
            XCTAssertEqual(model.bytes, filesystemBytes, model.path)
            modelBytes += model.bytes
        }
        XCTAssertEqual(result.totals.bytes, modelBytes)
#endif
    }

    func testMediaWorkerPreservesAgentFailure() async throws {
        let agent = try FixtureAgent(failingMedia: ())
        defer { agent.remove() }
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        do {
            _ = try await api.describe(path: "/m/vlm", prompt: "What?", image: "/i.png", video: nil, maxTokens: 16)
            XCTFail("Expected the agent failure to propagate")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, "fixture_media_failure")
            XCTAssertEqual(error.message, "Media failed")
        }
    }

    func testServeStartDuplicateRefusalNamesExistingEndpoint() async throws {
        func service(_ origin: String) -> [String: Any] {
            ["origin": origin, "api_base": origin + "/v1", "service_id": String(repeating: "ab12", count: 16),
             "runtime": "mlx_lm", "state": "ready", "auth_required": true]
        }
        let agent = try FixtureAgent(duplicateServeRefusal: [service("http://127.0.0.1:18015"), service("http://203.0.113.5:18016")])
        defer { agent.remove() }
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        do {
            _ = try await api.serveStart(repo: "org/model", runtime: "auto", port: nil, previewHash: "h")
            XCTFail("Expected the duplicate refusal to propagate")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, "model_already_served")
            let text = error.errorDescription ?? ""
            XCTAssertTrue(text.contains("http://127.0.0.1:18015/v1 (mlx_lm, ready, API key required)"), text)
            XCTAssertFalse(text.contains("203.0.113.5"), "An endpoint outside loopback is never named: \(text)")
            XCTAssertTrue(text.contains("Check its state and use the compatible endpoint with your authorized key."), text)
        }
    }

    func testConvertPreviewUnwrapsPlanEnvelope() async throws {
        // mlx-agent ≥ 0.5.x wraps previews in {plan, requires_confirmation}.
        let agent = try FixtureAgent(
            convertPreviewPayload: [
                "plan": ["preview_hash": "hash-plan", "out": "/out"],
                "requires_confirmation": true,
            ]
        )
        defer { agent.remove() }

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        let result = try await api.convertPreview(ggufPath: "/m/a.gguf", qBits: 4, out: nil)

        XCTAssertEqual(result["preview_hash"] as? String, "hash-plan")
        XCTAssertEqual(result["out"] as? String, "/out")
    }

    func testIntakeCommandsSendExpectedArgv() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("argv-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        let agent = try FixtureAgent(recordingTo: record, payload: ["plan": ["preview_hash": "h"], "jobs": [],
            "schema_version": 1, "services": [], "capabilities": ["model_storage_admission": true]])
        defer { agent.remove() }
        let receipts = FileManager.default.temporaryDirectory.appendingPathComponent("receipts-\(UUID().uuidString)").path
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path, receiptDirectory: receipts)

        _ = try await api.backendInstallPreview(id: "mlx-audio")
        _ = try await api.backendInstallStart(id: "mlx-audio", previewHash: "h")
        let revision = String(repeating: "a", count: 40)
        let request = IntakeFetchRequest(source: "unsloth/Qwen3-8B-GGUF", revision: revision, file: "a.gguf", localDir: "/models/gguf/Qwen3-8B-GGUF")
        _ = try await api.intakeFetchPreview(request)
        _ = try await api.intakeFetchStart(request, previewHash: "h")
        _ = try await api.intakeStatus()
        _ = try await api.convertRepoPreview(repo: "openai/whisper-tiny", qBits: 4, out: "/out", hfCache: nil, backend: "mlx-audio")
        _ = try await api.convertRepoPreview(repo: "convaiinnovations/laya", qBits: 8, out: "/out", hfCache: nil,
                                             backend: "mlx-embeddings", modelType: "laya", subfolder: "multilingual")
        _ = try? await api.decide(path: "/m/laya-MLX-4bit", request: "/tmp/request.json")
        _ = try? await api.generate(path: "/m/qwen", out: "/tmp/a.png", request: ImageRequest(prompt: "a; b", size: 768, steps: 12, seed: 3))
        _ = try await api.intakeFetchPreview(IntakeFetchRequest(source: "convaiinnovations/laya", revision: "main", file: nil, localDir: nil, modelType: "laya"))
        _ = try await api.intakeFetchPreview(IntakeFetchRequest(source: "org/x-GGUF", revision: "main", file: "a.gguf", localDir: nil, modelType: "llama"))

        let lines = try String(contentsOf: record, encoding: .utf8).split(separator: "\n")
        let argv = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String]) }.filter { $0.prefix(2) != ["serve", "discover"] }
        XCTAssertEqual(argv[0], ["backend", "install", "mlx-audio", "--receipts-dir", receipts, "--json"])
        XCTAssertEqual(argv[1], ["backend", "install", "mlx-audio", "--confirm", "--preview-hash", "h", "--receipts-dir", receipts, "--json"])
        XCTAssertEqual(argv[2], ["intake", "fetch", "unsloth/Qwen3-8B-GGUF", "--revision", revision, "--file", "a.gguf", "--local-dir", "/models/gguf/Qwen3-8B-GGUF", "--receipts-dir", receipts, "--json"])
        XCTAssertEqual(argv[3].suffix(5), ["--confirm", "--preview-hash", "h", "--receipts-dir", receipts, "--json"].suffix(5))
        XCTAssertEqual(argv[4], ["intake", "status", "--receipts-dir", receipts, "--json"])
        XCTAssertTrue(argv[5].contains("--backend") && argv[5].contains("mlx-audio"))
        XCTAssertFalse(argv[5].contains("--model-type"))
        let modelType = try XCTUnwrap(argv[6].firstIndex(of: "--model-type"))
        XCTAssertEqual(argv[6][modelType + 1], "laya")
        let subfolder = try XCTUnwrap(argv[6].firstIndex(of: "--subfolder"))
        XCTAssertEqual(argv[6][subfolder + 1], "multilingual")
        XCTAssertEqual(Array(argv[7].prefix(6)), ["convert", "decide", "--path", "/m/laya-MLX-4bit", "--request", "/tmp/request.json"])
        XCTAssertEqual(Array(argv[8].prefix(16)), ["convert", "generate", "--path", "/m/qwen", "--prompt", "a; b", "--out", "/tmp/a.png",
                                                  "--width", "768", "--height", "768", "--steps", "12", "--seed", "3"])
        XCTAssertEqual(Array(argv[9].prefix(7)), ["intake", "fetch", "convaiinnovations/laya", "--revision", "main", "--model-type", "laya"])
        XCTAssertFalse(argv[10].contains("--model-type"), "a single-file download is not narrowed by type")
    }

    func testSpeechComparisonPassesTheRequestLanguageToTranscribe() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("argv-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        let agent = try FixtureAgent(recordingTo: record, payload: ["text": "The quick brown fox.", "seconds": 1, "audio_seconds": 3])
        defer { agent.remove() }
        let runner = LiveComparisonMediaRunner(api: WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path))
        let entry = ComparisonMediaFixtures.speechToTextSet.prompts[0]

        for language in [SpeechCanary.language, nil] {
            let output = try await runner.run(MediaRunRequest(
                mode: .speechToText, modelPath: "/m/whisper", entry: entry,
                inputURL: URL(fileURLWithPath: "/tmp/clip.wav"), outputURL: nil, maxTokens: 64, language: language
            ))
            XCTAssertEqual(output.text, "The quick brown fox.")
        }

        let lines = try String(contentsOf: record, encoding: .utf8).split(separator: "\n")
        let argv = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String]) }
        XCTAssertEqual(argv.count, 2)
        XCTAssertEqual(Array(argv[0].prefix(8)), ["convert", "transcribe", "--path", "/m/whisper", "--audio", "/tmp/clip.wav", "--language", "en"])
        XCTAssertEqual(Array(argv[1].prefix(6)), ["convert", "transcribe", "--path", "/m/whisper", "--audio", "/tmp/clip.wav"])
        XCTAssertFalse(argv[1].contains("--language"), "a user clip lets the model detect its language")
    }

    func testConvertPreviewAcceptsFlatLegacyShape() async throws {
        let agent = try FixtureAgent(
            convertPreviewPayload: ["preview_hash": "hash-flat", "out": "/out"]
        )
        defer { agent.remove() }

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        let result = try await api.convertPreview(ggufPath: "/m/a.gguf", qBits: 4, out: nil)

        XCTAssertEqual(result["preview_hash"] as? String, "hash-flat")
    }

    func testRunPrependsInterpreterDirectoryToPath() async throws {
        let agent = try FixtureAgent(pathProbe: true)
        defer { agent.remove() }

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        let result = try await api.raw(["probe"])

        let reported = try XCTUnwrap(result["process_path"] as? String)
        // Expect the interpreter the bridge actually resolves for this agent
        // path (env override → repo .venv → PATH), not a hard-coded python3.
        let resolvedPython = try XCTUnwrap(WorkbenchPython.preferredExecutable(
            repoRoot: WorkbenchPython.repoRoot(agentPath: agent.root.path)
        ))
        let expectedDir = resolvedPython.deletingLastPathComponent().path
        XCTAssertTrue(
            reported.hasPrefix(expectedDir + ":"),
            "agent PATH should start with the interpreter's directory; got \(reported)"
        )
    }

    func testLiveServeLifecycleUsesAutomaticDeclaredRuntime() async throws {
        let agent = try FixtureAgent(expectedServeRuntime: "auto")
        defer { agent.remove() }

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        let lifecycle = ServeLifecycle.live(api: api)
        let previewHash = try await lifecycle.preview("mlx-community/Qwen3-0.6B-4bit", 8766)
        try await lifecycle.start("mlx-community/Qwen3-0.6B-4bit", 8766, previewHash)

        XCTAssertEqual(previewHash, "serve-hash")
    }

    func testLiveServeLifecycleUsesExplicitReceiptDirectory() async throws {
        let receiptDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-live-receipts-\(UUID().uuidString)", isDirectory: true)
        let agent = try FixtureAgent(expectedReceiptDirectory: receiptDirectory.path)
        defer { agent.remove() }

        let api = WorkbenchAPI(
            cli: CLIProcess(),
            agentPath: agent.root.path,
            receiptDirectory: receiptDirectory.path
        )
        let lifecycle = ServeLifecycle.live(api: api)
        let previewHash = try await lifecycle.preview("mlx-community/Qwen3-0.6B-4bit", 8766)
        try await lifecycle.start("mlx-community/Qwen3-0.6B-4bit", 8766, previewHash)

        XCTAssertEqual(previewHash, "serve-hash")
    }

    /// Regression: without --receipts-dir the agent derives its receipts dir
    /// from the CWD, which for a GUI app is "/" → Errno 30 (read-only) and
    /// "Conversion could not be queued".
    func testConvertCommandsCarryExplicitReceiptDirectory() async throws {
        let receiptDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-convert-receipts-\(UUID().uuidString)", isDirectory: true)
        let agent = try FixtureAgent(expectedConvertReceiptDirectory: receiptDirectory.path)
        defer { agent.remove() }

        let api = WorkbenchAPI(
            cli: CLIProcess(),
            agentPath: agent.root.path,
            receiptDirectory: receiptDirectory.path
        )

        _ = try await api.convertPreview(ggufPath: "/models/a.gguf", qBits: 4, out: "/out")
        _ = try await api.convertStart(ggufPath: "/models/a.gguf", qBits: 4, out: "/models/out", previewHash: "h")
        _ = try await api.convertRepoStart(repo: "org/model", qBits: 4, out: nil, hfCache: nil, previewHash: "h")
        _ = try await api.convertStatus()
        _ = try await api.allJobs()
    }

    func testLocalModelPathServesViaPathFlag() async throws {
        let agent = try FixtureAgent(expectedModelFlag: "--path", expectedModelValue: "/models/mlx/qwen3-8b-mlx")
        defer { agent.remove() }

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        let lifecycle = ServeLifecycle.live(api: api)
        let previewHash = try await lifecycle.preview("/models/mlx/qwen3-8b-mlx", 8766)
        try await lifecycle.start("/models/mlx/qwen3-8b-mlx", 8766, previewHash)

        XCTAssertEqual(previewHash, "serve-hash")
    }

    func testHFCachePathServesExactSnapshotWithoutResolvingRepo() async throws {
        let cachePath = "/Users/x/.cache/huggingface/hub/models--mlx-community--Qwen3-0.6B-4bit/snapshots/abc123"
        let agent = try FixtureAgent(expectedModelFlag: "--path", expectedModelValue: cachePath)
        defer { agent.remove() }

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.root.path)
        let lifecycle = ServeLifecycle.live(api: api)
        let previewHash = try await lifecycle.preview(cachePath, 8766)
        try await lifecycle.start(cachePath, 8766, previewHash)

        XCTAssertEqual(previewHash, "serve-hash")
    }

    func testTimeoutStopsTheAgentProcessGroupIncludingItsBackend() throws {
        let pids = FileManager.default.temporaryDirectory.appendingPathComponent("agent-pids-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: pids) }
        let agent = try FixtureAgent(spawningBackendRecordingPIDsTo: pids)
        defer { agent.remove() }
        let registry = CLIProcessRegistry(notificationCenter: NotificationCenter(), terminationGrace: 0.5)
        let cli = CLIProcess(registry: registry, terminationGrace: 0.5)

        XCTAssertThrowsError(try cli.run(agentPath: agent.root.path, argv: ["convert", "video"], timeout: 4)) { error in
            XCTAssertEqual((error as? BridgeError)?.code, "skill_timeout")
        }

        let spawned = try XCTUnwrap(SpawnedAgent(contentsOf: pids), "the agent started its backend before the timeout")
        XCTAssertEqual(spawned.agentGroup, spawned.agent, "the agent leads its own process group")
        XCTAssertEqual(spawned.backendGroup, spawned.agent, "the backend stays in the agent's group")
        XCTAssertNotEqual(spawned.agentGroup, getpgrp(), "the agent is outside the app's group")
        XCTAssertTrue(processIsGone(spawned.agent), "the timed-out agent \(spawned.agent) is stopped")
        XCTAssertTrue(processIsGone(spawned.backend), "the SIGTERM-ignoring backend \(spawned.backend) is killed after the grace")
    }

    func testAppTerminationStopsLiveAgentProcessGroups() throws {
        let pids = FileManager.default.temporaryDirectory.appendingPathComponent("agent-pids-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: pids) }
        let agent = try FixtureAgent(spawningBackendRecordingPIDsTo: pids)
        defer { agent.remove() }
        let center = NotificationCenter()
        let registry = CLIProcessRegistry(notificationCenter: center, terminationGrace: 0.5)
        let cli = CLIProcess(registry: registry, terminationGrace: 0.5)
        let path = agent.root.path
        let finished = DispatchSemaphore(value: 0)
        var failure: Error?
        Thread.detachNewThread {
            do {
                _ = try cli.run(agentPath: path, argv: ["convert", "video"], timeout: 120)
            } catch {
                failure = error
            }
            finished.signal()
        }

        var spawned: SpawnedAgent?
        for _ in 0..<500 where spawned == nil {
            spawned = SpawnedAgent(contentsOf: pids)
            if spawned == nil { usleep(20_000) }
        }
        let live = try XCTUnwrap(spawned, "the agent started its backend")
        XCTAssertEqual(kill(live.agent, 0), 0, "the agent is running before quit")
        XCTAssertEqual(kill(live.backend, 0), 0, "the backend is running before quit")

        center.post(name: NSApplication.willTerminateNotification, object: nil)

        XCTAssertTrue(processIsGone(live.agent), "quit stops the agent \(live.agent)")
        XCTAssertTrue(processIsGone(live.backend), "quit kills the SIGTERM-ignoring backend \(live.backend)")
        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success, "the in-flight call returns once its group is stopped")
        XCTAssertNotNil(failure, "a stopped agent call reports a failure")
    }

    func testAgentLaunchedAfterAppTerminationBeganIsStoppedAtOnce() throws {
        let pids = FileManager.default.temporaryDirectory.appendingPathComponent("agent-pids-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: pids) }
        let agent = try FixtureAgent(spawningBackendRecordingPIDsTo: pids)
        defer { agent.remove() }
        let center = NotificationCenter()
        let registry = CLIProcessRegistry(notificationCenter: center, terminationGrace: 0.5)
        let cli = CLIProcess(registry: registry, terminationGrace: 0.5)
        center.post(name: NSApplication.willTerminateNotification, object: nil)

        let started = Date()
        XCTAssertThrowsError(try cli.run(agentPath: agent.root.path, argv: ["convert", "video"], timeout: 60)) { error in
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 30, "the call ends with its stopped group, not at the timeout")
        if let spawned = SpawnedAgent(contentsOf: pids) {
            XCTAssertTrue(processIsGone(spawned.agent), "agent \(spawned.agent) is stopped")
            XCTAssertTrue(processIsGone(spawned.backend), "backend \(spawned.backend) is stopped")
        }
    }

    func testOversizedStdoutDrainsWithoutDeadlockAndThrowsOutputTooLarge() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-oversized-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import sys
        chunk = b"A" * (64 * 1024)
        for _ in range(144):  # 9 MiB > 8 MiB CLIProcess.maxOutputBytes
            sys.stdout.buffer.write(chunk)
        sys.stdout.buffer.flush()
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))

        let cli = CLIProcess()
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try cli.run(agentPath: root.path, argv: ["convert", "scan"], timeout: 10)) { error in
            guard case BridgeError.skillOutputTooLarge = error else {
                return XCTFail("Expected BridgeError.skillOutputTooLarge, got \(error)")
            }
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2.0, "oversized stdout must drain without hitting the timeout")
    }

    func testNonZeroExitAfterStartupJSONFailsWithStderrDiagnostics() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-nonzero-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json, sys
        print(json.dumps({"status": "ok", "data": {"state": "listening"}}), flush=True)
        sys.stderr.write("Sharing stopped: api_key=sk-frontdoor-secret\\n")
        sys.stderr.flush()
        sys.exit(2)
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))

        let cli = CLIProcess()
        for preserve in [false, true] {
            XCTAssertThrowsError(try cli.run(agentPath: root.path, argv: ["serve", "front-door"], timeout: 10, preserveEnvelope: preserve)) { error in
                guard case let BridgeError.remote(code, message, _) = error else {
                    return XCTFail("Expected BridgeError.remote, got \(error)")
                }
                XCTAssertEqual(code, "skill_failed")
                XCTAssertTrue(message.contains("Sharing stopped:"), "Expected stderr diagnostics, got: \(message)")
                XCTAssertFalse(message.contains("sk-frontdoor-secret"))
            }
        }
    }

    func testNoisyStdoutWithLeadingWarningLinesParsesValidEnvelope() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-noisy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)

        let singleLineScript = """
        import json
        print("WARNING: noisy deprecation {braces}")
        print(json.dumps({"event": "loading"}))
        print(json.dumps({"status": "ok", "data": {"mode": "single-line", "count": 3}}))
        print("trailing non-json log")
        """
        try Data(singleLineScript.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
        let cli = CLIProcess()
        let single = try cli.run(agentPath: root.path, argv: ["convert", "scan"], timeout: 10)
        XCTAssertEqual(single["mode"] as? String, "single-line")
        XCTAssertEqual(single["count"] as? Int, 3)

        let multiLineScript = """
        import json
        print("UserWarning: tokenizer fallback")
        print(json.dumps({"status": "ok", "data": {"mode": "multi-line", "count": 7}}, indent=2))
        """
        try Data(multiLineScript.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
        let multi = try cli.run(agentPath: root.path, argv: ["convert", "scan"], timeout: 10)
        XCTAssertEqual(multi["mode"] as? String, "multi-line")
        XCTAssertEqual(multi["count"] as? Int, 7)
    }

    func testAgentEnvironmentScrubsPythonPathAndForwardsAllowlist() throws {
        let constructed = CLIProcess.agentEnvironment(
            from: [
                "PATH": "/usr/bin:/bin",
                "HOME": "/Users/tester",
                "PYTHONPATH": "/evil/site-packages",
                "PYTHONHOME": "/evil/python",
                "VIRTUAL_ENV": "/evil/venv",
                "UNRELATED_SECRET": "must-not-leak",
                "HF_HOME": "/cache/hf",
                "HUGGINGFACE_HUB_CACHE": "/cache/hub",
                "XDG_STATE_HOME": "/state/xdg",
                "MLX_ENABLE_TF32": "0",
                "MLX_AGENT_HOME": "/agent/home",
                "SSL_CERT_FILE": "/etc/ssl/cert.pem",
                "REQUESTS_CA_BUNDLE": "/etc/ssl/ca.pem",
                "HTTP_PROXY": "http://127.0.0.1:8888",
                "HTTPS_PROXY": "http://127.0.0.1:8889",
                "NO_PROXY": "localhost,127.0.0.1",
                "ALL_PROXY": "socks5://127.0.0.1:1080",
                "LC_ALL": "en_US.UTF-8",
                "NO_COLOR": "1",
            ],
            pythonDirectory: "/app/.venv/bin"
        )
        XCTAssertNil(constructed["PYTHONPATH"])
        XCTAssertNil(constructed["PYTHONHOME"])
        XCTAssertNil(constructed["VIRTUAL_ENV"])
        XCTAssertNil(constructed["UNRELATED_SECRET"])
        XCTAssertEqual(constructed["PATH"], "/app/.venv/bin:/usr/bin:/bin")
        XCTAssertEqual(constructed["HOME"], "/Users/tester")
        XCTAssertEqual(constructed["HF_HOME"], "/cache/hf")
        XCTAssertEqual(constructed["HUGGINGFACE_HUB_CACHE"], "/cache/hub")
        XCTAssertEqual(constructed["XDG_STATE_HOME"], "/state/xdg")
        XCTAssertEqual(constructed["MLX_ENABLE_TF32"], "0")
        XCTAssertEqual(constructed["MLX_AGENT_HOME"], "/agent/home")
        XCTAssertEqual(constructed["SSL_CERT_FILE"], "/etc/ssl/cert.pem")
        XCTAssertEqual(constructed["REQUESTS_CA_BUNDLE"], "/etc/ssl/ca.pem")
        XCTAssertEqual(constructed["HTTP_PROXY"], "http://127.0.0.1:8888")
        XCTAssertEqual(constructed["HTTPS_PROXY"], "http://127.0.0.1:8889")
        XCTAssertEqual(constructed["NO_PROXY"], "localhost,127.0.0.1")
        XCTAssertEqual(constructed["ALL_PROXY"], "socks5://127.0.0.1:1080")
        XCTAssertEqual(constructed["LC_ALL"], "en_US.UTF-8")
        XCTAssertEqual(constructed["NO_COLOR"], "1")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-env-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json, os
        print(json.dumps({"status": "ok", "data": {"keys": sorted(os.environ.keys())}}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))

        let previousPythonPath = ProcessInfo.processInfo.environment["PYTHONPATH"]
        let previousVirtualEnv = ProcessInfo.processInfo.environment["VIRTUAL_ENV"]
        let previousSecret = ProcessInfo.processInfo.environment["UNLISTED_PARENT_SECRET"]
        setenv("PYTHONPATH", "/tmp/poisoned-pythonpath", 1)
        setenv("VIRTUAL_ENV", "/tmp/poisoned-venv", 1)
        setenv("UNLISTED_PARENT_SECRET", "do-not-forward", 1)
        defer {
            if let previousPythonPath { setenv("PYTHONPATH", previousPythonPath, 1) } else { unsetenv("PYTHONPATH") }
            if let previousVirtualEnv { setenv("VIRTUAL_ENV", previousVirtualEnv, 1) } else { unsetenv("VIRTUAL_ENV") }
            if let previousSecret { setenv("UNLISTED_PARENT_SECRET", previousSecret, 1) } else { unsetenv("UNLISTED_PARENT_SECRET") }
        }

        let data = try CLIProcess().run(agentPath: root.path, argv: ["probe"], timeout: 10)
        let keys = try XCTUnwrap(data["keys"] as? [String])
        XCTAssertFalse(keys.contains("PYTHONPATH"))
        XCTAssertFalse(keys.contains("PYTHONHOME"))
        XCTAssertFalse(keys.contains("VIRTUAL_ENV"))
        XCTAssertFalse(keys.contains("UNLISTED_PARENT_SECRET"))
    }

    /// True once `pid` no longer exists (exited and reaped), polling up to `seconds`.
    private func processIsGone(_ pid: pid_t, within seconds: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            usleep(20_000)
        } while Date() < deadline
        return false
    }

    private func fixture(named name: String) throws -> [String: Any] {
        // Shared contract fixtures live at the repo root so the Python
        // suite consumes the same files; see tests/fixtures/README.md.
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // mlx-macTests
            .deletingLastPathComponent()  // mlx-mac
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("tests", isDirectory: true)
            .appendingPathComponent("fixtures", isDirectory: true)
        let url = directory.appendingPathComponent(name).appendingPathExtension("json")
        let data = try Data(contentsOf: url)
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }
}

/// Agent invocations and blocked-call stages seen by an injected runner.
private final class AgentCallRecorder: @unchecked Sendable {
    enum Stage { case started, finished }
    struct Call { let path: String; let argv: [String]; let isScout: Bool; let timeout: TimeInterval? }

    private let lock = NSLock()
    private var calls: [Call] = []
    private var stages: Set<Stage> = []

    var values: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func record(path: String, argv: [String], isScout: Bool, timeout: TimeInterval?) {
        lock.lock()
        calls.append(Call(path: path, argv: argv, isScout: isScout, timeout: timeout))
        lock.unlock()
    }

    func mark(_ stage: Stage) {
        lock.lock()
        stages.insert(stage)
        lock.unlock()
    }

    func has(_ stage: Stage) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stages.contains(stage)
    }
}

/// The engine's duplication policy: reads return the saved allowlist, selections resolve and sort, only `--confirm` saves.
private final class DuplicationPolicyFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var saved: [String]
    private var seen: [[String]] = []

    init(saved: [String] = []) { self.saved = saved }

    var allowlist: [String] { lock.lock(); defer { lock.unlock() }; return saved }
    var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return seen }

    /// Another process replaces the policy.
    func replace(_ models: [String]) { lock.lock(); saved = models; lock.unlock() }

    func call(_ argv: [String]) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        seen.append(argv)
        guard Array(argv.prefix(2)) == ["serve", "duplication-policy"] else { throw BridgeError.skillOutputUnreadable }
        let options = Array(argv.dropFirst(2))
        guard options.contains("--allow-model") || options.contains("--clear") else {
            return ["schema_version": 1, "duplicate_model_allowlist": saved]
        }
        let selected = options.indices.filter { options[$0] == "--allow-model" }.map { options[$0 + 1] }
        let resolved = Set(selected.map { $0.replacingOccurrences(of: "/link/", with: "/models/") }).sorted()
        guard options.contains("--confirm") else {
            return ["schema_version": 1, "duplicate_model_allowlist": resolved, "status": "preview"]
        }
        saved = resolved
        return ["schema_version": 1, "duplicate_model_allowlist": resolved]
    }
}

/// Process identities the backend-spawning fixture agent records.
private struct SpawnedAgent {
    let agent: pid_t
    let agentGroup: pid_t
    let backend: pid_t
    let backendGroup: pid_t

    init?(contentsOf url: URL) {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Int],
              let agent = object["agent"], let agentGroup = object["agent_group"],
              let backend = object["backend"], let backendGroup = object["backend_group"] else {
            return nil
        }
        self.agent = pid_t(agent)
        self.agentGroup = pid_t(agentGroup)
        self.backend = pid_t(backend)
        self.backendGroup = pid_t(backendGroup)
    }
}

private final class FixtureAgent {
    let root: URL

    private init() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-fixture-agent-\(UUID().uuidString)", isDirectory: true)
    }

    convenience init(scanPayload: [String: Any]) throws {
        self.init()
        try write(scriptAssertion: "\"convert\" in sys.argv and \"scan\" in sys.argv", payload: scanPayload)
    }

    convenience init(adoptionState statePath: URL, recordingTo recordPath: URL) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        import os
        import sys

        args = sys.argv[1:]
        assert args[0] == "adopt" and args[1] in ("start", "status")
        state_path = args[args.index("--state") + 1]
        assert state_path == \(String(reflecting: statePath.path))
        assert os.path.isabs(state_path)
        assert os.path.isdir(os.path.dirname(state_path))
        if args[1] == "start":
            assert not os.path.exists(state_path)
            assert args[args.index("--role") + 1] == "coding"
            assert "--fast" in args and "--offline" in args
            state = {
                "workflow_id": "fixture-adoption-workflow", "status": "complete", "phase": "complete",
                "request": {"roles": ["coding"]},
                "recommendations": [{"repo": "org/coder", "evidence_strength": "heuristic_only"}],
            }
            with open(state_path, "w") as handle:
                json.dump(state, handle)
        else:
            assert "--role" not in args and "--fast" not in args and "--offline" not in args
            with open(state_path) as handle:
                state = json.load(handle)
        with open(\(String(reflecting: recordPath.path)), "a") as handle:
            handle.write(json.dumps(args) + "\\n")
        print(json.dumps({"status": "ok", "data": {"state": state}}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    /// Appends each invocation's argv (JSON) to `recordPath` and returns `payload`.
    convenience init(recordingTo recordPath: URL, payload: [String: Any]) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let body = String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8) ?? "{}"
        let literal = String(data: try JSONSerialization.data(withJSONObject: body, options: [.fragmentsAllowed]), encoding: .utf8) ?? "\"{}\""
        let script = """
        import json
        import sys

        with open(\(String(reflecting: recordPath.path)), "a") as handle:
            handle.write(json.dumps(sys.argv[1:]) + "\\n")
        print(json.dumps({"status": "ok", "data": json.loads(\(literal))}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    convenience init(envelope: [String: Any]) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let body = String(data: try JSONSerialization.data(withJSONObject: envelope), encoding: .utf8) ?? "{}"
        let script = "import json\nprint(json.dumps(\(body)))\n"
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    /// `describe` marks `started`, then waits (up to a minute) for `release` to exist; every other call answers at once.
    convenience init(blockingDescribeStarted started: URL, release: URL, commandStarted: URL, progress: URL) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        import os
        import sys
        import time

        data = {}
        if "describe" in sys.argv:
            open(\(String(reflecting: started.path)), "w").close()
            deadline = time.time() + 60
            while not os.path.exists(\(String(reflecting: release.path))) and time.time() < deadline:
                time.sleep(0.02)
            released = os.path.exists(\(String(reflecting: release.path)))
            text = "A red circle."
            if not released:
                try:
                    with open(\(String(reflecting: progress.path))) as handle:
                        stage = handle.read()
                except FileNotFoundError:
                    stage = "quick task not started"
                reached = os.path.exists(\(String(reflecting: commandStarted.path)))
                text = "Media gate timed out: " + stage + "; serve status reached agent: " + str(reached)
            data = {"text": text, "generation_tokens": 4}
        else:
            open(\(String(reflecting: commandStarted.path)), "w").close()
        print(json.dumps({"status": "ok", "data": data}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    /// Starts a backend stand-in that ignores SIGTERM and sleeps (as a media
    /// call's backend Python would run), records both pids and process groups
    /// to `pidsPath`, then sleeps without answering.
    convenience init(spawningBackendRecordingPIDsTo pidsPath: URL) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        import os
        import subprocess
        import time

        backend = subprocess.Popen(["/bin/sh", "-c", "trap '' TERM; exec sleep 600"])
        pids = {
            "agent": os.getpid(),
            "agent_group": os.getpgid(0),
            "backend": backend.pid,
            "backend_group": os.getpgid(backend.pid),
        }
        staging = \(String(reflecting: pidsPath.path)) + ".tmp"
        with open(staging, "w") as handle:
            json.dump(pids, handle)
        os.replace(staging, \(String(reflecting: pidsPath.path)))
        time.sleep(600)
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    convenience init(failingMedia: Void) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        print(json.dumps({"status": "error", "error": {"code": "fixture_media_failure", "message": "Media failed"}}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    /// Answers every call with the engine's duplicate-endpoint refusal envelope and exit status 2.
    convenience init(duplicateServeRefusal services: [[String: Any]]) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let envelope: [String: Any] = [
            "operation": "serve-start",
            "status": "error",
            "data": ["existing_services": services],
            "warnings": [] as [Any],
            "error": [
                "code": "model_already_served",
                "message": "This model already has a service.",
                "remediation": "Check its state and use the compatible endpoint with your authorized key.",
                "retryable": false,
            ] as [String: Any],
            "schema_version": "1.0",
            "generated_at": "2026-01-01T00:00:00+00:00",
        ]
        let encoded = try JSONSerialization.data(withJSONObject: envelope).base64EncodedString()
        let script = """
        import base64
        import sys

        print(base64.b64decode("\(encoded)").decode("utf-8"))
        sys.exit(2)
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    convenience init(convertPreviewPayload: [String: Any]) throws {
        self.init()
        try write(scriptAssertion: "\"convert\" in sys.argv and \"start\" in sys.argv and \"--confirm\" not in sys.argv", payload: convertPreviewPayload)
    }

    /// Emits the child process PATH in the payload, for the PATH-prepend test.
    convenience init(pathProbe: Bool) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        import os
        print(json.dumps({"status": "ok", "data": {"process_path": os.environ.get("PATH", "")}}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    convenience init(expectedServeRuntime: String) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        import sys

        runtime_index = sys.argv.index("--runtime") + 1
        assert "serve" in sys.argv and "start" in sys.argv
        assert sys.argv[runtime_index] == "\(expectedServeRuntime)"
        if "--confirm" in sys.argv:
            data = {}
        else:
            data = {"plan": {"preview_hash": "serve-hash"}}
        print(json.dumps({"status": "ok", "data": data}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    convenience init(expectedReceiptDirectory: String) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        import sys

        receipts_index = sys.argv.index("--receipts-dir") + 1
        assert "serve" in sys.argv and "start" in sys.argv
        assert sys.argv[receipts_index] == "\(expectedReceiptDirectory)"
        if "--confirm" in sys.argv:
            data = {}
        else:
            data = {"plan": {"preview_hash": "serve-hash"}}
        print(json.dumps({"status": "ok", "data": data}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    /// Asserts every convert invocation (start with/without --confirm, and
    /// status) carries --receipts-dir pointing at the expected directory.
    convenience init(expectedConvertReceiptDirectory: String) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        import sys

        assert sys.argv[1] == "convert"
        if "status" in sys.argv:
            receipts_index = sys.argv.index("--receipts-dir") + 1
            assert sys.argv[receipts_index] == "\(expectedConvertReceiptDirectory)"
            data = {"jobs": []}
        else:
            assert "start" in sys.argv
            if "--confirm" in sys.argv:
                receipts_index = sys.argv.index("--receipts-dir") + 1
                assert sys.argv[receipts_index] == "\(expectedConvertReceiptDirectory)"
                data = {}
            else:
                data = {"plan": {"preview_hash": "convert-hash"}}
        print(json.dumps({"status": "ok", "data": data}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    convenience init(expectedModelFlag: String, expectedModelValue: String) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        import sys

        assert "serve" in sys.argv and "start" in sys.argv
        assert "--repo" not in sys.argv or "\(expectedModelFlag)" == "--repo"
        assert "--path" not in sys.argv or "\(expectedModelFlag)" == "--path"
        flag_index = sys.argv.index("\(expectedModelFlag)") + 1
        assert sys.argv[flag_index] == "\(expectedModelValue)"
        if "--confirm" in sys.argv:
            data = {}
        else:
            data = {"plan": {"preview_hash": "serve-hash"}}
        print(json.dumps({"status": "ok", "data": data}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    /// Fleet fixture: asserts the argv contract (assignments, port-map,
    /// allow-missing, confirm discipline) and answers per subcommand.
    convenience init(fleetMode: Void) throws {
        self.init()
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let script = """
        import json
        import sys

        assert "fleet" in sys.argv and "--json" in sys.argv
        assert "--assign" in sys.argv and "coding=pub/coder" in sys.argv
        assert "--port-map" in sys.argv and "coding=8766" in sys.argv
        assert "--allow-missing" in sys.argv
        if "render" in sys.argv:
            data = {"config": "rendered"}
        elif "--confirm" in sys.argv:
            assert "--preview-hash" in sys.argv and "fleet-hash" in sys.argv
            data = {"receipt": {"status": "applied"}}
        else:
            data = {"preview": {"preview_hash": "fleet-hash", "diff": "diff-text"}}
        print(json.dumps({"status": "ok", "data": data}))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    private func write(scriptAssertion: String, payload: [String: Any]) throws {
        let scripts = root.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let envelope: [String: Any] = [
            "status": "ok",
            "data": payload,
        ]
        let encoded = try JSONSerialization.data(withJSONObject: envelope).base64EncodedString()
        let script = """
        import base64
        import sys

        assert \(scriptAssertion) and "--json" in sys.argv
        print(base64.b64decode("\(encoded)").decode("utf-8"))
        """
        try Data(script.utf8).write(to: scripts.appendingPathComponent("mlx-agent"))
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class TailnetStopFixture: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var shareID: String?
    private var stopped = false
    func call(_ argv: [String]) throws -> [String: Any] {
        if argv.contains("--confirm") {
            lock.lock(); shareID = argv[argv.firstIndex(of: "--share-id")! + 1]; lock.unlock()
            _ = release.wait(timeout: .now() + 10)
            return ["state": "off"]
        }
        if argv.contains("stop") {
            lock.lock(); stopped = true; lock.unlock()
            release.signal()
            Thread.sleep(forTimeInterval: 0.2)
            return ["state": "off"]
        }
        if argv.contains("status") {
            lock.lock(); let id = shareID; let isStopped = stopped; lock.unlock()
            if let id, !isStopped {
                return ["state": "sharing", "endpoint_port": 9000, "https_port": 8443, "share_id": id,
                        "api_base": "https://node:8443/v1", "model_id": "model"]
            }
            return ["state": "off"]
        }
        return ["state": "ready", "endpoint_port": 9000, "https_port": 8443, "preview_hash": "hash", "api_base": "https://node:8443/v1", "model_id": "model"]
    }
}
