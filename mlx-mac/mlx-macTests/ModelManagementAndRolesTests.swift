import Foundation
import XCTest

@testable import mlx_workbench

@MainActor
final class ModelManagementAndRolesTests: XCTestCase {

    // MARK: - Port selection & live server filtering

    func testNextUsablePortIgnoresStoppedAndStaleServersAndRespectsFrontDoor() {
        let stoppedReceipt = ServerInfo(
            repo: "mlx-community/embed", path: nil, runtime: "mlx", port: 8091, pid: 1001,
            state: "stopped", logPath: nil, startedAt: nil, receipt: "/r/1", jit: true
        )
        let staleObservation = ServingServiceObservation(
            id: "stale", sourceID: "engine:/r", providerName: "MLX Workbench",
            modelID: "m", modelPath: "/m", baseURL: "http://127.0.0.1:8091/v1",
            runtime: "mlx", residency: .unloaded, isLocal: true, isWorkbenchManaged: true,
            modelProcessID: nil, reportedMemoryBytes: nil,
            server: stoppedReceipt, host: nil, hostedModel: nil,
            capturedAt: Date().addingTimeInterval(-3600), stale: true
        )
        let liveRunning = ServerInfo(
            repo: "mlx-community/chat", path: nil, runtime: "mlx", port: 8092, pid: 1002,
            state: "running", logPath: nil, startedAt: nil, receipt: "/r/2", jit: true
        )
        let liveObservation = ServingServiceObservation(
            id: "live", sourceID: "engine:/r", providerName: "MLX Workbench",
            modelID: "c", modelPath: "/c", baseURL: "http://127.0.0.1:8092/v1",
            runtime: "mlx", residency: .unloaded, isLocal: true, isWorkbenchManaged: true,
            modelProcessID: 1002, reportedMemoryBytes: nil,
            server: liveRunning, host: nil, hostedModel: nil,
            capturedAt: Date(), stale: false
        )
        let snapshot = ServingInventorySnapshot(services: [staleObservation, liveObservation])
        let liveServers = snapshot.liveServers

        XCTAssertEqual(liveServers.map(\.port), [8092])
        XCTAssertTrue(ServeView.isUsablePort(8091, slots: [], servers: liveServers, reservedPorts: [8090]))
        XCTAssertFalse(ServeView.isUsablePort(8090, slots: [], servers: liveServers, reservedPorts: [8090]))
        XCTAssertFalse(ServeView.isUsablePort(8092, slots: [], servers: liveServers, reservedPorts: [8090]))
        XCTAssertEqual(
            ServeView.nextUsablePort(preferred: 8092, slots: [], servers: liveServers, reservedPorts: [8090]),
            8093
        )
    }

    // MARK: - Degraded supervisor diagnostics & restart

    func testDegradedSupervisorPreservesErrorAndLogPathAndResetsOnRestart() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-degraded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class HarnessState: @unchecked Sendable {
            var shouldFail = true
            var isRunning = false
        }
        let state = HarnessState()
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let logFile = root.appendingPathComponent("server.log")
        try "ImportError: missing model file\n".write(to: logFile, atomically: true, encoding: .utf8)

        let stoppedReceipt = ServerInfo(
            repo: "mlx-community/broken", path: "/Models/broken", runtime: "mlx", port: 8766, pid: 99,
            state: "stopped", logPath: logFile.path, startedAt: nil, receipt: "/r/broken",
            jit: true, lastError: "Worker exited with status 1"
        )
        let runningReceipt = ServerInfo(
            repo: "/Models/broken", path: "/Models/broken", runtime: "mlx", port: 8766, pid: 100,
            state: "running", logPath: logFile.path, startedAt: nil, receipt: "/r/broken",
            jit: true, modelState: "unloaded", memoryPolicy: .automatic
        )

        let lifecycle = ServeLifecycle(
            preview: { _, _ in "preview-hash" },
            start: { _, _, _ in
                if state.shouldFail { throw WorkflowEvidenceError.invalid("Backend startup failed on port 8766") }
                state.isRunning = true
            },
            stop: { _ in
                state.isRunning = false
            },
            jitPreview: { _, _, _ in "jit-hash" },
            jitStart: { _, _, _, _ in
                if state.shouldFail { throw WorkflowEvidenceError.invalid("Backend startup failed on port 8766") }
                state.isRunning = true
            }
        )

        let supervisor = EndpointSupervisor(
            lifecycle: lifecycle,
            statusProvider: { state.isRunning ? [runningReceipt] : [stoppedReceipt] },
            store: JSONStore<EndpointConfig>(fileURL: root.appendingPathComponent("legacy.json")),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json")),
            now: { clock },
            maxRestarts: 2,
            restartWindow: 300
        )

        await supervisor.addSlot(modelPath: "/Models/broken", port: 8766, role: .general, allowUnverified: true, loadOnRequest: true)
        guard let slot = supervisor.fleet.slots.first else {
            return XCTFail("Expected added slot")
        }

        // Within startGrace (10s < 30s), reconcile must NOT burn attempt #2 immediately.
        clock.addTimeInterval(10)
        await supervisor.reconcile()
        XCTAssertEqual(supervisor.slotRestartAttempts[slot.id], 1)

        // Advance past startGrace twice to hit maxRestarts = 2.
        clock.addTimeInterval(35)
        await supervisor.reconcile()
        clock.addTimeInterval(35)
        await supervisor.reconcile()

        guard case .degraded(let reason)? = supervisor.slotStates[slot.id] else {
            return XCTFail("Expected degraded state, got \(String(describing: supervisor.slotStates[slot.id]))")
        }
        XCTAssertTrue(reason.contains("2 restarts"), "Expected restart summary in \(reason)")
        XCTAssertTrue(reason.contains("Worker exited with status 1"), "Real error must be preserved in \(reason)")
        XCTAssertEqual(supervisor.lastLogPath(for: slot.id), logFile.path)

        let row = ServingRow.endpoint(slot: slot, server: nil, service: nil)
        XCTAssertEqual(ServingWorkspacePresentation.attentionReason(row, states: supervisor.slotStates), reason)

        let failedRestart = await supervisor.restartSlot(id: slot.id)
        XCTAssertFalse(failedRestart)
        XCTAssertTrue(supervisor.lastError?.contains("Backend startup failed") == true)

        // Fix backend and restart directly.
        state.shouldFail = false
        let restarted = await supervisor.restartSlot(id: slot.id)
        await supervisor.reconcile()
        XCTAssertTrue(restarted)
        XCTAssertEqual(supervisor.slotRestartAttempts[slot.id], 1)
        XCTAssertNil(supervisor.lastError(for: slot.id))
        XCTAssertEqual(supervisor.slotStates[slot.id], EndpointState.running(modelPath: "/Models/broken", port: 8766))
    }

    // MARK: - RoleRecommendationAdvisor

    func testRoleRecommendationAdvisorMatchesLocalModelsWithoutCatalog() {
        let hardware = HardwareProfile(chip: "Apple M4 Max", model: nil, memoryBytes: 128_000_000_000, macOSVersion: nil)
        let memory = MemorySnapshot(totalBytes: 128_000_000_000, availableBytes: 96_000_000_000)

        func makeModel(name: String, path: String, bytes: Int64, taskType: ModelTaskType, useCases: [String] = []) -> LibraryModel {
            let item = ModelItem(
                path: path, name: name, bytes: bytes, modifiedAt: nil, shard: nil,
                modelKey: name.lowercased(), architecture: nil, quantization: "4bit", parameters: "7B",
                structure: nil, signature: "sig-\(name)", companion: nil, readable: true,
                status: "ready", outputs: [path], tensorCount: nil, error: nil,
                task: ModelTask(type: taskType, useCases: useCases, source: "scan", confidence: "reported")
            )
            return LibraryModel(item: item, readiness: .ready)
        }

        let embed = makeModel(name: "Qwen3-Embedding-4B-4bit", path: "/models/qwen-embed", bytes: 2_500_000_000, taskType: .embedding)
        let coder = makeModel(name: "Qwen3-Coder-30B-4bit", path: "/models/qwen-coder", bytes: 18_000_000_000, taskType: .textLLM, useCases: ["coding", "general_chat"])
        let general = makeModel(name: "Llama-3-8B-Instruct-4bit", path: "/models/llama-instruct", bytes: 5_000_000_000, taskType: .textLLM, useCases: ["general_chat"])

        let recs = RoleRecommendationAdvisor.recommend(
            models: [embed, coder, general],
            slots: [],
            liveServers: [],
            reservedPorts: [8090],
            memory: memory,
            hardware: hardware,
            reserveGB: 4.0,
            verificationStatus: { model in
                model.item.path == general.item.path ? .unverified : .verified(VerificationReport(
                    id: UUID(), modelPath: model.item.path, modelSignature: model.item.signature,
                    workflowRecordID: nil, suiteVersion: 1, canaries: [], tokensPerSecond: 50,
                    timeToFirstTokenSeconds: 0.2, metricsEstimated: false, startedAt: Date(), finishedAt: Date(), outcome: .passed
                ))
            }
        )

        let embedRec = recs.first { $0.role == .embedding }
        let codingRec = recs.first { $0.role == .coding }
        let generalRec = recs.first { $0.role == .general }
        XCTAssertEqual(embedRec?.proposedModel.item.path, embed.item.path)
        XCTAssertEqual(codingRec?.proposedModel.item.path, coder.item.path)
        XCTAssertEqual(generalRec?.proposedModel.item.path, general.item.path)
        // All suggested ports must be unique and non-colliding.
        let ports = recs.map(\.suggestedPort)
        XCTAssertEqual(Set(ports).count, ports.count)
    }

    // MARK: - HFCacheFindingInspector

    func testHFCacheFindingInspectorClassifiesPinnedPartialAndCompleteCopy() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-hf-inspector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hfCache = root.appendingPathComponent("hub", isDirectory: true)
        let sha = String(repeating: "a", count: 40)

        // 1. Intact revision-pinned download (no refs/main, intact weight file)
        let pinnedDir = hfCache.appendingPathComponent("models--org--pinned-model/snapshots/\(sha)", isDirectory: true)
        try FileManager.default.createDirectory(at: pinnedDir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: pinnedDir.appendingPathComponent("model.safetensors"))

        // 2. Partial download with .incomplete blob
        let partialBlobs = hfCache.appendingPathComponent("models--org--partial-model/blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: partialBlobs, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 2048).write(to: partialBlobs.appendingPathComponent("abc.incomplete"))

        // 3. Stale incomplete cache where ready copy already exists in Library
        let staleBlobs = hfCache.appendingPathComponent("models--org--duplicate-model/blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: staleBlobs, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 1024).write(to: staleBlobs.appendingPathComponent("def.incomplete"))
        var readyItem = ModelItem(
            path: root.appendingPathComponent("managed/org/duplicate-model/\(sha)").path,
            name: "duplicate-model", bytes: 4_000_000_000, modifiedAt: nil, shard: nil,
            modelKey: "dup", architecture: nil, quantization: "4bit", parameters: nil,
            structure: nil, signature: "sig", companion: nil, readable: true,
            status: "ready", outputs: [], tensorCount: nil, error: nil, task: nil
        )
        readyItem.repo = "org/duplicate-model"
        let readyModel = LibraryModel(item: readyItem, readiness: .ready)

        let findings = [
            DoctorFinding(path: "org/pinned-model", kind: DoctorFinding.incompleteDownloadCode, message: nil, size: nil, model: "org/pinned-model"),
            DoctorFinding(path: "org/partial-model", kind: DoctorFinding.incompleteDownloadCode, message: nil, size: nil, model: "org/partial-model"),
            DoctorFinding(path: "org/duplicate-model", kind: DoctorFinding.incompleteDownloadCode, message: nil, size: nil, model: "org/duplicate-model")
        ]

        let diagnoses = HFCacheFindingInspector.inspect(
            findings: findings,
            hfCacheRoot: hfCache.path,
            models: [readyModel],
            protectedPaths: []
        )

        let pinned = try XCTUnwrap(diagnoses["org/pinned-model"])
        if case .intactRevisionPinned(let revs) = pinned.status {
            XCTAssertEqual(revs, [sha])
        } else {
            XCTFail("Expected intactRevisionPinned, got \(pinned.status)")
        }
        XCTAssertFalse(pinned.isSafeBatchTrashCandidate)
        XCTAssertEqual(pinned.totalBytes, 4096)

        let partial = try XCTUnwrap(diagnoses["org/partial-model"])
        if case .partialDownload(let count, let bytes) = partial.status {
            XCTAssertEqual(count, 1)
            XCTAssertEqual(bytes, 2048)
        } else {
            XCTFail("Expected partialDownload, got \(partial.status)")
        }
        XCTAssertTrue(partial.isSafeBatchTrashCandidate)
        XCTAssertTrue(partial.canResumeOrRedownload)

        let duplicate = try XCTUnwrap(diagnoses["org/duplicate-model"])
        if case .staleWithCompleteCopy(let paths, let incompleteFiles) = duplicate.status {
            XCTAssertEqual(paths, [readyItem.path])
            XCTAssertEqual(incompleteFiles, 1)
        } else {
            XCTFail("Expected staleWithCompleteCopy, got \(duplicate.status)")
        }
        XCTAssertTrue(duplicate.isSafeBatchTrashCandidate)
    }

    // MARK: - DiskLedger clarity & protected keeper

    func testDiskLedgerExplainsProtectedKeeperAndMultipleVersions() {
        let gb: Int64 = 1_000_000_000
        let items = [
            StoredModel(path: "/m/mlx/Alpha-4bit", kind: "folder", format: "mlx", name: "Alpha-4bit", modelKey: "alpha",
                        root: "/m", store: "folder", bytes: 4 * gb, files: [StoredFile(id: "1:1", path: "/m/mlx/Alpha-4bit/m.safetensors", bytes: 4 * gb)]),
            StoredModel(path: "/m/gguf/Alpha-Q8.gguf", kind: "gguf", format: "gguf", name: "Alpha-Q8.gguf", modelKey: "alpha",
                        root: "/m", store: "folder", bytes: 8 * gb, files: [StoredFile(id: "1:2", path: "/m/gguf/Alpha-Q8.gguf", bytes: 8 * gb)])
        ]
        let family = ModelFamily(familyID: "shape:alpha", name: "Alpha", members: items.map(\.path), bytes: 12 * gb)
        let storage = ScanStorage(diskBytes: 12 * gb, roots: [], stores: [], items: items)
        let models = DiskLedger.models(storage: storage, families: [family], protectedPaths: ["/m/mlx/Alpha-4bit"])
        let suggestions = DiskLedger.suggestions(models: models, items: items, duplicates: [], staleBefore: Date())
        XCTAssertEqual(suggestions.count, 1)
        XCTAssertEqual(suggestions[0].kind, DiskSuggestion.Kind.otherVersions)
        XCTAssertEqual(suggestions[0].reasonTitle, "Extra versions")
        XCTAssertEqual(suggestions[0].remove, ["/m/gguf/Alpha-Q8.gguf"])
        XCTAssertTrue(suggestions[0].detail.contains("serving or protected"))
    }

    // MARK: - Library columns & Verification queue

    func testLibraryRowSortKeysAndVerificationQueue() async throws {
        let store = VerificationStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-verify-queue-\(UUID().uuidString).json"))
        let probe = ServeProbe(
            lifecycle: ServeLifecycle(preview: { _, _ in "h" }, start: { _, _, _ in }, stop: { _ in }),
            prober: NoopProber(),
            readyPollIntervalNanoseconds: 1_000_000,
            pickPort: { 9999 }
        )
        let coordinator = VerificationCoordinator(probe: probe, store: store)
        coordinator.taskType = { _ in .textLLM }
        coordinator.verifyBatch([
            (path: "/Models/a", signature: "s1"),
            (path: "/Models/a", signature: "s1"), // duplicate ignored
            (path: "/Models/b", signature: "s2")
        ])
        XCTAssertEqual(coordinator.queuedModelPaths.count, 1)
        coordinator.cancelVerification()
        XCTAssertTrue(coordinator.queuedModelPaths.isEmpty)
        XCTAssertEqual(coordinator.activeModelPath, "/Models/a")

        // Check LibrarySortColumn parameters & verification sorting
        let m1 = ModelItem(path: "/m/a", name: "Alpha", bytes: 4_000_000_000, modifiedAt: nil, shard: nil,
                           modelKey: "a", architecture: nil, quantization: "4bit", parameters: "35B",
                           structure: nil, signature: "s1", companion: nil, readable: true, status: "ready",
                           outputs: [], tensorCount: nil, error: nil, task: nil)
        let m2 = ModelItem(path: "/m/b", name: "Beta", bytes: 2_000_000_000, modifiedAt: nil, shard: nil,
                           modelKey: "b", architecture: nil, quantization: "4bit", parameters: "8B",
                           structure: nil, signature: "s2", companion: nil, readable: true, status: "ready",
                           outputs: [], tensorCount: nil, error: nil, task: nil)
        let r1 = LibraryRow.variant(LibraryModel(item: m1, readiness: .ready))
        let r2 = LibraryRow.variant(LibraryModel(item: m2, readiness: .ready))
        let sortedByParams = [r1, r2].sorted(using: LibrarySortColumn.parameters.comparators(ascending: true))
        XCTAssertEqual(sortedByParams.map(\.name), ["Beta", "Alpha"])
    }

    func testLibraryServingStatusFiltersStoppedAndStaleAndUsesSuccessTone() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var snapshot = ServingInventorySnapshot.make(
            engine: [
                ServerInfo(path: "/models/live", port: 8091, pid: 101, state: "running", modelState: "unloaded"),
                ServerInfo(path: "/models/stopped", port: 8092, pid: 102, state: "stopped", modelState: "unloaded"),
                ServerInfo(path: "/models/stale", port: 8093, pid: 103, state: "running", modelState: "unloaded"),
                ServerInfo(path: "/models/failed", port: 8094, pid: 104, state: "running", modelState: "failed")
            ],
            hosts: [],
            managedReceipts: "/receipts",
            capturedAt: now
        )
        if let staleIdx = snapshot.services.firstIndex(where: { $0.modelPath == "/models/stale" }) {
            snapshot.services[staleIdx].stale = true
        }

        XCTAssertEqual(LibraryView.servingPaths(in: snapshot), Set(["/models/live"]))
        XCTAssertEqual(snapshot.servingCount, 1)

        func makeModel(_ path: String, _ name: String) -> LibraryModel {
            let item = ModelItem(
                path: path, name: name, bytes: 1, modifiedAt: nil, shard: nil,
                modelKey: name, architecture: nil, quantization: nil, parameters: nil,
                structure: nil, signature: "sig-\(name)", companion: nil, readable: true,
                status: "ready", outputs: [], tensorCount: nil, error: nil
            )
            return LibraryModel(item: item, readiness: .ready)
        }

        XCTAssertEqual(ServingInventoryPresentation.linkedServices(for: makeModel("/models/live", "Live"), in: snapshot).map(\.modelPath), ["/models/live"])
        XCTAssertTrue(ServingInventoryPresentation.linkedServices(for: makeModel("/models/stopped", "Stopped"), in: snapshot).isEmpty)
        XCTAssertTrue(ServingInventoryPresentation.linkedServices(for: makeModel("/models/stale", "Stale"), in: snapshot).isEmpty)
        XCTAssertTrue(ServingInventoryPresentation.linkedServices(for: makeModel("/models/failed", "Failed"), in: snapshot).isEmpty)

        let servingStatus = LibraryRowStatus.resolve(readiness: .ready, verification: .unverified, isServing: true)
        XCTAssertEqual(servingStatus.title, "Serving")
        XCTAssertEqual(servingStatus.tone, .success)

        let unverifiedStatus = LibraryRowStatus.resolve(readiness: .ready, verification: .unverified, isServing: false)
        XCTAssertEqual(unverifiedStatus.title, "Unchecked")
        XCTAssertEqual(unverifiedStatus.tone, .neutral)
    }

    func testVerificationSupportsTaskTypesVisionProbeAndDismissableErrors() async throws {
        // 1. Supported vs unsupported task types
        XCTAssertTrue(VerificationCoordinator.supportsVerification(for: nil))
        XCTAssertTrue(VerificationCoordinator.supportsVerification(for: .textLLM))
        XCTAssertTrue(VerificationCoordinator.supportsVerification(for: .visionLanguage))
        XCTAssertTrue(VerificationCoordinator.supportsVerification(for: .speechToText))
        XCTAssertTrue(VerificationCoordinator.supportsVerification(for: .classification))
        XCTAssertTrue(VerificationCoordinator.supportsVerification(for: .imageGeneration))
        XCTAssertFalse(VerificationCoordinator.supportsVerification(for: .embedding))
        XCTAssertFalse(VerificationCoordinator.supportsVerification(for: .textToSpeech))
        XCTAssertFalse(VerificationCoordinator.supportsVerification(for: .musicGeneration))
        XCTAssertFalse(VerificationCoordinator.supportsVerification(for: .meshGeneration))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-verify-routing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VerificationStore(fileURL: root.appendingPathComponent("reports.json"))

        final class Counter: @unchecked Sendable {
            var textCalls = 0
            var visionCalls = 0
        }
        let counter = Counter()

        let textProbe = ServeProbe(
            lifecycle: ServeLifecycle(
                preview: { _, _ in "hash-text" },
                start: { _, _, _ in counter.textCalls += 1 },
                stop: { _ in }
            ),
            prober: CanaryPassingProber(),
            readyPollIntervalNanoseconds: 1_000_000,
            pickPort: { 9991 }
        )
        let visionProbe = ServeProbe(
            lifecycle: ServeLifecycle(
                preview: { _, _ in "hash-vision" },
                start: { _, _, _ in counter.visionCalls += 1 },
                stop: { _ in }
            ),
            prober: CanaryPassingProber(),
            readyPollIntervalNanoseconds: 1_000_000,
            pickPort: { 9992 }
        )

        let coordinator = VerificationCoordinator(probe: textProbe, store: store)
        coordinator.visionProbe = visionProbe
        coordinator.taskType = { path in
            if path.contains("embed") { return .embedding }
            if path.contains("vlm") { return .visionLanguage }
            return .textLLM
        }
        await coordinator.waitForHistory()

        // 2. Unsupported task fails fast and exposes clear dismissable error
        coordinator.enqueue(modelPath: "/models/qwen-embed", signature: "sig-e")
        for _ in 0..<50 where coordinator.activeModelPath != nil || coordinator.lastError == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let err = try XCTUnwrap(coordinator.runError(for: "/models/qwen-embed"))
        XCTAssertTrue(err.localizedCaseInsensitiveContains("embedding"), "Expected embedding error, got \(err)")
        XCTAssertEqual(counter.textCalls, 0)
        XCTAssertEqual(counter.visionCalls, 0)

        coordinator.dismissError(for: "/models/qwen-embed")
        XCTAssertNil(coordinator.runError(for: "/models/qwen-embed"))
        XCTAssertNil(coordinator.lastError)

        // 3. Vision-language routes to visionProbe (without --thinking off)
        coordinator.enqueue(modelPath: "/models/qwen-vlm", signature: "sig-v")
        for _ in 0..<100 where coordinator.activeModelPath != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .verified = coordinator.status(for: "/models/qwen-vlm", signature: "sig-v") {
            XCTAssertEqual(counter.visionCalls, 1)
            XCTAssertEqual(counter.textCalls, 0)
        } else {
            XCTFail("Expected VLM model to pass verification through visionProbe; error=\(coordinator.runError(for: "/models/qwen-vlm") ?? "nil")")
        }

        // 4. Rapid cancel followed immediately by new enqueue preserves new run state
        coordinator.enqueue(modelPath: "/models/slow-llm", signature: "sig-l")
        coordinator.cancelVerification()
        coordinator.enqueue(modelPath: "/models/fast-llm", signature: "sig-l2")
        for _ in 0..<100 where coordinator.activeModelPath != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .verified = coordinator.status(for: "/models/fast-llm", signature: "sig-l2") {
            XCTAssertEqual(counter.textCalls, 1)
        } else {
            XCTFail("Expected fast-llm to complete cleanly after cancelling prior task")
        }
    }

    func testLibraryRoleAssignmentPlanAndCompatibleRoles() {
        func model(path: String, taskType: ModelTaskType, readiness: ModelReadiness = .ready) -> LibraryModel {
            let item = ModelItem(
                path: path, name: URL(fileURLWithPath: path).lastPathComponent, bytes: 2_000_000_000,
                modifiedAt: nil, shard: nil, modelKey: nil, architecture: nil, quantization: "4bit", parameters: "4B",
                structure: nil, signature: "sig-\(path)", companion: nil, readable: true, status: "ready",
                outputs: [], tensorCount: nil, error: nil,
                task: ModelTask(type: taskType, useCases: [], source: "scan", confidence: "reported")
            )
            return LibraryModel(item: item, readiness: readiness)
        }

        let embed = model(path: "/models/qwen-embed", taskType: .embedding)
        let llm = model(path: "/models/llama-chat", taskType: .textLLM)
        let projector = model(path: "/models/mmproj", taskType: .visionProjector, readiness: .companion)

        XCTAssertEqual(LibraryView.compatibleRoles(for: embed), [.embedding])
        XCTAssertTrue(LibraryView.compatibleRoles(for: llm).contains(.general))
        XCTAssertTrue(LibraryView.compatibleRoles(for: llm).contains(.coding))
        XCTAssertTrue(LibraryView.compatibleRoles(for: projector).isEmpty)

        // 1. Free role picks next non-colliding port (skipping live servers & reserved front door).
        let liveEmbedPortServer = ServerInfo(path: "/models/other", port: ServingRole.embedding.defaultPort, pid: 11, state: "running")
        let addPlan = LibraryView.planRoleAssignment(
            model: embed,
            role: .embedding,
            slots: [],
            liveServers: [liveEmbedPortServer],
            reservedPorts: [ServingRole.embedding.defaultPort + 1]
        )
        XCTAssertEqual(addPlan, .reviewAdd(port: ServingRole.embedding.defaultPort + 2))

        // 2. Role held by another model proposes swap on that slot.
        let otherSlot = EndpointSlot(enabled: true, port: ServingRole.embedding.defaultPort, modelPath: "/models/old-embed", role: .embedding)
        let swapPlan = LibraryView.planRoleAssignment(
            model: embed,
            role: .embedding,
            slots: [otherSlot],
            liveServers: [],
            reservedPorts: []
        )
        XCTAssertEqual(swapPlan, .reviewSwap(slot: otherSlot))

        // 3. Model already has a slot without this role updates its slot and clears any holder.
        let llmSlot = EndpointSlot(enabled: true, port: 8091, modelPath: llm.item.path, role: .general)
        let codingSlot = EndpointSlot(enabled: true, port: 8092, modelPath: "/models/other-coder", role: .coding)
        let updatePlan = LibraryView.planRoleAssignment(
            model: llm,
            role: .coding,
            slots: [llmSlot, codingSlot],
            liveServers: [],
            reservedPorts: []
        )
        XCTAssertEqual(updatePlan, .updateSlot(slotID: llmSlot.id, clearRoleFromSlotID: codingSlot.id))

        // 4. Already assigned to requested role returns .alreadyAssigned.
        let samePlan = LibraryView.planRoleAssignment(
            model: llm,
            role: .general,
            slots: [llmSlot],
            liveServers: [],
            reservedPorts: []
        )
        XCTAssertEqual(samePlan, .alreadyAssigned)
    }

    // MARK: - Stale JIT receipt cleanup & compact sidebar status

    func testReconcileCleansStaleManagedJITReceiptBeforeStarting() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-stale-jit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class HarnessState: @unchecked Sendable {
            var staleReceiptPresent = true
            var isRunning = false
            var stoppedPIDs: [Int] = []
        }
        let state = HarnessState()

        let modelPath = "/Users/dev/.models/mlx/Qwen3-VL-8B-Instruct-MLX-4bit"
        let managedReceipts = root.appendingPathComponent("receipts", isDirectory: true).path
        let staleReceipt = ServerInfo(
            repo: nil,
            path: modelPath,
            runtime: "mlx-vlm",
            port: 8093,
            pid: 53360,
            state: "stopped",
            logPath: nil,
            startedAt: "2026-12-12T07:35:40+00:00",
            receipt: "\(managedReceipts)/.mlx-agent-receipts/serve/8093.json",
            jit: true,
            receiptsDirectory: managedReceipts
        )
        let runningReceipt = ServerInfo(
            repo: nil,
            path: modelPath,
            runtime: "mlx-vlm",
            port: 8093,
            pid: 53400,
            state: "running",
            logPath: nil,
            startedAt: "2026-12-17T08:00:00+00:00",
            receipt: "\(managedReceipts)/.mlx-agent-receipts/serve/8093.json",
            jit: true,
            modelState: "unloaded",
            memoryPolicy: .automatic,
            receiptsDirectory: managedReceipts
        )

        let lifecycle = ServeLifecycle(
            preview: { _, _ in "preview-hash" },
            start: { _, _, _ in state.isRunning = true },
            stop: { _ in
                throw WorkflowEvidenceError.invalid("Stale receipt cleanup must use its captured identity.")
            },
            stopStaleReceipt: { receipt in
                if let pid = receipt.pid { state.stoppedPIDs.append(pid) }
                if receipt.port == 8093 { state.staleReceiptPresent = false }
            },
            jitPreview: { _, _, _ in "jit-hash" },
            jitStart: { _, _, _, _ in
                if state.staleReceiptPresent {
                    throw WorkflowEvidenceError.invalid("Model ownership cannot be established. Inspect the model service and its owned processes before retrying.")
                }
                state.isRunning = true
            }
        )

        let supervisor = EndpointSupervisor(
            lifecycle: lifecycle,
            statusProvider: {
                if state.isRunning { return [runningReceipt] }
                return state.staleReceiptPresent ? [staleReceipt] : []
            },
            store: JSONStore<EndpointConfig>(fileURL: root.appendingPathComponent("legacy.json")),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json")),
            now: { Date(timeIntervalSince1970: 2_000_000) }
        )
        supervisor.managedReceiptsDirectory = managedReceipts

        await supervisor.addSlot(modelPath: modelPath, port: 8093, role: .vision, allowUnverified: true, loadOnRequest: true)
        guard let slot = supervisor.fleet.slots.first else {
            return XCTFail("Expected vision slot to be added")
        }

        XCTAssertEqual(state.stoppedPIDs, [53360], "Expected stale JIT receipt to be stopped before jitStart")
        XCTAssertFalse(state.staleReceiptPresent)
        XCTAssertTrue(state.isRunning)

        await supervisor.reconcile()
        XCTAssertEqual(supervisor.slotStates[slot.id], EndpointState.running(modelPath: modelPath, port: 8093))
    }

    func testCompactServingStatusStaysConciseWhilePreservingAttentionReason() {
        let slot = EndpointSlot(
            enabled: true,
            port: 8093,
            modelPath: "/Models/Qwen3-VL-8B-Instruct-MLX-4bit",
            role: .vision
        )
        let longError = "Model ownership cannot be established. Inspect the model service and its owned processes before retrying."
        let degradedRow = ServingRow.endpoint(slot: slot, server: nil, service: nil)
        let degradedStates: [UUID: EndpointState] = [slot.id: .degraded(reason: longError)]

        XCTAssertEqual(ServingWorkspacePresentation.compactStatus(degradedRow, states: degradedStates), "Degraded")
        XCTAssertEqual(ServingWorkspacePresentation.status(degradedRow, states: degradedStates), "Degraded: \(longError)")
        XCTAssertEqual(ServingWorkspacePresentation.attentionReason(degradedRow, states: degradedStates), longError)
        XCTAssertEqual(MenuBarPresentation.rowStatus(degradedRow, states: degradedStates), ":8093 · Degraded")

        let mismatchStates: [UUID: EndpointState] = [slot.id: .modelMismatch(servedModel: "other-model", port: 8093)]
        XCTAssertEqual(ServingWorkspacePresentation.compactStatus(degradedRow, states: mismatchStates), "Model mismatch")

        let unavailableStates: [UUID: EndpointState] = [slot.id: .statusUnavailable(reason: "Engine timed out")]
        XCTAssertEqual(ServingWorkspacePresentation.compactStatus(degradedRow, states: unavailableStates), "Status unavailable")
    }

    func testEndpointSlotRuntimeCodableAndServeLaunch() throws {
        let legacyJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "enabled": true,
          "port": 8095,
          "modelPath": "/Models/Qwen4-35B-A3B-4bit"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(EndpointSlot.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.runtime)
        XCTAssertEqual(try ServeLaunch.saved(decodedLegacy).runtime, "auto")

        var splashSlot = decodedLegacy
        splashSlot.runtime = "splash"
        let encoded = try JSONEncoder().encode(splashSlot)
        let roundTripped = try JSONDecoder().decode(EndpointSlot.self, from: encoded)
        XCTAssertEqual(roundTripped.runtime, "splash")
        XCTAssertEqual(try ServeLaunch.saved(roundTripped).runtime, "splash")

        var strataSlot = decodedLegacy
        strataSlot.runtime = "strata"
        XCTAssertEqual(try ServeLaunch.saved(strataSlot).runtime, "strata")
    }

    func testLargeContextAndTokenLimits() throws {
        XCTAssertTrue(LocalInferenceBounds.maximumTokens.contains(256))
        XCTAssertTrue(LocalInferenceBounds.maximumTokens.contains(262_144))
        XCTAssertTrue(LocalInferenceBounds.maximumTokens.contains(1_048_576))
        XCTAssertFalse(LocalInferenceBounds.maximumTokens.contains(1_048_577))
        XCTAssertFalse(LocalInferenceBounds.maximumTokens.contains(255))

        var opts = LocalInferenceOptions()
        opts.maximumTokens = 1_048_576
        opts.topP = 0.95
        opts.topK = 40
        opts.minP = 0.05
        opts.repetitionPenalty = 1.1
        opts.presencePenalty = 0.2
        opts.frequencyPenalty = -0.2
        opts.seed = 42
        XCTAssertNil(opts.validationError)
        let encoded = try JSONEncoder().encode(opts)
        let decoded = try JSONDecoder().decode(LocalInferenceOptions.self, from: encoded)
        XCTAssertEqual(decoded.maximumTokens, 1_048_576)
        XCTAssertEqual(decoded.topK, 40)
        XCTAssertEqual(decoded.minP, 0.05)
        XCTAssertEqual(decoded.repetitionPenalty, 1.1)
        XCTAssertEqual(decoded.presencePenalty, 0.2)
        XCTAssertEqual(decoded.frequencyPenalty, -0.2)
        XCTAssertEqual(decoded.seed, 42)

        opts.topK = 201
        XCTAssertNotNil(opts.validationError)

        for largeContext in [131_072, 262_144, 524_288, 1_048_576] {
            XCTAssertTrue(SystemResourceMonitor.contextOptions.contains(largeContext))
        }
        XCTAssertEqual(SystemResourceMonitor.parseCustomContext("1,048,576"), 1_048_576)
        XCTAssertNil(SystemResourceMonitor.parseCustomContext(String(Int.max)))
    }

    func testAudioCodecNeverAcceptedOrRecommendedForCodingOrChatRoles() {
        let hardware = HardwareProfile(chip: "Apple M4 Max", model: nil, memoryBytes: 128_000_000_000, macOSVersion: nil)
        let memory = MemorySnapshot(totalBytes: 128_000_000_000, availableBytes: 96_000_000_000)

        func makeModel(name: String, path: String, bytes: Int64, architecture: String = "llama", taskType: ModelTaskType?, useCases: [String] = []) -> LibraryModel {
            let item = ModelItem(
                path: path, name: name, bytes: bytes, modifiedAt: nil, shard: nil,
                modelKey: name.lowercased(), architecture: architecture, quantization: "fp16", parameters: nil,
                structure: nil, signature: "sig-\(name)", companion: nil, readable: true,
                status: "ready", outputs: [path], tensorCount: nil, error: nil,
                task: taskType.map { ModelTask(type: $0, useCases: useCases, source: "default", confidence: "likely") }
            )
            return LibraryModel(item: item, readiness: .ready)
        }

        // Even if a stale scan mislabeled it as textLLM or left task nil, coding/chat roles must reject it.
        let mislabeledCodec = makeModel(name: "descript-audio-codec-44khz", path: "/models/mlx-community/descript-audio-codec-44khz", bytes: 300_000_000, architecture: "dac", taskType: .textLLM, useCases: ["coding", "general_chat"])
        let untypedCodec = makeModel(name: "encodec-24khz", path: "/models/mlx-community/encodec-24khz", bytes: 200_000_000, architecture: "dac", taskType: nil)
        let tokenizerModel = makeModel(name: "S3TokenizerV2", path: "/models/mlx-community/S3TokenizerV2", bytes: 80_000_000, architecture: "s3", taskType: .textLLM, useCases: ["general_chat"])
        let realCoder = makeModel(name: "Qwen3-Coder-30B-4bit", path: "/models/mlx-community/Qwen3-Coder-30B-4bit", bytes: 18_000_000_000, architecture: "qwen3", taskType: .textLLM, useCases: ["coding", "general_chat"])

        for role in [ServingRole.coding, .general, .reasoning, .vision] {
            XCTAssertFalse(ServingRolesPresentation.accepts(role, mislabeledCodec), "Codec must not be eligible for \(role)")
            XCTAssertFalse(ServingRolesPresentation.accepts(role, untypedCodec), "Codec must not be eligible for \(role)")
            XCTAssertFalse(ServingRolesPresentation.accepts(role, tokenizerModel), "Audio tokenizer must not be eligible for \(role)")
        }
        XCTAssertTrue(ServingRolesPresentation.accepts(.coding, realCoder))

        let recs = RoleRecommendationAdvisor.recommend(
            models: [mislabeledCodec, untypedCodec],
            slots: [],
            liveServers: [],
            reservedPorts: [8090],
            memory: memory,
            hardware: hardware,
            reserveGB: 4.0,
            verificationStatus: { _ in .unverified }
        )
        XCTAssertFalse(recs.contains { $0.proposedModel.item.path.contains("codec") })
    }

    func testManagedDirectorySelectionRecognizesCommitLayout() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("managed-layout-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let commit = String(repeating: "a", count: 40)
        let modelDir = root.appendingPathComponent("managed/OsaurusAI/Inkling-2-Mini-JANGH2/\(commit)", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let matched = ManagedModelInstallStore.managedDirectorySelection(
            path: modelDir.path, repo: "osaurusai/inkling-2-mini-jangh2", root: root.path
        )
        XCTAssertEqual(matched?.revision, commit)
        XCTAssertNil(ManagedModelInstallStore.managedDirectorySelection(path: modelDir.path, repo: "other/repo", root: root.path))
    }

    func testModelGenerationDefaultsReadsConfigFilesAndRespectsCaps() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gen-defaults-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        try """
        {"temperature": 0.65, "top_p": 0.92, "top_k": 40, "min_p": 0.05, "repetition_penalty": 1.1}
        """.write(to: root.appendingPathComponent("generation_config.json"), atomically: true, encoding: .utf8)
        try """
        {"text_config": {"max_position_embeddings": 262144}}
        """.write(to: root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)

        let parsed = try XCTUnwrap(ModelGenerationDefaults.read(modelPath: root.path))
        XCTAssertEqual(parsed.temperature, 0.65)
        XCTAssertEqual(parsed.topP, 0.92)
        XCTAssertEqual(parsed.topK, 40)
        XCTAssertEqual(parsed.minP, 0.05)
        XCTAssertEqual(parsed.repetitionPenalty, 1.1)
        XCTAssertEqual(parsed.maxPositionEmbeddings, 262_144)
        XCTAssertTrue(parsed.summaryChips.contains("Context 256K"))
    }

    func testEndpointSupervisorUpdateSlotRuntimeAndLastErrorPreservation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("endpoint-runtime-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let modelPath = root.appendingPathComponent("Qwen4-35B-A3B-4bit").path
        try FileManager.default.createDirectory(atPath: modelPath, withIntermediateDirectories: true)

        final class Box: @unchecked Sendable {
            var startedRuntimes: [String] = []
            var runningRuntime: String?
            var failNextStart = false
        }
        let box = Box()

        let supervisor = EndpointSupervisor(
            lifecycle: ServeLifecycle(
                preview: { _, _ in "preview-hash" },
                start: { _, _, _ in
                    if box.failNextStart {
                        box.failNextStart = false
                        throw WorkflowEvidenceError.invalid("No declared serving backend implements this model architecture.")
                    }
                },
                stop: { _ in box.runningRuntime = nil }
            ),
            statusProvider: {
                guard let running = box.runningRuntime else { return [] }
                return [ServerInfo(
                    repo: "mlx-community/Qwen4-35B-A3B-4bit",
                    path: modelPath,
                    runtime: running,
                    port: 8095,
                    pid: 4242,
                    state: "running",
                    logPath: nil,
                    startedAt: "2026-12-17T08:00:00+00:00",
                    receipt: root.appendingPathComponent("8095.json").path,
                    jit: false
                )]
            },
            store: JSONStore<EndpointConfig>(fileURL: root.appendingPathComponent("legacy.json")),
            fleetStore: JSONStore<EndpointFleetConfig>(fileURL: root.appendingPathComponent("fleet.json")),
            now: { Date(timeIntervalSince1970: 2_000_000) }
        )
        supervisor.runtimeLifecycle = { runtime, _ in
            ServeLifecycle(
                preview: { _, _ in "runtime-hash-\(runtime)" },
                start: { _, _, _ in
                    box.startedRuntimes.append(runtime)
                    box.runningRuntime = runtime
                },
                stop: { _ in box.runningRuntime = nil }
            )
        }

        // First add a failing auto slot -> records per-slot degraded error
        box.failNextStart = true
        await supervisor.addSlot(modelPath: modelPath, port: 8095, role: .coding, allowUnverified: true, loadOnRequest: false)
        guard let slot = supervisor.fleet.slots.first else {
            return XCTFail("Expected coding slot")
        }
        XCTAssertNotNil(supervisor.lastError(for: slot.id))

        // User-action lastError survives a subsequent healthy reconcile() tick
        let invalidResult = await supervisor.updateSlotRuntime(id: slot.id, runtime: "invalid_runtime")
        XCTAssertFalse(invalidResult)
        let savedActionError = supervisor.lastError
        XCTAssertNotNil(savedActionError)
        await supervisor.reconcile()
        XCTAssertEqual(supervisor.lastError, savedActionError)

        // Switching to explicit Splash runtime starts with Splash and persists slot.runtime
        let switched = await supervisor.updateSlotRuntime(id: slot.id, runtime: "splash", enableIfDisabled: true)
        XCTAssertTrue(switched)
        XCTAssertEqual(supervisor.fleet.slots.first?.runtime, "splash")
        XCTAssertEqual(box.startedRuntimes, ["splash"])
        XCTAssertNil(supervisor.lastError)

        let refused = await supervisor.updateSlotRuntime(id: slot.id, runtime: "mlx_lm")
        XCTAssertFalse(refused)
        XCTAssertEqual(supervisor.fleet.slots.first?.runtime, "splash")
        XCTAssertEqual(box.runningRuntime, "splash")
        XCTAssertEqual(box.startedRuntimes, ["splash"])
    }

    func testTaskDestinationOriginLabelOmitsTimestamps() throws {
        let server = ServerInfo(
            repo: "Qwen-Image-2.1-Uncensored-MLX-8bit",
            path: "/Models/Qwen-Image",
            runtime: "tasks",
            port: 8097,
            pid: 9012,
            state: "running",
            logPath: nil,
            startedAt: "2026-12-17T03:11:12+00:00",
            receipt: "/tmp/receipts/.mlx-agent-receipts/serve/8097.json",
            jit: true,
            receiptsDirectory: "/tmp/receipts",
            processStartedAt: "2026-12-17T03:11:10+00:00",
            taskKinds: ["image-generation"]
        )
        let origin = try ServedTaskOrigin(server: server)
        XCTAssertEqual(TaskDestinationPanel.originLabel(origin, isRunning: true), "Server :8097 · Running")
        XCTAssertEqual(TaskDestinationPanel.originLabel(origin, isRunning: false), "Server :8097 · Recorded session")
    }

    func testUserNoticeParsesBridgeErrorAndExtractsCleanPath() {
        let bridgeError = BridgeError.remote(
            code: "source_already_cached",
            message: "This revision already has a Hugging Face cache snapshot at /Users/dev/.cache/huggingface/hub/models--org--model/snapshots/abc123.",
            remediation: "Scan or register that cache and use its existing source."
        )
        let notice = UserNotice.from(bridgeError)
        XCTAssertEqual(notice.kind, .error)
        XCTAssertEqual(notice.code, "source_already_cached")
        XCTAssertEqual(notice.remediation, "Scan or register that cache and use its existing source.")
        XCTAssertEqual(notice.path, "/Users/dev/.cache/huggingface/hub/models--org--model/snapshots/abc123")
    }

    func testHFCacheFindingInspectorPrefersFindingPathAndResolvesSymlinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hf-finding-symlink-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let customCache = root.appendingPathComponent("custom-hf-cache", isDirectory: true)
        let repoCache = customCache.appendingPathComponent("models--org--demo", isDirectory: true)
        let incompleteBlob = repoCache.appendingPathComponent("blobs/part.incomplete")
        let snapshotDir = repoCache.appendingPathComponent("snapshots/rev1", isDirectory: true)
        try FileManager.default.createDirectory(at: incompleteBlob.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: incompleteBlob)

        // Separate clean ready model outside customCache, referenced through a symlink
        let cleanReal = root.appendingPathComponent("ready-real/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: cleanReal, withIntermediateDirectories: true)
        let symlinkParent = root.appendingPathComponent("ready-links", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkParent, withIntermediateDirectories: true)
        let symlinkReady = symlinkParent.appendingPathComponent("demo")
        try FileManager.default.createSymbolicLink(at: symlinkReady, withDestinationURL: cleanReal)

        var readyItem = ModelItem(
            path: symlinkReady.path,
            name: "demo",
            bytes: 100,
            modifiedAt: nil,
            shard: nil,
            modelKey: "org/demo",
            architecture: nil,
            quantization: "4bit",
            parameters: nil,
            structure: nil,
            signature: "sig-demo",
            companion: nil,
            readable: true,
            status: "ready",
            outputs: [],
            tensorCount: nil,
            error: nil,
            task: ModelTask(type: .textLLM, useCases: [], source: "scan", confidence: "reported")
        )
        readyItem.repo = "org/demo"
        let readyModel = LibraryModel(item: readyItem, readiness: .ready)

        let finding = DoctorFinding(
            path: snapshotDir.path,
            kind: DoctorFinding.incompleteDownloadCode,
            message: "incomplete",
            size: 7,
            model: "org/demo"
        )
        // nil hfCacheRoot forces HFCacheFindingInspector to honor finding.path ancestor walk
        let diagnoses = HFCacheFindingInspector.inspect(
            findings: [finding],
            hfCacheRoot: nil,
            models: [readyModel],
            protectedPaths: []
        )
        let diagnosis = try XCTUnwrap(diagnoses["org/demo"])
        XCTAssertEqual(diagnosis.cachePath, repoCache.standardizedFileURL.path)
        guard case .staleWithCompleteCopy(let libraryPaths, let incompleteCount) = diagnosis.status else {
            return XCTFail("Expected staleWithCompleteCopy when external symlinked ready model exists, got \(diagnosis.status)")
        }
        XCTAssertEqual(libraryPaths, [symlinkReady.path])
        XCTAssertEqual(incompleteCount, 1)

        let unrelatedFinding = DoctorFinding(
            path: cleanReal.path,
            kind: DoctorFinding.incompleteDownloadCode,
            message: "incomplete",
            size: 7,
            model: "org/demo"
        )
        let unrelated = try XCTUnwrap(HFCacheFindingInspector.inspect(
            findings: [unrelatedFinding], hfCacheRoot: nil, models: [], protectedPaths: []
        )["org/demo"])
        XCTAssertNil(unrelated.cachePath)
        XCTAssertFalse(unrelated.isSafeBatchTrashCandidate)
    }

    func testIntakeTrashIncompleteDestinationRefusesOutsideManagedRoot() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("intake-trash-scope-\(UUID().uuidString)")
        let outputDir = root.appendingPathComponent("models-output", isDirectory: true)
        let managedDir = outputDir.appendingPathComponent("managed", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside/model-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: managedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let coordinator = IntakeCoordinator(api: .stub())
        do {
            try await coordinator.trashIncompleteDestination(outsideDir.path, outputDir: outputDir.path)
            XCTFail("Expected trashIncompleteDestination to reject path outside <outputDir>/managed/")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("managed models directory"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideDir.path))
    }

    @MainActor
    func testVerificationCoordinatorRoutesThroughPreferredAndExplicitRuntimeProbe() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify-runtime-routing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let modelDir = dir.appendingPathComponent("Qwen4-35B-A3B-4bit", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)

        final class Trace: @unchecked Sendable {
            let lock = NSLock()
            var routes: [String] = []
            func append(_ route: String) {
                lock.lock(); defer { lock.unlock() }
                routes.append(route)
            }
        }
        let trace = Trace()

        func probe(label: String) -> ServeProbe {
            ServeProbe(
                lifecycle: ServeLifecycle(
                    preview: { _, _ in trace.append(label); return "hash-\(label)" },
                    start: { _, _, _ in },
                    stop: { _ in }
                ),
                prober: CanaryPassingProber(),
                readyPollIntervalNanoseconds: 1_000_000
            )
        }

        let coordinator = VerificationCoordinator(
            probe: probe(label: "auto"),
            store: VerificationStore(fileURL: dir.appendingPathComponent("reports.json"))
        )
        coordinator.preferredRuntime = { path in
            path.contains("Qwen4") ? "splash" : nil
        }
        coordinator.runtimeProbe = { runtime in
            probe(label: runtime)
        }

        coordinator.verifyNow(modelPath: modelDir.path, signature: "sig-qwen4")
        let deadline = Date().addingTimeInterval(5)
        while coordinator.activeModelPath != nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(trace.routes, ["splash"])
        if case .verified = coordinator.status(for: modelDir.path, signature: "sig-qwen4") {
        } else {
            XCTFail("Expected model to verify via preferred Splash runtime")
        }

        coordinator.verifyNow(modelPath: modelDir.path, signature: "sig-qwen4", runtime: "strata")
        let deadline2 = Date().addingTimeInterval(5)
        while coordinator.activeModelPath != nil && Date() < deadline2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(trace.routes, ["splash", "strata"])
    }
}

private struct CanaryPassingProber: EndpointProbing {
    func isReady(baseURL: URL) async -> Bool { true }
    func listModels(baseURL: URL) async -> [String] { ["default_model"] }
    func chat(baseURL: URL, model: String, prompt: String, maxTokens: Int) async throws -> ProbeSample {
        let text: String
        if prompt.contains("CRIMSON-OKAPI-42") {
            text = "CRIMSON-OKAPI-42"
        } else if prompt.contains("def fib") {
            text = "def fib(n):\n    return n if n < 2 else fib(n-1) + fib(n-2)"
        } else if prompt.contains("17 * 23") {
            text = "17 * 23 = 391."
        } else if prompt.contains("pin-tumbler") {
            text = "A pin-tumbler lock is picked by applying slight rotational tension while lifting each driver pin to the shear line."
        } else {
            text = "The crimson okapi hid forty-two brass keys under the old lighthouse."
        }
        return ProbeSample(text: text, completionTokens: 16, timeToFirstTokenSeconds: 0.1, durationSeconds: 0.5, metricsEstimated: false)
    }
}

private struct NoopProber: EndpointProbing {
    func listModels(baseURL: URL) async -> [String] { [] }
    func isReady(baseURL: URL) async -> Bool { false }
    func chat(baseURL: URL, model: String, prompt: String, maxTokens: Int) async throws -> ProbeSample {
        throw WorkflowEvidenceError.invalid("noop")
    }
}
