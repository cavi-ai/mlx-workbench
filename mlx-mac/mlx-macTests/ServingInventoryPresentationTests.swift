import Foundation
import XCTest

@testable import mlx_workbench

final class ServingInventoryPresentationTests: XCTestCase {
    func testSelectionUsesExactPathsEvenWhenTwoRevisionsShareARepository() {
        func revision(_ name: String) -> LibraryModel {
            let path = "/models/models--example--chat/snapshots/\(name)"
            return LibraryModel(item: ModelItem(path: path, name: name, bytes: 1, modifiedAt: nil,
                shard: nil, modelKey: nil, architecture: nil, quantization: nil, parameters: nil,
                structure: nil, signature: name, companion: nil, readable: true, status: "ready",
                outputs: [], tensorCount: nil, error: nil))
        }
        let first = revision("one"), second = revision("two")
        let index = LibraryModelIndex(models: [first, second])
        XCTAssertEqual(index.model(at: second.item.path), second)
        XCTAssertNil(index.model(at: revision("missing").item.path))
        XCTAssertNil(index.model(at: "example/chat"))
        XCTAssertEqual(index.model(for: "/models/models--example--chat/snapshots/../snapshots/two"), second)
        XCTAssertNil(index.model(for: revision("missing").item.path))
        XCTAssertEqual(index.model(for: "example/chat"), first)
        XCTAssertEqual(index.occupancyPaths.map(\.path), [first.item.path, second.item.path])
    }

    func testUnavailableEndpointDoesNotShowCachedReadyStatus() {
        let slot = EndpointSlot(enabled: true, port: 8000, modelPath: "/models/ready")
        let cached = ServerInfo(path: slot.modelPath, port: slot.port, pid: 100,
                                state: "running", modelState: "unloaded")
        let row = ServingRow.endpoint(slot: slot, server: cached, service: nil)
        XCTAssertEqual(ServingWorkspacePresentation.status(row, states: [slot.id: .running(modelPath: slot.modelPath, port: slot.port)]), "Ready on request")
        XCTAssertEqual(ServingWorkspacePresentation.status(row, states: [slot.id: .degraded(reason: "Disconnected")]), "Degraded: Disconnected")
        XCTAssertEqual(ServingWorkspacePresentation.status(row, states: [slot.id: .waitingForServer]), "Waiting for server…")
        var stoppedSlot = slot
        stoppedSlot.enabled = false
        let stopped = ServingRow.endpoint(slot: stoppedSlot, server: cached, service: nil)
        XCTAssertEqual(ServingWorkspacePresentation.status(stopped), "Stopped")
        XCTAssertEqual(ServingWorkspacePresentation.status(stopped, states: [slot.id: .degraded(reason: "Stop could not be confirmed")]),
                       "Degraded: Stop could not be confirmed")
    }

    func testTallySeparatesUnknownAndUnloadingFromLoaded() {
        let states: [String?] = ["loaded", "loading", "unloading", "unloaded", nil, "failed"]
        let servers = states.enumerated().map { index, state in
            ServerInfo(path: "/models/\(index)", port: 8000 + index, pid: 100 + index,
                       state: "running", modelState: state)
        }
        let snapshot = ServingInventorySnapshot.make(engine: servers, hosts: [], managedReceipts: "/receipts", capturedAt: capturedAt)
        let rows = ServingRows.build(slots: [], snapshot: snapshot)
        let tally = ServingWorkspacePresentation.tally(rows)
        XCTAssertEqual(tally, ServingTally(attention: 1, loaded: 1, loading: 1, unloading: 1, onRequest: 1, unknown: 1))
        XCTAssertEqual(ServingWorkspacePresentation.status(rows[2]), "Unloading")
        XCTAssertEqual(ServingWorkspacePresentation.status(rows[4]), "Running · residency unknown")
    }

    func testSiblingEndpointsRequireTheSameConcreteLocalPath() {
        let a = ServerInfo(path: "/models/a", port: 8001, pid: 1, state: "running", modelState: "loaded")
        let b = ServerInfo(path: "/models/./a", port: 8002, pid: 2, state: "running", modelState: "unloaded")
        let c = ServerInfo(path: "/other/a", port: 8003, pid: 3, state: "running", modelState: "loaded")
        let snapshot = ServingInventorySnapshot.make(engine: [a, b, c], hosts: [], managedReceipts: "/receipts", capturedAt: capturedAt)
        let rows = ServingRows.build(slots: [], snapshot: snapshot)
        XCTAssertEqual(ServingWorkspacePresentation.siblingEndpoints(of: rows[0], in: rows).map(\.id), [rows[1].id])
        XCTAssertEqual(ServingWorkspacePresentation.section(rows[0]), .live)
        let saved = EndpointSlot(enabled: false, port: 8004, modelPath: "/models/a")
        let savedRow = ServingRow.endpoint(slot: saved, server: nil, service: nil)
        XCTAssertEqual(ServingWorkspacePresentation.section(savedRow), .saved)
        XCTAssertEqual(ServingWorkspacePresentation.siblingEndpoints(of: savedRow, in: rows).count, 2)
        let waiting = EndpointSlot(enabled: true, port: 8005, modelPath: "/models/a")
        XCTAssertEqual(ServingWorkspacePresentation.section(.endpoint(slot: waiting, server: nil, service: nil)), .saved)
    }
    private let capturedAt = Date(timeIntervalSince1970: 1_000)

    func testConfiguredFleetRowsDoNotHideExternalServersAtTheSamePort() {
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/owned")
        let owned = ServerInfo(path: slot.modelPath, port: slot.port, pid: 10, state: "running",
            modelState: "loaded", receiptsDirectory: "/receipts/workbench")
        let external = ServerInfo(path: "/models/external", port: slot.port, pid: 20, state: "running",
            modelState: "unloaded", receiptsDirectory: "/receipts/external")
        let snapshot = ServingInventorySnapshot.make(engine: [external, owned], hosts: [],
            managedReceipts: "/receipts/workbench", capturedAt: capturedAt)
        XCTAssertNil(ServingInventoryPresentation.service(for: slot, in: snapshot))
        XCTAssertEqual(Set(ServingInventoryPresentation.additionalServices(snapshot, slots: [slot]).map(\.modelID)),
                       ["/models/external", slot.modelPath])
    }

    func testALoadedTaskWorkerShowsItsMLXCacheAndOffersReleaseOnlyWhileIdle() throws {
        func row(active: Int = 0, cache: [String: Any], memorySchema: String = "worker-memory/1") -> [String: Any] {
            ["path": "/models/vision", "runtime": "tasks", "port": 8770, "pid": 50, "state": "running", "jit": true, "worker_pid": 51,
             "model_state": "loaded", "active_requests": active, "receipts_dir": "/receipts", "process_started_at": "2026-11-13T10:00:00Z",
             "worker_memory": ["schema": memorySchema, "active_bytes": 6_000_000_000, "cache_bytes": 2_500_000_000,
                               "peak_bytes": 9_000_000_000, "loads": 1, "cache_hits": 0, "load_seconds": 4.2, "captured_at": 1_763_000_000.0],
             "allocator_cache": cache]
        }
        func service(_ row: [String: Any]) throws -> ServingServiceObservation {
            let server = try XCTUnwrap(WorkbenchAPI.servers(from: ["servers": [row]])?.first)
            return try XCTUnwrap(ServingInventorySnapshot.make(engine: [server], hosts: [], managedReceipts: "/receipts",
                                                               capturedAt: capturedAt).services.first)
        }
        let ready: [String: Any] = ["supported": true, "available": true, "active": false, "pending": false,
                                    "control_path": "/_mlx/cache", "last_reclaim": NSNull(), "error": NSNull()]
        let idle = try service(row(cache: ready))
        XCTAssertEqual(idle.server?.workerMemory?.cacheBytes, 2_500_000_000)
        XCTAssertEqual(ReclaimSystemPresentation.memoryText(idle, processMemory: [:]), "6 GB in use · 2.5 GB cache · 9 GB peak")
        XCTAssertTrue(idle.allows(.releaseCache))

        XCTAssertFalse(try service(row(active: 1, cache: ready)).allows(.releaseCache), "a request is running")
        var reclaiming = ready
        reclaiming["active"] = true
        XCTAssertFalse(try service(row(cache: reclaiming)).allows(.releaseCache), "a release is already running")
        var chat = ready
        chat["supported"] = false
        XCTAssertFalse(try service(row(cache: chat)).allows(.releaseCache), "this runtime has no cache control")

        let unknown = try service(row(cache: ready, memorySchema: "worker-memory/2"))
        XCTAssertNil(unknown.server?.workerMemory)
        XCTAssertEqual(ReclaimSystemPresentation.memoryText(unknown, processMemory: [51: 7_000_000_000]), "7 GB process memory")
    }

    func testUnknownAndStaleObservationsDoNotCountAsLoaded() {
        let servers = [
            ServerInfo(path: "/models/loaded", port: 1, pid: 10, state: "running", modelState: "loaded"),
            ServerInfo(path: "/models/unloaded", port: 2, pid: 20, state: "running", modelState: "unloaded"),
            ServerInfo(path: "/models/unknown", port: 3, pid: 30, state: "running")
        ]
        var snapshot = ServingInventorySnapshot.make(engine: servers, hosts: [], managedReceipts: "/receipts", capturedAt: capturedAt)
        XCTAssertEqual(ServingInventoryPresentation.summary(snapshot), "1 loaded · 3 local models · 1 unknown")
        let loadedIndex = snapshot.services.firstIndex { $0.modelID == "/models/loaded" }!
        snapshot.services[loadedIndex].stale = true
        XCTAssertEqual(ServingInventoryPresentation.summary(snapshot), "0 loaded · 3 local models · 2 unknown")
        XCTAssertEqual(ServingInventoryPresentation.icon(snapshot, slots: [], states: [:]), "exclamationmark.triangle")
        XCTAssertEqual(ServingInventoryPresentation.summary(.empty), "Reading local serving models…")
    }

    func testToolbarCountsTheRunningRowsMonitorListsAndLeadsWithTheModelThatNeedsAttention() throws {
        let failed = ServerInfo(path: "/models/strata", runtime: "strata", port: 8766, pid: 40, state: "running", jit: true,
                                modelState: "failed", receiptsDirectory: "/receipts",
                                lastError: "Agent memory guard stopped the owned model worker.")
        let servers = [
            ServerInfo(path: "/models/loaded", port: 1, pid: 10, state: "running", modelState: "loaded", receiptsDirectory: "/receipts"),
            ServerInfo(path: "/models/idle", port: 2, pid: 20, state: "running", jit: true, modelState: "unloaded", receiptsDirectory: "/receipts"),
            ServerInfo(path: "/models/stopped", port: 3, pid: 30, state: "stopped", receiptsDirectory: "/receipts"),
            failed,
        ]
        let snapshot = ServingInventorySnapshot.make(engine: servers, hosts: [], managedReceipts: "/receipts", capturedAt: capturedAt)
        let rows = ServingRows.build(slots: [], snapshot: snapshot)
        let tally = ServingWorkspacePresentation.tally(rows)
        let twelve: Int64 = 12_000_000_000

        XCTAssertEqual(tally, ServingTally(attention: 1, loaded: 1, loading: 0, onRequest: 1))
        XCTAssertEqual(tally.attention + tally.loaded + tally.loading + tally.onRequest,
                       rows.filter(ServingWorkspacePresentation.isRunning).count, "the toolbar counts what Monitor lists")
        XCTAssertEqual(ResourceHeaderPresentation.memoryText(availableBytes: twelve, tally: tally, compact: false),
                       "A model failed to load · 1 loaded · 1 ready on request · 12.0 GB available")
        XCTAssertEqual(ResourceHeaderPresentation.memoryText(availableBytes: twelve, tally: tally, compact: true), "A model failed to load")
        XCTAssertEqual(ServingWorkspacePresentation.sourceIssueTitle(1), "1 source needs attention.")
        XCTAssertEqual(ServingWorkspacePresentation.sourceIssueTitle(18), "18 sources need attention.")

        let attention = try XCTUnwrap(rows.first { ServingWorkspacePresentation.server($0)?.port == 8766 })
        XCTAssertEqual(ServingWorkspacePresentation.status(attention), "Needs attention")
        XCTAssertEqual(ServingWorkspacePresentation.attentionReason(attention), "Agent memory guard stopped the owned model worker.")
        XCTAssertEqual(ServingWorkspacePresentation.attentionFirst(rows).first?.id, attention.id)
        XCTAssertTrue(rows.filter { $0.id != attention.id }.allSatisfy { ServingWorkspacePresentation.attentionReason($0) == nil })

        let idleOnly = ServingWorkspacePresentation.tally(rows.filter { ServingWorkspacePresentation.server($0)?.port == 2 })
        XCTAssertEqual(ResourceHeaderPresentation.memoryText(availableBytes: twelve, tally: idleOnly, compact: false),
                       "1 ready on request · 12.0 GB available")
        XCTAssertEqual(ResourceHeaderPresentation.memoryText(availableBytes: twelve, tally: ServingTally(), compact: false), "12.0 GB available")
    }

    func testLibraryLinksRequireKnownPathsAndDoNotGuessByName() {
        let item = ModelItem(path: "/models/Qwen", name: "Qwen", bytes: 1, modifiedAt: nil,
            shard: nil, modelKey: nil, architecture: nil, quantization: nil, parameters: nil,
            structure: nil, signature: "identity", companion: nil, readable: true, status: "ready",
            outputs: [], tensorCount: nil, error: nil)
        let snapshot = ServingInventorySnapshot.make(engine: [
            ServerInfo(path: "/models/./Qwen", pid: 10, state: "running"),
            ServerInfo(path: "/other/Qwen", pid: 20, state: "running")
        ], hosts: [], managedReceipts: "/receipts", capturedAt: capturedAt)
        XCTAssertEqual(ServingInventoryPresentation.linkedServices(for: LibraryModel(item: item), in: snapshot).map(\.modelID), ["/models/./Qwen"])
    }

    func testProviderReleaseSelectionKeepsHostAndInstanceScopes() {
        let host = ModelHost(name: "LM Studio", provider: .lmStudio, baseURL: "http://127.0.0.1:1234")
        var model = HostedModel(hostID: host.id, modelID: "model", name: "Model", isLoaded: true,
            loadedInstanceIDs: ["instance-one"])
        func observation(_ host: ModelHost, _ model: HostedModel) -> ServingServiceObservation {
            ServingInventorySnapshot.make(engine: [], hosts: [HostInventory(host: host, models: [model], capturedAt: capturedAt)],
                managedReceipts: "/receipts", capturedAt: capturedAt).services[0]
        }
        XCTAssertEqual(ServingInventoryPresentation.resourceSelection(for: observation(host, model)),
            HostResourceSelection(modelID: "model", instanceID: "instance-one"))
        model.loadedInstanceIDs = ["instance-one", "instance-two"]
        XCTAssertNil(ServingInventoryPresentation.resourceSelection(for: observation(host, model)))
        let images = ModelHost(name: "Images", provider: .comfyUI, baseURL: "http://127.0.0.1:8188")
        let imageModel = HostedModel(hostID: images.id, modelID: "checkpoint", name: "Checkpoint", isLoaded: true)
        XCTAssertEqual(ServingInventoryPresentation.resourceSelection(for: observation(images, imageModel)), HostResourceSelection())
        XCTAssertEqual(ServingInventoryPresentation.unloadTitle(for: observation(images, imageModel)), "Free host memory…")
    }
}
