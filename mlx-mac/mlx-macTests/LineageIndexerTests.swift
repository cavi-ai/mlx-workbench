import Foundation
import XCTest

@testable import mlx_workbench

final class LineageIndexerTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 1_000_000_000)

    func testAssemblesFullTimelineNewestFirst() {
        let item = makeItem(path: "/Models/q4", signature: "sig-1", modifiedDaysAgo: 100)
        let workflow = makeWorkflow(outputPath: "/Models/q4", state: .verified, daysAgo: 90)
        let report = makeReport(modelPath: "/Models/q4", signature: "sig-1", outcome: .passed, daysAgo: 89)
        let run = makeRun(modelPath: "/Models/q4", signature: "sig-1", daysAgo: 80)
        let transaction = makeTransaction(modelName: "q4", daysAgo: 70)
        let usage = ["/Models/q4": now.addingTimeInterval(-60 * 86_400)]

        let lineage = LineageIndexer.assemble(
            modelPath: "/Models/q4",
            item: item,
            workflows: [workflow],
            reports: [report],
            runs: [run],
            lastUsedByPath: usage,
            transactions: [transaction],
            quarantineRecords: []
        )

        XCTAssertEqual(Set(lineage.events.map(\.kind)), [.source, .converted, .verified, .benchmarked, .served, .wired])
        XCTAssertEqual(lineage.events.map(\.at), lineage.events.map(\.at).sorted(by: >))
        XCTAssertTrue(lineage.events.allSatisfy { !$0.stale })
    }

    func testSignatureMismatchMarksEvidenceStale() {
        let report = makeReport(modelPath: "/Models/q4", signature: "old-sig", outcome: .passed, daysAgo: 10)
        let lineage = LineageIndexer.assemble(
            modelPath: "/Models/q4",
            item: makeItem(path: "/Models/q4", signature: "new-sig", modifiedDaysAgo: 1),
            workflows: [],
            reports: [report],
            runs: [],
            lastUsedByPath: [:],
            transactions: [],
            quarantineRecords: []
        )

        let verified = lineage.events.first { $0.kind == .verified }
        XCTAssertEqual(verified?.stale, true)
    }

    func testUnrelatedModelsAreExcluded() {
        let lineage = LineageIndexer.assemble(
            modelPath: "/Models/mine",
            item: nil,
            workflows: [makeWorkflow(outputPath: "/Models/other", state: .verified, daysAgo: 5)],
            reports: [makeReport(modelPath: "/Models/other", signature: nil, outcome: .passed, daysAgo: 4)],
            runs: [makeRun(modelPath: "/Models/other", signature: nil, daysAgo: 3)],
            lastUsedByPath: ["/Models/other": now],
            transactions: [makeTransaction(modelName: "other", daysAgo: 2)],
            quarantineRecords: []
        )
        XCTAssertTrue(lineage.events.isEmpty)
    }

    func testFailedVerificationRendersAsFailureEvent() {
        let report = makeReport(modelPath: "/Models/q4", signature: nil, outcome: .failed(canaryIDs: ["echo"]), daysAgo: 2)
        let lineage = LineageIndexer.assemble(
            modelPath: "/Models/q4",
            item: nil,
            workflows: [],
            reports: [report],
            runs: [],
            lastUsedByPath: [:],
            transactions: [],
            quarantineRecords: []
        )
        XCTAssertEqual(lineage.events.first?.kind, .verificationFailed)
        XCTAssertTrue(lineage.events.first?.summary.contains("echo") == true)
    }

    func testQuarantineEventMatchesOnSourcePath() {
        let record = QuarantineRecord(
            movedAt: ISO8601DateFormatter().string(from: now),
            from: "/Models/q4",
            to: "/quarantine/2026-q4",
            bytes: 1000
        )
        let lineage = LineageIndexer.assemble(
            modelPath: "/Models/q4",
            item: nil,
            workflows: [],
            reports: [],
            runs: [],
            lastUsedByPath: [:],
            transactions: [],
            quarantineRecords: [record]
        )
        XCTAssertEqual(lineage.events.first?.kind, .quarantined)
    }

    func testMarkdownExportContainsKeyFacts() {
        let lineage = LineageIndexer.assemble(
            modelPath: "/Models/q4",
            item: makeItem(path: "/Models/q4", signature: "sig-1", modifiedDaysAgo: 100),
            workflows: [makeWorkflow(outputPath: "/Models/q4", state: .verified, daysAgo: 90)],
            reports: [makeReport(modelPath: "/Models/q4", signature: "sig-1", outcome: .passed, daysAgo: 89)],
            runs: [],
            lastUsedByPath: [:],
            transactions: [],
            quarantineRecords: []
        )
        let markdown = lineage.markdown
        XCTAssertTrue(markdown.contains("# Lineage: q4"))
        XCTAssertTrue(markdown.contains("Signature: sig-1"))
        XCTAssertTrue(markdown.contains("**Converted**"))
        XCTAssertTrue(markdown.contains("**Verified**"))
    }

    func testCodableRoundTrip() throws {
        let lineage = LineageIndexer.assemble(
            modelPath: "/Models/q4",
            item: makeItem(path: "/Models/q4", signature: "sig-1", modifiedDaysAgo: 100),
            workflows: [makeWorkflow(outputPath: "/Models/q4", state: .verified, daysAgo: 90)],
            reports: [],
            runs: [],
            lastUsedByPath: [:],
            transactions: [],
            quarantineRecords: []
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(lineage)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ModelLineage.self, from: data)
        XCTAssertEqual(decoded.modelPath, lineage.modelPath)
        XCTAssertEqual(decoded.events.count, lineage.events.count)
    }

    func testQuarantineLedgerCacheHitsWhenUnmodifiedAndInvalidatesOnMoveTrashAndExternalWrite() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-ledger-cache-\(UUID().uuidString)", isDirectory: true)
        let quarantine = root.appendingPathComponent("quarantine", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = root.appendingPathComponent("a.gguf")
        let second = root.appendingPathComponent("b.gguf")
        try Data("a".utf8).write(to: first)
        try Data("b".utf8).write(to: second)

        let movedFirst = try Quarantine.move(target: first.path, roots: [root.path], quarantineDir: quarantine.path, now: now)
        let readsBefore = Quarantine.currentLedgerDiskReadCount()
        let loaded = Quarantine.ledger(quarantineDir: quarantine.path)
        XCTAssertEqual(loaded, [movedFirst])
        XCTAssertEqual(Quarantine.currentLedgerDiskReadCount(), readsBefore + 1)

        // Repeat unmodified reads (even with different limits) must use the cache.
        XCTAssertEqual(Quarantine.ledger(quarantineDir: quarantine.path), [movedFirst])
        XCTAssertEqual(Quarantine.ledger(quarantineDir: quarantine.path, limit: 10), [movedFirst])
        XCTAssertEqual(Quarantine.currentLedgerDiskReadCount(), readsBefore + 1)

        // Mutating through Quarantine.move invalidates the cache immediately.
        let movedSecond = try Quarantine.move(target: second.path, roots: [root.path], quarantineDir: quarantine.path, now: now.addingTimeInterval(5))
        let afterSecondMove = Quarantine.ledger(quarantineDir: quarantine.path)
        XCTAssertEqual(afterSecondMove, [movedSecond, movedFirst])
        XCTAssertEqual(Quarantine.currentLedgerDiskReadCount(), readsBefore + 2)

        // Mutating through Quarantine.trash invalidates the cache immediately.
        let snapshot = try Quarantine.trashSnapshot(movedFirst, quarantineDir: quarantine.path)
        let trashed = try Quarantine.trash(movedFirst, quarantineDir: quarantine.path, expected: snapshot, now: now.addingTimeInterval(10)) { url in
            try FileManager.default.removeItem(at: url)
        }
        XCTAssertNil(trashed.ledgerWarning)
        let afterTrash = Quarantine.ledger(quarantineDir: quarantine.path)
        XCTAssertEqual(Quarantine.currentLedgerDiskReadCount(), readsBefore + 3)
        XCTAssertNotNil(afterTrash.last?.deletedAt)

        // Replacing the ledger file on disk invalidates the stat stamp.
        let ledgerURL = quarantine.appendingPathComponent(Quarantine.ledgerName)
        let external = QuarantineRecord(movedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(20)),
                                        from: "/Models/ext.gguf", to: "/q/ext.gguf", bytes: 42)
        let encoded = try JSONEncoder().encode(external)
        var rewritten = Data()
        rewritten.append(encoded)
        rewritten.append(0x0A)
        try rewritten.write(to: ledgerURL, options: .atomic)

        let afterExternal = Quarantine.ledger(quarantineDir: quarantine.path)
        XCTAssertEqual(afterExternal, [external])
        XCTAssertEqual(Quarantine.currentLedgerDiskReadCount(), readsBefore + 4)

        // Replacing the ledger with a symlink must still be refused and clear cached entries.
        try FileManager.default.removeItem(at: ledgerURL)
        let outside = root.appendingPathComponent("outside.jsonl")
        try rewritten.write(to: outside)
        try FileManager.default.createSymbolicLink(at: ledgerURL, withDestinationURL: outside)
        XCTAssertEqual(Quarantine.ledger(quarantineDir: quarantine.path), [])
    }

    @MainActor
    func testAppHostLineageAsyncMatchesSyncLineageOffMainActor() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-lineage-async-\(UUID().uuidString)", isDirectory: true)
        let modelsDir = root.appendingPathComponent("models", isDirectory: true)
        let quarantineDir = root.appendingPathComponent("quarantine", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: quarantineDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let gguf = modelsDir.appendingPathComponent("q4.gguf")
        try Data("weights".utf8).write(to: gguf)
        let moved = try Quarantine.move(target: gguf.path, roots: [modelsDir.path], quarantineDir: quarantineDir.path, now: now)

        var config = Config.defaults(ggufRoots: [modelsDir.path])
        config.quarantineDir = quarantineDir.path
        let host = AppHost(
            config: config,
            discoveredRoots: [],
            vendorAgentPath: "/tmp/vendor/mlx-agent",
            configPath: root.appendingPathComponent("config.json").path,
            agentHealth: .notConfigured,
            runtimeReport: RuntimeReport(
                convert: ConvertStatus(ok: true, modules: [:], executables: [:], missingModules: [], missingExecutables: [], install: "", message: ""),
                serve: ServeStatus(ok: true, executables: [:], missingExecutables: [], install: "", message: ""),
                install: "",
                ok: true
            ),
            hardwareProfile: HardwareProfile(chip: "Apple M4", model: "Mac16,7", memoryBytes: 16_000, macOSVersion: "15.0")
        )
        let syncLineage = host.lineage(for: moved.from)
        let asyncLineage = await host.lineageAsync(for: moved.from)

        XCTAssertEqual(syncLineage, asyncLineage)
        XCTAssertEqual(asyncLineage.events.first?.kind, .quarantined)
    }

    // MARK: - Helpers

    private func makeItem(path: String, signature: String?, modifiedDaysAgo: Int) -> ModelItem {
        ModelItem(
            path: path, name: URL(fileURLWithPath: path).lastPathComponent, bytes: 1000,
            modifiedAt: Int(now.timeIntervalSince1970) - modifiedDaysAgo * 86_400, shard: nil,
            modelKey: "model", architecture: "qwen3", quantization: "Q4_K_M", parameters: "8B",
            structure: nil, signature: signature, companion: nil, readable: true,
            status: "ready", outputs: [], tensorCount: nil, error: nil
        )
    }

    private func makeWorkflow(outputPath: String, state: ConversionWorkflowState, daysAgo: Int) -> ConversionWorkflow {
        let date = now.addingTimeInterval(TimeInterval(-daysAgo) * 86_400)
        return ConversionWorkflow(
            id: UUID(), sourcePath: "/Models/source.gguf", sourceModelKey: "model",
            sourceSignature: nil, outputPath: outputPath, previewHash: "h",
            jobReceipt: "receipt-1", completedModelPath: outputPath,
            state: state, serveState: .idle, message: nil, errorMessage: nil,
            createdAt: date, updatedAt: date, lastKnownAgentState: nil
        )
    }

    private func makeReport(modelPath: String, signature: String?, outcome: VerificationOutcome, daysAgo: Int) -> VerificationReport {
        VerificationReport(
            id: UUID(), modelPath: modelPath, modelSignature: signature, workflowRecordID: nil,
            suiteVersion: 1,
            canaries: [CanaryResult(id: "echo", title: "Echo", passed: outcome == .passed, failureReason: nil, responseExcerpt: "", tokensPerSecond: 42, timeToFirstTokenSeconds: 0.1)],
            tokensPerSecond: 42, timeToFirstTokenSeconds: 0.1, metricsEstimated: false,
            startedAt: now.addingTimeInterval(TimeInterval(-daysAgo) * 86_400),
            finishedAt: now.addingTimeInterval(TimeInterval(-daysAgo) * 86_400),
            outcome: outcome
        )
    }

    private func makeRun(modelPath: String, signature: String?, daysAgo: Int) -> ComparisonRun {
        let date = now.addingTimeInterval(TimeInterval(-daysAgo) * 86_400)
        return ComparisonRun(
            id: UUID(), promptSetID: "builtin-coding", promptSetName: "Coding basics",
            useCase: .coding, variants: [modelPath],
            results: [VariantResult(
                modelPath: modelPath, modelSignature: signature,
                samples: [ComparisonSample(promptID: "p1", outputExcerpt: "", tokensPerSecond: 50, timeToFirstTokenSeconds: 0.1, error: nil)],
                aggregateTokensPerSecond: 50, aggregateTTFTSeconds: 0.1, error: nil
            )],
            startedAt: date, finishedAt: date, state: .completed
        )
    }

    private func makeTransaction(modelName: String, daysAgo: Int) -> WiringTransaction {
        WiringTransaction(
            id: UUID(), previewHash: "h", endpointBaseURL: "http://127.0.0.1:8766/v1",
            modelName: modelName, appliedAt: now.addingTimeInterval(TimeInterval(-daysAgo) * 86_400),
            receipts: [ClientEditReceipt(clientID: "zed", configPath: "/x", backupPath: nil, appliedAt: now)],
            failures: [], rolledBackAt: nil
        )
    }
}
