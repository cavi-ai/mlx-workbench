import AppKit
import CryptoKit
import Foundation
import XCTest

/// Inspects an archived comparison and real idle gateways in an isolated guest.
final class ServingUXRealUITests: XCTestCase {
    private var app: XCUIApplication?

    override func setUpWithError() throws {
        try NativeUITestEnvironment.requireIsolatedAquaSession()
        continueAfterFailure = false
    }

    override func tearDownWithError() throws { app?.terminate() }

    func testStoppedServerRemovalUsesTheInvokedRowAndKeepsModelFiles() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("workbench-remove-server-\(UUID().uuidString)")
        let support = root.appendingPathComponent("Library/Application Support/mlx-workbench")
        try files.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let model = root.appendingPathComponent("SampleModel")
        try files.createDirectory(at: model, withIntermediateDirectories: true)
        let modelFile = model.appendingPathComponent("config.json")
        try Data("{}".utf8).write(to: modelFile)
        let fleet = support.appendingPathComponent("endpoint-fleet.json")
        let config = root.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: ["mlx_agent_path": root.appendingPathComponent("unavailable-engine").path]).write(to: config)
        let firstID = UUID().uuidString, secondID = UUID().uuidString
        let slots: [[String: Any]] = [(firstID, 18761), (secondID, 18762)].map { id, port in
            ["id": id, "port": port, "enabled": false, "modelPath": model.path]
        }
        try JSONSerialization.data(withJSONObject: [["slots": slots, "installedAtLogin": false]]).write(to: fleet)

        let application = XCUIApplication(); app = application
        application.launchEnvironment["CFFIXED_USER_HOME"] = root.path
        application.launchEnvironment["XDG_STATE_HOME"] = root.appendingPathComponent("state").path
        application.launchEnvironment["MLX_WORKBENCH_CONFIG"] = config.path
        application.launchEnvironment["MLX_WORKBENCH_PYTHON"] = "/usr/bin/false"
        application.launchArguments = ["-mlx-workbench.setupCompleted.v1", "YES", "-mlx-workbench.selectedRoute", "serve"]
        application.launch()
        defer { application.terminate(); app = nil }
        XCTAssertTrue(application.windows.firstMatch.waitForExistence(timeout: 30))
        if application.windows.firstMatch.frame.width < 1100 { resize(width: 1280, height: 800) }

        let first = application.descendants(matching: .any)["serving-model-endpoint-\(firstID)"].firstMatch
        let second = application.descendants(matching: .any)["serving-model-endpoint-\(secondID)"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        XCTAssertTrue(second.exists)
        first.click()
        let trash = application.buttons["serving-remove-server"].firstMatch
        XCTAssertTrue(trash.waitForExistence(timeout: 10))
        trash.click()
        XCTAssertTrue(text("port 18761", in: application).waitForExistence(timeout: 10))
        application.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(first.exists)

        second.rightClick()
        let remove = application.menuItems["Remove server…"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 10))
        remove.click()
        XCTAssertTrue(text("port 18762", in: application).waitForExistence(timeout: 10))
        application.buttons["serving-confirm-remove-server"].firstMatch.click()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: second)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 15), .completed)
        XCTAssertTrue(first.exists)
        let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fleet)) as? [[String: Any]])
        XCTAssertEqual((saved.first?["slots"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, [firstID])
        XCTAssertTrue(files.fileExists(atPath: modelFile.path))
    }

    func testRealIdleEndpointsAndArchivedFailure() throws {
        let env = ProcessInfo.processInfo.environment
        let archive = URL(fileURLWithPath: try XCTUnwrap(env["MLX_UX_ARCHIVE_PATH"]))
        let archiveHash = try XCTUnwrap(env["MLX_UX_ARCHIVE_SHA256"])
        let archiveID = try XCTUnwrap(env["MLX_UX_ARCHIVE_ID"])
        let bytes = try Data(contentsOf: archive)
        XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), archiveHash)
        let archived = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(archived["id"] as? String, archiveID)

        let application = XCUIApplication(); app = application
        application.launchEnvironment["MLX_WORKBENCH_CONFIG"] = try XCTUnwrap(env["MLX_UX_CONFIG_PATH"])
        application.launchEnvironment["MLX_WORKBENCH_PYTHON"] = try XCTUnwrap(env["MLX_WORKBENCH_PYTHON"])
        application.launchEnvironment["CFFIXED_USER_HOME"] = try XCTUnwrap(env["MLX_UX_APP_HOME"])
        application.launchEnvironment["XDG_STATE_HOME"] = try XCTUnwrap(env["MLX_UX_APP_STATE"])
        application.launchEnvironment["XDG_CACHE_HOME"] = try XCTUnwrap(env["MLX_UX_APP_CACHE"])
        application.launchArguments = ["-mlx-workbench.setupCompleted.v1", "YES", "-sidebar.systemExpanded", "YES"]
        application.launch(); XCTAssertTrue(application.windows.firstMatch.waitForExistence(timeout: 30))
        let serving = application.buttons["Serving"].firstMatch
        XCTAssertTrue(serving.waitForExistence(timeout: 20)); serving.click()
        let first = text(":19081", in: application)
        XCTAssertTrue(first.waitForExistence(timeout: 30)); first.click()
        let sibling = application.links.matching(NSPredicate(format: "label CONTAINS %@", ":19082")).firstMatch
        XCTAssertTrue(sibling.waitForExistence(timeout: 15))
        resize(width: 1380, height: 850); XCTAssertGreaterThanOrEqual(application.windows.firstMatch.frame.width, 1300); capture("Serving real idle endpoints wide")
        resize(width: 1000, height: 720); XCTAssertLessThan(application.windows.firstMatch.frame.width, 1100); capture("Serving real idle endpoints ordinary")
        sibling.click()
        XCTAssertTrue(text("http://127.0.0.1:19082/v1", in: application).waitForExistence(timeout: 10))
        let monitor = application.buttons["Monitor"].firstMatch
        XCTAssertTrue(monitor.waitForExistence(timeout: 10)); monitor.click()
        XCTAssertTrue(text("Live endpoints", in: application).waitForExistence(timeout: 20))
        resize(width: 1380, height: 850); capture("Monitor real idle endpoints standard")
        resize(width: 1000, height: 720); capture("Monitor real idle endpoints ordinary")
        XCTAssertTrue(application.buttons["monitor-open-settings"].waitForExistence(timeout: 10))
        capture("Monitor endpoint details")
        let compare = application.buttons["Compare"].firstMatch
        XCTAssertTrue(compare.waitForExistence(timeout: 10)); compare.click()
        XCTAssertTrue(text("No comparison output", in: application).waitForExistence(timeout: 30))
        let started = try XCTUnwrap(archived["startedAt"] as? Double)
        let date = Date(timeIntervalSinceReferenceDate: started).formatted(date: .abbreviated, time: .shortened)
        XCTAssertTrue(text(date, in: application).exists)
        let results = try XCTUnwrap(archived["results"] as? [[String: Any]])
        let firstError = try XCTUnwrap(results.compactMap { $0["error"] as? String }.first)
        let firstLine = try XCTUnwrap(firstError.split(separator: "\n").first).description
        XCTAssertTrue(text(firstLine, in: application).exists)
        resize(width: 1380, height: 850); capture("Archived comparison failure wide")
        resize(width: 1000, height: 720); capture("Archived comparison failure ordinary")
    }

    func testMonitorMemoryOwnershipWithIdleEndpoints() throws {
        let env = ProcessInfo.processInfo.environment
        let application = XCUIApplication(); app = application
        application.launchEnvironment["MLX_WORKBENCH_CONFIG"] = try XCTUnwrap(env["MLX_UX_CONFIG_PATH"])
        application.launchEnvironment["MLX_WORKBENCH_PYTHON"] = try XCTUnwrap(env["MLX_WORKBENCH_PYTHON"])
        application.launchEnvironment["CFFIXED_USER_HOME"] = try XCTUnwrap(env["MLX_UX_APP_HOME"])
        application.launchEnvironment["XDG_STATE_HOME"] = try XCTUnwrap(env["MLX_UX_APP_STATE"])
        application.launchEnvironment["XDG_CACHE_HOME"] = try XCTUnwrap(env["MLX_UX_APP_CACHE"])
        application.launchArguments = ["-mlx-workbench.setupCompleted.v1", "YES", "-sidebar.systemExpanded", "YES"]
        application.launch(); XCTAssertTrue(application.windows.firstMatch.waitForExistence(timeout: 30))
        let monitor = application.buttons["Monitor"].firstMatch
        XCTAssertTrue(monitor.waitForExistence(timeout: 20)); monitor.click()
        let firstPID = try XCTUnwrap(env["MLX_UX_GATEWAY_PID_19081"])
        let secondPID = try XCTUnwrap(env["MLX_UX_GATEWAY_PID_19082"])
        let first = text(":19081", in: application), second = text(":19082", in: application)
        XCTAssertTrue(first.waitForExistence(timeout: 30)); XCTAssertTrue(second.waitForExistence(timeout: 30))
        second.click(); XCTAssertTrue(text("Gateway RAM · PID " + secondPID, in: application).waitForExistence(timeout: 20))
        first.click(); XCTAssertTrue(text("Gateway RAM · PID " + firstPID, in: application).waitForExistence(timeout: 20))
        XCTAssertTrue(text("2/2 measured", in: application).waitForExistence(timeout: 20))
        XCTAssertFalse(text("— · 2/2 measured", in: application).exists)
        resize(width: 1380, height: 850)
        XCTAssertGreaterThanOrEqual(application.windows.firstMatch.frame.width, 1300)
        assertRateColumnVisible(in: application); capture("Monitor memory wide")
        resize(width: 1000, height: 720)
        XCTAssertLessThan(application.windows.firstMatch.frame.width, 1100)
        assertRateColumnVisible(in: application); capture("Monitor memory ordinary")
        let copy = application.buttons["monitor-copy-address"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 10)); copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "http://127.0.0.1:19081/v1")
        let settings = application.buttons["monitor-open-settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10)); settings.click()
        let tabs = application.descendants(matching: .any)["serving-inspector"].firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15)); XCTAssertTrue(tabs.isHittable)
    }

    private func assertRateColumnVisible(in application: XCUIApplication) {
        let table = application.descendants(matching: .any)["serving-monitor-table"].firstMatch
        let header = application.buttons["Tok/s"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 10)); XCTAssertTrue(header.isHittable)
        XCTAssertGreaterThanOrEqual(header.frame.minX, table.frame.minX)
        XCTAssertLessThanOrEqual(header.frame.maxX, table.frame.maxX)
    }

    private func text(_ fragment: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", fragment, fragment)).firstMatch
    }

    private func resize(width: CGFloat, height: CGFloat) {
        guard let window = app?.windows.firstMatch else { return }
        let screen = NSScreen.main?.frame
        func moveHorizontally(_ delta: CGFloat) {
            let titlebar = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 20))
            titlebar.press(forDuration: 0.1, thenDragTo: titlebar.withOffset(CGVector(dx: delta, dy: 0)))
        }
        if let screen, window.frame.maxX > screen.maxX { moveHorizontally(screen.maxX - window.frame.maxX - 8) }
        let fittedWidth = min(width, screen?.width ?? width)
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -2, dy: -2))
        let target = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: fittedWidth - 2, dy: height - 2))
        corner.press(forDuration: 0.1, thenDragTo: target)
        if let screen, window.frame.minX < screen.minX { moveHorizontally(screen.minX - window.frame.minX) }
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
