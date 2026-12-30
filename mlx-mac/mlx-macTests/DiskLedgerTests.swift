import Foundation
import CryptoKit
import Darwin
import XCTest

@testable import mlx_workbench

final class DiskLedgerTests: XCTestCase {
    // MARK: Decode

    func testStorageAndFamiliesDecodeFromTheScanContract() throws {
        var payload = Self.scanPayload
        let result = try WorkbenchAPI.decodeScan(payload)
        let storage = try XCTUnwrap(result.storage)
        XCTAssertEqual(storage.diskBytes, 4_733_365_399)
        XCTAssertEqual(storage.roots.first?.totalBytes, 5_000_000_000)
        XCTAssertEqual(storage.roots.first?.other, [OtherPlace(path: "/m/lmstudio/unsorted", bytes: 266_634_601)])
        XCTAssertEqual(storage.stores, [StoreUsage(store: "ollama", bytes: 4_733_365_399)])
        XCTAssertEqual(storage.items.first?.store, "ollama")
        XCTAssertEqual(storage.items.first?.files.map(\.id), ["16777232:1295899263", "16777232:728849122"])
        XCTAssertEqual(result.families, [ModelFamily(familyID: "shape:fa0543a6567a6ca2", name: "llava", members: ["/m/ollama/manifests/registry.ollama.ai/library/llava/latest"], bytes: 4_733_365_399)])

        payload["storage"] = nil
        payload["families"] = nil
        let older = try WorkbenchAPI.decodeScan(payload)
        XCTAssertNil(older.storage)
        XCTAssertNil(older.families)
    }

    func testStandaloneAssetsRequireFullDigestAndHonorKeeperChoice() throws {
        let digest = String(repeating: "a", count: 64)
        func asset(_ name: String, id: String) -> StoredModel {
            let path = "/m/" + name
            return StoredModel(path: path, kind: "asset", format: "ckpt", name: name, modelKey: path,
                root: "/m", store: "folder", bytes: 10, files: [StoredFile(id: id, path: path, bytes: 10)],
                asset: AssetEvidence(sha256: digest, mtimeNS: 10, ctimeNS: 20, nlink: 1))
        }
        let a = asset("a.ckpt", id: "1:1"), b = asset("b.ckpt", id: "1:2")
        let storage = ScanStorage(diskBytes: 20, roots: [], stores: [], items: [a, b])
        let unchecked = DiskLedger.models(storage: storage, families: [])
        XCTAssertEqual(unchecked.count, 2)
        XCTAssertTrue(unchecked.allSatisfy { $0.removable.isEmpty })
        XCTAssertTrue(DiskLedger.suggestions(models: unchecked, items: storage.items, duplicates: [], staleBefore: Date()).isEmpty)
        let group = DuplicateGroup(kind: "exact", modelKey: "a.ckpt", quantization: nil, quantizations: nil,
            reclaimableBytes: 10, keep: a.path, redundant: [b.path], members: nil, count: nil, groupId: "asset",
            verification: "full_sha256", identity: "asset:sha256:" + digest)
        let verified = DiskLedger.models(storage: storage, families: [], duplicates: [group])
        let model = try XCTUnwrap(verified.first)
        XCTAssertEqual(verified.count, 1)
        XCTAssertEqual(model.keep, a.path)
        XCTAssertEqual(model.keepReason, .verified)
        let chosen = DiskLedger.models(storage: storage, families: [], duplicates: [group], keep: [model.id: b.path])
        XCTAssertEqual(chosen.first?.keep, b.path)
        let suggestions = DiskLedger.suggestions(models: chosen, items: storage.items, duplicates: [group], staleBefore: Date())
        XCTAssertEqual(suggestions.first?.remove, [a.path])
        let c = asset("c.ckpt", id: "1:3")
        let three = ScanStorage(diskBytes: 30, roots: [], stores: [], items: [a, b, c])
        let threeGroup = DuplicateGroup(kind: "exact", modelKey: "a.ckpt", quantization: nil, quantizations: nil,
            reclaimableBytes: 20, keep: a.path, redundant: [b.path, c.path], members: nil, count: nil, groupId: "asset",
            verification: "full_sha256", identity: "asset:sha256:" + digest)
        let protected = DiskLedger.models(storage: three, families: [], duplicates: [threeGroup], protectedPaths: [b.path])
        XCTAssertEqual(protected.first?.keep, b.path)
        XCTAssertEqual(protected.first?.keepReason, .protected)
        let override = DiskLedger.models(storage: three, families: [], duplicates: [threeGroup],
                                         protectedPaths: [b.path], keep: [model.id: a.path])
        let protectedSuggestion = try XCTUnwrap(DiskLedger.suggestions(models: override, items: three.items,
                                                                       duplicates: [threeGroup], staleBefore: Date()).first)
        XCTAssertEqual(protectedSuggestion.remove, [c.path])
        XCTAssertTrue(protectedSuggestion.detail.contains("stored 3 times"))
        var sampled = group
        sampled.verification = nil
        XCTAssertTrue(DiskLedger.models(storage: storage, families: [], duplicates: [sampled]).allSatisfy { $0.removable.isEmpty })
    }

    func testAssetEvidenceAndCoverageDecodeOnlyWhenReported() throws {
        var payload = Self.scanPayload
        payload["asset_scan"] = ["compared": true, "candidates": 2, "checked": 1,
            "errors": [["path": "/m/b.ckpt", "message": "unreadable"]]]
        payload["storage"] = ["disk_bytes": 10, "roots": [], "stores": [], "items": [[
            "path": "/m/a.ckpt", "kind": "asset", "format": "ckpt", "name": "a.ckpt", "model_key": "/m/a.ckpt",
            "root": "/m", "store": "folder", "bytes": 10, "files": [["id": "1:2", "path": "/m/a.ckpt", "bytes": 10]],
            "asset": ["sha256": String(repeating: "b", count: 64), "mtime_ns": Int64(1_700_000_000_000_000_123), "ctime_ns": Int64(1_700_000_000_000_000_456), "nlink": 1]
        ]]] as [String: Any]
        let result = try WorkbenchAPI.decodeScan(payload)
        XCTAssertEqual(result.assetScan?.errors.first?.path, "/m/b.ckpt")
        XCTAssertEqual(result.storage?.items.first?.asset?.mtimeNS, 1_700_000_000_000_000_123)
        XCTAssertEqual(result.storage?.items.first?.asset?.ctimeNS, 1_700_000_000_000_000_456)
        XCTAssertNil(try WorkbenchAPI.decodeScan(Self.scanPayload).assetScan)
    }

    @MainActor
    func testAssetReviewVerifiesMovesAndRestoresWithAChosenKeeper() async throws {
        let root = try makeRoot().resolvingSymlinksInPath()
        let quarantine = root.appendingPathComponent("quarantine")
        let a = root.appendingPathComponent("a.ckpt"), b = root.appendingPathComponent("b.safetensors")
        let contents = Data("fixture model bytes".utf8)
        try contents.write(to: a); try contents.write(to: b)
        let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        func item(_ url: URL) throws -> StoredModel {
            var value = stat()
            guard lstat(url.path, &value) == 0 else { throw CocoaError(.fileNoSuchFile) }
            return StoredModel(path: url.path, kind: "asset", format: url.pathExtension, name: url.lastPathComponent,
                modelKey: url.path, root: root.path, store: "folder", bytes: Int64(value.st_size),
                files: [StoredFile(id: "\(value.st_dev):\(value.st_ino)", path: url.path, bytes: Int64(value.st_size))],
                asset: AssetEvidence(sha256: digest,
                    mtimeNS: Int64(value.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(value.st_mtimespec.tv_nsec),
                    ctimeNS: Int64(value.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(value.st_ctimespec.tv_nsec), nlink: 1))
        }
        let one = try item(a), two = try item(b)
        let c = root.appendingPathComponent("c.ckpt")
        try contents.write(to: c)
        let third = try item(c)
        let threeGroup = DuplicateGroup(kind: "exact", modelKey: "a.ckpt", quantization: nil, quantizations: nil,
            reclaimableBytes: Int64(contents.count * 2), keep: one.path, redundant: [two.path, third.path],
            members: nil, count: nil, groupId: "asset", verification: "full_sha256", identity: "asset:sha256:" + digest)
        let protectedPlan = ReclaimCoordinator.removals([third], roots: [root.path], protected: [], fileManager: .default,
            allItems: [one, two, third], selected: [third.path], duplicates: [threeGroup], quarantineDir: quarantine.path,
            assetProtected: [two.path])
        guard case .quarantineAsset(let protectedReview) = try XCTUnwrap(protectedPlan.first?.step) else {
            return XCTFail("Expected an asset review with the protected keeper")
        }
        XCTAssertEqual(protectedReview.keeper.item.path, two.path)
        let group = DuplicateGroup(kind: "exact", modelKey: "a.ckpt", quantization: nil, quantizations: nil,
            reclaimableBytes: Int64(contents.count), keep: one.path, redundant: [two.path], members: nil, count: nil,
            groupId: "asset", verification: "full_sha256", identity: "asset:sha256:" + digest)
        let coordinator = ReclaimCoordinator()
        coordinator.ggufRoots = { [root.path] }; coordinator.mlxRoots = { [root.path] }
        coordinator.quarantineDir = { quarantine.path }; coordinator.servingModelPaths = { [] }
        await coordinator.previewCopies([one.path], items: [one, two], duplicates: [group], keep: ["asset:sha256:" + digest: two.path])
        let plan = try XCTUnwrap(coordinator.copyPlan)
        guard case .quarantineAsset(let review) = try XCTUnwrap(plan.actionable.first?.step) else { return XCTFail("Expected an asset review") }
        XCTAssertEqual(review.keeper.item.path, two.path)
        await coordinator.confirmCopies()
        XCTAssertNil(coordinator.lastError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: one.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: two.path))
        let record = try XCTUnwrap(Quarantine.ledger(quarantineDir: quarantine.path).first)
        XCTAssertEqual(record.kind, .assetFile)
        await coordinator.restore(record)
        XCTAssertNil(coordinator.lastError)
        XCTAssertEqual(try Data(contentsOf: a), contents)
    }

    func testAssetReviewRefusesDriftAndCancellation() throws {
        let root = try makeRoot().resolvingSymlinksInPath()
        let path = root.appendingPathComponent("file.ckpt"), quarantine = root.appendingPathComponent("q")
        let contents = Data("fixture".utf8); try contents.write(to: path)
        var value = stat(); XCTAssertEqual(lstat(path.path, &value), 0)
        let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let item = StoredModel(path: path.path, kind: "asset", format: "ckpt", name: path.lastPathComponent, modelKey: path.path,
            root: root.path, store: "folder", bytes: Int64(value.st_size), files: [StoredFile(id: "\(value.st_dev):\(value.st_ino)", path: path.path, bytes: Int64(value.st_size))],
            asset: AssetEvidence(sha256: digest, mtimeNS: Int64(value.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(value.st_mtimespec.tv_nsec),
                                 ctimeNS: Int64(value.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(value.st_ctimespec.tv_nsec), nlink: 1))
        let review = try Quarantine.assetReview(item, roots: [root.path], protected: [], quarantineDir: quarantine.path)
        let cancelled = AssetVerificationCancellation(); cancelled.cancel()
        XCTAssertThrowsError(try Quarantine.verifyAsset(review, roots: [root.path], protected: [], quarantineDir: quarantine.path,
            cancellation: cancelled, deadline: ProcessInfo.processInfo.systemUptime + 60))
        try Data("changed".utf8).write(to: path)
        XCTAssertThrowsError(try Quarantine.assetReview(item, roots: [root.path], protected: [], quarantineDir: quarantine.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
    }

    @MainActor
    func testCancelledComparisonKeepsPreviousScanWithoutRestarting() async throws {
        let entered = expectation(description: "comparison started")
        let gate = AssetComparisonGate()
        let original = try WorkbenchAPI.decodeScan(Self.scanPayload)
        let host = AppHost(config: Config.defaults(), scanOperation: { _, _, _, _, compareAssets, exclusions in
            XCTAssertTrue(compareAssets)
            XCTAssertFalse(exclusions.isEmpty)
            entered.fulfill()
            await gate.wait()
            var result = original
            result.assetScan = AssetScan(compared: true, candidates: 0, checked: 0, errors: [], excludedRoots: exclusions.map(Quarantine.resolve))
            return result
        })
        host.library.scanResult = original
        let task = Task { await host.compareStoredAssets() }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        await gate.release()
        await task.value
        XCTAssertEqual(host.library.scanResult, original)
        XCTAssertFalse(host.library.isScanning)
    }

    @MainActor
    func testChangedConfigDoesNotRepeatComparison() async throws {
        let entered = expectation(description: "comparison started")
        let gate = AssetComparisonGate()
        let original = try WorkbenchAPI.decodeScan(Self.scanPayload)
        let host = AppHost(config: Config.defaults(), scanOperation: { _, _, _, _, compareAssets, exclusions in
            XCTAssertTrue(compareAssets)
            XCTAssertFalse(exclusions.isEmpty)
            entered.fulfill()
            await gate.wait()
            var result = original
            result.assetScan = AssetScan(compared: true, candidates: 0, checked: 0, errors: [], excludedRoots: exclusions.map(Quarantine.resolve))
            return result
        })
        host.library.scanResult = original
        let task = Task { await host.compareStoredAssets() }
        await fulfillment(of: [entered], timeout: 5)
        host.config.outputDir = "/changed"
        await gate.release()
        await task.value
        XCTAssertEqual(host.library.scanResult, original)
        XCTAssertTrue(host.library.scanError?.contains("changed") == true)
        XCTAssertFalse(host.library.isScanning)
    }

    // MARK: Freed bytes

    func testAFileIsFreedOnlyWhenEveryCopyHoldingItGoes() {
        let items = Self.items
        XCTAssertEqual(DiskLedger.freedBytes(removing: ["/m/ollama/manifests/r/library/tiny/a"], items: items), 115)
        XCTAssertEqual(DiskLedger.freedBytes(removing: ["/m/ollama/manifests/r/library/tiny/a", "/m/ollama/manifests/r/library/tiny/b"], items: items), 182)
        XCTAssertEqual(DiskLedger.freedBytes(removing: ["/m/hub/models--org--x/snapshots/one"], items: items), 230,
                       "a snapshot leaves with its whole cache repository")
        XCTAssertEqual(DiskLedger.freedBytes(removing: ["/m/gguf/x-Q4.gguf"], items: items), 400,
                       "notes beside a GGUF stay on disk")
    }

    func testTheUsedVersionIsKeptAndAPersonCanChooseAnother() throws {
        let keyed: Set<String> = ["/m/gguf/x-Q4.gguf", "/m/ollama/manifests/r/library/tiny/a", "/m/mlx/x-4bit"]
        let items = Self.items.map { item in
            StoredModel(path: item.path, kind: item.kind, format: item.format, name: item.name, modelKey: keyed.contains(item.path) ? "x" : nil,
                        root: item.root, store: item.store, bytes: item.bytes, files: item.files)
        }
        let storage = ScanStorage(diskBytes: 0, roots: [], stores: [], items: items)
        let family = ModelFamily(familyID: "shape:x", name: "X", members: keyed.sorted(), bytes: 0)
        let usedAt = Date()
        let used = ["/m/ollama/manifests/r/library/tiny/a": usedAt]
        let models = DiskLedger.models(storage: storage, families: [family], lastUsedByPath: used, protectedPaths: ["/m/mlx/x-4bit"])
        let x = try XCTUnwrap(models.first { $0.copies.count == 3 })
        XCTAssertEqual(x.keep, "/m/mlx/x-4bit")
        XCTAssertEqual(x.keepReason, .protected)
        XCTAssertEqual(Set(x.removable.map(\.id)), Set(["/m/gguf/x-Q4.gguf", "/m/ollama/manifests/r/library/tiny/a"]))
        XCTAssertEqual(x.couldFree, 515)
        XCTAssertEqual(x.bytes, 403 + 10 + 5 + 100 + 7 + 300)
        XCTAssertEqual(models.count, 4, "every model outside a family is its own row")

        let chosen = DiskLedger.models(storage: storage, families: [family], lastUsedByPath: used, protectedPaths: [],
                                       keep: [x.id: "/m/mlx/x-4bit"]).first { $0.id == x.id }
        XCTAssertEqual(chosen?.keep, "/m/mlx/x-4bit")
        XCTAssertEqual(chosen?.keepReason, .chosen)
        XCTAssertEqual(chosen?.couldFree, 400 + 115)

        let stale = Date().addingTimeInterval(-86_400)
        XCTAssertEqual(DiskLedger.filter(models, by: .redundant, staleBefore: stale).map(\.id), [x.id])
        XCTAssertFalse(DiskLedger.filter(models, by: .unused, staleBefore: stale).contains { $0.id == x.id })
        XCTAssertTrue(DiskLedger.filter(models, by: .unused, staleBefore: stale).contains { $0.copies.first?.id == "/m/ollama/manifests/r/library/tiny/b" })
    }

    func testFineTunesInOneArchitectureFamilyAreSeparateModelsAndNothingIsKeptWithoutEvidence() throws {
        func item(_ path: String, key: String, _ bytes: Int64, kind: String = "folder") -> StoredModel {
            StoredModel(path: path, kind: kind, format: kind == "gguf" ? "gguf" : "mlx", name: URL(fileURLWithPath: path).lastPathComponent,
                        modelKey: key, root: "/models", store: "folder", bytes: bytes,
                        files: [Self.file(path, kind == "gguf" ? path : path + "/model.safetensors", bytes)])
        }
        let items = [
            item("/models/mlx/Qwen3.5-27B-4bit", key: "qwen3.5-27b", 15),
            item("/models/gguf/Qwen3.5-27B-Q8_0.gguf", key: "qwen3.5-27b", 28, kind: "gguf"),
            item("/models/mlx/Qwen3.8-27B-Coder-4bit", key: "qwen3.8-27b-coder", 15),
        ]
        let storage = ScanStorage(diskBytes: 0, roots: [], stores: [], items: items)
        let family = ModelFamily(familyID: "shape:q27", name: "Qwen3.5-27B", members: items.map(\.path), bytes: 58)
        let models = DiskLedger.models(storage: storage, families: [family])
        XCTAssertEqual(models.map(\.name), ["Qwen3.5-27B", "Qwen3.8-27B-Coder"])
        let base = try XCTUnwrap(models.first)
        XCTAssertEqual(base.copies.map(\.id), ["/models/gguf/Qwen3.5-27B-Q8_0.gguf", "/models/mlx/Qwen3.5-27B-4bit"], "largest first")
        XCTAssertNil(base.keep, "no recorded use and nothing serving: no version is marked to keep")
        XCTAssertEqual(base.couldFree, 15)
        XCTAssertEqual(base.copies.map { DiskLedger.versionLabel($0.item, model: base) }, ["GGUF Q8_0", "MLX 4bit"])
        XCTAssertEqual(models.last?.copies.count, 1)
    }

    func testSuggestionsSayWhatToRemoveWhyAndHowMuchItFrees() {
        let gb: Int64 = 1_000_000_000
        func item(_ path: String, key: String, _ bytes: Int64) -> StoredModel {
            StoredModel(path: path, kind: "folder", format: "mlx", name: URL(fileURLWithPath: path).lastPathComponent, modelKey: key,
                        root: "/models", store: "folder", bytes: bytes, files: [Self.file(path, path + "/model.safetensors", bytes)])
        }
        let items = [
            item("/models/a/Alpha-7B-4bit", key: "alpha-7b", 4 * gb), item("/models/b/Alpha-7B-4bit", key: "alpha-7b", 4 * gb),
            item("/models/Beta-9B-4bit", key: "beta-9b", 5 * gb), item("/models/Beta-9B-8bit", key: "beta-9b", 9 * gb),
            item("/models/Gamma-3B-4bit", key: "gamma-3b", 2 * gb), item("/models/Gamma-3B-bf16", key: "gamma-3b", 6 * gb),
            item("/models/Delta-30B-4bit", key: "delta-30b", 17 * gb),
            item("/models/Tiny-1B-4bit", key: "tiny-1b", gb / 2),
            item("/models/Served-4B-4bit", key: "served-4b", 3 * gb),
        ]
        let families = [
            ModelFamily(familyID: "shape:alpha", name: "Alpha", members: ["/models/a/Alpha-7B-4bit", "/models/b/Alpha-7B-4bit"], bytes: 0),
            ModelFamily(familyID: "shape:beta", name: "Beta", members: ["/models/Beta-9B-4bit", "/models/Beta-9B-8bit"], bytes: 0),
            ModelFamily(familyID: "shape:gamma", name: "Gamma", members: ["/models/Gamma-3B-4bit", "/models/Gamma-3B-bf16"], bytes: 0),
        ]
        let identical = DuplicateGroup(kind: "exact", modelKey: "alpha-7b", quantization: nil, quantizations: nil, reclaimableBytes: 4 * gb,
                                       keep: "/models/a/Alpha-7B-4bit", redundant: ["/models/b/Alpha-7B-4bit"], members: nil, count: 2, groupId: "g1")
        let now = Date()
        let storage = ScanStorage(diskBytes: 0, roots: [], stores: [], items: items)
        let models = DiskLedger.models(storage: storage, families: families, duplicates: [identical],
                                       lastUsedByPath: ["/models/Beta-9B-4bit": now.addingTimeInterval(-86_400)],
                                       protectedPaths: ["/models/Served-4B-4bit"])
        let suggestions = DiskLedger.suggestions(models: models, items: items, duplicates: [identical],
                                                 staleBefore: now.addingTimeInterval(-30 * 86_400),
                                                 modifiedByPath: ["/models/Delta-30B-4bit": now.addingTimeInterval(-90 * 86_400)], now: now)
        XCTAssertEqual(suggestions.map(\.kind), [.identical, .chooseVersion, .chooseVersion])
        XCTAssertEqual(suggestions.map(\.remove), [["/models/b/Alpha-7B-4bit"], [], []])
        XCTAssertEqual(suggestions.map(\.bytes), [4 * gb, 5 * gb, 2 * gb])
        XCTAssertTrue(suggestions.dropFirst().allSatisfy { !$0.detail.contains("used") })
    }

    // MARK: Ollama quarantine

    func testAnOllamaTagLeavesWithItsUnsharedBlobsAndComesBackWhole() throws {
        let root = try makeRoot(), quarantine = try makeRoot()
        let ollama = try Self.ollama(in: root)
        let plan = try Quarantine.ollamaSnapshot(manifest: ollama.a.path, roots: [root.path], protected: [])
        XCTAssertEqual(plan.blobs, ["sha256-a1", "sha256-b2"])
        XCTAssertEqual(plan.bytes, Int64(try Data(contentsOf: ollama.a).count) + 4 + 100)

        let record = try Quarantine.moveOllamaModel(expected: plan, roots: [root.path], protected: [], quarantineDir: quarantine.path)
        XCTAssertEqual(record.kind, .ollamaModel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ollama.a.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ollama.blobs.appendingPathComponent("sha256-b2").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ollama.blobs.appendingPathComponent("sha256-c3").path), "tag b still needs it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ollama.b.path))
        XCTAssertEqual(Quarantine.ledger(quarantineDir: quarantine.path).first, record)
        XCTAssertEqual(try Quarantine.trashSnapshot(record, quarantineDir: quarantine.path).bytes, plan.bytes)

        try Quarantine.restore(record)
        XCTAssertEqual(try Data(contentsOf: ollama.a), Self.manifest(["a1", "b2", "c3"]))
        XCTAssertEqual(try Data(contentsOf: ollama.blobs.appendingPathComponent("sha256-b2")).count, 100)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.to))
    }

    func testAnOllamaTagThatChangedAfterPreviewStays() throws {
        let root = try makeRoot(), quarantine = try makeRoot()
        let ollama = try Self.ollama(in: root)
        let plan = try Quarantine.ollamaSnapshot(manifest: ollama.a.path, roots: [root.path], protected: [])
        try Self.manifest(["c3", "b2"]).write(to: ollama.b)
        XCTAssertThrowsError(try Quarantine.moveOllamaModel(expected: plan, roots: [root.path], protected: [], quarantineDir: quarantine.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ollama.a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ollama.blobs.appendingPathComponent("sha256-b2").path))
    }

    // MARK: Coordinator

    @MainActor
    func testRemovingCopiesMovesEachFormatAndSkipsWhatAGuardRefuses() async throws {
        let root = try makeRoot(), quarantine = try makeRoot()
        let fm = FileManager.default
        let gguf = root.appendingPathComponent("gguf/x-Q4.gguf"), notes = root.appendingPathComponent("gguf/README.md")
        try fm.createDirectory(at: gguf.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 40).write(to: gguf)
        try Data("notes".utf8).write(to: notes)
        let folder = root.appendingPathComponent("mlx/x-4bit"), plain = root.appendingPathComponent("mlx/x-bf16")
        for directory in [folder, plain] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(repeating: 2, count: 30).write(to: directory.appendingPathComponent("model.safetensors"))
        }
        try Data("{\"quantization\":{\"bits\":4}}".utf8).write(to: folder.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: plain.appendingPathComponent("config.json"))
        let ollama = try Self.ollama(in: root)
        func item(_ url: URL, _ kind: String, _ store: String, _ files: [URL]) -> StoredModel {
            StoredModel(path: url.path, kind: kind, format: nil, name: url.lastPathComponent, modelKey: nil, root: root.path, store: store, bytes: 0,
                        files: files.map { StoredFile(id: $0.path, path: $0.path, bytes: 1) })
        }
        let items = [
            item(gguf, "gguf", "folder", [gguf, notes]),
            item(folder, "folder", "folder", [folder.appendingPathComponent("model.safetensors")]),
            item(plain, "folder", "folder", [plain.appendingPathComponent("model.safetensors")]),
            item(ollama.a, "ollama", "ollama", [ollama.a]),
        ]
        let coordinator = ReclaimCoordinator()
        coordinator.ggufRoots = { [root.path] }
        coordinator.mlxRoots = { [root.path] }
        coordinator.quarantineDir = { quarantine.path }
        coordinator.servingModelPaths = { [] }

        await coordinator.previewCopies(Set(items.map(\.path)), items: items)
        let plan = try XCTUnwrap(coordinator.copyPlan)
        XCTAssertEqual(plan.actionable.map(\.path).sorted(), [gguf.path, folder.path, ollama.a.path].sorted())
        XCTAssertNotNil(plan.removals.first { $0.path == plain.path }?.refusal)

        await coordinator.confirmCopies()
        XCTAssertNil(coordinator.lastError)
        XCTAssertNil(coordinator.copyPlan)
        XCTAssertFalse(fm.fileExists(atPath: gguf.path))
        XCTAssertTrue(fm.fileExists(atPath: notes.path))
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        XCTAssertTrue(fm.fileExists(atPath: plain.path))
        XCTAssertFalse(fm.fileExists(atPath: ollama.a.path))
        XCTAssertEqual(Set(coordinator.quarantined.map(\.kind)), [nil, .mlxDirectory, .ollamaModel])
    }

    @MainActor
    func testCopyRemovalStopsWhenServingOwnershipBecomesUnavailable() async throws {
        let root = try makeRoot().resolvingSymlinksInPath()
        let quarantine = root.appendingPathComponent("quarantine")
        let files = [root.appendingPathComponent("one.gguf"), root.appendingPathComponent("two.gguf")]
        for file in files { try Data([1]).write(to: file) }
        let items = files.map { file in
            StoredModel(path: file.path, kind: "gguf", format: "gguf", name: file.lastPathComponent,
                        modelKey: nil, root: root.path, store: "folder", bytes: 1,
                        files: [StoredFile(id: file.path, path: file.path, bytes: 1)])
        }
        let coordinator = ReclaimCoordinator()
        coordinator.ggufRoots = { [root.path] }
        coordinator.quarantineDir = { quarantine.path }
        coordinator.servingModelPaths = { [] }
        await coordinator.previewCopies(Set(files.map(\.path)), items: items)
        XCTAssertEqual(coordinator.copyPlan?.actionable.count, 2)
        var calls = 0
        coordinator.servingModelPaths = {
            calls += 1
            throw ReclaimError.servingOwnershipUnavailable("Local source unavailable")
        }
        await coordinator.confirmCopies()
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(coordinator.copyMoves.count, 1)
        XCTAssertNil(coordinator.lastError)
        guard case .serving? = coordinator.copyError else { return XCTFail("Expected a serving ownership error") }
        coordinator.servingModelPaths = { [] }
        await coordinator.previewCopies(Set(files.map(\.path)), items: items)
        coordinator.servingModelPaths = nil
        await coordinator.confirmCopies()
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        guard case .serving? = coordinator.copyError else { return XCTFail("Missing ownership check must refuse removal") }
    }

    // MARK: Model sources

    func testModelSourceColumnsSortByWhatTheyShow() {
        let servers = [
            ServerInfo(path: "/models/zeta", port: 1, pid: 10, state: "running", modelState: "unloaded", receiptsDirectory: "/receipts"),
            ServerInfo(path: "/models/alpha", port: 2, pid: 20, state: "running", modelState: "loaded", receiptsDirectory: "/receipts"),
        ]
        let snapshot = ServingInventorySnapshot.make(engine: servers, hosts: [], managedReceipts: "/receipts", capturedAt: Date())
        let rows = ServingRows.build(slots: [], snapshot: snapshot)
        let byModel = ModelSourceRow.rows(rows, models: [], sortOrder: [KeyPathComparator(\ModelSourceRow.model)])
        let byState = ModelSourceRow.rows(rows, models: [], sortOrder: [KeyPathComparator(\ModelSourceRow.state)])
        XCTAssertEqual(byModel.map(\.model), byModel.map(\.model).sorted())
        XCTAssertEqual(byModel.map(\.model), ["alpha", "zeta"])
        XCTAssertEqual(byState.map(\.state), ["Available · unloaded", "Loaded"])
        XCTAssertNotEqual(byModel.map(\.id), byState.map(\.id))
    }

    func testHolderIndexMatchesFreedBytesAcross100ModelsBy50Files() {
        var items: [StoredModel] = []
        var families: [ModelFamily] = []
        items.reserveCapacity(100)

        for modelIndex in 0..<100 {
            let groupIndex = modelIndex / 2
            let isSecond = modelIndex % 2 == 1
            let isHF = groupIndex % 5 == 0
            let isGGUF = groupIndex % 5 == 1
            let basePath = isHF
                ? "/m/hub/models--org--model-\(groupIndex)/snapshots/snap-\(modelIndex)"
                : (isGGUF ? "/m/gguf/model-\(groupIndex)-\(modelIndex).gguf" : "/m/mlx/model-\(groupIndex)-\(modelIndex)")
            let store = isHF ? "huggingface" : "folder"
            let kind = isGGUF ? "gguf" : "folder"

            var files: [StoredFile] = []
            files.reserveCapacity(50)
            var totalBytes: Int64 = 0
            for fileIndex in 0..<50 {
                let sharedWithPair = fileIndex < 10
                let fileID = sharedWithPair ? "shared:\(groupIndex):\(fileIndex)" : "uniq:\(modelIndex):\(fileIndex)"
                let filePath: String
                if isGGUF {
                    filePath = fileIndex == 0 ? basePath : (fileIndex == 1 ? "/m/gguf/README-\(modelIndex).md" : "\(basePath).part\(fileIndex).gguf")
                } else {
                    filePath = "\(basePath)/shard-\(fileIndex).safetensors"
                }
                let size = Int64((fileIndex + 1) * 1024 + modelIndex)
                totalBytes += size
                files.append(StoredFile(id: fileID, path: filePath, bytes: size))
            }

            let item = StoredModel(
                path: basePath,
                kind: kind,
                format: isGGUF ? "gguf" : "mlx",
                name: "model-\(groupIndex)-\(modelIndex)",
                modelKey: "key-\(groupIndex)",
                root: "/m",
                store: store,
                bytes: totalBytes,
                files: files
            )
            items.append(item)
            if isSecond {
                families.append(ModelFamily(
                    familyID: "shape:\(groupIndex)",
                    name: "Model \(groupIndex)",
                    members: [items[modelIndex - 1].path, item.path],
                    bytes: totalBytes
                ))
            }
        }

        let storage = ScanStorage(diskBytes: 0, roots: [], stores: [], items: items)
        let index = DiskLedger.HolderIndex(items: items)

        // Compare individual and pair removals across all 100 models x 50 files.
        for offset in stride(from: 0, to: items.count, by: 5) {
            let single = Set([items[offset].path])
            XCTAssertEqual(index.freedBytes(removing: single), DiskLedger.freedBytes(removing: single, items: items))
            if offset + 1 < items.count {
                let pair = Set([items[offset].path, items[offset + 1].path])
                XCTAssertEqual(index.freedBytes(removing: pair), DiskLedger.freedBytes(removing: pair, items: items))
            }
        }

        let baselineModels = DiskLedger.models(storage: storage, families: families)
        let indexedModels = DiskLedger.models(storage: storage, families: families, holderIndex: index)
        XCTAssertEqual(indexedModels, baselineModels)

        let baselineRows = DiskRow.rows(baselineModels, items: items, sortOrder: DiskRow.defaultSortOrder)
        let indexedRows = DiskRow.rows(indexedModels, items: items, sortOrder: DiskRow.defaultSortOrder, holderIndex: index)
        XCTAssertEqual(indexedRows, baselineRows)
    }

    func testReclaimDiskLedgerCacheSkipsRecomputationOnSelectionChanges() {
        let storage = ScanStorage(diskBytes: 1_000, roots: [], stores: [], items: Self.items)
        let family = ModelFamily(
            familyID: "shape:tiny",
            name: "tiny",
            members: ["/m/ollama/manifests/r/library/tiny/a", "/m/ollama/manifests/r/library/tiny/b"],
            bytes: 182
        )
        let cache = ReclaimDiskLedgerCache()

        let initial = cache.resolve(
            storage: storage,
            families: [family],
            duplicates: [],
            lastUsedByPath: [:],
            protectedPaths: [],
            ownershipReady: true,
            keep: [:],
            staleDays: 30,
            librarySnapshot: nil,
            filter: .all,
            sortOrder: DiskRow.defaultSortOrder,
            selected: []
        )
        XCTAssertEqual(cache.baseBuildCount, 1)
        XCTAssertEqual(cache.rowsBuildCount, 1)
        XCTAssertEqual(initial.freedBytes, 0)

        let selectedOne = cache.resolve(
            storage: storage,
            families: [family],
            duplicates: [],
            lastUsedByPath: [:],
            protectedPaths: [],
            ownershipReady: true,
            keep: [:],
            staleDays: 30,
            librarySnapshot: nil,
            filter: .all,
            sortOrder: DiskRow.defaultSortOrder,
            selected: ["/m/ollama/manifests/r/library/tiny/b"]
        )
        XCTAssertEqual(cache.baseBuildCount, 1, "Checkbox selection must not rebuild DiskLedger")
        XCTAssertEqual(cache.rowsBuildCount, 1, "Checkbox selection must not rebuild DiskRow")
        XCTAssertEqual(selectedOne.freedBytes, 60)

        _ = cache.resolve(
            storage: storage,
            families: [family],
            duplicates: [],
            lastUsedByPath: [:],
            protectedPaths: [],
            ownershipReady: true,
            keep: [:],
            staleDays: 30,
            librarySnapshot: nil,
            filter: .redundant,
            sortOrder: DiskRow.defaultSortOrder,
            selected: ["/m/ollama/manifests/r/library/tiny/b"]
        )
        XCTAssertEqual(cache.baseBuildCount, 1, "Changing filter must reuse DiskLedger models")
        XCTAssertEqual(cache.rowsBuildCount, 2, "Changing filter must rebuild DiskRow")

        let modelID = initial.models.first { $0.copies.count == 2 }?.id ?? ""
        _ = cache.resolve(
            storage: storage,
            families: [family],
            duplicates: [],
            lastUsedByPath: ["/m/ollama/manifests/r/library/tiny/a": Date()],
            protectedPaths: [],
            ownershipReady: true,
            keep: [modelID: "/m/ollama/manifests/r/library/tiny/a"],
            staleDays: 30,
            librarySnapshot: nil,
            filter: .redundant,
            sortOrder: DiskRow.defaultSortOrder,
            selected: []
        )
        XCTAssertEqual(cache.baseBuildCount, 2, "Keep and usage updates must invalidate the cache immediately")
        XCTAssertEqual(cache.rowsBuildCount, 3)
    }

    // MARK: Fixtures

    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mlx-workbench-disk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    static func manifest(_ digests: [String]) -> Data {
        let layers = digests.dropFirst().map { "{\"digest\":\"sha256:\($0)\"}" }.joined(separator: ",")
        return Data("{\"config\":{\"digest\":\"sha256:\(digests[0])\"},\"layers\":[\(layers)]}".utf8)
    }

    /// Tags a and b share blob c3; a1 and b2 belong to a alone.
    static func ollama(in root: URL) throws -> (a: URL, b: URL, blobs: URL) {
        let fm = FileManager.default
        let tags = root.appendingPathComponent("ollama/manifests/registry.ollama.ai/library/tiny")
        let blobs = root.appendingPathComponent("ollama/blobs")
        try fm.createDirectory(at: tags, withIntermediateDirectories: true)
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        for (name, size) in [("a1", 4), ("b2", 100), ("c3", 7), ("d4", 50)] {
            try Data(repeating: 3, count: size).write(to: blobs.appendingPathComponent("sha256-" + name))
        }
        try manifest(["a1", "b2", "c3"]).write(to: tags.appendingPathComponent("a"))
        try manifest(["d4", "c3"]).write(to: tags.appendingPathComponent("b"))
        return (tags.appendingPathComponent("a"), tags.appendingPathComponent("b"), blobs)
    }

    static func file(_ id: String, _ path: String, _ bytes: Int64) -> StoredFile { StoredFile(id: id, path: path, bytes: bytes) }

    static let items: [StoredModel] = [
        StoredModel(path: "/m/ollama/manifests/r/library/tiny/a", kind: "ollama", format: "gguf", name: "tiny:a", modelKey: nil, root: "/m", store: "ollama", bytes: 122,
                    files: [file("m1", "/m/ollama/manifests/r/library/tiny/a", 10), file("a1", "/m/ollama/blobs/sha256-a1", 5),
                            file("b2", "/m/ollama/blobs/sha256-b2", 100), file("c3", "/m/ollama/blobs/sha256-c3", 7)]),
        StoredModel(path: "/m/ollama/manifests/r/library/tiny/b", kind: "ollama", format: "gguf", name: "tiny:b", modelKey: nil, root: "/m", store: "ollama", bytes: 67,
                    files: [file("m2", "/m/ollama/manifests/r/library/tiny/b", 10), file("c3", "/m/ollama/blobs/sha256-c3", 7), file("d4", "/m/ollama/blobs/sha256-d4", 50)]),
        StoredModel(path: "/m/hub/models--org--x/snapshots/one", kind: "folder", format: "mlx", name: "x", modelKey: nil, root: "/m", store: "huggingface", bytes: 200,
                    files: [file("h1", "/m/hub/models--org--x/snapshots/one/model.safetensors", 200)]),
        StoredModel(path: "/m/hub/models--org--x/snapshots/two", kind: "folder", format: "mlx", name: "x", modelKey: nil, root: "/m", store: "huggingface", bytes: 230,
                    files: [file("h1", "/m/hub/models--org--x/snapshots/two/model.safetensors", 200), file("h2", "/m/hub/models--org--x/snapshots/two/extra.safetensors", 30)]),
        StoredModel(path: "/m/gguf/x-Q4.gguf", kind: "gguf", format: "gguf", name: "x-Q4", modelKey: nil, root: "/m", store: "folder", bytes: 403,
                    files: [file("g1", "/m/gguf/x-Q4.gguf", 400), file("n1", "/m/gguf/README.md", 3)]),
        StoredModel(path: "/m/mlx/x-4bit", kind: "folder", format: "mlx", name: "x-4bit", modelKey: nil, root: "/m", store: "folder", bytes: 300,
                    files: [file("f1", "/m/mlx/x-4bit/model.safetensors", 300)]),
    ]

    /// Trimmed from a real `convert scan --json` data object.
    static let scanPayload: [String: Any] = [
        "models": [] as [[String: Any]],
        "outputs": [] as [[String: Any]],
        "totals": ["gguf": 0, "bytes": 0],
        "storage": [
            "disk_bytes": 4_733_365_399,
            "roots": [["root": "/m", "bytes": 4_733_365_399, "total_bytes": 5_000_000_000,
                       "other": [["path": "/m/lmstudio/unsorted", "bytes": 266_634_601]]]],
            "stores": [["store": "ollama", "bytes": 4_733_365_399]],
            "items": [[
                "path": "/m/ollama/manifests/registry.ollama.ai/library/llava/latest", "kind": "ollama", "format": "gguf",
                "name": "llava:latest", "model_key": "liuhaotian", "shape": "fa0543a6567a6ca2", "root": "/m", "store": "ollama", "bytes": 4_733_365_399,
                "files": [
                    ["id": "16777232:1295899263", "path": "/m/ollama/manifests/registry.ollama.ai/library/llava/latest", "bytes": 1011],
                    ["id": "16777232:728849122", "path": "/m/ollama/blobs/sha256-170370233dd5c5415250a2ecd5c71586352850729062ccef1496385647293868", "bytes": 4_733_364_388],
                ],
            ]],
        ] as [String: Any],
        "families": [["family_id": "shape:fa0543a6567a6ca2", "name": "llava", "copies": 1,
                      "members": ["/m/ollama/manifests/registry.ollama.ai/library/llava/latest"], "bytes": 4_733_365_399]],
    ]
}

private actor AssetComparisonGate {
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { isOpen = true; continuation?.resume(); continuation = nil }
}

// Test scan providers report the exclusion supplied by the app's scan contract.
extension ScanResult {
    func reportingExclusions(_ exclusions: [String]) -> ScanResult {
        var copy = self
        copy.assetScan = AssetScan(compared: false, candidates: 0, checked: 0, errors: [], excludedRoots: exclusions.map(Quarantine.resolve))
        return copy
    }
}
