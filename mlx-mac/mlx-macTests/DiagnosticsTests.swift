import XCTest
import os
@testable import mlx_workbench

@MainActor
final class DiagnosticsTests: XCTestCase {
    private var root: URL!
    private var lockedDirectory: URL?

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-diagnostics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // The temporary folder sits behind /var -> /private/var; config paths are reported at their real location.
        let real = try XCTUnwrap(realpath(url.path, nil))
        defer { free(real) }
        root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let lockedDirectory {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDirectory.path)
        }
        try FileManager.default.removeItem(at: root)
    }

    func testCopyTextListsFailuresNewestFirstWithTheHomeFolderShortened() {
        let seconds = OSAllocatedUnfairLock(initialState: 1_700_000_000.0)
        let log = DiagnosticsLog(home: "/Users/sam", now: {
            Date(timeIntervalSince1970: seconds.withLock { $0 += 1; return $0 })
        })
        log.record(.wiring, "Could not restore /Users/sam/.config/app.json")
        log.record(.serving, "Endpoint on port 8766 did not start:\nout of memory")
        log.record(.settings, "Could not save settings to /Users/samantha/config.json")

        XCTAssertEqual(log.copyText().components(separatedBy: "\n"), [
            "2023-11-14T22:13:23Z  settings  Could not save settings to /Users/samantha/config.json",
            "2023-11-14T22:13:22Z  serving  Endpoint on port 8766 did not start: out of memory",
            "2023-11-14T22:13:21Z  wiring  Could not restore ~/.config/app.json",
        ])
        XCTAssertEqual(log.entries.last?.message, "Could not restore ~/.config/app.json")
    }

    func testTheOldestEntryLeavesOnceTheLimitIsReached() {
        let log = DiagnosticsLog(limit: 200)
        for index in 1...201 { log.record(.keys, "failure \(index)") }

        XCTAssertEqual(log.entries.count, 200)
        XCTAssertEqual(log.entries.first?.message, "failure 201")
        XCTAssertEqual(log.entries.last?.message, "failure 2")
    }

    func testRecordingFromABackgroundTaskNotifiesObserversAfterStoringTheEntry() async {
        let log = DiagnosticsLog()
        let receivedCount = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: DiagnosticsLog.didRecord, object: log, queue: nil) { _ in
            receivedCount.withLock { $0 = log.count }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        await Task.detached { log.record(.serving, "Endpoint restart failed") }.value

        XCTAssertEqual(receivedCount.withLock { $0 }, 1)
        XCTAssertEqual(log.entries.first?.message, "Endpoint restart failed")
    }

    private let endpoint = WireEndpoint(baseURL: "http://127.0.0.1:8766/v1", modelName: "qwen3-8b")

    /// The sample client's config folder; tearDown makes it writable again.
    private func sampleConfigDirectory(in home: URL) throws -> URL {
        let directory = home.appendingPathComponent(".config/sample", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lockedDirectory = directory
        return directory
    }

    private func sampleWiring(home: URL, log: DiagnosticsLog,
                              validate: @escaping @Sendable (String) throws -> Void) -> WiringCoordinator {
        let adapter = ClientAdapter(
            clientID: "sample", displayName: "Sample", relativeConfigPath: ".config/sample/settings.json",
            advisoryOnly: false, advisoryNote: nil,
            validate: validate,
            read: { _ in .entries([]) },
            plan: { _, _ in "{}" }
        )
        return WiringCoordinator(
            adapters: [adapter], home: home,
            store: JSONStore<WiringTransaction>(fileURL: root.appendingPathComponent("transactions.json")),
            diagnostics: log
        )
    }

    func testAConfigThatWasNeverWrittenLeavesNoRemovalEntry() throws {
        let home = root.appendingPathComponent("home", isDirectory: true)
        let directory = try sampleConfigDirectory(in: home)
        let log = DiagnosticsLog(home: home.path)
        let coordinator = sampleWiring(home: home, log: log) { _ in }
        coordinator.preview(endpoint: endpoint)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let transaction = try XCTUnwrap(coordinator.confirm(
            endpoint: endpoint, previewHash: try XCTUnwrap(coordinator.previewHash)))

        XCTAssertTrue(transaction.receipts.isEmpty)
        XCTAssertEqual(transaction.failures.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("settings.json").path))
        XCTAssertTrue(log.entries.isEmpty, "Nothing was created, so there is no removal to report")
    }

    func testAConfigThatCannotBeRemovedAfterValidationFailsIsRecorded() throws {
        let home = root.appendingPathComponent("home", isDirectory: true)
        let directory = try sampleConfigDirectory(in: home)
        let log = DiagnosticsLog(home: home.path)
        let coordinator = sampleWiring(home: home, log: log) { _ in
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            throw CocoaError(.fileReadCorruptFile)
        }
        coordinator.preview(endpoint: endpoint)
        let transaction = try XCTUnwrap(coordinator.confirm(
            endpoint: endpoint, previewHash: try XCTUnwrap(coordinator.previewHash)))

        XCTAssertTrue(transaction.receipts.isEmpty)
        XCTAssertEqual(transaction.failures,
                       [try XCTUnwrap(WiringError.postWriteValidationFailed(client: "Sample").errorDescription)])
        XCTAssertEqual(log.entries.map(\.area), [.wiring])
        let message = try XCTUnwrap(log.entries.first?.message)
        XCTAssertTrue(message.hasPrefix(
            "Could not remove the config created for Sample at ~/.config/sample/settings.json: "), message)
        XCTAssertFalse(message.contains(home.path), message)
    }

    func testConcurrentRecordsKeepExactlyTheLimit() {
        let log = DiagnosticsLog(limit: 200)
        DispatchQueue.concurrentPerform(iterations: 2) { thread in
            for index in 0..<500 { log.record(.quarantine, "thread \(thread) failure \(index)") }
        }
        XCTAssertEqual(log.entries.count, 200)
    }
}
