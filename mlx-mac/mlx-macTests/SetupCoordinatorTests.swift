import Foundation
import XCTest

@testable import mlx_workbench

@MainActor
final class SetupCoordinatorTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "mlx-workbench-setup-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testPresentsOnFirstLaunch() {
        XCTAssertTrue(SetupCoordinator(defaults: defaults).isPresented)
    }

    func testDoesNotPresentOnceCompleted() {
        defaults.set(true, forKey: SetupCoordinator.completionKey)
        XCTAssertFalse(SetupCoordinator(defaults: defaults).isPresented)
    }

    func testFinishPersistsCompletionAndCloses() {
        let coordinator = SetupCoordinator(defaults: defaults)
        coordinator.finish()

        XCTAssertFalse(coordinator.isPresented)
        XCTAssertFalse(SetupCoordinator(defaults: defaults).isPresented)
    }

    func testDismissWithoutFinishReturnsNextLaunch() {
        let coordinator = SetupCoordinator(defaults: defaults)
        coordinator.dismiss()

        XCTAssertFalse(coordinator.isPresented)
        XCTAssertTrue(SetupCoordinator(defaults: defaults).isPresented)
    }

    func testPresentAgainResetsToFirstStep() {
        let coordinator = SetupCoordinator(defaults: defaults)
        coordinator.advance()
        coordinator.advance()
        coordinator.dismiss()

        coordinator.presentAgain()

        XCTAssertTrue(coordinator.isPresented)
        XCTAssertEqual(coordinator.step, .agent)
    }

    func testStepNavigationBounds() {
        let coordinator = SetupCoordinator(defaults: defaults)
        coordinator.retreat()
        XCTAssertEqual(coordinator.step, .agent)

        for _ in 0..<10 { coordinator.advance() }
        XCTAssertEqual(coordinator.step, .done)

        coordinator.advance()
        XCTAssertEqual(coordinator.step, .done)
    }

    func testStepTitlesExistForEveryStep() {
        for step in SetupCoordinator.Step.allCases {
            XCTAssertFalse(step.title.isEmpty)
        }
        XCTAssertEqual(SetupCoordinator.Step.done.title, "Review setup")
    }

    func testReadinessNeverTreatsOnePassedPrerequisiteAsComplete() {
        for engine in [false, true] {
            for convert in [false, true] {
                for serve in [false, true] {
                    let readiness = SetupReadiness(agentReady: engine, convertReady: convert, serveReady: serve)
                    XCTAssertEqual(readiness.isReady, engine && convert && serve)
                    XCTAssertEqual(readiness.finishTitle, readiness.isReady ? "Scan my library" : "Finish for now")
                    XCTAssertEqual(readiness.needsEngine, !engine)
                    XCTAssertEqual(readiness.needsRuntime, !convert || !serve)
                    if !readiness.isReady { XCTAssertEqual(readiness.title, "Setup needs attention") }
                }
            }
        }
    }

    func testReadinessReportsConversionAndServingSeparately() {
        let convert = SetupReadiness(agentReady: true, convertReady: false, serveReady: true)
        XCTAssertEqual(convert.runtimeMessage, "Conversion tools need setup; base serving tools passed their checks.")
        let serve = SetupReadiness(agentReady: true, convertReady: true, serveReady: false)
        XCTAssertEqual(serve.runtimeMessage, "Base serving tools need setup; conversion tools passed their checks.")
    }

    func testReviewReturnsToAnEarlierStepWithoutCompletingOrJumpingAhead() {
        let coordinator = SetupCoordinator(defaults: defaults)
        coordinator.revisit(.roots)
        XCTAssertEqual(coordinator.step, .agent)
        for _ in 0..<3 { coordinator.advance() }
        coordinator.revisit(.runtime)
        XCTAssertEqual(coordinator.step, .runtime)
        XCTAssertTrue(coordinator.isPresented)
        XCTAssertFalse(defaults.bool(forKey: SetupCoordinator.completionKey))
    }

    func testProgressLabelCountsFromOne() {
        XCTAssertEqual(SetupCoordinator.Step.agent.progressLabel, "Step 1 of 4")
        XCTAssertEqual(SetupCoordinator.Step.done.progressLabel, "Step 4 of 4")
    }

}

extension SetupCoordinatorTests {
    func testFolderSelectionWaitsForReadbackAndRecoversAfterFailure() async throws {
        let c = SetupCoordinator(defaults: defaults)
        c.advance()
        c.advance()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.json")
        let module = ConfigModule(pathOverride: file.path)
        let folders = ["/models/chosen"]
        let config = Config.defaults(ggufRoots: folders)
        try Data().write(to: dir)
        await c.chooseRoots(folders) { _ in
            c.advance()
            c.retreat()
            c.finish()
            c.dismiss()
            XCTAssertEqual(c.step, .roots)
            XCTAssertTrue(c.isPresented)
            XCTAssertTrue(c.saving)
            return try module.saveSetupRoots(config).ggufRoots
        }
        c.advance()
        XCTAssertEqual(c.step, .roots)
        guard case .failed(let retained, _) = c.roots else { return XCTFail("Expected a failed save") }
        XCTAssertEqual(retained, folders)
        try FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data(#"{"extra":"preserved","gguf_roots":[]}"#.utf8).write(to: file)
        await c.chooseRoots(retained) { _ in try module.saveSetupRoots(config).ggufRoots }
        XCTAssertEqual(c.roots, .saved(folders))
        XCTAssertEqual(ConfigModule(pathOverride: file.path).load().ggufRoots, folders)
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("preserved"))
        XCTAssertThrowsError(try module.saveSetupRoots(Config.defaults(ggufRoots: ["/different"])))
        XCTAssertEqual(module.load().ggufRoots, folders)
        c.advance()
        XCTAssertEqual(c.step, .done)
    }

    func testFailedSelectionCanBeExplicitlySkipped() async {
        let c = SetupCoordinator(defaults: defaults)
        c.advance()
        c.advance()
        await c.chooseRoots(["/models"]) { _ in [] }
        XCTAssertTrue(c.needsRetry)
        c.skipFolders()
        XCTAssertEqual(c.step, .done)
        XCTAssertEqual(c.roots, .idle)
    }
}
