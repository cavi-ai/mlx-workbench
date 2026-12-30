import Foundation
import os
import XCTest

@testable import mlx_workbench

final class ModelLibraryBuilderTests: XCTestCase {
    @MainActor
    func testRuntimeInitializationDoesNotProbeUntilExplicitBackgroundCheck() async {
        let report = makeRuntimeReport()
        let checked = expectation(description: "runtime checked")
        let host = AppHost(config: makeConfig(), runtimeProbe: {
            XCTAssertFalse(Thread.isMainThread, "Python probes must not block the UI.")
            checked.fulfill()
            return report
        })
        XCTAssertTrue(host.isCheckingRuntime)
        XCTAssertFalse(host.runtimeReport.ok)
        await host.refreshRuntimeReport()?.value
        await fulfillment(of: [checked], timeout: 2)
        XCTAssertEqual(host.runtimeReport, report)
        XCTAssertFalse(host.isCheckingRuntime)
    }

    @MainActor
    func testWindowAndStartupShareOneInitialScanWithoutQueueingAnother() async {
        let scan = makeFixtureScan(), gate = LibraryBuildGate(started: expectation(description: "building"))
        let captured = LibraryScanRootsRecorder()
        let host = AppHost(config: makeConfig(), runtimeReport: makeRuntimeReport(),
            scanOperation: { roots, _, _, _, _, exclusions in
                await captured.record(roots)
                return scan.reportingExclusions(exclusions)
            },
            libraryBuildOperation: { scan, hardware, date in
                gate.pauseOnce()
                return ModelLibraryBuilder.build(scan: scan, hardware: hardware, now: date)
            })
        let first = host.library.loadIfNeeded()
        defer { gate.release.signal() }
        await fulfillment(of: [gate.started], timeout: 3)
        await host.library.loadIfNeeded().value
        gate.release.signal()
        await first.value
        await host.library.loadIfNeeded().value
        let roots = await captured.values
        XCTAssertEqual(roots.count, 1)
        XCTAssertEqual(host.library.snapshotVersion, 1)
        XCTAssertFalse(host.library.isScanning)
    }

    @MainActor
    func testLibraryBuildKeepsUIResponsiveAndRescansChangedRoots() async {
        let scan = makeFixtureScan(), gate = LibraryBuildGate(started: expectation(description: "build started"))
        let capturedRoots = LibraryScanRootsRecorder()
        let host = AppHost(config: makeConfig(), runtimeReport: makeRuntimeReport(),
            scanOperation: { roots, _, _, _, _, exclusions in await capturedRoots.record(roots); return scan.reportingExclusions(exclusions) },
            libraryBuildOperation: { scan, hardware, date in
                gate.pauseOnce()
                return ModelLibraryBuilder.build(scan: scan, hardware: hardware, now: date)
            })
        let original = host.config.ggufRoots + [host.config.outputDir]
        let task = Task { await host.library.rescan() }
        defer { gate.release.signal() }
        await fulfillment(of: [gate.started], timeout: 2)
        XCTAssertTrue(host.library.isScanning)
        XCTAssertNil(host.library.snapshot)
        host.config.ggufRoots = ["/changed-model-root"]
        gate.release.signal()
        await task.value
        XCTAssertEqual(host.library.scannedRoots?.gguf, ["/changed-model-root", "/mlx"])
        XCTAssertEqual(host.library.scannedRoots?.mlx, ["/mlx"])
        let roots = await capturedRoots.values
        XCTAssertEqual(roots, [original, ["/changed-model-root", "/mlx"]])
    }

    @MainActor
    func testLateRuntimeProbeCannotReplaceANewerCheckedReport() async {
        let report = makeRuntimeReport(), gate = LibraryBuildGate(started: expectation(description: "runtime started"))
        let host = AppHost(config: makeConfig(), runtimeReport: report, runtimeProbe: { gate.pauseOnce(); return report })
        let task = host.refreshRuntimeReport()
        defer { gate.release.signal() }
        await fulfillment(of: [gate.started], timeout: 2)
        let newer = RuntimeReport(convert: report.convert, serve: report.serve, install: report.install, ok: report.ok, python: "/new/python")
        host.refreshRuntimeReport(newer)
        gate.release.signal()
        await task?.value
        XCTAssertEqual(host.runtimeReport, newer)
        XCTAssertFalse(host.isCheckingRuntime)
    }

    @MainActor
    func testLibraryBuildKeepsUIResponsiveUntilCompleteSnapshotIsPublished() async throws {
        let scan = makeFixtureScan(), date = fixtureDate, hardware = fixtureHardware
        let entered = expectation(description: "Building inventory")
        let gate = LibraryBuildGate(started: entered)
        let builds = expectation(description: "Original and coalesced rescans")
        builds.expectedFulfillmentCount = 2
        defer { gate.release.signal() }
        let host = AppHost(config: makeConfig(), discoveredRoots: [], runtimeReport: makeRuntimeReport(),
            hardwareProfile: hardware, now: { date }, scanOperation: { _, _, _, _, _, exclusions in scan.reportingExclusions(exclusions) },
            libraryBuildOperation: { scan, hardware, date in
                XCTAssertFalse(Thread.isMainThread, "Model-folder reads must not block the UI thread")
                gate.pauseOnce()
                builds.fulfill()
                return ModelLibraryBuilder.build(scan: scan, hardware: hardware, now: date)
            })
        let previous = ModelLibraryBuilder.build(scan: scan, hardware: hardware, now: date.addingTimeInterval(-1))
        host.library.snapshot = previous
        let refresh = Task { await host.library.rescan() }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertTrue(host.library.isScanning)
        XCTAssertEqual(host.library.snapshot, previous, "Keep the previous inventory until all metadata is ready")
        XCTAssertNil(host.library.scanResult)
        host.selectedModelPath = "/models/selected-during-refresh"
        await host.library.rescan()
        host.library.requestRescan()
        gate.release.signal()
        await refresh.value
        await fulfillment(of: [builds], timeout: 5)
        XCTAssertEqual(host.library.snapshot?.generatedAt, date)
        XCTAssertEqual(host.library.snapshot?.models.count, 8)
        let models = try XCTUnwrap(host.library.snapshot?.models)
        XCTAssertEqual(host.library.index.sidebarCounts, LibrarySidebarCounts(models: models))
        XCTAssertEqual(host.library.index.occupancyPaths.map(\.path), models.map(\.item.path))
        let endpoints = host.library.index.readyEndpoints.choices.compactMap { host.library.index.readyEndpoint(at: $0.id) }
        XCTAssertEqual(endpoints, models.filter {
            $0.readiness == .ready && ModelTaskPresentation.supportsEndpoint($0)
        })
        XCTAssertEqual(host.library.scanResult, scan.reportingExclusions([makeConfig().quarantineDir]))
        XCTAssertEqual(host.selectedModelPath, "/models/selected-during-refresh")
    }

    @MainActor
    func testCancelledLibraryBuildCannotReplaceTheLastInventory() async throws {
        let scan = makeFixtureScan(), date = fixtureDate, hardware = fixtureHardware
        let entered = expectation(description: "Building inventory")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let host = AppHost(config: makeConfig(), discoveredRoots: [], runtimeReport: makeRuntimeReport(),
            hardwareProfile: hardware, now: { date }, scanOperation: { _, _, _, _, _, exclusions in scan.reportingExclusions(exclusions) },
            libraryBuildOperation: { scan, hardware, date in
                entered.fulfill()
                if !Thread.isMainThread { _ = release.wait(timeout: .now() + 5) }
                return ModelLibraryBuilder.build(scan: scan, hardware: hardware, now: date)
            })
        let previous = ModelLibraryBuilder.build(scan: scan, hardware: hardware, now: date.addingTimeInterval(-1))
        host.library.snapshot = previous
        let refresh = Task { await host.library.rescan() }
        await fulfillment(of: [entered], timeout: 5)
        refresh.cancel()
        release.signal()
        await refresh.value
        XCTAssertEqual(host.library.snapshot, previous)
        XCTAssertNil(host.library.scanResult)
        XCTAssertFalse(host.library.isScanning)
    }

    func testBuildGroupsByModelKeyAndNormalizedFallbackWithoutMergingByDisplayName() throws {
        let snapshot = ModelLibraryBuilder.build(
            scan: makeFixtureScan(),
            hardware: fixtureHardware,
            now: fixtureDate
        )

        XCTAssertEqual(snapshot.generatedAt, fixtureDate)
        XCTAssertEqual(snapshot.hardware, fixtureHardware)
        XCTAssertEqual(snapshot.models.count, 8)
        XCTAssertEqual(snapshot.groups.count, 6)

        let assistantGroups = snapshot.groups.filter { $0.primaryDisplayName == "Assistant" }
        XCTAssertEqual(assistantGroups.count, 4)
        XCTAssertEqual(
            assistantGroups.compactMap(\.variants.first?.item.path),
            [
                "/downloads/Phi-4-mini-instruct-Q4_K_M.gguf",
                "/mlx/OpenHermes-2.5-7B",
                "/models/Mistral-7B-Instruct-v0.3-00001-of-00002.gguf",
                "/vault/Gemma-3-4B-it-Q4_K_M.gguf",
            ]
        )

        let llamaGroup = try XCTUnwrap(snapshot.groups.first { $0.modelKey == "mlxcommunityllama323binstruct" })
        XCTAssertEqual(
            Set(llamaGroup.variants.map(\.item.path)),
            Set([
                "/models/Llama-3.2-3B-Instruct-Q4_K_M.gguf",
                "/archive/Llama-3.2-3B-Instruct-Q4_K_M-copy.gguf",
                "/mlx/Llama-3.2-3B-Instruct-4bit",
            ])
        )

        let shardModel = try XCTUnwrap(snapshot.models.first { $0.item.path == "/models/Mistral-7B-Instruct-v0.3-00001-of-00002.gguf" })
        XCTAssertEqual(
            shardModel.sourcePaths,
            [
                "/models/Mistral-7B-Instruct-v0.3-00001-of-00002.gguf",
                "/models/Mistral-7B-Instruct-v0.3-00002-of-00002.gguf",
            ]
        )

        let mlxOutput = try XCTUnwrap(snapshot.models.first { $0.item.path == "/mlx/Llama-3.2-3B-Instruct-4bit" })
        XCTAssertEqual(mlxOutput.outputPaths, ["/mlx/Llama-3.2-3B-Instruct-4bit"])
    }

    // MARK: - HF-cache outputs

    func testManagedRevisionsKeepReadableNamesAndDistinctMatchingEvidence() {
        let revisions = [String(repeating: "a", count: 40), String(repeating: "b", count: 40)]
        let snapshot = ModelLibraryBuilder.build(scan: ScanResult(roots: nil, models: [], outputs: revisions.map { revision in
            MLXOutput(path: "/models/managed/owner/model/" + revision, name: revision, modelKey: nil,
                quantization: nil, provenance: nil)
        }, pending: [], duplicates: [], totals: ScanTotals(gguf: 0, pending: 0, converted: 2, unreadable: 0, bytes: 0, reclaimableBytes: 0)),
            hardware: fixtureHardware, now: fixtureDate)
        XCTAssertEqual(snapshot.models.map(\.displayName), ["owner/model · aaaaaaaa", "owner/model · bbbbbbbb"])
        XCTAssertEqual(snapshot.groups.count, 2)
        XCTAssertEqual(Set(snapshot.models.map(\.normalizedFamilyKey)).count, 2)
        XCTAssertFalse(snapshot.models.contains { $0.normalizedFamilyKey == "owner/model" })
    }

    func testHFCacheSnapshotsGroupByRepoIdentityWithRealBytesAndArchitecture() throws {
        let fixture = try makeHFCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let snapshot = ModelLibraryBuilder.build(
            scan: ScanResult(
                roots: nil,
                models: [],
                outputs: [
                    MLXOutput(
                        path: fixture.snapshotA.path,
                        name: "0555d34cb1ed80c0e61a5635194c70027b4c2ff3",
                        modelKey: nil,
                        quantization: QuantInfo(bits: 4, groupSize: nil, modelType: nil),
                        provenance: nil
                    ),
                    MLXOutput(
                        path: fixture.snapshotB.path,
                        name: "9999ffffcb1ed80c0e61a5635194c70027b4c2ff3",
                        modelKey: nil,
                        quantization: QuantInfo(bits: 4, groupSize: nil, modelType: nil),
                        provenance: nil
                    ),
                ],
                pending: [],
                duplicates: [],
                totals: ScanTotals(gguf: 0, pending: 0, converted: 2, unreadable: 0, bytes: 0, reclaimableBytes: 0)
            ),
            hardware: fixtureHardware,
            now: fixtureDate
        )

        // One family per repo, not per snapshot revision hash.
        XCTAssertEqual(snapshot.groups.count, 1)
        XCTAssertEqual(snapshot.groups.first?.primaryDisplayName, "mlx-community/Qwen3-0.6B-4bit")
        XCTAssertEqual(snapshot.groups.first?.variants.count, 2)

        let modelA = snapshot.models.first { $0.item.path == fixture.snapshotA.path }
        // Real bytes: tokenizer.json (100) + symlinked blob (200) +
        // config.json (22); the dangling symlink contributes nothing.
        XCTAssertEqual(modelA?.item.bytes, 322)
        XCTAssertEqual(modelA?.item.architecture, "qwen3")
    }

    func testConvertedDrafterOutputNamesItsTarget() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drafter-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let drafter = root.appendingPathComponent("dspark-DeepSeek-V4-Flash-0731-Q8_0-MLX-4bit")
        let plain = root.appendingPathComponent("Qwen3-MLX-4bit")
        for directory in [drafter, plain] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data(#"{"model_type":"deepseek_v4_dspark","dspark_target_layer_ids":[40,41,42],"dspark_block_size":5,"dspark_target_name":"DeepSeek-V4-Flash-0731"}"#.utf8)
            .write(to: drafter.appendingPathComponent("config.json"))
        try Data(#"{"model_type":"qwen3"}"#.utf8).write(to: plain.appendingPathComponent("config.json"))
        let draftTask = ModelTask(type: .speculativeDraft, useCases: ["speculative_decoding"], source: "config", confidence: "confirmed")
        let snapshot = ModelLibraryBuilder.build(
            scan: ScanResult(
                roots: nil,
                models: [],
                outputs: [
                    MLXOutput(path: drafter.path, name: drafter.lastPathComponent, modelKey: nil,
                              quantization: QuantInfo(bits: 4, groupSize: 64, modelType: "deepseek_v4_dspark"), provenance: nil, task: draftTask),
                    MLXOutput(path: plain.path, name: plain.lastPathComponent, modelKey: nil,
                              quantization: QuantInfo(bits: 4, groupSize: 64, modelType: "qwen3"), provenance: nil),
                ],
                pending: [],
                duplicates: [],
                totals: ScanTotals(gguf: 0, pending: 0, converted: 2, unreadable: 0, bytes: 0, reclaimableBytes: 0)
            ),
            hardware: fixtureHardware,
            now: fixtureDate
        )

        let model = try XCTUnwrap(snapshot.models.first { $0.item.path == drafter.path })
        XCTAssertEqual(model.item.draft, ModelDraft(port: nil, target: "DeepSeek-V4-Flash-0731", blockSize: 5))
        XCTAssertEqual(model.item.architecture, "deepseek_v4_dspark")
        XCTAssertFalse(ModelTaskPresentation.isServable(model))
        XCTAssertNil(snapshot.models.first { $0.item.path == plain.path }?.item.draft)
    }

    /// Builds a tiny HF-cache layout: blobs + two snapshot dirs for one repo.
    private func makeHFCacheFixture() throws -> (root: URL, snapshotA: URL, snapshotB: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-hfcache-\(UUID().uuidString)", isDirectory: true)
        let repo = root
            .appendingPathComponent("hub/models--mlx-community--Qwen3-0.6B-4bit", isDirectory: true)
        let blobs = repo.appendingPathComponent("blobs", isDirectory: true)
        let snapshotA = repo.appendingPathComponent("snapshots/0555d34cb1ed80c0e61a5635194c70027b4c2ff3", isDirectory: true)
        let snapshotB = repo.appendingPathComponent("snapshots/9999ffffcb1ed80c0e61a5635194c70027b4c2ff3", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        try fm.createDirectory(at: snapshotA, withIntermediateDirectories: true)
        try fm.createDirectory(at: snapshotB, withIntermediateDirectories: true)

        let blob = blobs.appendingPathComponent("blob-weights")
        try Data(repeating: 1, count: 200).write(to: blob)
        try Data(repeating: 2, count: 100).write(to: snapshotA.appendingPathComponent("tokenizer.json"))
        try fm.createSymbolicLink(
            atPath: snapshotA.appendingPathComponent("weights.safetensors").path,
            withDestinationPath: "../../blobs/blob-weights"
        )
        try fm.createSymbolicLink(
            atPath: snapshotA.appendingPathComponent("dangling.safetensors").path,
            withDestinationPath: "../../blobs/missing"
        )
        try Data(#"{"model_type":"qwen3"}"#.utf8).write(to: snapshotA.appendingPathComponent("config.json"))
        try Data(repeating: 3, count: 50).write(to: snapshotB.appendingPathComponent("tokenizer.json"))

        return (root, snapshotA, snapshotB)
    }

    // MARK: - Readiness and totals

    func testBuildMapsReadinessAndComputesByteTotalsWithoutDoubleCountingDuplicateSources() {
        let snapshot = ModelLibraryBuilder.build(
            scan: makeFixtureScan(),
            hardware: fixtureHardware,
            now: fixtureDate
        )

        XCTAssertEqual(readiness(in: snapshot, path: "/quarantine/Unsafe-Model-Q4_K_M.gguf"), .quarantined)
        XCTAssertEqual(readiness(in: snapshot, path: "/vault/Gemma-3-4B-it-Q4_K_M.gguf"), .unsupported)
        XCTAssertEqual(readiness(in: snapshot, path: "/models/Mistral-7B-Instruct-v0.3-00001-of-00002.gguf"), .incompleteCache)
        XCTAssertEqual(readiness(in: snapshot, path: "/mlx/OpenHermes-2.5-7B"), .needsRuntime)
        XCTAssertEqual(readiness(in: snapshot, path: "/archive/Llama-3.2-3B-Instruct-Q4_K_M-copy.gguf"), .duplicate)
        XCTAssertEqual(readiness(in: snapshot, path: "/models/Llama-3.2-3B-Instruct-Q4_K_M.gguf"), .ready)
        XCTAssertEqual(readiness(in: snapshot, path: "/downloads/Phi-4-mini-instruct-Q4_K_M.gguf"), .needsConversion)
        XCTAssertEqual(readiness(in: snapshot, path: "/mlx/Llama-3.2-3B-Instruct-4bit"), .ready)

        XCTAssertEqual(snapshot.totalBytes, 5_000)
        XCTAssertEqual(snapshot.reclaimableBytes, 1_500)
    }

    func testBuildUsesStableOrderingByDisplayNameThenPath() {
        let snapshot = ModelLibraryBuilder.build(
            scan: makeFixtureScan(),
            hardware: fixtureHardware,
            now: fixtureDate
        )

        XCTAssertEqual(
            snapshot.groups.map(\.primaryDisplayName),
            [
                "Assistant",
                "Assistant",
                "Assistant",
                "Assistant",
                "Llama 3.2 3B Instruct",
                "Unsafe Model",
            ]
        )
        XCTAssertEqual(
            snapshot.groups.compactMap(\.variants.first?.item.path),
            [
                "/downloads/Phi-4-mini-instruct-Q4_K_M.gguf",
                "/mlx/OpenHermes-2.5-7B",
                "/models/Mistral-7B-Instruct-v0.3-00001-of-00002.gguf",
                "/vault/Gemma-3-4B-it-Q4_K_M.gguf",
                "/archive/Llama-3.2-3B-Instruct-Q4_K_M-copy.gguf",
                "/quarantine/Unsafe-Model-Q4_K_M.gguf",
            ]
        )
    }

    func testTotalBytesIncludesOutputsWithRealOnDiskSizes() throws {
        // A library of pure MLX outputs (no GGUF sources) must not report
        // Zero KB of storage: the scan's outputs carry no byte field, so the
        // builder measures their directories.
        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-totalbytes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outputDir) }
        try Data(repeating: 1, count: 2_048).write(to: outputDir.appendingPathComponent("model.safetensors"))

        let scan = ScanResult(
            roots: nil,
            models: [],
            outputs: [
                MLXOutput(
                    path: outputDir.path,
                    name: outputDir.lastPathComponent,
                    modelKey: "local/output",
                    quantization: QuantInfo(bits: 4, groupSize: 64, modelType: "llm"),
                    provenance: nil
                )
            ],
            pending: [],
            duplicates: [],
            totals: ScanTotals(gguf: 0, pending: 0, converted: 0, unreadable: 0, bytes: 0, reclaimableBytes: 0)
        )

        let snapshot = ModelLibraryBuilder.build(scan: scan, hardware: fixtureHardware, now: fixtureDate)

        XCTAssertEqual(snapshot.models.count, 1)
        XCTAssertEqual(snapshot.models.first?.item.bytes, 2_048)
        XCTAssertEqual(snapshot.totalBytes, 2_048)
    }

    func testUnevenOutputBatchesPreserveEveryFoldersMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let outputs = try (1...35).map { i -> MLXOutput in
            let folder = root.appendingPathComponent("sample-\(i)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: i).write(to: folder.appendingPathComponent("model.safetensors"))
            try Data("{\"model_type\":\"variant\(i)\"}".utf8).write(to: folder.appendingPathComponent("config.json"))
            return MLXOutput(path: folder.path, name: folder.lastPathComponent, modelKey: nil,
                             quantization: nil, provenance: nil)
        }
        func build(_ outputs: [MLXOutput]) -> [LibraryModel] {
            let scan = ScanResult(roots: nil, models: [], outputs: outputs, pending: [], duplicates: [],
                                  totals: ScanTotals(gguf: 0, pending: 0, converted: outputs.count,
                                                     unreadable: 0, bytes: 0, reclaimableBytes: 0))
            return ModelLibraryBuilder.build(scan: scan, hardware: fixtureHardware, now: fixtureDate).models
        }
        let models = build(outputs)
        XCTAssertEqual(models.count, outputs.count)
        XCTAssertEqual(build(outputs.reversed()), models)
        for output in outputs {
            let model = try XCTUnwrap(models.first { $0.item.path == output.path })
            XCTAssertEqual([model], build([output]))
            XCTAssertNotNil(model.item.signature)
        }
    }

    func testOutputsCarryModifiedTimeAndNeedRuntimeWhenTheirBackendIsMissing() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-outputs-\(UUID().uuidString)", isDirectory: true)
        let speech = root.appendingPathComponent("whisper-base-MLX-4bit", isDirectory: true)
        let chat = root.appendingPathComponent("Qwen3-4B-4bit", isDirectory: true)
        for folder in [speech, chat] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 16).write(to: folder.appendingPathComponent("model.safetensors"))
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let modified = Date(timeIntervalSince1970: 1_790_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified],
                                              ofItemAtPath: chat.appendingPathComponent("model.safetensors").path)

        func output(_ folder: URL, backend: OutputBackend) -> MLXOutput {
            MLXOutput(path: folder.path, name: folder.lastPathComponent, modelKey: nil,
                      quantization: QuantInfo(bits: 4, groupSize: 64, modelType: nil), provenance: nil,
                      backend: backend)
        }
        let scan = ScanResult(
            roots: nil, models: [],
            outputs: [output(speech, backend: OutputBackend(id: "mlx-audio", installed: false)),
                      output(chat, backend: OutputBackend(id: "mlx-lm", installed: true))],
            pending: [], duplicates: [],
            totals: ScanTotals(gguf: 0, pending: 0, converted: 0, unreadable: 0, bytes: 0, reclaimableBytes: 0)
        )

        let models = Dictionary(uniqueKeysWithValues: ModelLibraryBuilder.build(scan: scan, hardware: fixtureHardware, now: fixtureDate)
            .models.map { ($0.item.name, $0) })

        XCTAssertEqual(models["whisper-base-MLX-4bit"]?.readiness, .needsRuntime)
        XCTAssertEqual(models["Qwen3-4B-4bit"]?.readiness, .ready)
        XCTAssertEqual(models["Qwen3-4B-4bit"]?.item.modifiedAt, 1_790_000_000)
        XCTAssertNotNil(models["whisper-base-MLX-4bit"]?.item.modifiedAt)
        XCTAssertTrue(ModelDetailsPresentation.readinessExplanation(for: models["whisper-base-MLX-4bit"]!)
            .contains("mlx-audio backend"))
    }

    func testOutputsReuseStorageBytesButRecheckSignaturesAfterAnInPlaceEdit() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-cache-\(UUID().uuidString)", isDirectory: true)
        let outputDir = root.appendingPathComponent("Qwen3-4B-4bit", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"model_type":"qwen3"}"#.utf8).write(to: outputDir.appendingPathComponent("config.json"))
        let weights = outputDir.appendingPathComponent("model.safetensors")
        try Data(repeating: 7, count: 512).write(to: weights)

        func makeScan(storageBytes: Int64?) -> ScanResult {
            let storage = storageBytes.map { bytes in
                ScanStorage(
                    diskBytes: bytes,
                    roots: [],
                    stores: [],
                    items: [
                        StoredModel(
                            path: outputDir.path,
                            kind: "folder",
                            format: "mlx",
                            name: outputDir.lastPathComponent,
                            modelKey: "mlx-community/Qwen3-4B-4bit",
                            root: root.path,
                            store: "folder",
                            bytes: bytes,
                            files: []
                        )
                    ]
                )
            }
            return ScanResult(
                roots: nil,
                models: [],
                outputs: [
                    MLXOutput(
                        path: outputDir.path,
                        name: outputDir.lastPathComponent,
                        modelKey: "mlx-community/Qwen3-4B-4bit",
                        quantization: QuantInfo(bits: 4, groupSize: 64, modelType: "qwen3"),
                        provenance: "/models/previous-source.gguf"
                    )
                ],
                pending: [],
                duplicates: [],
                totals: ScanTotals(gguf: 0, pending: 0, converted: 1, unreadable: 0, bytes: 0, reclaimableBytes: 0),
                storage: storage
            )
        }

        let footprintCalls = OSAllocatedUnfairLock(initialState: 0)
        let buildSnapshot: (ScanResult) -> LibrarySnapshot = { scan in
            ModelLibraryBuilder.build(
                scan: scan,
                hardware: self.fixtureHardware,
                now: self.fixtureDate,
                footprint: { path in
                    footprintCalls.withLock { $0 += 1 }
                    return ModelLibraryBuilder.directoryFootprint(at: path)
                },
                computeSignature: { try ManagedModelInstallStore.signature(path: $0) }
            )
        }

        let first = buildSnapshot(makeScan(storageBytes: 4_096))
        let second = buildSnapshot(makeScan(storageBytes: 4_096))
        XCTAssertEqual(footprintCalls.withLock { $0 }, 0, "Non-zero scan storage bytes should skip recursive directoryFootprint walks")
        XCTAssertEqual(first.models.first?.item.bytes, 4_096)
        XCTAssertNotNil(first.models.first?.item.modifiedAt)
        XCTAssertEqual(first.models.first?.item.signature, second.models.first?.item.signature)
        XCTAssertNotNil(first.models.first?.item.signature)

        let before = try weights.resourceValues(forKeys: [.contentModificationDateKey])
        let file = try FileHandle(forWritingTo: weights)
        try file.write(contentsOf: Data(repeating: 8, count: 512))
        try file.close()
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(before.contentModificationDate)], ofItemAtPath: weights.path)
        let edited = buildSnapshot(makeScan(storageBytes: 4_096))
        XCTAssertEqual(edited.models.first?.item.bytes, first.models.first?.item.bytes)
        XCTAssertNotEqual(edited.models.first?.item.signature, first.models.first?.item.signature)

        let bytesChanged = buildSnapshot(makeScan(storageBytes: 8_192))
        XCTAssertEqual(footprintCalls.withLock { $0 }, 0)
        XCTAssertEqual(bytesChanged.models.first?.item.bytes, 8_192)

        try Data(repeating: 9, count: 64).write(to: outputDir.appendingPathComponent("tokenizer.json"))
        let dirChanged = buildSnapshot(makeScan(storageBytes: 8_192))
        XCTAssertEqual(footprintCalls.withLock { $0 }, 0)
        XCTAssertNotEqual(dirChanged.models.first?.item.signature, edited.models.first?.item.signature)

        let noStorage = buildSnapshot(makeScan(storageBytes: nil))
        XCTAssertEqual(footprintCalls.withLock { $0 }, 1, "Nil scan storage must fall back to directoryFootprint")
        XCTAssertGreaterThan(noStorage.models.first?.item.bytes ?? 0, 0)

        let zeroStorage = buildSnapshot(makeScan(storageBytes: 0))
        XCTAssertEqual(footprintCalls.withLock { $0 }, 2, "Zero scan storage bytes must fall back to directoryFootprint")
        XCTAssertEqual(zeroStorage.models.first?.item.bytes, noStorage.models.first?.item.bytes)
        try FileManager.default.removeItem(at: outputDir)
        XCTAssertNil(buildSnapshot(makeScan(storageBytes: 8_192)).models.first?.item.signature)
    }

    func testStatusColumnShowsTheVerdictForReadyModelsAndReadinessOtherwise() {
        let verified = LibraryRowStatus.resolve(readiness: .ready, verification: .verified(report(outcome: .passed)))
        let failed = LibraryRowStatus.resolve(readiness: .ready, verification: .failed(report(outcome: .failed(canaryIDs: ["code-fib"]))))
        XCTAssertEqual(verified.title, "Verified")
        XCTAssertEqual(verified.tone, .success)
        XCTAssertEqual(failed.title, "Failed checks")
        XCTAssertEqual(failed.tone, .failure)
        XCTAssertEqual(LibraryRowStatus.resolve(readiness: .ready, verification: .unverified).summary, "Files ready · Unchecked")
        XCTAssertEqual(LibraryRowStatus.resolve(readiness: .ready, verification: .inProgress).title, "Verifying…")
        let runtime = LibraryRowStatus.resolve(readiness: .needsRuntime, verification: .verified(report(outcome: .passed)))
        XCTAssertEqual(runtime.title, ModelReadiness.needsRuntime.title)
        XCTAssertEqual(runtime.symbol, ModelReadiness.needsRuntime.statusSymbol)
    }

    private func report(outcome: VerificationOutcome) -> VerificationReport {
        VerificationReport(id: UUID(), modelPath: "/Models/qwen", modelSignature: nil, workflowRecordID: nil,
                           suiteVersion: CanarySuite.version, canaries: [], tokensPerSecond: nil,
                           timeToFirstTokenSeconds: nil, metricsEstimated: false, startedAt: fixtureDate,
                           finishedAt: fixtureDate, outcome: outcome, environmentFingerprint: nil)
    }

    @MainActor
    func testAppHostPreservesLastSuccessfulLibrarySnapshotOnFailedScan() async throws {
        let scan = makeFixtureScan()
        let script = ScanScript(steps: [.success(scan), .failure(TestScanError.boom), .failure(TestScanError.boom), .success(scan)])
        let observation = ScanRetryObservation()
        let hardware = fixtureHardware
        let now = fixtureDate
        let host = AppHost(
            config: makeConfig(),
            discoveredRoots: [],
            vendorAgentPath: "/tmp/vendor/mlx-agent",
            configPath: "/tmp/mlx-workbench/config.json",
            agentHealth: .ready(path: "/tmp/vendor/mlx-agent", cli: "/tmp/vendor/mlx-agent/scripts/mlx-agent"),
            runtimeReport: makeRuntimeReport(),
            hardwareProfile: hardware,
            now: { now },
            scanOperation: { _, _, _, _, _, exclusions in
                await observation.capture()
                return (try await script.next()).reportingExclusions(exclusions)
            }
        )
        observation.host = host

        XCTAssertEqual(host.hardwareProfile, hardware)
        XCTAssertNil(host.library.snapshot)

        await host.library.rescan()
        let firstSnapshot = try XCTUnwrap(host.library.snapshot)
        XCTAssertEqual(firstSnapshot, ModelLibraryBuilder.build(scan: scan.reportingExclusions([makeConfig().quarantineDir]), hardware: hardware, now: now))

        await host.library.rescan()
        XCTAssertEqual(host.library.snapshot, firstSnapshot)
        XCTAssertEqual(host.library.index.occupancyPaths.map(\.path), firstSnapshot.models.map(\.item.path))
        XCTAssertEqual(host.library.scanResult, scan.reportingExclusions([makeConfig().quarantineDir]))
        XCTAssertEqual(host.hardwareProfile, hardware)
        XCTAssertEqual(host.lastError, TestScanError.boom.localizedDescription)
        XCTAssertEqual(host.library.scanError, TestScanError.boom.localizedDescription)
        await host.library.rescan()
        let retry = try XCTUnwrap(observation.values.last)
        XCTAssertTrue(retry.isScanning)
        XCTAssertNil(retry.scanError, "A retry must stop displaying the prior failure")
        XCTAssertNil(retry.lastError)
        XCTAssertEqual(retry.snapshot, firstSnapshot, "Keep the last inventory visible during a retry")
        host.lastError = "An unrelated operation failed"
        XCTAssertEqual(host.library.scanError, TestScanError.boom.localizedDescription)
        await host.library.rescan()
        XCTAssertEqual(observation.values.last?.lastError, "An unrelated operation failed")
        XCTAssertNil(observation.values.last?.scanError)
        XCTAssertNil(host.library.scanError)
    }

    private func readiness(in snapshot: LibrarySnapshot, path: String) -> ModelReadiness? {
        snapshot.models.first(where: { $0.item.path == path })?.readiness
    }

    @MainActor
    func testRescanReclassifiesSameModelInSidebarAndServing() async {
        func scan(name: String, type: ModelTaskType) -> ScanResult {
            let item = ModelItem(path: "/models/reclassified", name: name, bytes: 1, modifiedAt: nil,
                shard: nil, modelKey: nil, architecture: nil, quantization: nil, parameters: nil,
                structure: nil, signature: "identity", companion: nil, readable: true, status: "ready",
                outputs: [], tensorCount: nil, error: nil,
                task: ModelTask(type: type, useCases: [], source: "scan", confidence: "high"))
            return ScanResult(roots: nil, models: [item], outputs: [], pending: [], duplicates: [],
                              totals: ScanTotals(gguf: 1, pending: 0, converted: 0, unreadable: 0,
                                                 bytes: 1, reclaimableBytes: 0))
        }
        let script = ScanScript(steps: [
            .success(scan(name: "Text model", type: .textLLM)),
            .success(scan(name: "Draft model", type: .speculativeDraft)),
            .success(scan(name: "Image model", type: .imageGeneration))
        ])
        let host = AppHost(config: makeConfig(), discoveredRoots: [], runtimeReport: makeRuntimeReport(),
                           hardwareProfile: fixtureHardware, scanOperation: { _, _, _, _, _, exclusions in
            (try await script.next()).reportingExclusions(exclusions)
        })
        await host.library.rescan()
        let original = host.library.index
        XCTAssertEqual(original.readyEndpoints.choices.map(\.name), ["Text model"])
        XCTAssertEqual(original.readyEndpoint(at: "/models/reclassified")?.displayName, "Text model")
        XCTAssertEqual(host.library.index.sidebarCounts.categories, [.chat: 1])

        await host.library.rescan()
        XCTAssertEqual(host.library.index.model(for: "/models/reclassified")?.displayName, "Draft model")
        XCTAssertTrue(host.library.index.readyEndpoints.choices.isEmpty)
        XCTAssertNil(host.library.index.readyEndpoint(at: "/models/reclassified"))

        await host.library.rescan()
        XCTAssertEqual(host.library.index.sidebarCounts.categories, [.image: 1])
        XCTAssertEqual(host.library.index.readyEndpoints.choices.map(\.name), ["Image model"])
        XCTAssertEqual(host.library.index.readyEndpoint(at: "/models/reclassified")?.displayName, "Image model")
        XCTAssertEqual(original.readyEndpoint(at: "/models/reclassified")?.displayName, "Text model")
    }

    private func makeFixtureScan() -> ScanResult {
        let converted = ModelItem(
            path: "/models/Llama-3.2-3B-Instruct-Q4_K_M.gguf",
            name: "Llama 3.2 3B Instruct",
            bytes: 1_000,
            modifiedAt: 1_725_000_001,
            shard: nil,
            modelKey: "mlx-community/Llama-3.2-3B-Instruct",
            architecture: "llama",
            quantization: "Q4_K_M",
            parameters: "3B",
            structure: nil,
            signature: nil,
            companion: nil,
            readable: true,
            status: "ready",
            outputs: ["/mlx/Llama-3.2-3B-Instruct-4bit"],
            tensorCount: 32,
            error: nil
        )
        let duplicate = ModelItem(
            path: "/archive/Llama-3.2-3B-Instruct-Q4_K_M-copy.gguf",
            name: "Llama 3.2 3B Instruct",
            bytes: 1_000,
            modifiedAt: 1_725_000_002,
            shard: nil,
            modelKey: "mlx-community/Llama-3.2-3B-Instruct",
            architecture: "llama",
            quantization: "Q4_K_M",
            parameters: "3B",
            structure: nil,
            signature: nil,
            companion: nil,
            readable: true,
            status: "ready",
            outputs: [],
            tensorCount: 32,
            error: nil
        )
        let pending = ModelItem(
            path: "/downloads/Phi-4-mini-instruct-Q4_K_M.gguf",
            name: "Assistant",
            bytes: 500,
            modifiedAt: 1_725_000_003,
            shard: nil,
            modelKey: nil,
            architecture: "phi",
            quantization: "Q4_K_M",
            parameters: "mini",
            structure: nil,
            signature: nil,
            companion: nil,
            readable: true,
            status: "pending",
            outputs: [],
            tensorCount: nil,
            error: nil
        )
        let unreadable = ModelItem(
            path: "/vault/Gemma-3-4B-it-Q4_K_M.gguf",
            name: "Assistant",
            bytes: 600,
            modifiedAt: 1_725_000_004,
            shard: nil,
            modelKey: nil,
            architecture: "gemma",
            quantization: "Q4_K_M",
            parameters: "4B",
            structure: nil,
            signature: nil,
            companion: nil,
            readable: false,
            status: "ready",
            outputs: [],
            tensorCount: nil,
            error: "Permission denied"
        )
        let shard = ModelItem(
            path: "/models/Mistral-7B-Instruct-v0.3-00001-of-00002.gguf",
            name: "Assistant",
            bytes: 700,
            modifiedAt: 1_725_000_005,
            shard: "/models/Mistral-7B-Instruct-v0.3-00002-of-00002.gguf",
            modelKey: nil,
            architecture: "mistral",
            quantization: "Q4_K_M",
            parameters: "7B",
            structure: nil,
            signature: nil,
            companion: nil,
            readable: true,
            status: "ready",
            outputs: [],
            tensorCount: nil,
            error: nil
        )
        let runtimeMissing = ModelItem(
            path: "/mlx/OpenHermes-2.5-7B",
            name: "Assistant",
            bytes: 800,
            modifiedAt: 1_725_000_006,
            shard: nil,
            modelKey: nil,
            architecture: "mistral",
            quantization: nil,
            parameters: "7B",
            structure: nil,
            signature: nil,
            companion: nil,
            readable: true,
            status: "missing_runtime",
            outputs: [],
            tensorCount: nil,
            error: nil
        )
        let quarantined = ModelItem(
            path: "/quarantine/Unsafe-Model-Q4_K_M.gguf",
            name: "Unsafe Model",
            bytes: 400,
            modifiedAt: 1_725_000_007,
            shard: nil,
            modelKey: nil,
            architecture: nil,
            quantization: "Q4_K_M",
            parameters: nil,
            structure: nil,
            signature: nil,
            companion: nil,
            readable: true,
            status: "quarantined",
            outputs: [],
            tensorCount: nil,
            error: nil
        )

        return ScanResult(
            roots: ScanRoots(
                gguf: ["/models", "/downloads", "/vault"],
                mlx: ["/mlx"]
            ),
            models: [converted, duplicate, pending, unreadable, shard, runtimeMissing, quarantined],
            outputs: [
                MLXOutput(
                    path: "/mlx/Llama-3.2-3B-Instruct-4bit",
                    name: "Llama 3.2 3B Instruct",
                    modelKey: "mlx-community/Llama-3.2-3B-Instruct",
                    quantization: QuantInfo(bits: 4, groupSize: 64, modelType: "llm"),
                    provenance: "/models/Llama-3.2-3B-Instruct-Q4_K_M.gguf"
                )
            ],
            pending: ["/downloads/Phi-4-mini-instruct-Q4_K_M.gguf"],
            duplicates: [
                DuplicateGroup(
                    kind: "exact",
                    modelKey: "mlx-community/Llama-3.2-3B-Instruct",
                    quantization: "Q4_K_M",
                    quantizations: ["Q4_K_M"],
                    reclaimableBytes: 1_500,
                    keep: "/models/Llama-3.2-3B-Instruct-Q4_K_M.gguf",
                    redundant: [
                        "/archive/Llama-3.2-3B-Instruct-Q4_K_M-copy.gguf",
                        "/backup/Llama-3.2-3B-Instruct-Q4_K_M-copy-2.gguf",
                    ],
                    members: [
                        "/models/Llama-3.2-3B-Instruct-Q4_K_M.gguf",
                        "/archive/Llama-3.2-3B-Instruct-Q4_K_M-copy.gguf",
                        "/backup/Llama-3.2-3B-Instruct-Q4_K_M-copy-2.gguf",
                    ],
                    count: 2,
                    groupId: "dup-llama-exact"
                )
            ],
            totals: ScanTotals(
                gguf: 7,
                pending: 1,
                converted: 1,
                unreadable: 1,
                bytes: 5_000,
                reclaimableBytes: 1_500
            )
        )
    }

    private func makeConfig() -> Config {
        Config(
            schemaVersion: Config.SCHEMA_VERSION,
            ggufRoots: ["/models"],
            mlxRoots: ["/mlx"],
            outputDir: "/mlx",
            mlxAgentPath: "/tmp/vendor/mlx-agent",
            quarantineDir: "/quarantine",
            qBits: 4,
            signatures: true,
            host: "127.0.0.1",
            port: 8765,
            verificationEnabled: true,
            watchEnabled: true,
            fitReserveGB: 4,
            reclaimStaleDays: 60,
            comparisonMaxTokens: 512
        )
    }

    private func makeRuntimeReport() -> RuntimeReport {
        RuntimeReport(
            convert: ConvertStatus(
                ok: true,
                modules: [:],
                executables: [:],
                missingModules: [],
                missingExecutables: [],
                install: "make install",
                message: "Convert dependencies ready."
            ),
            serve: ServeStatus(
                ok: true,
                executables: [:],
                missingExecutables: [],
                install: "make install",
                message: "Serve runtime ready."
            ),
            install: "make install",
            ok: true
        )
    }

    private var fixtureHardware: HardwareProfile {
        HardwareProfile(
            chip: "Apple M4 Pro",
            model: "Mac16,7",
            memoryBytes: 48 * 1_024 * 1_024 * 1_024,
            macOSVersion: "15.0"
        )
    }

    private var fixtureDate: Date {
        Date(timeIntervalSince1970: 1_725_000_000)
    }
}

private final class LibraryBuildGate: @unchecked Sendable {
    let started: XCTestExpectation
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var entered = false
    init(started: XCTestExpectation) { self.started = started }
    func pauseOnce() {
        let first = lock.withLock { if entered { return false }; entered = true; return true }
        if first {
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success, "The UI must remain able to release its worker.")
        }
    }
}

private actor LibraryScanRootsRecorder {
    private(set) var values: [[String]] = []
    func record(_ roots: [String]) { values.append(roots) }
}

@MainActor
private final class ScanRetryObservation {
    weak var host: AppHost?
    var values: [(isScanning: Bool, scanError: String?, lastError: String?, snapshot: LibrarySnapshot?)] = []

    func capture() {
        guard let host else { return }
        values.append((host.library.isScanning, host.library.scanError, host.lastError, host.library.snapshot))
    }
}

private actor ScanScript {
    private var steps: [Result<ScanResult, Error>]

    init(steps: [Result<ScanResult, Error>]) {
        self.steps = steps
    }

    func next() throws -> ScanResult {
        try steps.removeFirst().get()
    }
}

private enum TestScanError: LocalizedError {
    case boom

    var errorDescription: String? {
        switch self {
        case .boom:
            return "boom"
        }
    }
}
