import AppKit
import Foundation
import SwiftUI
import XCTest

@testable import mlx_workbench

final class LibraryViewTests: XCTestCase {
    @MainActor
    func testStaleLibraryDrawDoesNotClearRefreshTiming() {
        let host = AppHost(
            config: Config(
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
            ),
            runtimeReport: RuntimeReport(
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
        )
        host.library.beginRefreshTimingForTesting()
        XCTAssertNotNil(host.library.refreshTiming)
        host.library.recordDraw(version: host.library.snapshotVersion &+ 1)
        XCTAssertNotNil(host.library.refreshTiming)
        host.library.recordDraw(version: host.library.snapshotVersion)
        XCTAssertNil(host.library.refreshTiming)
    }

    func testProjectionWorkerDropsCancelledQueriesAndReindexesSameSizeScans() async {
        let worker = LibraryProjectionWorker()
        let original = makeSnapshot()
        let updated = makeMultiVariantSnapshot()
        let query = LibraryProjectionWorker.ProjectionKey(snapshotVersion: 1, search: "assistant",
            readiness: nil, quantization: "Q8_0", sidebarFilter: .all, groupMode: .list,
            sortOrder: [], contextTokens: 512)
        let first = await worker.projection(for: query, snapshot: original)
        XCTAssertEqual(first?.visiblePaths, [])
        let next = LibraryProjectionWorker.ProjectionKey(snapshotVersion: 2, search: query.search,
            readiness: nil, quantization: query.quantization, sidebarFilter: .all, groupMode: .list,
            sortOrder: [], contextTokens: 512)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await worker.projection(for: next, snapshot: updated)
        }.value
        XCTAssertNil(cancelled)
        let refreshed = await worker.projection(for: next, snapshot: updated)
        XCTAssertEqual(refreshed?.visiblePaths, ["/models/assistant-runtime.gguf"])
        // A filtered table still describes the complete inventory for this version.
        XCTAssertEqual(refreshed?.summary, LibraryPresentation.summary(for: updated,
            familyCount: Set(updated.models.map(ComparePresentation.familyLabel)).count))
    }

    func testRecentResultsRequireTheSameScanAndDisplaySettingsAndEvictOldEdits() async {
        let snapshot = makeMultiVariantSnapshot()
        let worker = LibraryProjectionWorker()
        var recent = LibraryRecentProjections()
        func key(_ search: String, version: UInt64 = 1, filter: String? = nil,
                 group: LibraryGroupMode = .list, context: Int = 512) -> LibraryProjectionWorker.ProjectionKey {
            .init(snapshotVersion: version, search: search, readiness: nil, quantization: filter,
                  sidebarFilter: .all, groupMode: group, sortOrder: [], contextTokens: context)
        }
        for text in ["a", "as", "ass", "assi", "assis", "assist", "assista"] {
            guard let result = await worker.projection(for: key(text), snapshot: snapshot) else {
                return XCTFail("Missing result for \(text)")
            }
            recent.remember(result, for: key(text))
        }
        XCTAssertNil(recent.result(for: key("a")))
        XCTAssertEqual(recent.result(for: key("assist"))?.visiblePaths.count, 2)
        XCTAssertNil(recent.result(for: key("assist", filter: "Q8_0")))
        XCTAssertNil(recent.result(for: key("assist", group: .family)))
        XCTAssertNil(recent.result(for: key("assist", context: 2048)))
        let next = key("assist", version: 2)
        XCTAssertNil(recent.result(for: next))
        if let refreshed = await worker.projection(for: next, snapshot: makeSnapshot()) {
            recent.remember(refreshed, for: next)
        }
        XCTAssertNotNil(recent.result(for: next))
        XCTAssertNil(recent.result(for: key("assist")))
    }

    func testFlatSearchReusesRowsWithoutChangingSortSelectionOrFilterScope() async throws {
        let worker = LibraryProjectionWorker()
        let snapshot = makeMultiVariantSnapshot()
        let order = [KeyPathComparator(\LibraryRow.bytes, order: .reverse)]
        func key(_ search: String, version: UInt64 = 1, readiness: ModelReadiness? = nil,
                 sidebar: LibrarySidebarFilter = .all, sorted: Bool = true) -> LibraryProjectionWorker.ProjectionKey {
            .init(snapshotVersion: version, search: search, readiness: readiness, quantization: nil,
                  sidebarFilter: sidebar, groupMode: .list, sortOrder: sorted ? order : [], contextTokens: 512)
        }

        let original = await worker.projection(for: key(""), snapshot: snapshot)
        var recent = LibraryRecentProjections()
        recent.remember(try XCTUnwrap(original), for: key(""))
        for text in ["a", "as", "ass", "assi", "assis", "assist", "  ASSISTANT  ", "Q8_0", "missing!", "/vault/"] {
            let result = try XCTUnwrap(recent.result(for: key(text)), text)
            let expected = await worker.projection(for: key(text), snapshot: snapshot)
            XCTAssertEqual(result.rows.map(\.id), expected?.rows.map(\.id), text)
            XCTAssertEqual(result.visiblePaths, expected?.visiblePaths, text)
            for path in snapshot.models.map(\.item.path) {
                XCTAssertEqual(result.contextModel(for: path)?.item.path, expected?.contextModel(for: path)?.item.path, text)
            }
            recent.remember(result, for: key(text))
        }
        XCTAssertNil(recent.result(for: key("bravo", version: 2)))
        XCTAssertNil(recent.result(for: key("assistant", readiness: .ready)))
        XCTAssertNil(recent.result(for: key("bravo", sidebar: .needsConversion)))
        XCTAssertNil(recent.result(for: key("a", sorted: false)))
        XCTAssertNil(recent.result(for: key("Bravo\nbravo")))
        XCTAssertNil(recent.result(for: key(String(repeating: "a", count: 129))))
    }

    func testExpandableGroupsAndOversizedOrAmbiguousIndexesRequireWorkerSearch() {
        func rows(_ snapshot: LibrarySnapshot, _ mode: LibraryGroupMode) -> LibraryBrowseProjection {
            .init(snapshot: snapshot, search: "", readiness: nil, quantization: nil, sidebarFilter: .all,
                  groupMode: mode, sortOrder: [], contextTokens: 512)
        }
        let singletons = rows(makeSnapshot(), .family)
        XCTAssertFalse(singletons.hasDisclosureRows)
        XCTAssertEqual(singletons.filteringRows(for: "bravo")?.visiblePaths, ["/vault/bravo-ready.gguf"])
        for mode in [LibraryGroupMode.family, .type] {
            let grouped = rows(makeMultiVariantSnapshot(), mode)
            XCTAssertTrue(grouped.hasDisclosureRows)
            XCTAssertNil(grouped.filteringRows(for: "assistant"))
        }
        let model = makeSnapshot().models[0]
        let large = makeLibraryModel(path: "/models/large", name: "Large", modelKey: "large",
                                     quantization: nil, status: "ready", signature: String(repeating: "x", count: 65_537))
        for variants in [[model, model], [large]] {
            let snapshot = LibrarySnapshot(models: variants,
                groups: [ModelGroup(variants: variants, normalizedModelKey: "sample")],
                hardware: makeSnapshot().hardware, generatedAt: Date())
            XCTAssertNil(rows(snapshot, .list).filteringRows(for: "a"))
        }
    }

    func testIndexedSearchRespectsFieldBoundariesAndHiddenModels() {
        let snapshot = makeMultiVariantSnapshot()
        let index = LibraryPresentation.SearchIndex(snapshot)
        for query in ["  aSsIsTanT  ", "Q8_0", "Bravo\nbravo", "gguf\nassistant", "/vault/"] {
            let actual = index.groupsMatching(search: query, readiness: nil, quantization: nil)
                .flatMap(\.variants).map(\.item.path)
            let expected = snapshot.models.filter { LibraryPresentation.matchesSearch($0, query: query) }
            XCTAssertEqual(actual.sorted(), expected.map(\.item.path).sorted(), query)
        }
        let filtered = LibraryBrowseProjection(snapshot: snapshot, search: "assistant", readiness: .ready,
            quantization: nil, sidebarFilter: .all, groupMode: .type, sortOrder: [], contextTokens: 512,
            searchIndex: index)
        XCTAssertFalse(filtered.contains(path: "/models/assistant-runtime.gguf"))
        XCTAssertNil(filtered.contextModel(for: "/models/assistant-runtime.gguf"))
        XCTAssertEqual(filtered.contextModel(for: "/models/assistant-ready.gguf")?.item.name, "Assistant")
    }

    func testSearchAndSelectionInFiveThousandModels() {
        let models = (0..<5_000).map { index in
            let name = "sample-\(index)"
            return LibraryModel(item: ModelItem(path: "/models/\(name)", name: name, bytes: 1, modifiedAt: nil,
                shard: nil, modelKey: name, architecture: nil, quantization: "q4", parameters: nil, structure: nil,
                signature: name, companion: nil, readable: true, status: "ready", outputs: [], tensorCount: nil, error: nil))
        }
        let snapshot = LibrarySnapshot(models: models, groups: models.map { ModelGroup(variants: [$0], normalizedModelKey: $0.item.name) },
            hardware: HardwareProfile(chip: nil, model: nil, memoryBytes: nil, macOSVersion: nil),
            totalBytes: Int64(models.count), reclaimableBytes: 0, generatedAt: Date())
        let searchIndex = LibraryPresentation.SearchIndex(snapshot)
        XCTAssertNil(searchIndex.smallSearchTerms())
        let milliseconds = (4_980..<5_000).map { index in
            let start = ProcessInfo.processInfo.systemUptime
            let projection = LibraryBrowseProjection(snapshot: snapshot, search: "sample-\(index)", readiness: .ready,
                quantization: "q4", sidebarFilter: .all, groupMode: .list, sortOrder: [], contextTokens: 512,
                searchIndex: searchIndex)
            XCTAssertEqual(projection.visiblePaths, ["/models/sample-\(index)"])
            XCTAssertEqual(projection.contextModel(for: projection.rows.first?.id)?.item.path, "/models/sample-\(index)")
            return (ProcessInfo.processInfo.systemUptime - start) * 1_000
        }.sorted()
        print("Library 5,000-model warm search and selection p95: \(milliseconds[18]) ms")
    }

    func testInferenceOptionsOfferSplashOnlyToScannedFamiliesAndMarkExperimentalPaths() {
        func model(_ type: ModelTaskType, quantization: String?, runtime: String? = nil, splash: String? = nil) -> LibraryModel {
            LibraryModel(item: ModelItem(
                path: "/models/\(type.rawValue)", name: type.rawValue, bytes: 1, modifiedAt: nil, shard: nil, modelKey: nil,
                architecture: nil, quantization: quantization, parameters: nil, structure: nil, signature: nil, companion: nil,
                readable: true, status: "ready", outputs: [], tensorCount: nil, error: nil,
                task: ModelTask(type: type, useCases: [], source: "scan", confidence: "high"), servingRuntime: runtime,
                splashFamily: splash))
        }
        func ids(_ model: LibraryModel, chip: String? = "Apple M3 Max") -> [String] {
            ModelInferencePresentation.options(for: model, chip: chip).map(\.id)
        }

        let vision = ModelInferencePresentation.options(for: model(.visionLanguage, quantization: "q8", splash: "Qwen3.8-27B"), chip: "Apple M3 Max")
        XCTAssertEqual(vision.map(\.id), ["splash", "vision"])
        XCTAssertEqual(vision.first?.place, .run(runtime: "splash"))
        XCTAssertEqual(vision.first?.detail.contains("Qwen3.8-27B family"), true)
        XCTAssertEqual(vision.filter(\.experimental).map(\.id), ["splash"])
        XCTAssertEqual(ids(model(.visionLanguage, quantization: "q4")), ["vision"])
        XCTAssertEqual(ids(model(.visionLanguage, quantization: nil, runtime: "strata")), ["strata", "splash"])
        XCTAssertEqual(ids(model(.visionLanguage, quantization: "Q4_K_M")), ["vision"])
        XCTAssertEqual(ids(model(.textLLM, quantization: "q4")), ["lookup"])
        XCTAssertEqual(ids(model(.textLLM, quantization: "q4", splash: "Qwen3.6-35B-A3B")), ["splash", "lookup"])
        XCTAssertEqual(ids(model(.textLLM, quantization: "q4", splash: "Qwen3.6-35B-A3B"), chip: "Apple M5 Max"), ["splash", "lookup", "m5"])
        XCTAssertEqual(ids(model(.musicGeneration, quantization: "q8")), ["fx"])
        XCTAssertEqual(ids(model(.videoGeneration, quantization: "q4")), ["reuse"])
        XCTAssertEqual(ids(model(.textToSpeech, quantization: "q8")), [])
    }
    func testServingAddressUsesOnlyAdvertisedWorkbenchRoutes() {
        var slot = EndpointSlot(enabled: true, port: 49152, modelPath: "/Models/example", loadOnRequest: false)
        let listener = FrontDoorListener(port: 8090, models: ["example"])
        func address(_ listener: FrontDoorListener?) -> String? {
            ServingWorkspacePresentation.baseURL(.endpoint(slot: slot, server: nil, service: nil), listener: listener)
        }

        XCTAssertEqual(address(listener), "http://127.0.0.1:49152/v1")
        slot.loadOnRequest = true
        XCTAssertEqual(address(nil), "http://127.0.0.1:49152/v1")
        XCTAssertEqual(address(FrontDoorListener(port: 8090, models: ["other"])), "http://127.0.0.1:49152/v1")
        XCTAssertEqual(address(listener), "http://127.0.0.1:8090/v1")
        slot.apiKeySHA256 = String(repeating: "a", count: 64)
        XCTAssertEqual(address(listener), "http://127.0.0.1:49152/v1")
    }

    func testModelSourceFoldersCombineFormatsAndManagedStorageAtOnePath() {
        var config = Config.defaults(ggufRoots: ["/Models/shared", "/Models/shared/"])
        config.mlxRoots = ["/Models/shared", "/Models/managed"]
        config.outputDir = "/Models/managed"
        let folders = ModelSourcesPresentation.folders(config)
        XCTAssertEqual(folders.count, 2)
        XCTAssertEqual(folders.first { $0.path == "/Models/shared" }?.uses, ["GGUF", "MLX"])
        XCTAssertEqual(folders.first { $0.path == "/Models/managed" }?.uses, ["MLX", "Managed downloads & conversions"])
    }

    func testModelSourcesGroupOnlyMatchingOllamaDigestsAcrossAddresses() {
        func row(_ address: String, _ digest: String?, provider: ModelHostProvider = .ollama, modelID: String = "tag:latest") -> ServingRow {
            let host = ModelHost(name: address, provider: provider, baseURL: address)
            let model = HostedModel(hostID: host.id, modelID: modelID, name: modelID, digest: digest)
            let snapshot = ServingInventorySnapshot.make(engine: [], hosts: [HostInventory(host: host, models: [model], capturedAt: Date())],
                                                         managedReceipts: "/receipts", capturedAt: Date())
            return .service(snapshot.services[0])
        }
        let original = [row("http://127.0.0.1:1", "abc"), row("http://127.0.0.1:2", "abc"),
                        row("http://127.0.0.1:3", "different"), row("http://127.0.0.1:4", nil),
                        row("http://127.0.0.1:5", "", provider: .ollama),
                        row("http://127.0.0.1:6", "abc", provider: .openAICompatible),
                        row("http://127.0.0.1:7", "abc", modelID: "other:latest")]
        let result = ModelSourceRow.rows(original, models: [], sortOrder: [])
        XCTAssertEqual(result.count, 6)
        let group = result.first { $0.members.count == 2 }
        XCTAssertEqual(Set(group?.members.map(\.id) ?? []), Set(original.prefix(2).map(\.id)))
        XCTAssertEqual(Set(group?.members.compactMap { ServingWorkspacePresentation.baseURL($0) } ?? []),
                       Set(["http://127.0.0.1:1/v1", "http://127.0.0.1:2/v1"]))
        XCTAssertEqual(group?.state, "2 connections")
        XCTAssertEqual(Set(result.flatMap(\.members).map(\.id)), Set(original.map(\.id)))
    }

    func testModelSourcesTagEachModelWithItsTypeAndKeyTheCategories() {
        func hosted(_ provider: ModelHostProvider, _ id: String, port: Int, category: String? = nil, capabilities: [String]? = nil) -> ServingRow {
            let host = ModelHost(name: id, provider: provider, baseURL: "http://127.0.0.1:\(port)")
            let model = HostedModel(hostID: host.id, modelID: id, name: id, capabilities: capabilities, category: category)
            let snapshot = ServingInventorySnapshot.make(engine: [], hosts: [HostInventory(host: host, models: [model], capturedAt: Date())],
                                                         managedReceipts: "/receipts", capturedAt: Date())
            return .service(snapshot.services[0])
        }
        let scanned = LibraryModel(item: ModelItem(
            path: "/models/qwen-vl", name: "qwen-vl", bytes: 1, modifiedAt: nil, shard: nil, modelKey: nil,
            architecture: nil, quantization: nil, parameters: nil, structure: nil, signature: nil, companion: nil,
            readable: true, status: "ready", outputs: [], tensorCount: nil, error: nil,
            task: ModelTask(type: .visionLanguage, useCases: [], source: "scan", confidence: "high"), servingRuntime: nil,
            splashFamily: nil))
        let original: [ServingRow] = [
            .server(ServerInfo(path: "/models/qwen-vl", runtime: "mlx_lm", port: 8091, state: "running"), service: nil),
            .server(ServerInfo(path: "/models/kokoro", runtime: "tasks", port: 8092, state: "running", taskKinds: ["speak"]), service: nil),
            .server(ServerInfo(path: "/models/coder", runtime: "splash", port: 8095, state: "running"), service: nil),
            hosted(.lmStudio, "nomic-embed", port: 1234, category: "embeddings"),
            hosted(.ollama, "llava:latest", port: 11434, capabilities: ["completion", "vision"]),
            hosted(.comfyUI, "checkpoints/flux.safetensors", port: 8188, category: "checkpoints"),
            hosted(.openAICompatible, "gpt-oss", port: 8000)
        ]
        let result = ModelSourceRow.rows(original, models: [scanned], sortOrder: [])
        XCTAssertEqual(result.count, original.count)
        let types = original.map { row in result.first { $0.members.contains { $0.id == row.id } }?.type }
        XCTAssertEqual(types, [.visionLanguage, .textToSpeech, .textLLM, .embedding, .visionLanguage, .imageGeneration, nil])
        XCTAssertEqual(ModelSourcesPresentation.key(result), [
            ModelSourceKeyEntry(category: .chat, count: 1), ModelSourceKeyEntry(category: .vision, count: 2),
            ModelSourceKeyEntry(category: .speech, count: 1), ModelSourceKeyEntry(category: .image, count: 1),
            ModelSourceKeyEntry(category: .other, count: 1), ModelSourceKeyEntry(category: nil, count: 1)
        ])
    }

    func testInspectorEvidenceRendersLabeledRowsInsteadOfKeyValueText() {
        let home = NSHomeDirectory()
        let rows = ModelDetailsPresentation.evidenceRows(["path=\(home)/.models/a", "quant_bits=4", "signature=abc", "free text"])
        XCTAssertEqual(rows, [
            DetailRow("Path", "~/.models/a", prose: true),
            DetailRow("Quant bits", "4", prose: true),
            DetailRow("Signature", "abc"),
            DetailRow("", "free text", prose: true)
        ])
        XCTAssertEqual(ModelDetailsPresentation.lineageRows(["size": "44.86 GB", "architecture": "qwen3_next"]),
                       [DetailRow("Architecture", "qwen3_next", prose: true), DetailRow("Size", "44.86 GB", prose: true)])
    }

    func testSourceChoicesTreatEverySavedHostEquallyAndPreserveLocalFiles() {
        let hosts = [
            ModelHost(name: "Shared", provider: .ollama, baseURL: "http://127.0.0.1:11434"),
            ModelHost(name: "Shared", provider: .lmStudio, baseURL: "http://127.0.0.1:1234"),
            ModelHost(name: "Images", provider: .comfyUI, baseURL: "http://127.0.0.1:8188")
        ]
        XCTAssertEqual(LibrarySource.available(in: hosts), [.allModels] + hosts.map { .host($0.id) } + [.hosted, .lmStudio])
        XCTAssertEqual(LibrarySource.available(in: []), [.allModels, .hosted, .lmStudio])
        XCTAssertEqual(LibrarySource.host(hosts[0].id).title(in: hosts), "Shared · Ollama")
        XCTAssertEqual(LibrarySource.host(hosts[1].id).title(in: hosts), "Shared · LM Studio")
        XCTAssertEqual(LibrarySource.lmStudio.title(in: hosts), "LM Studio files")
        XCTAssertEqual(LibrarySource.allModels.title(in: hosts), "All local models")
    }

    func testSourceIdentitySurvivesHostEditsAndRemovalReturnsToHostedSelection() {
        var first = ModelHost(name: "Same", provider: .ollama, baseURL: "http://127.0.0.1:11434")
        let second = ModelHost(name: "Same", provider: .ollama, baseURL: "http://127.0.0.1:11435")
        let selected = LibrarySource.host(first.id)
        XCTAssertNotEqual(selected.title(in: [first, second]), LibrarySource.host(second.id).title(in: [first, second]))
        first.name = "Renamed"
        XCTAssertEqual(selected.resolved(in: [first, second]), selected)
        XCTAssertEqual(selected.title(in: [first, second]), "Renamed · Ollama")
        XCTAssertEqual(selected.workspace, .hosted)
        XCTAssertEqual(selected.resolved(in: [second]), .hosted)
        XCTAssertEqual(LibrarySource.lmStudio.resolved(in: [second]), .lmStudio)
    }

    func testEmptyInventoryOffersAcquisitionWithoutClaimingFiltersHidModels() {
        let empty = LibraryEmptyPresentation(modelCount: 0, search: "", readiness: nil, quantization: nil)
        XCTAssertTrue(empty.showsAcquisition)
        XCTAssertEqual(empty.title, "No models found")
        XCTAssertFalse(empty.hasSearch)
        XCTAssertFalse(empty.hasFilters)
        let retainedFilters = LibraryEmptyPresentation(modelCount: 0, search: "missing", readiness: .ready, quantization: "4-bit")
        XCTAssertEqual(retainedFilters.title, "No models found")
        XCTAssertTrue(retainedFilters.showsAcquisition)
        XCTAssertTrue(retainedFilters.hasSearch)
        XCTAssertTrue(retainedFilters.hasFilters)
    }

    func testFilteredInventoryOffersRecoveryWithoutSuggestingAnotherDownload() {
        let search = LibraryEmptyPresentation(modelCount: 3, search: "missing", readiness: nil, quantization: nil)
        XCTAssertEqual(search.title, "No models matched that search")
        XCTAssertFalse(search.showsAcquisition)
        XCTAssertTrue(search.hasSearch)
        XCTAssertFalse(search.hasFilters)
        let filtered = LibraryEmptyPresentation(modelCount: 3, search: " \n", readiness: .ready, quantization: "8-bit")
        XCTAssertEqual(filtered.title, "No models matched the current filters")
        XCTAssertFalse(filtered.showsAcquisition)
        XCTAssertFalse(filtered.hasSearch)
        XCTAssertTrue(filtered.hasFilters)
        XCTAssertTrue(filtered.description.contains("Clear"))
    }

    func testUnfilteredInvisibleInventoryAsksForRescan() {
        let state = LibraryEmptyPresentation(modelCount: 3, search: "", readiness: nil, quantization: nil)
        XCTAssertFalse(state.showsAcquisition)
        XCTAssertEqual(state.title, "No visible models")
        XCTAssertTrue(state.description.contains("Scan again"))
    }
    func testFirstScanFailurePreservesActualErrorAndRetryLoadingState() {
        let detail = "Scan failed: configured checkout is missing.\n/path/to/agent"
        XCTAssertEqual(LibraryLoadState.derive(hasSnapshot: false, isScanning: false, error: detail), .failed(detail))
        XCTAssertEqual(LibraryLoadState.derive(hasSnapshot: false, isScanning: true, error: detail), .scanning)
        XCTAssertEqual(LibraryLoadState.derive(hasSnapshot: false, isScanning: false, error: " \n"), .empty)
    }

    func testRefreshFailureKeepsExistingSnapshotVisible() {
        XCTAssertEqual(LibraryLoadState.derive(hasSnapshot: true, isScanning: false, error: "refresh failed"), .snapshot)
        XCTAssertEqual(LibraryLoadState.derive(hasSnapshot: true, isScanning: true, error: nil), .snapshot)
    }

    func testSummaryDescribesTheSnapshot() {
        let summary = LibraryPresentation.summary(for: makeSnapshot())

        XCTAssertEqual(summary.families, 3)
        XCTAssertEqual(summary.models, 3)
        XCTAssertEqual(summary.storage, ByteCountFormatter.string(fromByteCount: 3_072, countStyle: .file))
        XCTAssertEqual(summary.reclaimable, ByteCountFormatter.string(fromByteCount: 0, countStyle: .file))
        XCTAssertFalse(summary.scanned.isEmpty)
    }

    func testTableRowsFlattenSingleVariantFamiliesAndNestMultiVariantFamilies() {
        let groups = LibraryPresentation.filteredGroups(in: makeMultiVariantSnapshot(), search: "", readiness: nil, quantization: nil)
        let rows = LibraryTablePresentation.rows(groups: groups, sortOrder: [])

        XCTAssertEqual(rows.map(\.name), ["Assistant", "Bravo"])
        XCTAssertTrue(rows[0].id.hasPrefix(LibraryRow.familyIDPrefix))
        XCTAssertNil(rows[0].modelPath)
        XCTAssertNil(rows[0].readiness)
        XCTAssertEqual(rows[0].detail, "2 variants")
        XCTAssertEqual(rows[0].bytes, 5_120)
        XCTAssertEqual(rows[0].children?.map(\.modelPath), ["/models/assistant-ready.gguf", "/models/assistant-runtime.gguf"])
        XCTAssertNil(rows[1].children)
        XCTAssertEqual(rows[1].id, "/vault/bravo-ready.gguf")
        XCTAssertEqual(rows[1].readiness, .ready)
        XCTAssertEqual(rows[1].detail, "/vault")
    }

    func testListRowsShowEveryModelOnceWithoutFamilyHeadings() {
        let groups = LibraryPresentation.filteredGroups(in: makeMultiVariantSnapshot(), search: "", readiness: nil, quantization: nil)
        let rows = LibraryTablePresentation.listRows(
            groups: groups,
            sortOrder: [KeyPathComparator(\LibraryRow.bytes, order: .reverse)]
        )

        XCTAssertEqual(rows.map(\.modelPath), ["/models/assistant-runtime.gguf", "/models/assistant-ready.gguf", "/vault/bravo-ready.gguf"])
        XCTAssertEqual(rows.map(\.bytes), [4_096, 1_024, 1_024])
        XCTAssertTrue(rows.allSatisfy { $0.children == nil && $0.isLeaf })
        XCTAssertEqual(LibraryGroupMode.allCases.first, .list)
    }

    func testTableRowsSortAtEveryLevel() {
        let groups = LibraryPresentation.filteredGroups(in: makeMultiVariantSnapshot(), search: "", readiness: nil, quantization: nil)
        let bySizeDescending = LibraryTablePresentation.rows(
            groups: groups,
            sortOrder: [KeyPathComparator(\LibraryRow.bytes, order: .reverse)]
        )

        XCTAssertEqual(bySizeDescending.map(\.bytes), [5_120, 1_024])
        XCTAssertEqual(bySizeDescending[0].children?.map(\.bytes), [4_096, 1_024])

        let byNameDescending = LibraryTablePresentation.rows(
            groups: groups,
            sortOrder: [KeyPathComparator(\LibraryRow.name, order: .reverse)]
        )
        XCTAssertEqual(byNameDescending.map(\.name), ["Bravo", "Assistant"])
        XCTAssertEqual(byNameDescending[1].children?.map(\.name), ["Assistant Runtime", "Assistant"])
    }

    func testSelectionMapsFamilyRowsToNoModelPath() {
        XCTAssertNil(LibraryTablePresentation.modelPath(forSelection: nil))
        XCTAssertNil(LibraryTablePresentation.modelPath(forSelection: LibraryRow.familyIDPrefix + "assistant"))
        XCTAssertEqual(LibraryTablePresentation.modelPath(forSelection: "/models/a.gguf"), "/models/a.gguf")
    }

    func testRowDetailPrefersTheHuggingFaceRepoID() {
        let cached = makeLibraryModel(
            path: "/Users/x/.cache/huggingface/hub/models--org--name/snapshots/abc/config.json",
            name: "Cached",
            modelKey: "cached",
            quantization: nil,
            status: "ready"
        )
        XCTAssertEqual(LibraryTablePresentation.detail(for: cached), "org/name")
        XCTAssertEqual(ModelDetailsPresentation.identityLine(for: cached), "org/name · Unknown · 1 KB")
    }

    func testIdentityRowsCollapseDuplicatePathsAndKeepConditionalRows() {
        let ready = makeLibraryModel(path: "/models/assistant-ready.gguf", name: "Assistant", modelKey: "assistant", quantization: "Q4_K_M", status: "ready")
        let readyRows = ModelDetailsPresentation.identityRows(for: ready, prepareDestination: nil)
        XCTAssertEqual(readyRows.first, DetailRow("Path", "/models/assistant-ready.gguf"))
        XCTAssertFalse(readyRows.contains { $0.label == "Source" })
        XCTAssertEqual(readyRows.first { $0.label == "Outputs" }?.value, "/mlx/Assistant")
        XCTAssertFalse(readyRows.contains { $0.label == "Duplicate status" })
        XCTAssertFalse(readyRows.contains { $0.label == "Convert destination" })
        XCTAssertTrue(readyRows.first { $0.label == "Readiness" }?.value.hasPrefix("Ready — ") == true)
        XCTAssertFalse(readyRows.contains { $0.label == "Signature" })

        let source = makeLibraryModel(path: "/models/source.gguf", name: "Source", modelKey: "source", quantization: "Q4_K_M", status: "needs_conversion")
        let sourceRows = ModelDetailsPresentation.identityRows(for: source, prepareDestination: "/models/source-mlx")
        XCTAssertEqual(sourceRows.first { $0.label == "Convert destination" }?.value, "/models/source-mlx")
        XCTAssertFalse(sourceRows.contains { $0.label == "Outputs" })

        let duplicate = makeLibraryModel(path: "/models/dup.gguf", name: "Dup", modelKey: "dup", quantization: nil, status: "duplicate")
        let duplicateRows = ModelDetailsPresentation.identityRows(for: duplicate, prepareDestination: nil)
        XCTAssertTrue(duplicateRows.contains { $0.label == "Duplicate status" })
    }

    func testFlightPathRequiresExactMeasurementIdentityAndBothServingAuthorities() {
        let model = makeLibraryModel(path: "/models/flight.gguf", name: "Flight", modelKey: "flight", quantization: "Q4_K_M", status: "ready", signature: "new")
        let result = VariantResult(modelPath: model.item.path, modelSignature: "old", samples: [ComparisonSample(promptID: "p", outputExcerpt: "ok", tokensPerSecond: 1, timeToFirstTokenSeconds: 0.1, error: nil)], aggregateTokensPerSecond: 1, aggregateTTFTSeconds: 0.1, error: nil)
        let run = ComparisonRun(id: UUID(), promptSetID: "set", promptSetName: "Set", useCase: .coding, variants: [model.item.path], results: [result], startedAt: Date(), finishedAt: Date(), state: .completed)
        let server = ServerInfo(repo: model.item.path, runtime: "mlx", port: 8766, pid: 1, state: "running", logPath: nil, startedAt: nil, receipt: "receipt")

        let pendingMeasurement = ModelFlightPathPresentation.derive(model: model, verification: .unverified, completedRuns: [run], endpointState: .running(modelPath: model.item.path, port: 8766), servers: [server])
        XCTAssertEqual(pendingMeasurement.stages.first(where: { $0.stage == .measured })?.state, .pending)
        XCTAssertEqual(pendingMeasurement.stages.first(where: { $0.stage == .serving })?.state, .complete)

        let matching = VariantResult(modelPath: model.item.path, modelSignature: "new", samples: result.samples, aggregateTokensPerSecond: 1, aggregateTTFTSeconds: 0.1, error: nil)
        let matchingRun = ComparisonRun(id: UUID(), promptSetID: "set", promptSetName: "Set", useCase: .coding, variants: [model.item.path], results: [matching], startedAt: Date(), finishedAt: Date(), state: .completed)
        let mismatchedEndpoint = ModelFlightPathPresentation.derive(model: model, verification: .unverified, completedRuns: [matchingRun], endpointState: .running(modelPath: "/models/other", port: 8766), servers: [server])
        XCTAssertEqual(mismatchedEndpoint.stages.first(where: { $0.stage == .measured })?.state, .complete)
        XCTAssertEqual(mismatchedEndpoint.stages.first(where: { $0.stage == .serving })?.state, .pending)
    }

    func testFlightPathReportsTheActualPendingReadiness() {
        let model = makeLibraryModel(
            path: "/models/source.gguf",
            name: "Source",
            modelKey: "source",
            quantization: "Q4_K_M",
            status: "needs_conversion",
            signature: "source-signature"
        )

        let presentation = ModelFlightPathPresentation.derive(
            model: model,
            verification: .unverified,
            completedRuns: [],
            endpointState: .disabled,
            servers: []
        )

        XCTAssertEqual(
            presentation.stages.first(where: { $0.stage == .prepared })?.detail,
            "Library readiness is Needs Conversion."
        )
    }

    func testFlightPathDoesNotSubstituteAReadyModelWhenNothingIsSelected() {
        let snapshot = makeSnapshot()

        XCTAssertNil(
            ModelFlightPathPresentation.selectedModel(
                in: snapshot,
                selectedModelPath: nil
            )
        )
    }

    func testFlightPathReportsFailedCanaryEvidenceAsFailure() {
        let model = makeLibraryModel(
            path: "/models/failed.gguf",
            name: "Failed",
            modelKey: "failed",
            quantization: "Q4_K_M",
            status: "ready",
            signature: "failed-signature"
        )
        let report = VerificationReport(
            id: UUID(),
            modelPath: model.item.path,
            modelSignature: model.item.signature,
            workflowRecordID: nil,
            suiteVersion: CanarySuite.version,
            canaries: [],
            tokensPerSecond: nil,
            timeToFirstTokenSeconds: nil,
            metricsEstimated: false,
            startedAt: Date(),
            finishedAt: Date(),
            outcome: .failed(canaryIDs: ["echo"])
        )

        let presentation = ModelFlightPathPresentation.derive(
            model: model,
            verification: .failed(report),
            completedRuns: [],
            endpointState: .disabled,
            servers: []
        )
        let verification = presentation.stages.first { $0.stage == .verified }

        XCTAssertEqual(verification?.state, .failed)
        XCTAssertEqual(verification?.state.label, "Failed")
        XCTAssertEqual(verification?.detail, "Failed canaries: echo.")
    }

    func testSearchMatchesFamilyVariantAndKnownPathFields() {
        let snapshot = makeSnapshot()

        let familyMatches = LibraryPresentation.filteredGroups(
            in: snapshot,
            search: "assistant",
            readiness: nil,
            quantization: nil
        )
        XCTAssertEqual(familyMatches.map(\.sourceGroup.normalizedModelKey), ["assistant-alpha", "assistant-beta"])

        let variantMatches = LibraryPresentation.filteredGroups(
            in: snapshot,
            search: "runtime",
            readiness: nil,
            quantization: nil
        )
        XCTAssertEqual(variantMatches.flatMap(\.variants).map(\.item.path), ["/models/assistant-runtime.gguf"])

        let pathMatches = LibraryPresentation.filteredGroups(
            in: snapshot,
            search: "/vault/bravo-ready.gguf",
            readiness: nil,
            quantization: nil
        )
        XCTAssertEqual(pathMatches.map(\.primaryDisplayName), ["Bravo"])
    }

    func testSearchMatchesModelTypeCategoryAndShortNames() {
        func model(_ type: ModelTaskType?, name: String) -> LibraryModel {
            LibraryModel(item: ModelItem(
                path: "/models/\(name)", name: name, bytes: 1, modifiedAt: nil, shard: nil, modelKey: name,
                architecture: nil, quantization: nil, parameters: nil, structure: nil, signature: nil, companion: nil,
                readable: true, status: "ready", outputs: [], tensorCount: nil, error: nil,
                task: type.map { ModelTask(type: $0, useCases: [], source: "scan", confidence: "high") }))
        }
        let voice = model(.textToSpeech, name: "kokoro"), image = model(.imageGeneration, name: "flux"),
            mesh = model(.meshGeneration, name: "triposg"), chat = model(.textLLM, name: "qwen"), unlabeled = model(nil, name: "blob")
        let all = [voice, image, mesh, chat, unlabeled]
        func names(_ query: String) -> [String] {
            all.filter { LibraryPresentation.matchesSearch($0, query: query) }.map(\.item.name)
        }
        XCTAssertEqual(names("tts"), ["kokoro"])
        XCTAssertEqual(names("Speech"), ["kokoro"])
        XCTAssertEqual(names("image and video"), ["flux"])
        XCTAssertEqual(names("3d"), ["triposg"])
        XCTAssertEqual(names("music and 3d"), ["triposg"])
        XCTAssertEqual(names("llm"), ["qwen"])
        XCTAssertEqual(names("embedding and other"), ["blob"])
    }

    func testReadinessFilterLimitsVisibleVariants() {
        let snapshot = makeSnapshot()

        let runtimeMatches = LibraryPresentation.filteredGroups(
            in: snapshot,
            search: "",
            readiness: .needsRuntime,
            quantization: nil
        )

        XCTAssertEqual(runtimeMatches.count, 1)
        XCTAssertEqual(runtimeMatches.first?.variants.map(\.item.path), ["/models/assistant-runtime.gguf"])
    }

    func testQuantizationFilterHandlesKnownAndUnknownValues() {
        let snapshot = makeSnapshot()

        let q4Matches = LibraryPresentation.filteredGroups(
            in: snapshot,
            search: "",
            readiness: nil,
            quantization: "Q4_K_M"
        )
        XCTAssertEqual(q4Matches.flatMap(\.variants).map(\.item.path), [
            "/models/assistant-ready.gguf",
            "/models/assistant-runtime.gguf",
        ])

        let unknownMatches = LibraryPresentation.filteredGroups(
            in: snapshot,
            search: "",
            readiness: nil,
            quantization: LibraryPresentation.unknownQuantizationLabel
        )
        XCTAssertEqual(unknownMatches.flatMap(\.variants).map(\.item.path), ["/vault/bravo-ready.gguf"])
    }

    func testGroupOrderingIsStableByDisplayNameThenKeyThenPath() {
        let ordered = LibraryPresentation.filteredGroups(
            in: makeSnapshot(),
            search: "",
            readiness: nil,
            quantization: nil
        )

        XCTAssertEqual(
            ordered.map(\.sourceGroup.normalizedModelKey),
            ["assistant-alpha", "assistant-beta", "bravo"]
        )
        XCTAssertEqual(
            ordered.compactMap { $0.variants.first?.item.path },
            [
                "/models/assistant-ready.gguf",
                "/models/assistant-runtime.gguf",
                "/vault/bravo-ready.gguf",
            ]
        )
    }

    func testOrderedGroupsBreaksNameAndKeyTiesUsingMinimumVariantPath() {
        let modelAHigh = makeLibraryModel(path: "/models/z-second.gguf", name: "Same", modelKey: "same-key", quantization: "Q4_K_M", status: "ready")
        let modelALow = makeLibraryModel(path: "/models/b-first.gguf", name: "Same", modelKey: "same-key", quantization: "Q8_0", status: "ready")
        let modelB = makeLibraryModel(path: "/models/a-earliest.gguf", name: "Same", modelKey: "same-key", quantization: "Q4_K_M", status: "ready")

        let groupA = ModelGroup(variants: [modelAHigh, modelALow], normalizedModelKey: "same-key", primaryDisplayName: "Same")
        let groupB = ModelGroup(variants: [modelB], normalizedModelKey: "same-key", primaryDisplayName: "Same")

        let ordered = LibraryPresentation.orderedGroups([groupA, groupB])
        XCTAssertEqual(ordered.map { $0.variants.map(\.item.path) }, [
            ["/models/a-earliest.gguf"],
            ["/models/z-second.gguf", "/models/b-first.gguf"],
        ])

        let snapshot = LibrarySnapshot(
            models: [modelAHigh, modelALow, modelB],
            groups: [groupA, groupB],
            hardware: HardwareProfile(chip: "M4", model: "Mac16,1", memoryBytes: 32_000_000_000, macOSVersion: "14.0"),
            generatedAt: Date(timeIntervalSince1970: 1_726_500_000)
        )
        let projection = LibraryBrowseProjection(
            snapshot: snapshot,
            search: "",
            readiness: nil,
            quantization: nil,
            sidebarFilter: .all,
            groupMode: .family,
            sortOrder: [],
            contextTokens: FitAdvisor.defaultContextTokens
        )
        XCTAssertEqual(projection.visiblePaths, [
            "/models/a-earliest.gguf",
            "/models/b-first.gguf",
            "/models/z-second.gguf",
        ])
    }

    func testPreparePresentationShowsSourceAndSameDirectoryDestination() {
        let presentation = PrepareWorkflowPresentation(workflow: makeWorkflow(
            sourcePath: "/models/atlas.gguf",
            outputPath: "/models/atlas-mlx",
            state: .inspectingSource
        ))

        XCTAssertEqual(presentation.sourcePath, "/models/atlas.gguf")
        XCTAssertEqual(presentation.destinationPath, "/models/atlas-mlx")
        XCTAssertEqual(presentation.primaryAction, .preview)
        XCTAssertTrue(presentation.canPreview)
    }

    func testPreparePresentationDescribesRepoSourcesWithoutGGUFWording() {
        var workflow = makeWorkflow(
            sourcePath: "hf://openai/whisper-tiny",
            outputPath: "/models/mlx/whisper-tiny-MLX-4bit",
            state: .inspectingSource
        )
        workflow.sourceRepo = "openai/whisper-tiny"
        let repo = PrepareWorkflowPresentation(workflow: workflow)
        XCTAssertEqual(repo.sourceLabel, "Source repo")
        XCTAssertEqual(repo.sourceDisplay, "openai/whisper-tiny")
        XCTAssertFalse(repo.destinationNote.contains("same-directory"))

        let gguf = PrepareWorkflowPresentation(workflow: makeWorkflow(state: .inspectingSource))
        XCTAssertEqual(gguf.sourceLabel, "Source GGUF")
        XCTAssertEqual(gguf.sourceDisplay, "/models/atlas.gguf")
        XCTAssertTrue(gguf.destinationNote.contains("same-directory"))
    }

    func testPreparePresentationChoosesRunExistingForEquivalentModel() {
        let presentation = PrepareWorkflowPresentation(workflow: makeWorkflow(
            outputPath: "/models/atlas-mlx",
            state: .existingModelFound
        ))

        XCTAssertEqual(presentation.primaryAction, .runExisting)
        XCTAssertFalse(presentation.canPreview)
    }

    func testPreparePresentationDisablesConfirmationWithoutPreviewHash() {
        let presentation = PrepareWorkflowPresentation(workflow: makeWorkflow(state: .readyToConfirm))

        XCTAssertEqual(presentation.primaryAction, .confirm)
        XCTAssertFalse(presentation.canConfirm)
    }

    func testPreparePresentationShowsExactBlockedDestinationError() {
        let blockedReason = "Destination already exists and is not an equivalent MLX model."
        let presentation = PrepareWorkflowPresentation(workflow: makeWorkflow(
            outputPath: "/models/atlas-mlx",
            state: .failed,
            errorMessage: blockedReason
        ))

        XCTAssertEqual(presentation.errorMessage, blockedReason)
        XCTAssertEqual(presentation.stateTitle, "Preparation needs attention")
    }

    func testPreparePresentationHidesPrimaryActionForBlockedDestinationWithOldPreviewHash() {
        let presentation = PrepareWorkflowPresentation(workflow: makeWorkflow(
            previewHash: "old-preview",
            state: .failed,
            errorMessage: "Destination already exists and is not an equivalent MLX model."
        ))

        XCTAssertFalse(presentation.canConfirm)
        XCTAssertEqual(presentation.primaryAction, .none)
    }

    func testPreparePresentationLocksQuantizationAfterPreview() {
        let noPreview = PrepareWorkflowPresentation(workflow: makeWorkflow())
        let previewed = PrepareWorkflowPresentation(workflow: makeWorkflow(
            previewHash: "preview-hash",
            state: .readyToConfirm
        ))

        XCTAssertFalse(noPreview.isQuantizationLocked)
        XCTAssertTrue(previewed.isQuantizationLocked)
    }

    private func makeSnapshot() -> LibrarySnapshot {
        let assistantReady = makeLibraryModel(
            path: "/models/assistant-ready.gguf",
            name: "Assistant",
            modelKey: "assistant-alpha",
            quantization: "Q4_K_M",
            status: "ready"
        )
        let assistantRuntime = makeLibraryModel(
            path: "/models/assistant-runtime.gguf",
            name: "Assistant Runtime",
            modelKey: "assistant-beta",
            quantization: "Q4_K_M",
            status: "missing_runtime"
        )
        let bravo = makeLibraryModel(
            path: "/vault/bravo-ready.gguf",
            name: "Bravo",
            modelKey: "bravo",
            quantization: nil,
            status: "ready"
        )

        return LibrarySnapshot(
            models: [assistantRuntime, bravo, assistantReady],
            groups: [
                ModelGroup(variants: [bravo], normalizedModelKey: "bravo", primaryDisplayName: "Bravo"),
                ModelGroup(variants: [assistantRuntime], normalizedModelKey: "assistant-beta", primaryDisplayName: "Assistant"),
                ModelGroup(variants: [assistantReady], normalizedModelKey: "assistant-alpha", primaryDisplayName: "Assistant"),
            ],
            hardware: HardwareProfile(chip: "M4", model: "Mac16,1", memoryBytes: 32_000_000_000, macOSVersion: "14.0"),
            generatedAt: Date(timeIntervalSince1970: 1_726_500_000)
        )
    }

    private func makeMultiVariantSnapshot() -> LibrarySnapshot {
        let assistantReady = makeLibraryModel(
            path: "/models/assistant-ready.gguf",
            name: "Assistant",
            modelKey: "assistant",
            quantization: "Q4_K_M",
            status: "ready"
        )
        let assistantRuntime = makeLibraryModel(
            path: "/models/assistant-runtime.gguf",
            name: "Assistant Runtime",
            modelKey: "assistant",
            quantization: "Q8_0",
            status: "missing_runtime",
            bytes: 4_096
        )
        let bravo = makeLibraryModel(
            path: "/vault/bravo-ready.gguf",
            name: "Bravo",
            modelKey: "bravo",
            quantization: nil,
            status: "ready"
        )

        return LibrarySnapshot(
            models: [assistantRuntime, bravo, assistantReady],
            groups: [
                ModelGroup(variants: [bravo], normalizedModelKey: "bravo", primaryDisplayName: "Bravo"),
                ModelGroup(variants: [assistantRuntime, assistantReady], normalizedModelKey: "assistant", primaryDisplayName: "Assistant"),
            ],
            hardware: HardwareProfile(chip: "M4", model: "Mac16,1", memoryBytes: 32_000_000_000, macOSVersion: "14.0"),
            generatedAt: Date(timeIntervalSince1970: 1_726_500_000)
        )
    }

    private func makeLibraryModel(
        path: String,
        name: String,
        modelKey: String,
        quantization: String?,
        status: String,
        signature: String? = nil,
        bytes: Int64 = 1_024
    ) -> LibraryModel {
        LibraryModel(
            item: ModelItem(
                path: path,
                name: name,
                bytes: bytes,
                modifiedAt: 1_726_500_000,
                shard: nil,
                modelKey: modelKey,
                architecture: "llama",
                quantization: quantization,
                parameters: "7B",
                structure: nil,
                signature: signature,
                companion: nil,
                readable: true,
                status: status,
                outputs: status == "ready" ? ["/mlx/\(name)"] : [],
                tensorCount: 32,
                error: nil
            ),
            normalizedFamilyKey: modelKey,
            displayName: name
        )
    }

    private func makeWorkflow(
        sourcePath: String = "/models/atlas.gguf",
        outputPath: String = "/models/atlas-mlx",
        previewHash: String? = nil,
        state: ConversionWorkflowState = .idle,
        errorMessage: String? = nil
    ) -> ConversionWorkflow {
        let timestamp = Date(timeIntervalSince1970: 1_726_500_000)
        return ConversionWorkflow(
            id: UUID(),
            sourcePath: sourcePath,
            sourceModelKey: "atlas",
            sourceSignature: "signature",
            outputPath: outputPath,
            previewHash: previewHash,
            jobReceipt: nil,
            completedModelPath: nil,
            state: state,
            serveState: .idle,
            message: nil,
            errorMessage: errorMessage,
            createdAt: timestamp,
            updatedAt: timestamp,
            lastKnownAgentState: nil
        )
    }
}
