import XCTest

@testable import mlx_workbench

@MainActor
final class LibraryCoordinatorTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("library-coordinator-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
    }

    func testConcurrentInitialLoadsShareOneScanAndPublishOnce() async throws {
        let scan = try fixtureScan()
        let scans = ScanCounter()
        let library = makeLibrary { _, _, _, _, _, _ in
            await scans.begin()
            return scan
        }

        let first = library.loadIfNeeded()
        let second = library.loadIfNeeded()
        await first.value
        await second.value

        let count = await scans.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(library.snapshotVersion, 1)
        XCTAssertEqual(library.scanResult, scan)
        XCTAssertEqual(library.snapshot?.models.contains { $0.item.path == "/fixtures/gguf/compact.gguf" }, true)
        XCTAssertFalse(library.isScanning)
    }

    func testRescanRequestsDuringAScanRunExactlyOneMore() async throws {
        let scan = try fixtureScan()
        let started = expectation(description: "first scan started")
        let scans = ScanCounter(holdFirst: started)
        let library = makeLibrary { _, _, _, _, _, _ in
            await scans.begin()
            return scan
        }
        let finished = expectation(description: "both scans finished")
        finished.expectedFulfillmentCount = 2
        library.didScan = { finished.fulfill() }

        let first = library.loadIfNeeded()
        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(library.isScanning)
        library.requestRescan()
        library.requestRescan()
        let held = await scans.count
        XCTAssertEqual(held, 1)

        await scans.release()
        await first.value
        await fulfillment(of: [finished], timeout: 5)

        let count = await scans.count
        XCTAssertEqual(count, 2)
        XCTAssertEqual(library.snapshotVersion, 2)
        XCTAssertFalse(library.isScanning)
    }

    func testAFailedScanReportsItsErrorAndPublishesNothing() async {
        let library = makeLibrary { _, _, _, _, _, _ in
            throw BridgeError.remote(code: "scan_failed", message: "The model folder is unreadable.", remediation: "Choose another folder.")
        }
        var reported: [String?] = []
        library.setLastError = { reported.append($0) }
        library.didScan = { XCTFail("A failed scan must not run the follow-up work.") }

        await library.rescan()

        XCTAssertNil(library.snapshot)
        XCTAssertEqual(library.snapshotVersion, 0)
        XCTAssertEqual(library.scanError?.contains("The model folder is unreadable."), true)
        XCTAssertEqual(reported, [library.scanError])
        XCTAssertFalse(library.isScanning)
    }

    private func makeLibrary(
        scan: @escaping @Sendable ([String], [String], Bool, Int?, Bool, [String]) async throws -> ScanResult
    ) -> LibraryCoordinator {
        let library = LibraryCoordinator(
            scanOperation: scan,
            libraryBuildOperation: { ModelLibraryBuilder.build(scan: $0, hardware: $1, now: $2) },
            now: { Date() }
        )
        var config = Config.defaults(ggufRoots: [root.path])
        config.mlxRoots = [root.path]
        config.outputDir = root.path
        config.quarantineDir = ""
        library.config = { config }
        return library
    }

    private func fixtureScan() throws -> ScanResult {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/fixtures/convert-scan-valid.json")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        return try WorkbenchAPI.decodeScan(payload)
    }
}

/// Counts scans and can hold the first one until it is released.
private actor ScanCounter {
    private(set) var count = 0
    private let holdFirst: XCTestExpectation?
    private var held: CheckedContinuation<Void, Never>?

    init(holdFirst: XCTestExpectation? = nil) { self.holdFirst = holdFirst }

    func begin() async {
        count += 1
        guard count == 1, let holdFirst else { return }
        await withCheckedContinuation {
            held = $0
            holdFirst.fulfill()
        }
    }

    func release() {
        held?.resume()
        held = nil
    }
}
