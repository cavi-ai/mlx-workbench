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

extension SetupCoordinatorTests {
    func testNextStepUsesOnlyCommittedEligibleModelsAndExactActiveEndpoint() {
        let path = "/Models/chat"
        func makeItem(task: ModelTask) -> ModelItem {
            ModelItem(path: path, name: "Chat", bytes: 10, modifiedAt: nil, shard: nil, modelKey: "chat",
                architecture: nil, quantization: nil, parameters: nil, structure: nil, signature: "test",
                companion: nil, readable: true, status: "ready", outputs: [], tensorCount: nil, error: nil, task: task)
        }
        let item = makeItem(task: ModelTask(type: .textLLM, useCases: [], source: "test", confidence: "test"))
        let model = LibraryModel(item: item, readiness: .ready, capabilities: nil)
        let runtime = LibraryModel(item: item, readiness: .needsRuntime, capabilities: nil)
        let vision = LibraryModel(
            item: makeItem(task: ModelTask(type: .visionLanguage, useCases: [], source: "test", confidence: "test")),
            readiness: .ready, capabilities: nil)
        let endpoint = ServerInfo(path: path, runtime: "mlx_lm", port: 8085, pid: 45, state: "running",
            startedAt: "2026-11-10T12:00:00Z", receipt: "/state/.mlx-agent-receipts/serve/8085.json",
            receiptsDirectory: "/state", processStartedAt: "Tue Nov 10 07:00:00 2026")
        let taskEndpoint = ServerInfo(path: path, runtime: "tasks", port: 8085, pid: 46, state: "running",
            startedAt: "2026-11-10T12:00:00Z", receipt: "/state/.mlx-agent-receipts/serve/8085.json",
            receiptsDirectory: "/state", processStartedAt: "Tue Nov 10 07:00:00 2026", taskKinds: ["image_understanding"])
        let slot = EndpointSlot(enabled: true, port: 8085, modelPath: path)
        func select(_ models: [LibraryModel]?, _ servers: [ServerInfo] = [], scanning: Bool = false,
                    failed: Bool = false, partial: Bool = false) -> SetupNextStep {
            SetupNextStep.select(scanning: scanning, failed: failed, partial: partial, models: models,
                                 slots: [slot], servers: servers) { _ in .unverified }
        }
        XCTAssertEqual(select([model], [endpoint]).server, endpoint)
        XCTAssertEqual(select([model], [endpoint]).action, .use)
        XCTAssertEqual(select([vision], [taskEndpoint]).server, taskEndpoint)
        XCTAssertEqual(select([vision], [taskEndpoint]).action, .use)
        XCTAssertEqual(select([model], [taskEndpoint]).action, .check)
        XCTAssertEqual(select([model], [endpoint, endpoint]).action, .check)
        XCTAssertEqual(select([model]).action, .check)
        XCTAssertEqual(select([runtime], [endpoint]).action, .repair)
        XCTAssertEqual(select([]).action, .sources)
        XCTAssertEqual(select(nil).action, .pending)
        XCTAssertEqual(select([model], [endpoint], scanning: true).action, .pending)
        XCTAssertEqual(select([model], [endpoint], failed: true).action, .retry)
        XCTAssertEqual(select([model], [endpoint], partial: true).action, .partial)
    }
}

extension SetupCoordinatorTests {
    func testPurposeReusesOnlyConfirmedTools() {
        let serving = SetupReadiness(agentReady: true, convertReady: false, serveReady: true)
        XCTAssertEqual(SetupRequirements.resolve(serving, purpose: .use, checking: false), .reusable)
        XCTAssertEqual(SetupRequirements.resolve(serving, purpose: .use, checking: true), .checking)
        XCTAssertNotEqual(SetupRequirements.resolve(serving, purpose: .both, checking: false), .reusable)
        let missing = SetupReadiness(agentReady: false, convertReady: true, serveReady: true)
        XCTAssertEqual(SetupRequirements.resolve(missing, purpose: .both, checking: false), .engine)
        let tools = SetupReadiness(agentReady: true, convertReady: false, serveReady: false)
        for purpose in SetupPurpose.allCases {
            XCTAssertNotEqual(SetupRequirements.resolve(tools, purpose: purpose, checking: false), .reusable)
        }
    }
}
