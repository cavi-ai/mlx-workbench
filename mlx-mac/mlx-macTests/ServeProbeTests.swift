import Foundation
import Network
import XCTest

@testable import mlx_workbench

final class ServeProbeTests: XCTestCase {
    func testStatusParserPreservesUsageAndDefaultsIndependentlyOfAdapterFields() throws {
        let usage: [String: Any] = ["schema": 1, "scope": "gateway-process", "started_at": "2026-11-11T12:00:00Z",
            "captured_at": "2026-11-11T12:04:00Z", "requests": 4, "completed_requests": 3,
            "failed_requests": 1, "measured_requests": 2, "input_tokens": 1200, "output_tokens": 480]
        let row: [String: Any] = ["repo": "org/text", "runtime": "mlx_lm", "port": 8766, "pid": 123,
            "state": "running", "adapter_path": 42, "inference_telemetry": usage,
            "request_defaults": ["temperature": 0.0, "top_p": 0.8]]
        let server = try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [row]])?.first)
        let telemetry = try XCTUnwrap(ServingTelemetry(raw: server.inferenceTelemetry))
        XCTAssertEqual(telemetry.inputTokens, 1200)
        XCTAssertEqual(telemetry.outputTokens, 480)
        XCTAssertEqual(telemetry.measuredRequests, 2)
        XCTAssertTrue(ServingRequestDefaults.matches(server.requestDefaults, options: .init(temperature: 0, topP: 0.8)))
        XCTAssertFalse(ServingRequestDefaults.matches(server.requestDefaults, options: .init(temperature: 0.7, topP: 0.8)))
        XCTAssertNil(server.adapterPath)
    }

    func testGatewayDefaultsPersistAndBindPreviewAndStatus() async throws {
        let defaults = LocalInferenceOptions(systemPrompt: "Explain 'why'\n$HOME stays literal", temperature: 0, topP: 0.8,
                                             topK: 40, minP: 0.05, repetitionPenalty: 1.1,
                                             presencePenalty: 0.2, frequencyPenalty: -0.1, seed: 42)
        let saved = try JSONDecoder().decode(LocalInferenceOptions.self, from: JSONEncoder().encode(defaults))
        XCTAssertEqual(saved, defaults)
        XCTAssertEqual(try JSONDecoder().decode(LocalInferenceOptions.self, from: Data("{}".utf8)), .init())
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, args, _, _ in
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--system-prompt")) + 1], defaults.systemPrompt)
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--default-temperature")) + 1], "0.0")
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--default-top-p")) + 1], "0.8")
            for (flag, expected) in [("top-k", "40"), ("min-p", "0.05"), ("repetition-penalty", "1.1"),
                                     ("presence-penalty", "0.2"), ("frequency-penalty", "-0.1"), ("seed", "42")] {
                XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--default-\(flag)")) + 1], expected)
            }
            return ["plan": ["runtime": "mlx_lm", "preview_hash": "reviewed", "request_defaults": [
                "system_prompt": defaults.systemPrompt, "temperature": 0.0, "top_p": 0.8, "top_k": 40,
                "min_p": 0.05, "repetition_penalty": 1.1, "presence_penalty": 0.2, "frequency_penalty": -0.1, "seed": 42
            ]]]
        })
        _ = try await api.servePreview(repo: "/Models/text", runtime: "auto", port: 8766, jit: true, requestDefaults: defaults)
        let lifecycle = ServeLifecycle.live(api: api, acceleration: defaults)
        _ = try await XCTUnwrap(lifecycle.jitPreview)("/Models/text", 8766, .automatic)
        try await XCTUnwrap(lifecycle.jitStart)("/Models/text", 8766, "reviewed", .automatic)
        var slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/Models/text", loadOnRequest: true)
        slot.acceleration = defaults
        let login = try await api.loginItemPlan(slot: slot, fleetURL: URL(fileURLWithPath: "/state/fleet.json"))
        XCTAssertTrue(login.arguments.contains(defaults.systemPrompt))
        let missing = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, _, _, _ in ["plan": ["runtime": "mlx_lm", "preview_hash": "reviewed"]] })
        do { _ = try await missing.servePreview(repo: "/Models/text", runtime: "auto", port: 8766, jit: true, requestDefaults: defaults); XCTFail("Missing defaults must not be accepted") } catch { }
        let summary: LabValue = .object(["temperature": .number(0), "top_p": .number(0.8)])
        XCTAssertTrue(ServingRequestDefaults.matches(summary, options: .init(temperature: 0, topP: 0.8)))
        XCTAssertFalse(ServingRequestDefaults.matches(summary, options: defaults))
        XCTAssertFalse(ServingRequestDefaults.matches(nil, options: defaults))
        XCTAssertNotNil(LocalInferenceOptions(temperature: .nan).validationError)
        XCTAssertNotNil(LocalInferenceOptions(topP: 1.1).validationError)
        XCTAssertNotNil(LocalInferenceOptions(systemPrompt: String(repeating: "é", count: 4097)).validationError)
        XCTAssertEqual(ServingInferenceContext(runtime: "tasks").normalized(defaults), .init())
    }

    func testGatewayDefaultsRejectFractionalAndOutOfRangeIntegers() {
        let options = LocalInferenceOptions(topK: 40, seed: 42)
        XCTAssertTrue(ServingRequestDefaults.matches(.object(["top_k": .integer(40), "seed": .integer(42)]), options: options))
        XCTAssertFalse(ServingRequestDefaults.matches(.object(["top_k": .number(40.5), "seed": .integer(42)]), options: options))
        XCTAssertFalse(ServingRequestDefaults.matches(.object(["top_k": .integer(40), "seed": .number(1e30)]), options: options))
    }

    func testServingListHidesIdleCatalogAndStoppedReceiptsButKeepsReachableGateways() {
        func service(_ id: String, residency: ServingResidency, server: ServerInfo? = nil, stale: Bool = false) -> ServingRow {
            .service(ServingServiceObservation(id: id, sourceID: "fixture", providerName: "Local host", modelID: id, modelPath: nil, baseURL: "http://127.0.0.1:8766/v1", runtime: nil, residency: residency, isLocal: true, isWorkbenchManaged: false, modelProcessID: nil, reportedMemoryBytes: nil, server: server, host: nil, hostedModel: nil, capturedAt: Date(), stale: stale))
        }
        let gateway = ServerInfo(repo: "gateway", runtime: "mlx_lm", port: 8766, pid: 1, state: "running", jit: true, modelState: "unloaded")
        let stopped = ServerInfo(repo: "old", runtime: "mlx_lm", port: 8767, pid: 2, state: "stopped")
        let rows = [service("loaded", residency: .loaded), service("catalog", residency: .unloaded), service("unknown", residency: .unknown), service("gateway", residency: .unloaded, server: gateway), service("old", residency: .unknown, server: stopped), service("__inventory__", residency: .unknown), service("stale", residency: .loaded, stale: true)]
        XCTAssertEqual(ServingWorkspacePresentation.rows(rows, includeAvailable: false).map(\.id), ["service-loaded", "service-gateway"])
        XCTAssertEqual(ServingWorkspacePresentation.rows(rows, includeAvailable: true).count, 5)
        XCTAssertTrue(ServingWorkspacePresentation.isRunning(rows[3]))
        XCTAssertFalse(ServingWorkspacePresentation.isRunning(rows[2]))
        XCTAssertFalse(ServingWorkspacePresentation.isRunning(rows[4]))
        XCTAssertFalse(ServingWorkspacePresentation.isRunning(rows[6]))
    }

    func testNormalProbeCleanupUsesStartReceiptEvenWithoutAHistoryCallback() async throws {
        let recorded = ComparisonServerReceipt(port: 9090, pid: 123, modelIdentity: "/Models/text",
                                               previewHash: "reviewed", startedAt: "receipt-time", processStartedAt: "process-time")
        let lifecycle = ServeLifecycle(
            preview: { _, _ in recorded.previewHash },
            start: { _, _, _ in XCTFail("Expected receipt-aware start") },
            stop: { _ in XCTFail("Port-only stop could stop a different server") },
            startWithReceipt: { _, _, _ in recorded },
            stopWithReceipt: { receipt in
                XCTAssertEqual(receipt, recorded)
                throw WorkflowEvidenceError.invalid("The process on this port changed.")
            })
        let probe = ServeProbe(lifecycle: lifecycle, prober: StubProber(ready: true) { _ in throw URLError(.badServerResponse) },
                               pickPort: { 9090 })
        do {
            _ = try await probe.run(modelPath: recorded.modelIdentity, prompts: [])
            XCTFail("The replacement must leave cleanup unconfirmed")
        } catch ServeProbeError.stopFailed(_, let port, let partial) {
            XCTAssertEqual(port, recorded.port)
            XCTAssertEqual(partial?.ownedServer, recorded)
        }
    }

    func testTelemetryKeepsUnknownSeparateFromZeroAndRejectsInvalidScope() throws {
        var raw: [String: Any] = ["schema": 1, "scope": "gateway-process", "started_at": "2026-11-11T12:00:00Z", "captured_at": "2026-11-11T12:01:00Z", "requests": 0, "completed_requests": 0, "failed_requests": 0, "measured_requests": 0]
        func decode() throws -> ServingTelemetry? {
            ServingTelemetry(raw: try JSONDecoder().decode(LabValue.self, from: JSONSerialization.data(withJSONObject: raw)))
        }
        XCTAssertNil(try XCTUnwrap(decode()).inputTokens)
        raw["requests"] = 2; raw["completed_requests"] = 1; raw["measured_requests"] = 1
        raw["input_tokens"] = 0; raw["output_tokens"] = 0
        XCTAssertEqual(try XCTUnwrap(decode()).outputTokens, 0)
        raw["measured_requests"] = 2
        XCTAssertNil(try decode())
        raw["measured_requests"] = 1; raw["scope"] = "all-processes"
        XCTAssertNil(try decode())
    }

    func testMonitorListsSettingsADiscoveredServerReports() throws {
        let row: [String: Any] = ["repo": "/Models/flash", "runtime": "splash", "port": 8095, "pid": 34790, "state": "running",
            "jit": true, "api_key_sha256": String(repeating: "a", count: 64), "request_defaults": ["temperature": 0.6],
            "memory_policy": ["idle_timeout_seconds": 300, "keep_loaded": false, "minimum_headroom_gb": 16.0]]
        let server = try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [row]])?.first)
        let fields = Dictionary(uniqueKeysWithValues: MonitorSettings.reported(server).map { ($0.label, $0.value) })
        XCTAssertEqual(fields["Runtime"], "Splash")
        XCTAssertEqual(fields["Load on request"], "On")
        XCTAssertEqual(fields["Residency"], "Unload after 5 minutes idle")
        XCTAssertEqual(fields["Reserve"], "16 GB")
        XCTAssertEqual(fields["Temperature"], "0.60")
        XCTAssertEqual(fields["Top-p"], "Model default")
        XCTAssertEqual(fields["API key"], "Required")

        let embedding = try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [["repo": "/Models/embed", "runtime": "tasks", "port": 8091,
            "pid": 34660, "state": "running", "jit": true, "task_kinds": ["embedding"]]]])?.first)
        let labels = MonitorSettings.reported(embedding).map(\.label)
        XCTAssertEqual(MonitorSettings.reported(embedding).first { $0.label == "Tasks" }?.value, "Embedding")
        XCTAssertFalse(labels.contains("Temperature"))
        XCTAssertEqual(MonitorSettings.reported(embedding).last?.value, "Not required")
    }

    func testTelemetryReadsGatewayStageTimingAsResponseShares() throws {
        var last: [String: Any] = ["completed_at": "2026-11-11T12:01:00Z", "outcome": "completed", "input_tokens": 100,
            "output_tokens": 9, "response_seconds": 9.0, "output_tokens_per_second": 1.0, "wait_seconds": 3.0,
            "first_token_seconds": 5.0, "prompt_tokens_per_second": 20.0, "decode_tokens_per_second": 2.0]
        func decode() throws -> ServingTelemetry? {
            let raw: [String: Any] = ["schema": 1, "scope": "gateway-process", "started_at": "2026-11-11T12:00:00Z",
                "captured_at": "2026-11-11T12:02:00Z", "requests": 1, "completed_requests": 1, "failed_requests": 0,
                "measured_requests": 1, "input_tokens": 100, "output_tokens": 9, "last_request": last]
            return ServingTelemetry(raw: try JSONDecoder().decode(LabValue.self, from: JSONSerialization.data(withJSONObject: raw)))
        }
        let request = try XCTUnwrap(try XCTUnwrap(decode()).lastRequest)
        XCTAssertEqual(request.promptTokensPerSecond, 20)
        XCTAssertEqual(request.decodeTokensPerSecond, 2)
        let stages = try XCTUnwrap(request.stages)
        XCTAssertEqual(stages.wait, 3.0 / 9, accuracy: 1e-9)
        XCTAssertEqual(stages.prompt, 2.0 / 9, accuracy: 1e-9)
        XCTAssertEqual(stages.decode, 4.0 / 9, accuracy: 1e-9)
        last["first_token_seconds"] = 12.0
        XCTAssertNil(try XCTUnwrap(try XCTUnwrap(decode()).lastRequest).stages)
        last["decode_tokens_per_second"] = -1.0
        XCTAssertNil(try decode())
    }

    func testClientSetupUsesTheExactEndpointAndRequiredProtocol() throws {
        var server = ServerInfo(repo: "org/model's-name", runtime: "mlx_lm", port: 8767, pid: 1, state: "running", logPath: nil, startedAt: nil, receipt: "r", jit: true)
        for client in ServingClient.allCases {
            let setup = try XCTUnwrap(client.setup(server: server))
            XCTAssertTrue(setup.contains("127.0.0.1:8767"))
            XCTAssertFalse(setup.contains("8766"))
        }
        XCTAssertTrue(try XCTUnwrap(ServingClient.codex.setup(server: server)).contains("responses"))
        XCTAssertTrue(try XCTUnwrap(ServingClient.claude.setup(server: server)).contains("'\\''"))
        server = ServerInfo(repo: "org/text", runtime: "mlx_lm", port: 8767, pid: 1, state: "running", logPath: nil, startedAt: nil, receipt: "r")
        XCTAssertNil(ServingClient.codex.setup(server: server))
        XCTAssertNil(ServingClient.claude.setup(server: server))
        XCTAssertNotNil(ServingClient.hermes.setup(server: server))
    }

    func testStrataInferenceDefaultsKeepVerifiedModeThroughAuthenticationAndLogin() async throws {
        let options = StrataComparisonOptions(contextTokens: 8192, decoding: "lookup")
        var profile = ServingProfile(id: UUID(), name: "Prompt reuse", modelPath: "/Models/strata", options: options)
        profile.verification = ServingProfileVerification(options: options, modelFingerprint: "model", runtimeFingerprint: "runtime",
            suiteVersion: CanarySuite.version, canaries: CanarySuite.cases.map {
                CanaryResult(id: $0.id, title: $0.title, passed: true, failureReason: nil, responseExcerpt: "fixture",
                    tokensPerSecond: nil, timeToFirstTokenSeconds: nil)
            }, verifiedAt: Date())
        XCTAssertTrue(profile.hasPassedVerification)
        let key = String(repeating: "b", count: 64)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, _ in
            XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--strata-decoding")) + 1], "lookup")
            XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--max-tokens")) + 1], "4096")
            XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--api-key-sha256")) + 1], key)
            XCTAssertFalse(argv.contains("--strata-speculation"))
            return ["plan": ["runtime": "strata", "preview_hash": "reviewed", "max_tokens": 4096,
                "strata_model_fingerprint": "model", "strata_runtime_fingerprint": "runtime", "strata_context_tokens": 8192,
                "strata_speculation": false, "strata_decoding": "lookup"]]
        })
        let base = ServeLifecycle.verifiedProfile(profile, api: api)
        let configured = try XCTUnwrap(base.configured)(.init(maximumTokens: 4096))
        let lifecycle = try XCTUnwrap(configured.authenticated)(key)
        _ = try await lifecycle.preview(profile.modelPath, 9999)
        _ = try await XCTUnwrap(lifecycle.reviewedPreview)(profile.modelPath, 9999)
        try await lifecycle.start(profile.modelPath, 9999, "reviewed")
        _ = try await XCTUnwrap(lifecycle.startWithReceipt)(profile.modelPath, 9999, "reviewed")
        _ = try await XCTUnwrap(lifecycle.jitPreview)(profile.modelPath, 9999, .automatic)
        try await XCTUnwrap(lifecycle.jitStart)(profile.modelPath, 9999, "reviewed", .automatic)
        var slot = EndpointSlot(enabled: true, port: 9999, modelPath: profile.modelPath, loadOnRequest: true, memoryPolicy: .automatic)
        slot.servingProfile = profile; slot.acceleration = .init(maximumTokens: 4096); slot.apiKeySHA256 = key
        let login = try await api.loginItemPlan(slot: slot, fleetURL: URL(fileURLWithPath: "/state/fleet.json"))
        XCTAssertEqual(login.arguments[try XCTUnwrap(login.arguments.firstIndex(of: "--strata-decoding")) + 1], "lookup")
        XCTAssertEqual(login.arguments[try XCTUnwrap(login.arguments.firstIndex(of: "--max-tokens")) + 1], "4096")
        var drift: [String: Any] = ["runtime": "strata", "preview_hash": "changed", "strata_model_fingerprint": "model",
            "strata_runtime_fingerprint": "runtime", "strata_context_tokens": 8192, "strata_speculation": false, "strata_decoding": "mtp"]
        XCTAssertThrowsError(try profile.validate(plan: drift))
        drift["strata_decoding"] = "lookup"
        XCTAssertNoThrow(try profile.validate(plan: drift))
    }

    func testLocalInferenceDefaultsReachEveryLaunchAndAuthenticationPath() async throws {
        let key = String(repeating: "a", count: 64)
        let options = LocalInferenceOptions(promptLookup: true, thinkingOff: true, maximumTokens: 2048)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, _ in
            XCTAssertTrue(argv.contains("--prompt-lookup"))
            XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--thinking")) + 1], "off")
            XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--max-tokens")) + 1], "2048")
            XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--api-key-sha256")) + 1], key)
            return ["plan": ["runtime": "mlx_lm", "preview_hash": "reviewed", "max_tokens": 2048, "thinking": "off"]]
        })
        let base = ServeLifecycle.live(api: api, acceleration: options)
        let lifecycle = try XCTUnwrap(base.authenticated)(key)
        _ = try await lifecycle.preview("/Models/text", 9999)
        _ = try await XCTUnwrap(lifecycle.reviewedPreview)("/Models/text", 9999)
        try await lifecycle.start("/Models/text", 9999, "reviewed")
        _ = try await XCTUnwrap(lifecycle.startWithReceipt)("/Models/text", 9999, "reviewed")
        _ = try await XCTUnwrap(lifecycle.jitPreview)("/Models/text", 9999, .automatic)
        try await XCTUnwrap(lifecycle.jitStart)("/Models/text", 9999, "reviewed", .automatic)
        let configured = try XCTUnwrap(lifecycle.configured)(options)
        _ = try await configured.preview("/Models/text", 9999)
    }

    func testOutputDefaultsRefuseARuntimeThatDoesNotApplyThem() async throws {
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, _, _, _ in
            ["plan": ["runtime": "mlx-vlm", "preview_hash": "reviewed", "max_tokens": 2048]]
        })
        do {
            _ = try await api.servePreview(repo: "/Models/vision", runtime: "auto", port: nil, maximumTokens: 2048)
            XCTFail("An ignored server default must not be presented as applied")
        } catch { }
    }

    func testExplicitStrataModesBindEvidenceAndLegacyModesKeepTheirArguments() throws {
        for mode in ["plain", "lookup", "mtp"] {
            let options = StrataComparisonOptions(contextTokens: 8192, decoding: mode)
            XCTAssertNil(options.validationError)
            XCTAssertEqual(Array(options.arguments.prefix(2)), ["--strata-decoding", mode])
            XCTAssertFalse(options.arguments.contains("--strata-speculation"))
            var plan: [String: Any] = ["runtime": "strata", "preview_hash": "reviewed", "strata_speculation": false,
                "strata_decoding": mode, "strata_context_tokens": 8192]
            XCTAssertTrue(options.matches(try XCTUnwrap(ProbeServingEvidence(plan: plan))))
            plan["strata_decoding"] = mode == "plain" ? "lookup" : "plain"
            XCTAssertFalse(options.matches(try XCTUnwrap(ProbeServingEvidence(plan: plan))))
        }
        let saved = try JSONDecoder().decode(StrataComparisonOptions.self, from: Data(#"{"speculation":true,"contextTokens":8192}"#.utf8))
        XCTAssertNil(saved.decoding)
        XCTAssertEqual(saved.decodingSelection, "automatic")
        XCTAssertEqual(Array(saved.arguments.prefix(2)), ["--strata-speculation", "on"])
        let future = try JSONDecoder().decode(StrataComparisonOptions.self, from: Data(#"{"speculation":false,"contextTokens":8192,"decoding":"future"}"#.utf8))
        XCTAssertEqual(future.decoding, "future")
        XCTAssertNotNil(future.validationError)
        XCTAssertFalse(StrataComparisonOptions(decoding: "mtp").isDefault)
    }

    func testInferenceControlsOfferOnlyApplicableOptionsAndReportFallbackHonestly() {
        let text = ServingInferenceContext(runtime: "mlx_lm", chip: "Apple M5 Max")
        XCTAssertTrue(text.isText); XCTAssertTrue(text.supportsM5); XCTAssertTrue(text.hasGenerationDefaults)
        let all = LocalInferenceOptions(m5Prefill: true, promptLookup: true, visionCache: true, thinkingOff: true, maximumTokens: 2048)
        let vision = ServingInferenceContext(runtime: "mlx-vlm", chip: "Apple M4")
        XCTAssertFalse(vision.supportsM5)
        XCTAssertEqual(vision.normalized(all), LocalInferenceOptions(visionCache: true))
        XCTAssertEqual(ServingInferenceContext(runtime: "strata").normalized(all), LocalInferenceOptions(maximumTokens: 2048))
        XCTAssertEqual(ServingInferenceContext(runtime: "tasks").normalized(all), LocalInferenceOptions())
        let rows = InferenceOptionEvidence.rows(prefill: .object(["adapter_enabled": .boolean(false)]), lookup: .object(["adapter_enabled": .boolean(true)]), vision: .object([:]))
        XCTAssertTrue(rows[0].detail.contains("Native fallback"))
        XCTAssertTrue(rows[1].detail.contains("Configured"))
        XCTAssertTrue(rows[2].detail.contains("not reported"))
        XCTAssertEqual(LocalInferenceOptions(visionCache: true).summary, "Image feature reuse")
    }

    func testSplashKeepsOnlyReasoningAndWaitsForItsReadinessDeadline() async throws {
        let splash = ServingInferenceContext(runtime: "splash", chip: "Apple M5 Max")
        let all = LocalInferenceOptions(m5Prefill: true, promptLookup: true, visionCache: true, thinkingOff: true, maximumTokens: 2048)
        XCTAssertEqual(splash.normalized(all), LocalInferenceOptions(thinkingOff: true))
        XCTAssertFalse(splash.hasGenerationDefaults)
        let plan: [String: Any] = ["runtime": "splash", "preview_hash": "h", "weight_format": "mlx", "max_tokens": 8192, "thinking": "off",
            "splash_version": "1.6.1", "splash_served_model": "local/Qwen3.8-Flash", "splash_model_fingerprint": "m", "splash_runtime_fingerprint": "r"]
        let rows = InferenceOptionEvidence.rows(plan: plan)
        XCTAssertEqual(rows.map(\.title), ["Splash", "Reasoning"])
        XCTAssertEqual(rows.first?.detail, "1.6.1 · local/Qwen3.8-Flash")
        let evidence = try XCTUnwrap(ProbeServingEvidence(plan: plan))
        XCTAssertEqual(evidence.summary, "Splash · Metal · MLX")
        XCTAssertEqual([evidence.modelFingerprint, evidence.runtimeFingerprint], ["m", "r"])
        let deadlines = StartDeadlineRecorder()
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, timeout in
            if argv.contains("--confirm") { deadlines.record(argv[argv.firstIndex(of: "--runtime")! + 1], timeout) }
            return ["receipt": ["pid": 131071, "port": 8086]]
        })
        let run = ModelWorkflowAPI.live(api: api)
        _ = try await run.serveStart("/Models/flash", "splash", nil, "h")
        _ = try await run.accelerationStart("/Models/flash", "splash", nil, "h", LocalInferenceOptions(thinkingOff: true))
        _ = try await run.serveStart("/Models/text", "mlx_lm", nil, "h")
        XCTAssertEqual(deadlines.values.map(\.runtime), ["splash", "splash", "mlx_lm"])
        XCTAssertEqual(deadlines.values.map(\.timeout), [960, 960, nil])
    }

    func testM5PrefillIsExplicitInPreviewAndConfirmationArguments() {
        let stock = WorkbenchAPI.serveArguments(model: "/Models/q4", runtime: "auto", port: 8766, receipts: "/state")
        XCTAssertFalse(stock.contains("--m5-prefill"))
        XCTAssertFalse(stock.contains("--prompt-lookup"))
        for hash in [String?.none, "reviewed"] {
            let args = WorkbenchAPI.serveArguments(model: "/Models/q4", runtime: "auto", port: 8766,
                receipts: "/state", previewHash: hash, m5Prefill: true, promptLookup: true)
            XCTAssertTrue(args.contains("--m5-prefill"))
            XCTAssertTrue(args.contains("--prompt-lookup"))
            XCTAssertTrue(args.contains("auto"))
        }
    }

    @MainActor
    func testLocalNativeChatComparisonWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["MLX_WORKBENCH_CHAT_COMPARISON_MANIFEST"] else {
            throw XCTSkip("Set MLX_WORKBENCH_CHAT_COMPARISON_MANIFEST for local chat comparison acceptance.")
        }
        struct Manifest: Decodable { let agentPath: String; let models: [String]; let evidenceRoot: String }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(manifest.models.count, 2)
        for model in manifest.models {
            XCTAssertTrue(model.hasPrefix("/"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: model + "/config.json"))
        }
        let root = URL(fileURLWithPath: manifest.evidenceRoot)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: manifest.agentPath, receiptDirectory: root.path)
        let store = JSONStore<ComparisonRun>(fileURL: root.appendingPathComponent("runs.json"))
        let coordinator = ComparisonCoordinator(
            probe: ServeProbe(lifecycle: .live(api: api), prober: OpenAIEndpointProber()),
            runStore: store, promptSetStore: JSONStore(fileURL: root.appendingPathComponent("prompts.json")),
            recoverCleanup: { try await api.recoverComparisonServer($0) })
        let tool = PromptToolSpec(name: "get_current_weather", description: "Get current weather for a city.",
            parametersJSON: "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"]}")
        let prompts = PromptSet(id: UUID().uuidString, name: "Local chat acceptance", useCase: .generalChat,
            prompts: [PromptEntry(id: "answer", text: "Reply with only the word hello.", maxTokens: 32),
                      PromptEntry(id: "tool", text: "What is the current weather in Paris? Use the get_current_weather tool.",
                                  maxTokens: 128, tool: tool)], origin: .userCreated)
        coordinator.start(variants: manifest.models.map { (path: $0, signature: nil) }, promptSet: prompts)
        let runID = try XCTUnwrap(coordinator.activeRunID)
        let deadline = Date().addingTimeInterval(180)
        while coordinator.activeRunID != nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        if coordinator.activeRunID != nil {
            coordinator.cancel()
            let cleanupDeadline = Date().addingTimeInterval(90)
            while coordinator.activeRunID != nil && Date() < cleanupDeadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("The local comparison exceeded its deadline.")
        }
        XCTAssertNil(coordinator.activeRunID)
        XCTAssertNil(coordinator.lastError)
        XCTAssertNil(coordinator.persistenceError)
        let run = try XCTUnwrap(store.load().first { $0.id == runID })
        XCTAssertEqual(run.state, .completed)
        XCTAssertNil(run.pendingServerCleanup)
        XCTAssertEqual(run.results.map(\.modelPath), manifest.models)
        for result in run.results {
            XCTAssertNil(result.error)
            XCTAssertEqual(result.samples.count, 2)
            for sample in result.samples {
                XCTAssertNil(sample.error)
                XCTAssertTrue(!(sample.fullOutput ?? sample.outputExcerpt).isEmpty || (sample.toolCalls ?? 0) > 0)
            }
        }
        let servers = try await api.serveStatus()
        XCTAssertTrue(servers.isEmpty)
    }

    func testReadinessPrefersHealthFallsBackOnlyForMissingHealthAndClosesRequests() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for health in [200, 503, 404] {
            let opened = expectation(description: "readiness headers received")
            let closed = expectation(description: "readiness request closed")
            opened.expectedFulfillmentCount = health == 404 ? 2 : 1
            closed.expectedFulfillmentCount = opened.expectedFulfillmentCount
            // A successful health response must bypass an unavailable inventory;
            // a failed health response must not be hidden by a successful inventory.
            let server = try await ProbeStreamPeer.start(body: "{", status: health == 200 ? 503 : 200, healthStatus: health,
                opened: { opened.fulfill() }, closed: { closed.fulfill() })
            defer { server.stop() }
            let started = Date()
            let ready = await OpenAIEndpointProber(session: session).isReady(
                baseURL: URL(string: "http://127.0.0.1:\(server.port)")!)
            XCTAssertEqual(ready, health != 503)
            XCTAssertLessThan(Date().timeIntervalSince(started), 2)
            await fulfillment(of: [opened, closed], timeout: 3)
        }
    }

    func testInlineReasoningIsSplitFromTheAnswer() {
        XCTAssertNil(InlineReasoning.split("def fib(n): ..."))
        let finished = InlineReasoning.split("<think>\nplan the recursion\n</think>\n\ndef fib(n): ...")
        XCTAssertEqual(finished?.reasoning, "\nplan the recursion\n")
        XCTAssertEqual(finished?.answer, "def fib(n): ...")
        XCTAssertEqual(InlineReasoning.split("<think>\nOkay, I need to write")?.answer, "")
        XCTAssertTrue(InlineReasoning.isInside("<think>still planning"))
        XCTAssertTrue(InlineReasoning.isInside("<think>plan</think>\n"))
        XCTAssertFalse(InlineReasoning.isInside("<think>plan</think>def"))
        XCTAssertFalse(InlineReasoning.isInside("def"))
    }

    func testEmptyReasoningDelimitersRequireAnEntireTurn() {
        let wrapped = InlineReasoning.split("</think>\n\nHello 🌱<|im_end|>")
        XCTAssertEqual(wrapped?.reasoning, "")
        XCTAssertEqual(wrapped?.answer, "Hello 🌱")
        XCTAssertEqual(InlineReasoning.split("</think>\n\n<|im_end|>")?.answer, "")
        XCTAssertNil(InlineReasoning.split("</think>\n\nliteral"))
        XCTAssertNil(InlineReasoning.split("literal<|im_end|>"))
        XCTAssertNil(InlineReasoning.split("Explain </think>\n\nthis<|im_end|>"))
        XCTAssertNil(InlineReasoning.split("</think>\n\nword<|im_end|> more"))
    }

    func testIncrementalReasoningHandlesEveryTagBoundaryAndLiteralMarkup() {
        let cases: [(String, Bool)] = [
            ("<think>still planning", false), ("  <think>plan</think>\n", false),
            ("\u{2003}<think>plan<</think>\nHello", true), ("<think>plan</think>答え 🐈", true),
            ("Hello", true), ("<div>literal markup", true), ("<thinking>literal", true),
            ("<thin", false), (" \n", false)
        ]
        for (text, expected) in cases {
            for boundary in text.indices {
                var tracker = InlineReasoning.StreamTracker()
                tracker.consume(String(text[..<boundary]))
                tracker.consume(String(text[boundary...]))
                XCTAssertEqual(tracker.hasAnswer, expected, text)
            }
            var scalarTracker = InlineReasoning.StreamTracker()
            for scalar in text.unicodeScalars { scalarTracker.consume(String(scalar)) }
            XCTAssertEqual(scalarTracker.hasAnswer, expected, text)
        }
    }

    func testIncrementalPartsMatchTheFullParserForEveryPrefix() {
        let fragments = ["\u{2003}<", "think", ">", "計画 🐈", "<</", "th", "ink>", "\n", "答", "え", " "]
        var tracker = InlineReasoning.StreamTracker()
        var text = ""
        for fragment in fragments {
            text += fragment
            tracker.consume(fragment)
            let incremental = tracker.parts(in: text)
            let full = InlineReasoning.split(text)
            XCTAssertEqual(incremental?.reasoning, full?.reasoning, text)
            XCTAssertEqual(incremental?.answer, full?.answer, text)
        }
    }

    func testConversationPublishesFirstAndLatestTextWithoutReplayingTheBurst() async throws {
        for trailingEvent in ["[DONE]", #"{"error":{"message":"stream failed"}}"#] {
            let fragments = ["<think>Plan", " continued", "</th", "ink>\n", "Hello", " world"]
            let events = try fragments.map { content in
                let data = try JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": content]]]])
                return "data: " + String(decoding: data, as: UTF8.self) + "\n"
            }.joined()
            let session = stubSession(body: events + "data: " + trailingEvent + "\n")
            defer { session.invalidateAndCancel() }
            let updates = ConversationUpdates()
            let prober = OpenAIEndpointProber(session: session, conversationUpdateInterval: .seconds(60))
            do {
                let sample = try await prober.conversation(baseURL: URL(string: "http://127.0.0.1:9999")!,
                    model: "model", messages: [["role": .string("user"), "content": .string("Hello")]], settings: UseRequestDefaults(),
                    onUpdate: { text, reasoning in await updates.append(text: text, reasoning: reasoning) })
                XCTAssertEqual(trailingEvent, "[DONE]")
                XCTAssertEqual(sample.text, "Hello world")
                XCTAssertEqual(sample.reasoningText, "Plan continued")
            } catch ProbeHTTPError.invalidResponse {
                XCTAssertNotEqual(trailingEvent, "[DONE]")
            }
            let published = await updates.values
            XCTAssertEqual(published.map(\.text), ["", "Hello world"])
            XCTAssertEqual(published.map(\.reasoning), ["Plan", "Plan continued"])
        }
    }

    func testFragmentedInlineTagsDoNotRecordReasoningAsAnAnswer() async throws {
        for includeAnswer in [false, true] {
            var fragments = ["<", "thi", "nk>", "Plan the answer.", "</th", "ink>", "\n"]
            if includeAnswer { fragments.append("Hello") }
            let body = try fragments.map { content -> String in
                let data = try JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": content]]]])
                return "data: " + String(decoding: data, as: UTF8.self) + "\n"
            }.joined() + "data: [DONE]\n"
            let session = stubSession(body: body)
            defer { session.invalidateAndCancel() }
            let sample = try await OpenAIEndpointProber(session: session).chat(
                baseURL: URL(string: "http://127.0.0.1:9999")!, model: "model", prompt: "hello", maxTokens: 64)
            XCTAssertEqual(sample.text, includeAnswer ? "Hello" : "")
            XCTAssertEqual(sample.reasoningText, "Plan the answer.")
            XCTAssertEqual(sample.timeToFirstAnswerSeconds != nil, includeAnswer)
            XCTAssertNotNil(sample.timeToFirstTokenSeconds)
        }
    }

    func testOpenHTTPStreamsCloseAfterDoneErrorsLimitsAndCancellation() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for mode in ["done", "error", "limit", "status", "cancel", "done"] {
            let opened = expectation(description: "stream opened: " + mode)
            let closed = expectation(description: "stream closed: " + mode)
            let body: String
            switch mode {
            case "done": body = "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\ndata: [DONE]\n\n"
            case "error": body = "data: {\"error\":{\"message\":\"failed\"}}\n\n"
            case "limit": body = String(repeating: "x", count: 256)
            default: body = ": waiting\n\n"
            }
            let server = try await ProbeStreamPeer.start(body: body, status: mode == "status" ? 503 : 200,
                opened: { opened.fulfill() }, closed: { closed.fulfill() })
            defer { server.stop() }
            let task = Task {
                try await OpenAIEndpointProber(session: session, maximumResponseBytes: 128, maximumLineBytes: 128).chat(
                    baseURL: URL(string: "http://127.0.0.1:\(server.port)")!, model: "model", prompt: "hello", maxTokens: 8)
            }
            await fulfillment(of: [opened], timeout: 5)
            if mode == "cancel" { task.cancel() }
            do {
                let sample = try await task.value
                XCTAssertEqual(mode, "done")
                XCTAssertEqual(sample.text, "Hello")
            } catch {
                switch mode {
                case "error": XCTAssertEqual(error as? ProbeHTTPError, .invalidResponse)
                case "limit": XCTAssertEqual(error as? ProbeHTTPError, .responseTooLarge)
                case "status": XCTAssertEqual(error as? ProbeHTTPError, .httpStatus(503))
                case "cancel": XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
                default: XCTFail("Unexpected error: \(error)")
                }
            }
            // The peer never sends EOF: closure must come from the request owner,
            // before this test invalidates the shared session or stops the peer.
            await fulfillment(of: [closed], timeout: 5)
            server.stop()
        }
    }

    func testDecodeRateIsWithheldWhenDeltasArriveInABurst() {
        var burst = ProbeSample(text: "x", completionTokens: 87, timeToFirstTokenSeconds: 3.094,
                                durationSeconds: 3.103, metricsEstimated: false)
        burst.streamedDeltas = 87
        burst.deltaWindowSeconds = 0.009
        XCTAssertNil(burst.decodeTokensPerSecond)
        XCTAssertNil(CanarySuite.tokensPerSecond(burst))

        var steady = ProbeSample(text: "x", completionTokens: 75, timeToFirstTokenSeconds: 0.214,
                                 durationSeconds: 0.980, metricsEstimated: false)
        steady.streamedDeltas = 75
        steady.deltaWindowSeconds = 0.76
        XCTAssertEqual(steady.decodeTokensPerSecond ?? 0, 97.9, accuracy: 0.1)

        let recorded = ProbeSample(text: "x", completionTokens: 10, timeToFirstTokenSeconds: 0.1,
                                   durationSeconds: 1.1, metricsEstimated: false)
        XCTAssertEqual(recorded.decodeTokensPerSecond ?? 0, 10, accuracy: 0.001)
    }

    func testLocalPerPromptWarmupWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["MLX_WORKBENCH_PROMPT_WARMUP_MANIFEST"] else {
            throw XCTSkip("Set MLX_WORKBENCH_PROMPT_WARMUP_MANIFEST for local per-prompt warm-up acceptance.")
        }
        struct Manifest: Decodable { let agentPath: String; let profilesFile: String; let evidenceRoot: String }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let source = JSONStore<ServingProfile>(fileURL: URL(fileURLWithPath: manifest.profilesFile))
        let before = try Data(contentsOf: source.url)
        let profile = try XCTUnwrap(try source.load().first { $0.hasPassedVerification })
        let root = URL(fileURLWithPath: manifest.evidenceRoot)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: manifest.agentPath, receiptDirectory: root.path)
        let probe = ServeProbe(lifecycle: .verifiedProfile(profile, api: api),
            prober: OpenAIEndpointProber(requestTimeout: 900), readyTimeout: 900)
        let prompts = [("first", "17 times 19", 323), ("second", "23 times 17", 391)].map { id, question, _ in
            ProbePrompt(id: id, prompt: "Calculate \(question). In your final answer, return only JSON with one key named answer and its numeric value.", maxTokens: 1024)
        }
        let outcome = try await probe.run(modelPath: profile.modelPath, prompts: prompts,
            warmup: [ProbePrompt(id: "startup", prompt: "Say OK.", maxTokens: 4)], warmEachPrompt: true)
        XCTAssertEqual(Set(outcome.samples.keys), ["first", "second"])
        let samples = try prompts.enumerated().map { index, prompt in
            let sample = ComparisonAggregation.sample(from: try XCTUnwrap(outcome.samples[prompt.id]), promptID: prompt.id)
            XCTAssertTrue(sample.hasCompletedAnswer)
            let work = try XCTUnwrap(sample.promptProcessing)
            XCTAssertTrue(work.isValid); XCTAssertEqual(work.promptTokens, sample.promptTokens)
            XCTAssertGreaterThan(work.cachedTokens, 0)
            XCTAssertLessThanOrEqual(work.processedTokens, 1)
            let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((sample.fullOutput ?? sample.outputExcerpt).utf8)) as? [String: Int])
            XCTAssertEqual(answer, ["answer": index == 0 ? 323 : 391])
            return sample
        }
        struct Evidence: Encodable {
            let warmEachPrompt: Bool
            let servingEvidence: ProbeServingEvidence?
            let samples: [ComparisonSample]
        }
        try JSONEncoder().encode(Evidence(warmEachPrompt: true, servingEvidence: outcome.servingEvidence, samples: samples))
            .write(to: root.appendingPathComponent("samples.json"), options: .atomic)
        XCTAssertEqual(try Data(contentsOf: source.url), before)
        let servers = try await api.serveStatus()
        XCTAssertTrue(servers.isEmpty)
    }
    func testPerPromptWarmupRunsImmediatelyBeforeItsMeasurementAndPreservesTools() async throws {
        let events = ProbeEventRecorder(), prober = WarmupRecordingProber()
        let probe = ServeProbe(lifecycle: ServeLifecycle(preview: { _, _ in "hash" }, start: { _, _, _ in },
            stop: { _ in await events.record("stop") }), prober: prober, pickPort: { 9999 })
        let tool = PromptToolSpec(name: "lookup", description: "Lookup", parametersJSON: "{\"type\":\"object\"}")
        let prompts = [ProbePrompt(id: "a", prompt: "First", maxTokens: 32, tool: tool),
                       ProbePrompt(id: "b", prompt: "Second", maxTokens: 64)]
        let result = try await probe.run(modelPath: "/Models/strata", prompts: prompts,
            warmup: [ProbePrompt(id: "startup", prompt: "Say OK.", maxTokens: 4)], warmEachPrompt: true)
        let requests = await prober.requests
        XCTAssertEqual(requests.map(\.prompt), ["Say OK.", "First", "First", "Second", "Second"])
        XCTAssertEqual(requests.map(\.maxTokens), [4, 1, 32, 1, 64])
        XCTAssertEqual(requests.map(\.model), Array(repeating: "/Models/strata", count: 5))
        XCTAssertEqual(requests.map(\.tool), [nil, tool, tool, nil, nil])
        XCTAssertEqual(Set(result.samples.keys), ["a", "b"])
        XCTAssertEqual(result.samples["a"]?.text, "measured First")
        XCTAssertEqual(result.samples["b"]?.text, "measured Second")
        let lifecycle = await events.values
        XCTAssertEqual(lifecycle, ["stop"])
    }
    func testPerPromptWarmupIsOptInAndFailuresStopBeforeMeasurement() async throws {
        let prompts = [ProbePrompt(id: "a", prompt: "First", maxTokens: 32)]
        let ordinary = WarmupRecordingProber()
        let base = ServeProbe(lifecycle: ServeLifecycle(preview: { _, _ in "hash" }, start: { _, _, _ in }, stop: { _ in }),
            prober: ordinary, pickPort: { 9999 })
        _ = try await base.run(modelPath: "/Models/strata", prompts: prompts)
        let ordinaryRequests = await ordinary.requests
        XCTAssertEqual(ordinaryRequests.map(\.maxTokens), [32])
        for cancel in [false, true] {
            let events = ProbeEventRecorder()
            let prober = WarmupRecordingProber(failOnCall: cancel ? nil : 1, cancelOnCall: cancel ? 1 : nil)
            let probe = ServeProbe(lifecycle: ServeLifecycle(preview: { _, _ in "hash" }, start: { _, _, _ in },
                stop: { _ in await events.record("stop") }), prober: prober, pickPort: { 9999 })
            let task = Task { try await probe.run(modelPath: "/Models/strata", prompts: prompts, warmEachPrompt: true) }
            do { _ = try await task.value; XCTFail("Warm-up failure or cancellation must stop the run") }
            catch {
                if cancel { XCTAssertTrue(error is ServeProbeCancelled) }
                else { XCTAssertEqual(error as? WarmupRecordingProber.Failure, .warmup) }
            }
            let requests = await prober.requests, lifecycle = await events.values
            XCTAssertEqual(requests.map(\.maxTokens), [1])
            XCTAssertEqual(lifecycle, ["stop"])
        }
    }
    func testChangedSuggestedFingerprintIsRefusedBeforeStarting() async throws {
        let expected = try XCTUnwrap(ProbeServingEvidence(plan: ["runtime": "strata", "preview_hash": "old",
            "strata_model_fingerprint": "model", "strata_runtime_fingerprint": "old-runtime",
            "strata_speculation": false, "strata_expert_memory_gb": 2.0, "strata_context_tokens": 8192]))
        let actual = try XCTUnwrap(ProbeServingEvidence(plan: ["runtime": "strata", "preview_hash": "new",
            "strata_model_fingerprint": "model", "strata_runtime_fingerprint": "new-runtime",
            "strata_speculation": false, "strata_expert_memory_gb": 2.0, "strata_context_tokens": 8192]))
        var probe = ServeProbe(lifecycle: ServeLifecycle(preview: { _, _ in "unused" },
            start: { _, _, _ in XCTFail("A stale suggestion must not load") }, stop: { _ in XCTFail("No server started") },
            reviewedPreview: { _, _ in ProbeServePreview(hash: "new", evidence: actual) }), prober: OpenAIEndpointProber())
        probe.expectedServingEvidence = expected
        do { _ = try await probe.run(modelPath: "/Models/strata"); XCTFail("Expected stale runtime rejection") } catch { }
    }
    func testTradeoffLatencyRequiresCompleteAnswersAndFiniteTimings() {
        func result(_ samples: [ComparisonSample]) -> VariantResult {
            VariantResult(modelPath: "/m", modelSignature: nil, samples: samples, aggregateTokensPerSecond: nil,
                aggregateTTFTSeconds: nil, error: nil)
        }
        let first = ComparisonSample(promptID: "a", outputExcerpt: "ok", tokensPerSecond: nil, timeToFirstTokenSeconds: nil,
            error: nil, finishReason: "stop", timeToFirstAnswerSeconds: 2)
        let second = ComparisonSample(promptID: "b", outputExcerpt: "ok", tokensPerSecond: nil, timeToFirstTokenSeconds: nil,
            error: nil, finishReason: "stop", timeToFirstAnswerSeconds: 4)
        XCTAssertEqual(result([first, second]).memoryTradeoffAnswerSeconds, 3)
        let unfinished = ComparisonSample(promptID: "b", outputExcerpt: "", tokensPerSecond: nil, timeToFirstTokenSeconds: nil,
            error: nil, reasoningText: "thinking", finishReason: "length", timeToFirstAnswerSeconds: 1)
        XCTAssertNil(result([first, unfinished]).memoryTradeoffAnswerSeconds)
        XCTAssertNil(result([ComparisonSample(promptID: "a", outputExcerpt: "ok", tokensPerSecond: nil,
            timeToFirstTokenSeconds: nil, error: nil, finishReason: "stop", timeToFirstAnswerSeconds: .nan)]).memoryTradeoffAnswerSeconds)
        XCTAssertNil(result([]).memoryTradeoffAnswerSeconds)
    }

    func testMemoryEvidenceIsRecordedAndLegacyResultsRemainUnknown() async throws {
        let events = ProbeEventRecorder()
        var probe = makeProbe(events: events, responder: { _ in self.sample() })
        probe.memoryProbe = { MemorySnapshot(totalBytes: 128_000_000_000, availableBytes: 40_000_000_000) }
        let outcome = try await probe.run(modelPath: "/Models/model", prompts: [ProbePrompt(id: "p", prompt: "hello", maxTokens: 8)])
        let evidence = try XCTUnwrap(outcome.systemMemory)
        XCTAssertEqual(evidence.baselineAvailableBytes, 40_000_000_000)
        XCTAssertEqual(evidence.minimumAvailableBytes, 40_000_000_000)
        XCTAssertGreaterThanOrEqual(evidence.sampleCount, 2)
        let result = VariantResult(modelPath: "/Models/model", modelSignature: nil, samples: [],
            aggregateTokensPerSecond: nil, aggregateTTFTSeconds: nil, error: nil, systemMemory: evidence)
        let data = try JSONEncoder().encode(result)
        XCTAssertEqual(try JSONDecoder().decode(VariantResult.self, from: data).systemMemory, evidence)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "systemMemory")
        XCTAssertNil(try JSONDecoder().decode(VariantResult.self, from: JSONSerialization.data(withJSONObject: legacy)).systemMemory)
        probe.memoryProbe = { MemorySnapshot(totalBytes: 1, availableBytes: 2) }
        let unavailable = try await probe.run(modelPath: "/Models/model", prompts: [])
        XCTAssertNil(unavailable.systemMemory)
    }

    func testMemorySamplingEndsWhenStartFails() async throws {
        let readings = MemoryReadCounter()
        var probe = ServeProbe(lifecycle: ServeLifecycle(preview: { _, _ in "hash" },
            start: { _, _, _ in throw StubError.boom }, stop: { _ in XCTFail("A failed start owns its cleanup") }),
            prober: StubProber(ready: true, responder: { _ in self.sample() }), pickPort: { 9999 })
        probe.memoryProbe = { readings.read() }
        do { _ = try await probe.run(modelPath: "/Models/model"); XCTFail("Expected a start failure") } catch { }
        let ended = readings.count
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(readings.count, ended)
    }

    func testMemorySamplingCoversLoadingAndKeepsUnavailableReadingsSeparate() async throws {
        for invalidSecond in [false, true] {
            let readings = MemoryReadCounter(invalidSecond: invalidSecond)
            var probe = ServeProbe(lifecycle: ServeLifecycle(preview: { _, _ in "hash" },
                start: { _, _, _ in
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    while readings.count < 2 && ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    XCTAssertGreaterThanOrEqual(readings.count, 2, "A loading sample must precede server readiness")
                }, stop: { _ in }),
                prober: StubProber(ready: true, responder: { _ in self.sample() }), pickPort: { 9999 })
            probe.memoryProbe = { readings.read() }
            let outcome = try await probe.run(modelPath: "/Models/model", prompts: [])
            let memory = try XCTUnwrap(outcome.systemMemory)
            XCTAssertEqual(memory.baselineAvailableBytes, 40_000_000_000)
            XCTAssertEqual(memory.minimumAvailableBytes, invalidSecond ? 35_000_000_000 : 10_000_000_000)
            XCTAssertEqual(memory.endingAvailableBytes, 35_000_000_000)
            XCTAssertEqual(memory.missedSamples, invalidSecond ? 1 : 0)
        }
    }
    func testProfileReceiptRequiresTheConfirmedPlanAndProcessIdentity() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let receipt: [String: Any] = ["preview_hash": "confirmed", "pid": 123, "port": 9999, "path": "/Models/strata"]
        try JSONSerialization.data(withJSONObject: receipt).write(to: file)
        let server = ServerInfo(path: "/Models/strata", runtime: "strata", port: 9999, pid: 123, receipt: file.path)
        XCTAssertTrue(ServingProfile.matchesReceipt(server, previewHash: "confirmed"))
        XCTAssertFalse(ServingProfile.matchesReceipt(server, previewHash: "old"))
        XCTAssertFalse(ServingProfile.matchesReceipt(server, previewHash: nil))
        XCTAssertFalse(ServingProfile.matchesReceipt(ServerInfo(path: "/Models/strata", port: 9999, pid: 456, receipt: file.path), previewHash: "confirmed"))
        XCTAssertFalse(ServingProfile.matchesReceipt(ServerInfo(path: "/Models/other", port: 9999, pid: 123, receipt: file.path), previewHash: "confirmed"))
        XCTAssertFalse(ServingProfile.matchesReceipt(ServerInfo(path: "/Models/strata", receipt: file.path), previewHash: "confirmed"))
    }
    @MainActor
    func testVerifiedServingProfileUsesReviewedOptionsForEagerAndJIT() async throws {
        let options = StrataComparisonOptions(speculation: true, expertMemoryGB: 2, contextTokens: 8192)
        var profile = ServingProfile(id: UUID(), name: "Paged", modelPath: "/Models/strata", options: options)
        profile.verification = ServingProfileVerification(options: options, modelFingerprint: "model", runtimeFingerprint: "runtime",
            suiteVersion: CanarySuite.version, canaries: CanarySuite.cases.map {
                CanaryResult(id: $0.id, title: $0.title, passed: true, failureReason: nil, responseExcerpt: "fixture",
                             tokensPerSecond: nil, timeToFirstTokenSeconds: nil)
            }, verifiedAt: Date())
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, argv, _, _ in
            XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--strata-speculation")) + 1], "on")
            XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--strata-expert-memory-gb")) + 1], "2.0")
            XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--strata-context-tokens")) + 1], "8192")
            if argv.contains("--confirm") {
                XCTAssertEqual(argv[try XCTUnwrap(argv.firstIndex(of: "--preview-hash")) + 1], "reviewed")
                return [:]
            }
            return ["plan": ["runtime": "strata", "preview_hash": "reviewed", "strata_model_fingerprint": "model",
                "strata_runtime_fingerprint": "runtime", "strata_speculation": true, "strata_expert_memory_gb": 2.0,
                "strata_context_tokens": 8192]]
        })
        let lifecycle = ServeLifecycle.verifiedProfile(profile, api: api)
        let hash = try await lifecycle.preview(profile.modelPath, 9999)
        try await lifecycle.start(profile.modelPath, 9999, hash)
        let jitHash = try await XCTUnwrap(lifecycle.jitPreview)(profile.modelPath, 9999, .automatic)
        try await XCTUnwrap(lifecycle.jitStart)(profile.modelPath, 9999, jitHash, .automatic)
        var changed = profile; changed.options.contextTokens = 2048
        do { _ = try await changed.preview(api: api, port: 9999); XCTFail("Changed profile settings must require verification") }
        catch { XCTAssertFalse(changed.hasPassedVerification) }
    }
    func testServingProfileVerificationBindsSettingsAndBothFingerprints() throws {
        let options = StrataComparisonOptions(expertMemoryGB: 2, contextTokens: 8192)
        let canaries = CanarySuite.cases.map { CanaryResult(id: $0.id, title: $0.title, passed: true,
            failureReason: nil, responseExcerpt: "fixture", tokensPerSecond: nil, timeToFirstTokenSeconds: nil) }
        var profile = ServingProfile(id: UUID(), name: "Paged", modelPath: "/Models/strata", options: options)
        let plan: [String: Any] = ["runtime": "strata", "preview_hash": "preview", "strata_model_fingerprint": "model",
            "strata_runtime_fingerprint": "runtime", "strata_speculation": false,
            "strata_expert_memory_gb": 2.0, "strata_context_tokens": 8192]
        XCTAssertThrowsError(try profile.validate(plan: plan))
        profile.verification = ServingProfileVerification(options: options, modelFingerprint: "model", runtimeFingerprint: "runtime",
            suiteVersion: CanarySuite.version, canaries: canaries, verifiedAt: Date())
        XCTAssertNoThrow(try profile.validate(plan: plan))
        for key in ["strata_model_fingerprint", "strata_runtime_fingerprint"] {
            var changed = plan; changed[key] = "changed"
            XCTAssertThrowsError(try profile.validate(plan: changed))
        }
        profile.options.speculation = true
        XCTAssertThrowsError(try profile.validate(plan: plan))
    }
    private func sample(text: String = "ok") -> ProbeSample {
        ProbeSample(text: text, completionTokens: 10, timeToFirstTokenSeconds: 0.05, durationSeconds: 0.5, metricsEstimated: false)
    }

    private func makeProbe(
        events: ProbeEventRecorder,
        ready: Bool = true,
        readyTimeout: TimeInterval = 0.2,
        previewHash: String = "hash-1",
        responder: @escaping @Sendable (String) throws -> ProbeSample
    ) -> ServeProbe {
        ServeProbe(
            lifecycle: ServeLifecycle(
                preview: { modelPath, port in
                    await events.record("preview:\(modelPath):\(port)")
                    return previewHash
                },
                start: { modelPath, port, hash in
                    await events.record("start:\(modelPath):\(port):\(hash)")
                },
                stop: { port in
                    await events.record("stop:\(port)")
                }
            ),
            prober: StubProber(ready: ready, responder: responder),
            readyTimeout: readyTimeout,
            readyPollIntervalNanoseconds: 1_000_000,
            pickPort: { 9999 }
        )
    }

    func testStopFailureIsReportedInsteadOfSuccessfulMeasurements() async throws {
        let probe = ServeProbe(lifecycle: ServeLifecycle(preview: { _, _ in "hash" },
            start: { _, _, _ in }, stop: { _ in throw StubError.boom }),
            prober: StubProber(ready: true, responder: { _ in self.sample() }), pickPort: { 9999 })
        do {
            _ = try await probe.run(modelPath: "/Models/strata")
            XCTFail("Stop failure must not return a successful result")
        } catch { guard case ServeProbeError.stopFailed = error else { return XCTFail("Unexpected error: \(error)") } }
    }

    func testStreamedServerErrorDoesNotBecomeAnEstimatedMeasurement() async throws {
        let prober = OpenAIEndpointProber(session: stubSession(body: "data: {\"error\":{\"message\":\"context exceeded\"}}\n\n"))
        do {
            _ = try await prober.chat(baseURL: URL(string: "http://127.0.0.1:9999")!, model: "model", prompt: "hello", maxTokens: 8)
            XCTFail("Server error must fail the sample")
        } catch { guard case ProbeHTTPError.invalidResponse = error else { return XCTFail("Unexpected error: \(error)") } }
    }

    func testStrataReasoningStreamRecordsOutputAndFirstTokenTime() async throws {
        let body = #"data: {"choices":[{"delta":{"reasoning_content":"Checking the example."}}]}"#
            + "\n" + #"data: {"usage":{"completion_tokens":4,"prompt_tokens":10},"choices":[]}"# + "\ndata: [DONE]\n"
        let sample = try await OpenAIEndpointProber(session: stubSession(body: body)).chat(
            baseURL: URL(string: "http://127.0.0.1:9999")!, model: "strata", prompt: "hello", maxTokens: 8)
        XCTAssertEqual(sample.text, "")
        XCTAssertEqual(sample.reasoningText, "Checking the example.")
        XCTAssertNotNil(sample.timeToFirstTokenSeconds)
        XCTAssertEqual(sample.completionTokens, 4)
        XCTAssertFalse(sample.metricsEstimated)
    }

    func testStreamDraftCountsPersistWithoutChangingAnswerMetrics() async throws {
        let body = #"data: {"choices":[{"delta":{"content":"323"}}]}"# + "\n"
            + #"data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"completion_tokens":12},"timings":{"draft_n":18,"draft_n_accepted":8}}"#
            + "\ndata: [DONE]\n"
        let sample = try await OpenAIEndpointProber(session: stubSession(body: body)).chat(
            baseURL: URL(string: "http://127.0.0.1:9999")!, model: "strata", prompt: "17 * 19", maxTokens: 128)
        XCTAssertEqual(sample.draftTokens?.offered, 18)
        XCTAssertEqual(sample.draftTokens?.accepted, 8)
        XCTAssertEqual(try XCTUnwrap(sample.draftTokens?.acceptanceFraction), 8.0 / 18.0, accuracy: 0.000001)
        XCTAssertEqual(sample.text, "323"); XCTAssertEqual(sample.completionTokens, 12)
        let recorded = ComparisonAggregation.sample(from: sample, promptID: "p")
        let data = try JSONEncoder().encode(recorded)
        let restored = try JSONDecoder().decode(ComparisonSample.self, from: data)
        XCTAssertEqual(restored.draftTokens, sample.draftTokens)
        XCTAssertTrue(restored.hasCompletedAnswer)
        let label = ComparisonDraftTokenEvidenceView.description(restored.draftTokens)
        XCTAssertTrue(label.contains("8 of 18")); XCTAssertTrue(label.contains("44.4%"))
        var legacy = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "draftTokens")
        let old = try JSONDecoder().decode(ComparisonSample.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.draftTokens)
        XCTAssertEqual(ComparisonDraftTokenEvidenceView.description(old.draftTokens), "Draft counts not reported")
    }

    func testDraftCountsRequireValidReportedPairsAndDoNotInventAcceptance() throws {
        XCTAssertNil(DraftTokenEvidence(timings: [:]))
        for timings: [String: Any] in [["draft_n": 10], ["draft_n": 10, "draft_n_accepted": 11],
            ["draft_n": -1, "draft_n_accepted": 0], ["draft_n": true, "draft_n_accepted": 0],
            ["draft_n": 1.5, "draft_n_accepted": 0], ["draft_n": "10", "draft_n_accepted": 1]] {
            XCTAssertNil(DraftTokenEvidence(timings: timings))
        }
        let zero = try XCTUnwrap(DraftTokenEvidence(timings: ["draft_n": 0, "draft_n_accepted": 0]))
        XCTAssertNil(zero.acceptanceFraction)
        XCTAssertEqual(ComparisonDraftTokenEvidenceView.description(zero), "Server reported 0 draft tokens")
    }

    func testReportedPromptProcessingSeparatesCachedTokensAndServerClock() async throws {
        let body = #"data: {"choices":[{"delta":{"content":"323"}}]}"# + "\n"
            + #"data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":100,"completion_tokens":12},"timings":{"cache_n":80,"prompt_n":20,"prompt_ms":200}}"#
            + "\ndata: [DONE]\n"
        let sample = try await OpenAIEndpointProber(session: stubSession(body: body)).chat(
            baseURL: URL(string: "http://127.0.0.1:9999")!, model: "strata", prompt: "17 * 19", maxTokens: 128)
        let evidence = try XCTUnwrap(sample.promptProcessing)
        XCTAssertEqual(evidence.cachedTokens, 80); XCTAssertEqual(evidence.processedTokens, 20)
        XCTAssertEqual(evidence.processingSeconds, 0.2)
        XCTAssertEqual(evidence.tokensPerSecond, 100)
        let ttft = try XCTUnwrap(sample.timeToFirstTokenSeconds)
        XCTAssertEqual(try XCTUnwrap(sample.prefillTokensPerSecond), 20 / ttft, accuracy: 1)
        let recorded = ComparisonAggregation.sample(from: sample, promptID: "p")
        let saved = try JSONDecoder().decode(ComparisonSample.self, from: JSONEncoder().encode(recorded))
        XCTAssertEqual(saved.promptProcessing, evidence)
        XCTAssertTrue(ComparisonPromptProcessingEvidenceView.description(saved.promptProcessing).contains("80 cached"))
        var legacy = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(recorded)) as? [String: Any])
        legacy.removeValue(forKey: "promptProcessing")
        let old = try JSONDecoder().decode(ComparisonSample.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.promptProcessing)
        XCTAssertEqual(ComparisonPromptProcessingEvidenceView.description(old.promptProcessing), "Prompt cache and server timing not reported")
    }

    func testPromptProcessingValidatesCountsAndDoesNotInventZeroWorkSpeed() throws {
        let usage: [String: Any] = ["prompt_tokens": 100]
        let cached = try XCTUnwrap(PromptProcessingEvidence(usage: usage, timings: ["cache_n": 100, "prompt_n": 0, "prompt_ms": 0]))
        XCTAssertNil(cached.tokensPerSecond)
        let sample = ProbeSample(text: "323", completionTokens: 1, promptTokens: 100, timeToFirstTokenSeconds: 2,
            durationSeconds: 3, metricsEstimated: false, promptProcessing: cached)
        XCTAssertNil(sample.prefillTokensPerSecond)
        XCTAssertTrue(ComparisonPromptProcessingEvidenceView.description(cached).contains("No new prompt tokens"))
        for timings: [String: Any] in [["cache_n": 80, "prompt_n": 21, "prompt_ms": 200],
            ["cache_n": -1, "prompt_n": 101, "prompt_ms": 200], ["cache_n": 80, "prompt_n": 20, "prompt_ms": -1],
            ["cache_n": 80, "prompt_n": 20, "prompt_ms": true], ["cache_n": "80", "prompt_n": 20, "prompt_ms": 200]] {
            XCTAssertNil(PromptProcessingEvidence(usage: usage, timings: timings))
        }
    }

    func testConflictingPromptProcessingRemainsUnreported() async throws {
        let body = #"data: {"usage":{"prompt_tokens":100},"timings":{"cache_n":80,"prompt_n":20,"prompt_ms":200},"choices":[]}"#
            + "\n" + #"data: {"usage":{"prompt_tokens":100},"timings":{"cache_n":90,"prompt_n":10,"prompt_ms":100},"choices":[]}"#
            + "\ndata: [DONE]\n"
        let sample = try await OpenAIEndpointProber(session: stubSession(body: body)).chat(
            baseURL: URL(string: "http://127.0.0.1:9999")!, model: "strata", prompt: "hello", maxTokens: 32)
        XCTAssertNil(sample.promptProcessing)
    }

    func testConflictingStreamDraftCountsRemainUnreported() async throws {
        let body = #"data: {"usage":{"completion_tokens":12},"timings":{"draft_n":18,"draft_n_accepted":8},"choices":[]}"#
            + "\n" + #"data: {"usage":{"completion_tokens":13},"timings":{"draft_n":20,"draft_n_accepted":9},"choices":[]}"#
            + "\ndata: [DONE]\n"
        let sample = try await OpenAIEndpointProber(session: stubSession(body: body)).chat(
            baseURL: URL(string: "http://127.0.0.1:9999")!, model: "strata", prompt: "hello", maxTokens: 32)
        XCTAssertNil(sample.draftTokens)
    }

    func testReasoningAndAnswerInOneDeltaRemainSeparateWithFinishAndUsage() async throws {
        let body = #"data: {"choices":[{"delta":{"reasoning_content":"Compute.","content":"323"}}]}"#
            + "\n" + #"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#
            + "\n" + #"data: {"usage":{"completion_tokens":7,"prompt_tokens":12},"choices":[]}"# + "\ndata: [DONE]\n"
        let sample = try await OpenAIEndpointProber(session: stubSession(body: body)).chat(
            baseURL: URL(string: "http://127.0.0.1:9999")!, model: "strata", prompt: "17 * 19", maxTokens: 128)
        XCTAssertEqual(sample.text, "323")
        XCTAssertEqual(sample.reasoningText, "Compute.")
        XCTAssertEqual(sample.finishReason, "stop")
        XCTAssertNotNil(sample.timeToFirstAnswerSeconds)
        let recorded = ComparisonAggregation.sample(from: sample, promptID: "p")
        XCTAssertEqual(recorded.fullOutput, "323")
        XCTAssertEqual(recorded.reasoningText, "Compute.")
        XCTAssertEqual(recorded.completionTokens, 7)
        XCTAssertEqual(recorded.finishReason, "stop")
        XCTAssertEqual(recorded.metricsEstimated, false)
    }

    func testReasoningOnlyLengthFinishIsNotACompletedAnswer() async throws {
        let body = #"data: {"choices":[{"delta":{"reasoning":"Still calculating."}}]}"#
            + "\n" + #"data: {"choices":[{"finish_reason":"length","delta":{}}]}"# + "\ndata: [DONE]\n"
        let sample = try await OpenAIEndpointProber(session: stubSession(body: body)).chat(
            baseURL: URL(string: "http://127.0.0.1:9999")!, model: "strata", prompt: "compute", maxTokens: 8)
        let recorded = ComparisonAggregation.sample(from: sample, promptID: "p")
        XCTAssertEqual(recorded.fullOutput, "")
        XCTAssertEqual(recorded.finishReason, "length")
        XCTAssertNil(recorded.timeToFirstAnswerSeconds)
        XCTAssertFalse(recorded.hasCompletedAnswer)
        XCTAssertTrue(recorded.metricsEstimated == true)
    }

    func testRunServesEveryCanaryThenStops() async throws {
        let events = ProbeEventRecorder()
        let probe = makeProbe(events: events) { _ in self.sample() }

        let result = try await probe.run(modelPath: "/Models/converted")

        XCTAssertEqual(result.port, 9999)
        XCTAssertEqual(Set(result.samples.keys), Set(CanarySuite.cases.map(\.id)))
        let recorded = await events.values
        XCTAssertEqual(recorded.first, "preview:/Models/converted:9999")
        XCTAssertEqual(recorded.dropFirst().first, "start:/Models/converted:9999:hash-1")
        XCTAssertEqual(recorded.last, "stop:9999")
    }

    func testStopIsCalledWhenACanaryThrows() async {
        let events = ProbeEventRecorder()
        let probe = makeProbe(events: events) { id in
            if id == "arithmetic" { throw StubError.boom }
            return self.sample()
        }

        do {
            _ = try await probe.run(modelPath: "/Models/converted")
            XCTFail("expected the canary failure to propagate")
        } catch {
            XCTAssertEqual(error as? StubError, .boom)
        }

        let recorded = await events.values
        XCTAssertEqual(recorded.last, "stop:9999")
    }

    func testFailedWarmupStopsServerWithoutMeasuringPrompts() async throws {
        let events = ProbeEventRecorder()
        let probe = makeProbe(events: events) { id in
            if id == "unknown" { throw StubError.boom }
            XCTFail("Measured a canary after warm-up failed")
            return self.sample()
        }
        do {
            _ = try await probe.run(modelPath: "/Models/strata",
                prompts: [ProbePrompt(id: "arithmetic", prompt: CanarySuite.cases[0].prompt, maxTokens: 8)],
                warmup: [ProbePrompt(id: "warmup", prompt: "Say OK.", maxTokens: 4)])
            XCTFail("Expected warm-up failure")
        } catch {
            XCTAssertEqual(error as? StubError, .boom)
        }
        let recorded = await events.values
        XCTAssertEqual(recorded, ["preview:/Models/strata:9999", "start:/Models/strata:9999:hash-1", "stop:9999"])
    }

    func testNeverReadyThrowsAndStops() async {
        let events = ProbeEventRecorder()
        let probe = makeProbe(events: events, ready: false) { _ in self.sample() }

        do {
            _ = try await probe.run(modelPath: "/Models/converted")
            XCTFail("expected serverNeverReady")
        } catch {
            guard case ServeProbeError.serverNeverReady = error else {
                return XCTFail("expected serverNeverReady, got \(error)")
            }
        }

        let recorded = await events.values
        XCTAssertEqual(recorded.last, "stop:9999")
        XCTAssertFalse(recorded.contains { $0.hasPrefix("chat") })
    }

    func testChatsKeepTheSelectedSnapshotPath() async throws {
        let models = ModelListBox(listed: ["mlx-community/Qwen3-0.6B-4bit"])
        let probe = makeProbeWithModels(models)
        let cachePath = "/Users/x/.cache/huggingface/hub/models--mlx-community--Qwen3-0.6B-4bit/snapshots/abc"

        _ = try await probe.run(modelPath: cachePath)

        let used = await models.usedModels
        XCTAssertTrue(used.allSatisfy { $0 == cachePath })
        XCTAssertFalse(used.isEmpty)
    }

    func testChatsNeverSubstituteAnUnrelatedCachedModel() async throws {
        let models = ModelListBox(listed: ["other/loaded-model"])
        let probe = makeProbeWithModels(models)

        _ = try await probe.run(modelPath: "/models/outside-cache")

        let used = await models.usedModels
        XCTAssertTrue(used.allSatisfy { $0 == "/models/outside-cache" })
        XCTAssertFalse(used.isEmpty)
    }

    func testMissingPreviewHashDoesNotStart() async {        let events = ProbeEventRecorder()
        let probe = makeProbe(events: events, previewHash: "") { _ in self.sample() }

        do {
            _ = try await probe.run(modelPath: "/Models/converted")
            XCTFail("expected servePreviewMissingHash")
        } catch {
            guard case ServeProbeError.servePreviewMissingHash = error else {
                return XCTFail("expected servePreviewMissingHash, got \(error)")
            }
        }

        let recorded = await events.values
        XCTAssertFalse(recorded.contains { $0.hasPrefix("start") })
    }

    private func makeProbeWithModels(_ models: ModelListBox) -> ServeProbe {
        ServeProbe(
            lifecycle: ServeLifecycle(
                preview: { _, _ in "hash-1" },
                start: { _, _, _ in },
                stop: { _ in }
            ),
            prober: models,
            readyPollIntervalNanoseconds: 1_000_000,
            pickPort: { 9999 }
        )
    }

    private enum StubError: Error { case boom }

    // MARK: - OpenAIEndpointProber parsing

    func testChatCapturesPromptTokensAndDerivesPrefill() async throws {
        let sse = [
            #"data: {"choices":[{"delta":{"content":"Hello"}}]}"#,
            #"data: {"choices":[{"delta":{"content":" world"}}],"usage":{"prompt_tokens":96,"completion_tokens":2}}"#,
            "data: [DONE]",
        ].joined(separator: "\n")
        let session = stubSession(body: sse)
        let prober = OpenAIEndpointProber(session: session)

        let sample = try await prober.chat(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            model: "m",
            prompt: "p",
            maxTokens: 16
        )

        XCTAssertEqual(sample.text, "Hello world")
        XCTAssertEqual(sample.promptTokens, 96)
        XCTAssertEqual(sample.completionTokens, 2)
        XCTAssertFalse(sample.metricsEstimated)
        XCTAssertNil(sample.toolCalls)
        let ttft = try XCTUnwrap(sample.timeToFirstTokenSeconds)
        XCTAssertEqual(sample.prefillTokensPerSecond ?? 0, 96 / ttft, accuracy: 1)
    }

    func testChatCountsStreamedToolCallsByIndex() async throws {
        let sse = [
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"get_current_weather","arguments":""}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"city\":\"Paris\"}"}}]}}],"finish_reason":"tool_calls"}"#,
            #"data: {"usage":{"prompt_tokens":40,"completion_tokens":9}}"#,
            "data: [DONE]",
        ].joined(separator: "\n")
        let session = stubSession(body: sse)
        let prober = OpenAIEndpointProber(session: session)
        let tool = PromptToolSpec(
            name: "get_current_weather",
            description: "Get the current weather for a city.",
            parametersJSON: #"{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}"#
        )

        let sample = try await prober.chat(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            model: "m",
            prompt: "Weather in Paris?",
            maxTokens: 64,
            tool: tool
        )

        XCTAssertEqual(sample.toolCalls, 1)
        XCTAssertEqual(sample.toolNames, ["get_current_weather"])
        XCTAssertEqual(sample.promptTokens, 40)
    }

    func testToolSpecWithUnreadableSchemaDropsTool() {
        let spec = PromptToolSpec(name: "broken", description: "d", parametersJSON: "not json")
        XCTAssertNil(spec.openAITool)
    }

    func testToolSpecValidatesArgumentsAgainstRequiredKeys() {
        let spec = PromptToolSpec(
            name: "get_current_weather",
            description: "Get the current weather for a city.",
            parametersJSON: #"{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}"#
        )
        XCTAssertTrue(spec.argumentsAreValid(#"{"city":"Paris"}"#))
        XCTAssertFalse(spec.argumentsAreValid(#"{"location":"Paris"}"#))  // missing required key
        XCTAssertFalse(spec.argumentsAreValid("not json"))
        XCTAssertFalse(spec.argumentsAreValid(""))
        XCTAssertFalse(spec.argumentsAreValid(#"["city"]"#))  // not an object
    }

    func testChatValidatesStreamedToolCallArguments() async throws {
        let sse = [
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"get_current_weather","arguments":""}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"city\":"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"Paris\"}"}}]}}]}"#,
            #"data: {"usage":{"prompt_tokens":40,"completion_tokens":9}}"#,
            "data: [DONE]",
        ].joined(separator: "\n")
        let session = stubSession(body: sse)
        let prober = OpenAIEndpointProber(session: session)
        let tool = PromptToolSpec(
            name: "get_current_weather",
            description: "Get the current weather for a city.",
            parametersJSON: #"{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}"#
        )

        let sample = try await prober.chat(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            model: "m",
            prompt: "Weather in Paris?",
            maxTokens: 64,
            tool: tool
        )

        XCTAssertEqual(sample.toolCalls, 1)
        XCTAssertEqual(sample.toolCallsValid, 1)
    }

    func testChatFlagsToolCallWithMissingRequiredKeysAsInvalid() async throws {
        let sse = [
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"get_current_weather","arguments":"{\"wrong\":\"key\"}"}}]}}]}"#,
            "data: [DONE]",
        ].joined(separator: "\n")
        let session = stubSession(body: sse)
        let prober = OpenAIEndpointProber(session: session)
        let tool = PromptToolSpec(
            name: "get_current_weather",
            description: "d",
            parametersJSON: #"{"type":"object","required":["city"]}"#
        )

        let sample = try await prober.chat(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            model: "m",
            prompt: "Weather?",
            maxTokens: 64,
            tool: tool
        )

        XCTAssertEqual(sample.toolCalls, 1)
        XCTAssertEqual(sample.toolCallsValid, 0)
    }

    /// URLProtocol-backed session that replays a canned SSE body.
    private func stubSession(body: String) -> URLSession {
        SSEStub.body = body
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SSEStub.self]
        return URLSession(configuration: configuration)
    }

    private final class SSEStub: URLProtocol {
        static var body = ""

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
}

private actor ConversationUpdates {
    private(set) var values: [(text: String, reasoning: String)] = []
    func append(text: String, reasoning: String) { values.append((text, reasoning)) }
}

private actor ModelListBox {
    let listed: [String]
    private(set) var usedModels: [String] = []

    init(listed: [String]) { self.listed = listed }

    func record(_ model: String) { usedModels.append(model) }
}

extension ModelListBox: EndpointProbing {
    func isReady(baseURL: URL) async -> Bool { true }
    func listModels(baseURL: URL) async -> [String] { listed }
    func chat(baseURL: URL, model: String, prompt: String, maxTokens: Int) async throws -> ProbeSample {
        record(model)
        return ProbeSample(text: "ok", completionTokens: 5, timeToFirstTokenSeconds: 0.05, durationSeconds: 0.2, metricsEstimated: false)
    }
}

private actor WarmupRecordingProber: EndpointProbing {
    enum Failure: Error, Equatable { case warmup }
    struct Request: Sendable {
        let model: String
        let prompt: String
        let maxTokens: Int
        let tool: PromptToolSpec?
    }
    private(set) var requests: [Request] = []
    let failOnCall: Int?
    let cancelOnCall: Int?
    init(failOnCall: Int? = nil, cancelOnCall: Int? = nil) {
        self.failOnCall = failOnCall; self.cancelOnCall = cancelOnCall
    }
    func isReady(baseURL: URL) async -> Bool { true }
    func listModels(baseURL: URL) async -> [String] { ["served-model"] }
    func chat(baseURL: URL, model: String, prompt: String, maxTokens: Int) async throws -> ProbeSample {
        try await chat(baseURL: baseURL, model: model, prompt: prompt, maxTokens: maxTokens, tool: nil)
    }
    func chat(baseURL: URL, model: String, prompt: String, maxTokens: Int, tool: PromptToolSpec?) async throws -> ProbeSample {
        requests.append(Request(model: model, prompt: prompt, maxTokens: maxTokens, tool: tool))
        if requests.count == failOnCall { throw Failure.warmup }
        if requests.count == cancelOnCall { withUnsafeCurrentTask { $0?.cancel() } }
        return ProbeSample(text: maxTokens == 1 ? "warm" : "measured \(prompt)", completionTokens: maxTokens == 1 ? 1 : 10,
            timeToFirstTokenSeconds: 0.1, durationSeconds: 1, metricsEstimated: false,
            finishReason: maxTokens == 1 ? "length" : "stop", timeToFirstAnswerSeconds: 0.1)
    }
}

private final class StartDeadlineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(runtime: String, timeout: TimeInterval?)] = []
    var values: [(runtime: String, timeout: TimeInterval?)] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
    func record(_ runtime: String, _ timeout: TimeInterval?) {
        lock.lock()
        recorded.append((runtime, timeout))
        lock.unlock()
    }
}

private actor ProbeEventRecorder {
    private(set) var values: [String] = []
    func record(_ value: String) { values.append(value) }
}

private final class MemoryReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    private let invalidSecond: Bool
    init(invalidSecond: Bool = false) { self.invalidSecond = invalidSecond }
    var count: Int { lock.withLock { value } }
    func read() -> MemorySnapshot? {
        let reading = lock.withLock { value += 1; return value }
        if invalidSecond && reading == 2 { return nil }
        return MemorySnapshot(totalBytes: 128_000_000_000,
            availableBytes: reading == 1 ? 40_000_000_000 : reading == 2 ? 10_000_000_000 : 35_000_000_000)
    }
}

private struct StubProber: EndpointProbing {
    let ready: Bool
    let responder: @Sendable (String) throws -> ProbeSample

    func listModels(baseURL: URL) async -> [String] { [] }

    func isReady(baseURL: URL) async -> Bool { ready }

    func chat(baseURL: URL, model: String, prompt: String, maxTokens: Int) async throws -> ProbeSample {
        let id = CanarySuite.cases.first(where: { $0.prompt == prompt })?.id ?? "unknown"
        return try responder(id)
    }
}

/// Sends an HTTP stream without its terminating chunk, and observes the client's close.
private final class ProbeStreamPeer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "probe-stream-peer")
    private var connections: [NWConnection] = []
    private let body: String
    private let status: Int
    private let healthStatus: Int?
    private let opened: @Sendable () -> Void
    private let closed: @Sendable () -> Void
    var port: UInt16 { listener.port!.rawValue }

    private init(body: String, status: Int, healthStatus: Int?, opened: @escaping @Sendable () -> Void,
                 closed: @escaping @Sendable () -> Void) throws {
        self.body = body; self.status = status; self.healthStatus = healthStatus; self.opened = opened; self.closed = closed
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    static func start(body: String, status: Int, healthStatus: Int? = nil, opened: @escaping @Sendable () -> Void,
                      closed: @escaping @Sendable () -> Void) async throws -> ProbeStreamPeer {
        let peer = try ProbeStreamPeer(body: body, status: status, healthStatus: healthStatus, opened: opened, closed: closed)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peer.listener.stateUpdateHandler = { state in
                switch state {
                case .ready: peer.listener.stateUpdateHandler = nil; continuation.resume()
                case .failed(let error): peer.listener.stateUpdateHandler = nil; continuation.resume(throwing: error)
                default: break
                }
            }
            peer.listener.newConnectionHandler = { connection in
                peer.connections.append(connection)
                connection.start(queue: peer.queue)
                peer.receiveRequest(connection, data: Data())
            }
            peer.listener.start(queue: peer.queue)
        }
        return peer
    }

    private func receiveRequest(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] chunk, _, complete, error in
            guard error == nil else { connection.cancel(); return }
            var data = data; data.append(chunk ?? Data())
            guard data.count < 1_048_576, let request = String(data: data, encoding: .utf8) else { connection.cancel(); return }
            guard let end = request.range(of: "\r\n\r\n") else {
                if complete { connection.cancel() } else { receiveRequest(connection, data: data) }; return
            }
            let header = String(request[..<end.lowerBound])
            let length = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":", maxSplits: 1).last!.trimmingCharacters(in: .whitespaces)) } ?? 0
            guard request[end.upperBound...].utf8.count >= length else { receiveRequest(connection, data: data); return }
            let response: String
            if header.hasPrefix("GET /health "), let healthStatus {
                let healthBody = "{\"status\":\"ok\"}"
                response = "HTTP/1.1 \(healthStatus) Response\r\nContent-Type: application/json\r\nContent-Length: \(healthBody.utf8.count)\r\nConnection: close\r\n\r\n" + healthBody
            } else {
                response = "HTTP/1.1 \(status) Response\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
                    + String(body.utf8.count, radix: 16) + "\r\n" + body + "\r\n"
            }
            connection.send(content: Data(response.utf8), completion: .contentProcessed { [self] error in
                guard error == nil else { connection.cancel(); return }
                opened()
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [self] _, _, complete, error in
                    if complete || error != nil { closed() }
                    connection.cancel()
                }
            })
        }
    }

    func stop() {
        queue.sync {
            listener.newConnectionHandler = nil
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }
}

final class SplashLaunchArgumentTests: XCTestCase {
    func testSplashDraftModelAndChatTemplateReachServeStartArguments() {
        let options = LocalInferenceOptions(splashDraftModel: "/models/drafts/qwen-dflash2", splashChatTemplate: "/templates/chat.jinja")
        let argv = WorkbenchAPI.serveArguments(model: "/models/qwen", runtime: "splash", port: 8094, receipts: "/state",
                                               jit: true, previewHash: "reviewed", requestDefaults: options, profileName: "agent")

        func value(after flag: String) -> String? {
            argv.firstIndex(of: flag).flatMap { argv.index(after: $0) < argv.endIndex ? argv[argv.index(after: $0)] : nil }
        }
        XCTAssertEqual(value(after: "--splash-draft-model"), "/models/drafts/qwen-dflash2")
        XCTAssertEqual(value(after: "--splash-chat-template"), "/templates/chat.jinja")
        XCTAssertEqual(value(after: "--profile"), "agent")
        XCTAssertEqual(argv.suffix(3), ["--confirm", "--preview-hash", "reviewed"])
    }

    func testExtendedSplashAndMLXEngineServingArgumentsAndCodableRoundTrip() throws {
        var tuning = SplashTuning(
            verifyRows: "all",
            cachedStates: "exact",
            kvFormat: "bf16",
            reasoningEffort: "low",
            thinkingBudget: 2048,
            persistentCache: true,
            maxCacheDiskGB: 32,
            expertMemory: .off,
            pleMemory: .gigabytes(4.5),
            sparseKVMemoryGB: 8,
            weightsMode: "auto"
        )
        XCTAssertNil(tuning.problem)
        let decodedTuning = try JSONDecoder().decode(SplashTuning.self, from: JSONEncoder().encode(tuning))
        XCTAssertEqual(decodedTuning, tuning)

        let splashOptions = LocalInferenceOptions(
            splashDraftModel: "/models/drafts/qwen",
            splashMaxMemoryGB: 48,
            splashMaxContextTokens: 65536,
            splashTuning: tuning
        )
        XCTAssertNil(splashOptions.validationError)
        let splashArgv = WorkbenchAPI.serveArguments(
            model: "/models/qwen4", runtime: "splash", port: 8095, receipts: "/state",
            jit: true, previewHash: "reviewed", requestDefaults: splashOptions
        )
        XCTAssertTrue(splashArgv.contains("--splash-max-memory-gb"))
        XCTAssertTrue(splashArgv.contains("48.0"))
        XCTAssertTrue(splashArgv.contains("--splash-max-context"))
        XCTAssertTrue(splashArgv.contains("65536"))
        XCTAssertTrue(splashArgv.contains("--splash-expert-memory-gb"))
        XCTAssertTrue(splashArgv.contains("off"))
        XCTAssertTrue(splashArgv.contains("--splash-ple-memory-gb"))
        XCTAssertTrue(splashArgv.contains("4.5"))
        XCTAssertTrue(splashArgv.contains("--splash-sparse-kv-memory-gb"))
        XCTAssertTrue(splashArgv.contains("--splash-weights"))
        XCTAssertTrue(splashArgv.contains("auto"))

        let textOptions = LocalInferenceOptions(ssdMoEExpertMemoryGB: 12.5)
        XCTAssertNil(textOptions.validationError)
        let textArgv = WorkbenchAPI.serveArguments(
            model: "/models/moe", runtime: "mlx_lm", port: 8092, receipts: "/state",
            jit: true, previewHash: "reviewed", requestDefaults: textOptions
        )
        XCTAssertTrue(textArgv.contains("--ssd-moe-expert-memory-gb"))
        XCTAssertTrue(textArgv.contains("12.5"))
        XCTAssertNotNil(LocalInferenceOptions(m5Prefill: true, ssdMoEExpertMemoryGB: 12.5).validationError)

        let prefixOptions = LocalInferenceOptions(sharedPrefixCacheMiB: 256, sharedPrefixScheduling: "adaptive")
        XCTAssertNil(prefixOptions.validationError)
        let prefixArgv = WorkbenchAPI.serveArguments(
            model: "/models/text", runtime: "mlx_lm", port: 8092, receipts: "/state",
            jit: true, requestDefaults: prefixOptions, apiKeyFile: "/state/key"
        )
        XCTAssertTrue(prefixArgv.contains("--adaptive-prefix-scheduling"))
        XCTAssertNotNil(LocalInferenceOptions(sharedPrefixScheduling: "adaptive").validationError)

        let vlmOptions = LocalInferenceOptions(visionPrefixCacheGiB: 16)
        XCTAssertNil(vlmOptions.validationError)
        let vlmArgv = WorkbenchAPI.serveArguments(
            model: "/models/vl", runtime: "mlx-vlm", port: 8093, receipts: "/state",
            jit: true, previewHash: "reviewed", requestDefaults: vlmOptions
        )
        XCTAssertTrue(vlmArgv.contains("--prefix-cache-gib"))
        XCTAssertTrue(vlmArgv.contains("16"))

        let roundTripped = try JSONDecoder().decode(LocalInferenceOptions.self, from: JSONEncoder().encode(splashOptions))
        XCTAssertEqual(roundTripped, splashOptions)

        tuning.sparseKVMemoryGB = 0
        XCTAssertNotNil(tuning.problem)
    }
}
