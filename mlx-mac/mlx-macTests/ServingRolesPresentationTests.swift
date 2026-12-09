import XCTest
@testable import mlx_workbench

final class ServingRolesPresentationTests: XCTestCase {
    private func model(_ path: String, task: ModelTaskType) -> LibraryModel {
        LibraryModel(item: ModelItem(path: path, name: path, bytes: 1_000, modifiedAt: nil, shard: nil, modelKey: path,
            architecture: nil, quantization: "Q4", parameters: "1B", structure: nil, signature: "s",
            companion: nil, readable: true, status: "ready", outputs: [], tensorCount: nil, error: nil,
            task: ModelTask(type: task, useCases: [], source: "test", confidence: "test")), readiness: .ready, capabilities: nil)
    }

    func testClassifierCandidatesExcludeTextModels() {
        let models = [model("/m/llm", task: .textLLM), model("/m/clf", task: .classification), model("/m/vlm", task: .visionLanguage)]
        let classifier = ServingRolesPresentation.candidates(for: .classification, models: models, slots: [])
        XCTAssertEqual(classifier.map(\.item.path), ["/m/clf"])
        let coding = ServingRolesPresentation.candidates(for: .coding, models: models, slots: [])
        XCTAssertEqual(Set(coding.map(\.item.path)), ["/m/llm", "/m/vlm"])
    }

    func testReplacementSearchKeepsTheRoleAndExcludesAssignedModels() {
        let current = EndpointSlot(enabled: false, port: 8096, modelPath: "/m/classifier-current", role: .classification)
        let other = EndpointSlot(enabled: true, port: 8100, modelPath: "/m/classifier-running")
        let models = [model(current.modelPath, task: .classification), model(other.modelPath, task: .classification),
                      model("/m/classifier-new", task: .classification), model("/m/classifier-named-llm", task: .textLLM)]

        let matches = ServingRolesPresentation.replacements(for: current, models: models, slots: [current, other], query: " CLASSIFIER ")
        XCTAssertEqual(matches.map(\.item.path), ["/m/classifier-new"])
        XCTAssertTrue(ServingRolesPresentation.replacements(for: current, models: models, slots: [current, other], query: "missing").isEmpty)
    }
}
