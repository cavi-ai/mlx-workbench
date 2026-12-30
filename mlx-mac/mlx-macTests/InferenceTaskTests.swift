import Foundation
import CryptoKit
import AVFoundation
import AppKit
import XCTest

@testable import mlx_workbench

final class InferenceTaskTests: XCTestCase {
    private static func reuseCapabilities(path: String, fingerprint: String = "a", supported: Bool = true) throws -> TaskCapabilities {
        let cache: [String: Any] = ["modes": supported ? ["off", "adaptive"] : ["off"], "default": "off", "approximate": true,
                                   "cache_memory_mib": ["minimum": 8, "maximum": 4096, "default": 256]]
        let value: [String: Any] = ["schema": "task-capabilities/1", "request_schema": "task-request/1", "run_schema": "task-run/1",
            "model": ["path": path, "config_sha256": String(repeating: fingerprint, count: 64)],
            "tasks": [["kind": "video_generation", "result_schema": "video/1", "request_schema": "task-request/2", "run_schema": "task-run/2",
                       "requires_local_model": true, "cancellation": true, "denoiser_cache": cache]]]
        return try JSONDecoder().decode(TaskCapabilities.self, from: JSONSerialization.data(withJSONObject: value))
    }

    func testReuseCapabilityBindsModelAndRejectsUnsupportedSettings() throws {
        let request = TaskRequest(kind: .videoGeneration, modelPath: "/Models/video", parameters: ["prompt": .string("Pan"), "denoiser_cache": .string("adaptive"), "cache_memory_mib": .number(64)])
        let supported = try Self.reuseCapabilities(path: request.modelPath)
        try supported.validateReuse(request)
        XCTAssertEqual(try JSONDecoder().decode(TaskCapabilities.self, from: JSONEncoder().encode(supported)), supported)
        XCTAssertThrowsError(try Self.reuseCapabilities(path: "/Models/other").validateReuse(request))
        XCTAssertThrowsError(try Self.reuseCapabilities(path: request.modelPath, supported: false).validateReuse(request))
        for invalid: JSONValue in [.number(7), .number(4097), .bool(true), .number(12.5)] {
            var values = request.parameters; values["cache_memory_mib"] = invalid
            XCTAssertThrowsError(try TaskRequest(kind: request.kind, modelPath: request.modelPath, parameters: values).validate())
        }
        var unknown = request.parameters; unknown["denoiser_cache"] = .string("always")
        XCTAssertThrowsError(try TaskRequest(kind: request.kind, modelPath: request.modelPath, parameters: unknown).validate())
        XCTAssertNil(try VideoGenerationTaskDraft(prompt: "Pan").request(modelPath: request.modelPath).parameters["denoiser_cache"])
    }

    func testReuseTelemetryDoesNotImplySpeedOrQuality() throws {
        let fallback: JSONValue = .object(["mode": .string("adaptive"), "full_steps": .number(10), "reused_steps": .number(0),
            "peak_cache_bytes": .number(0), "memory_limit_bytes": .number(8_388_608), "fallback_reason": .string("memory_limit")])
        let report = try XCTUnwrap(MediaReuseReport(raw: fallback))
        XCTAssertEqual(report.summary, "10 full · 0 reused steps")
        XCTAssertTrue(report.explanation.contains("exceeded"))
        let payload: JSONValue = .object(["path": .string("/output.mp4"), "denoiser_cache": fallback])
        let decoded = try JSONDecoder().decode(VideoResult.self, from: JSONEncoder().encode(payload))
        XCTAssertEqual(decoded.denoiserCache, fallback)
        XCTAssertNil(decoded.seconds)
        XCTAssertNil(MediaReuseReport(raw: .object(["mode": .string("adaptive"), "full_steps": .number(-1)])))
    }

    @MainActor
    func testRequestExportKeepsExactSettingsAndRefusesChangedSource() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let request = TaskRequest(kind: .videoGeneration, modelPath: "/Models/video", parameters: ["prompt": .string("Pan"),
            "denoiser_cache": .string("adaptive"), "cache_memory_mib": .number(64)])
        let bytes = try JSONEncoder().encode(request)
        let source = try fixture.write("request.json", data: bytes)
        let reference = fixture.reference(source, data: bytes)
        let record = try Self.taskRecordV2(id: fixture.taskID, kind: "video_generation", modelPath: request.modelPath, request: reference, input: nil)
        let resultBytes = Data("{}".utf8)
        let result = try fixture.write("result.json", data: resultBytes)
        let response = TaskResultResponse(task: record, artifact: fixture.reference(result, data: resultBytes), inline: true, result: .object([:]))
        let api = FakeInferenceTaskAPI(record: record, capabilities: try Self.reuseCapabilities(path: request.modelPath), resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)
        let destination = fixture.root.appendingPathComponent("exports/request.json")
        try await coordinator.exportRequest(id: record.id, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        try Data("changed".utf8).write(to: source)
        do { try await coordinator.exportRequest(id: record.id, to: destination); XCTFail("Changed request must be refused") } catch { }
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    @MainActor
    func testAdaptiveJobsRequireReviewAndRefuseConfigOrDraftDrift() async throws {
        let path = "/Models/video_generation"
        let base = try Self.taskRecordV2(id: "11111111-1111-4111-8111-111111111111", kind: "video_generation", modelPath: path,
            request: TaskArtifactReference(path: "/tasks/request.json", sha256: String(repeating: "a", count: 64), bytes: 1), input: nil)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? [String: Any])
        fields["state"] = "running"; fields["completed_at"] = NSNull()
        let record = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: fields))
        let api = FakeInferenceTaskAPI(record: record, capabilities: try Self.reuseCapabilities(path: path))
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        coordinator.videoGenerationDraft = VideoGenerationTaskDraft(prompt: "Pan", reuse: MediaReuseSettings(adaptive: true, memoryMiB: "64"))
        let model = Self.libraryModel(type: .videoGeneration)
        await coordinator.start(kind: .videoGeneration, model: model)
        let review = try XCTUnwrap(coordinator.mediaReview)
        let before = await api.startEvidence()
        XCTAssertEqual(before.count, 0)
        coordinator.videoGenerationDraft.seed = "1"
        await coordinator.start(kind: .videoGeneration, model: model, review: review)
        XCTAssertNil(coordinator.mediaReview)
        XCTAssertTrue(coordinator.error?.contains("settings changed") == true)
        await coordinator.start(kind: .videoGeneration, model: model)
        let second = try XCTUnwrap(coordinator.mediaReview)
        await api.setCapabilities(try Self.reuseCapabilities(path: path, fingerprint: "b"))
        await coordinator.start(kind: .videoGeneration, model: model, review: second)
        XCTAssertTrue(coordinator.error?.contains("config changed") == true)
        let afterDrift = await api.startEvidence()
        XCTAssertEqual(afterDrift.count, 0)
        await coordinator.start(kind: .videoGeneration, model: model)
        let current = try XCTUnwrap(coordinator.mediaReview)
        await coordinator.start(kind: .videoGeneration, model: model, review: current)
        let submitted = await api.startEvidence()
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted.last?.parameters["cache_memory_mib"], .number(64))
    }

    func testMediaReuseSettingsSurviveTaskReuse() throws {
        let parameters: [String: JSONValue] = ["prompt": .string("Slow camera pan"), "denoiser_cache": .string("adaptive"), "cache_memory_mib": .number(64)]
        let request = TaskRequest(kind: .videoGeneration, modelPath: "/Models/video", parameters: parameters)
        try request.validate()
        var draft = VideoGenerationTaskDraft()
        try draft.load(request)
        XCTAssertEqual(try draft.request(modelPath: request.modelPath).parameters, parameters)
        let mesh = TaskRequest(kind: .meshGeneration, modelPath: "/Models/mesh", parameters: ["image_path": .string("/Inputs/shape.png"), "denoiser_cache": .string("adaptive"), "cache_memory_mib": .number(64)])
        var meshDraft = MeshGenerationTaskDraft()
        try meshDraft.load(mesh, retainedImagePath: "/Inputs/shape.png")
        XCTAssertEqual(try meshDraft.request(modelPath: mesh.modelPath), mesh)
    }

    func testEmbeddingAndMeshUseSupportedV2Contracts() throws {
        let capabilities = try JSONDecoder().decode(TaskCapabilities.self, from: JSONSerialization.data(withJSONObject: Self.engineCapabilitiesFixture()))
        for (wireKind, modelType, parameters) in [
            ("embedding", ModelTaskType.embedding, ["input": JSONValue.array([.string("First text"), .string("Second text")])]),
            ("mesh_generation", ModelTaskType.meshGeneration, ["image_path": JSONValue.string("/Inputs/shape.png")]),
        ] {
            let kind = try JSONDecoder().decode(TaskKind.self, from: JSONEncoder().encode(wireKind))
            XCTAssertTrue(kind.isSupported, wireKind)
            XCTAssertEqual(kind.modelTaskType, modelType)
            let request = TaskRequest(kind: kind, modelPath: "/Models/local", parameters: parameters)
            XCTAssertEqual(request.schema, "task-request/2")
            XCTAssertNoThrow(try request.validate())
            XCTAssertNil(capabilities.unavailabilityReason(for: request))
            let record = try Self.taskRecordV2(id: "11111111-1111-4111-8111-111111111111", kind: wireKind,
                                              modelPath: request.modelPath,
                                              request: TaskArtifactReference(path: "/tasks/request.json", sha256: String(repeating: "a", count: 64), bytes: 1), input: nil)
            XCTAssertTrue(record.isSupported, wireKind)
        }
    }

    func testEmbeddingDraftPreservesBatchOrderAndValidatesEngineLimits() throws {
        var draft = EmbeddingTaskDraft()
        draft.inputs = [EmbeddingTextDraft(text: "First\nparagraph"), EmbeddingTextDraft(text: "Second text")]
        let request = try draft.request(modelPath: "/Models/embedding")
        XCTAssertEqual(request.parameters, ["input": .array([.string("First\nparagraph"), .string("Second text")])])
        draft.maxLength = "8192"
        XCTAssertEqual(try draft.request(modelPath: request.modelPath).parameters["max_length"], .number(8192))
        var restored = EmbeddingTaskDraft()
        try restored.load(request)
        XCTAssertEqual(restored.inputs.map(\.text), ["First\nparagraph", "Second text"])
        XCTAssertEqual(restored.maxLength, "")
        for inputs in [[], [EmbeddingTextDraft(text: " ")], Array(repeating: EmbeddingTextDraft(text: "text"), count: 129),
                       [EmbeddingTextDraft(text: String(repeating: "x", count: 32_769))]] {
            draft.inputs = inputs
            XCTAssertNotNil(draft.validationError)
            XCTAssertThrowsError(try draft.request(modelPath: request.modelPath))
        }
        draft.inputs = [EmbeddingTextDraft(text: "Valid")]
        for length in ["0", "8193", "1.5", "nan"] {
            draft.maxLength = length
            XCTAssertNotNil(draft.validationError)
        }
        for parameters: [String: JSONValue] in [
            ["input": .string("not a batch")], ["input": .array([.string("text")]), "max_length": .bool(true)],
            ["input": .array([.string("text")]), "unknown": .number(1)],
        ] {
            XCTAssertThrowsError(try TaskRequest(kind: .embedding, modelPath: request.modelPath, parameters: parameters).validate())
        }
    }

    func testMeshDraftOmitsDefaultsAndReusesRetainedImage() throws {
        var draft = MeshGenerationTaskDraft(imagePath: "/Inputs/object.png")
        let request = try draft.request(modelPath: "/Models/mesh")
        XCTAssertEqual(request.parameters, ["image_path": .string("/Inputs/object.png")])
        draft.steps = "20"; draft.seed = "42"; draft.resolution = "384"; draft.guidance = "6.5"; draft.maxFaces = "10000"
        let configured = try draft.request(modelPath: request.modelPath)
        XCTAssertEqual(configured.parameters, ["image_path": .string("/Inputs/object.png"), "steps": .number(20),
                                               "seed": .number(42), "resolution": .number(384), "guidance": .number(6.5), "max_faces": .number(10000)])
        var reused = MeshGenerationTaskDraft()
        try reused.load(configured, retainedImagePath: "/tasks/input.png")
        XCTAssertEqual(reused.imagePath, "/tasks/input.png")
        XCTAssertEqual(reused.resolution, "384", "Model-specific resolution choices belong to the engine.")
        for invalid in [MeshGenerationTaskDraft(imagePath: "relative.png"), MeshGenerationTaskDraft(imagePath: "/image.png", steps: "101"),
                        MeshGenerationTaskDraft(imagePath: "/image.png", seed: "-1"), MeshGenerationTaskDraft(imagePath: "/image.png", resolution: "0"),
                        MeshGenerationTaskDraft(imagePath: "/image.png", guidance: "nan"), MeshGenerationTaskDraft(imagePath: "/image.png", maxFaces: "999")] {
            XCTAssertNotNil(invalid.validationError)
            XCTAssertThrowsError(try invalid.request(modelPath: request.modelPath))
        }
    }

    func testEmbeddingResultRequiresFiniteRectangularVectorsAndMatchingDimensions() throws {
        let valid = JSONValue.object(["schema": .string("embed/1"), "dimensions": .number(2),
                                      "embeddings": .array([.array([.number(0.5), .number(-0.5)]), .array([.number(0), .number(1)])])])
        let result = try EmbeddingTaskResult(raw: valid)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.dimensions, 2)
        for replacement in [JSONValue.array([]), .array([.array([])]), .array([.array([.number(1)]), .array([.number(1), .number(2)])]),
                            .array([.array([.number(.infinity), .number(1)])]), .array([.array([.bool(true), .number(1)])])] {
            var fields = try XCTUnwrap(valid.objectValue)
            fields["embeddings"] = replacement
            XCTAssertThrowsError(try EmbeddingTaskResult(raw: .object(fields)))
        }
        var fields = try XCTUnwrap(valid.objectValue)
        fields["schema"] = .string("embed/9")
        XCTAssertThrowsError(try EmbeddingTaskResult(raw: .object(fields)))
        fields["schema"] = .string("embed/1"); fields["dimensions"] = .number(3)
        XCTAssertThrowsError(try EmbeddingTaskResult(raw: .object(fields)))
    }

    @MainActor
    func testEmbeddingHistoryReuseAndExportVerifyRecordedResults() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let model = Self.libraryModel(type: .embedding)
        let request = TaskRequest(kind: .embedding, modelPath: model.item.path, parameters: ["input": .array([.string("One"), .string("Two")])])
        let data = try JSONEncoder().encode(request)
        let requestURL = try fixture.write("request.json", data: data)
        let record = try Self.taskRecordV2(id: fixture.taskID, kind: "embedding", modelPath: model.item.path,
                                          request: fixture.reference(requestURL, data: data), input: nil)
        let payload = JSONValue.object(["schema": .string("embed/1"), "dimensions": .number(2),
                                        "embeddings": .array([.array([.number(1), .number(0)]), .array([.number(0), .number(1)])]),
                                        "model": .string(model.item.path), "input": request.parameters["input"]!])
        let resultData = try JSONEncoder().encode(payload)
        let resultURL = try fixture.write("result.json", data: resultData)
        let response = TaskResultResponse(task: record, artifact: fixture.reference(resultURL, data: resultData), inline: true, result: payload)
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record], resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)
        await coordinator.refreshRecent()
        await coordinator.inspect(id: record.id)
        XCTAssertNil(coordinator.readError)
        XCTAssertEqual(try EmbeddingTaskResult(raw: XCTUnwrap(coordinator.verifiedResult?.json)).count, 2)
        await coordinator.reuse(id: record.id, for: model)
        XCTAssertNil(coordinator.error)
        XCTAssertEqual(coordinator.embeddingDraft.inputs.map(\.text), ["One", "Two"])
        let submitted = await api.startEvidence()
        XCTAssertTrue(submitted.isEmpty)
        let destination = fixture.root.appendingPathComponent("exports/vectors.json")
        try await coordinator.export(id: record.id, to: destination)
        let exported = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: destination))
        XCTAssertEqual(exported.objectValue?["embeddings"], payload.objectValue?["embeddings"])
        XCTAssertNil(exported.objectValue?["model"])
        XCTAssertNil(exported.objectValue?["input"])
        try Data("changed".utf8).write(to: resultURL)
        let refused = fixture.root.appendingPathComponent("exports/changed.json")
        do { try await coordinator.export(id: record.id, to: refused); XCTFail("Changed vectors must not be exported") } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: refused.path))
    }

    @MainActor
    func testMeshHistoryVerifiesInputPreviewAndExportAndRefusesChangedOutput() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let model = Self.libraryModel(type: .meshGeneration)
        let request = TaskRequest(kind: .meshGeneration, modelPath: model.item.path, parameters: ["image_path": .string("/Inputs/removed.png")])
        let data = try JSONEncoder().encode(request)
        let requestURL = try fixture.write("request.json", data: data)
        let image = try Self.pngData()
        let inputURL = try fixture.write("input.png", data: image)
        let input = fixture.reference(inputURL, data: image)
        let record = try Self.taskRecordV2(id: fixture.taskID, kind: "mesh_generation", modelPath: model.item.path,
                                          request: fixture.reference(requestURL, data: data), input: input)
        let mesh = Self.meshGLB()
        let outputURL = try fixture.write("output.glb", data: mesh)
        let output = fixture.reference(outputURL, data: mesh)
        func value(_ reference: TaskArtifactReference) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(reference)) }
        let payload = JSONValue.object(["schema": .string("mesh/1"), "output_artifact": try value(output), "input_artifact": try value(input)])
        let resultData = try JSONEncoder().encode(payload)
        let resultURL = try fixture.write("result.json", data: resultData)
        let response = TaskResultResponse(task: record, artifact: fixture.reference(resultURL, data: resultData), inline: true, result: payload)
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record], resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)
        await coordinator.refreshRecent()
        await coordinator.inspect(id: record.id)
        XCTAssertNil(coordinator.readError)
        XCTAssertEqual(coordinator.verifiedInput?.reference, input)
        XCTAssertEqual(coordinator.verifiedOutput?.mesh?.positions.count, 3)
        XCTAssertEqual(coordinator.verifiedOutput?.mesh?.indices, [0, 1, 2])
        XCTAssertNil(coordinator.verifiedOutput?.data, "Preview keeps parsed geometry without retaining another GLB byte buffer.")
        let destination = fixture.root.appendingPathComponent("exports/shape.glb")
        try await coordinator.exportMesh(id: record.id, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), mesh)
        await coordinator.reuse(id: record.id, for: model)
        XCTAssertNil(coordinator.error)
        XCTAssertEqual(coordinator.meshGenerationDraft.imagePath, inputURL.path)
        try Data("changed".utf8).write(to: outputURL)
        let refused = fixture.root.appendingPathComponent("exports/changed.glb")
        do { try await coordinator.exportMesh(id: record.id, to: refused); XCTFail("Changed meshes must not be exported") } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: refused.path))
        let malformed = Data("not a GLB".utf8)
        let badURL = try fixture.write("bad.glb", data: malformed)
        do {
            _ = try await TaskArtifactVerifier.verifyMesh(reference: fixture.reference(badURL, data: malformed), taskID: fixture.taskID, root: fixture.root)
            XCTFail("A digest match alone must not authorize mesh preview")
        } catch { }
    }

    @MainActor
    func testEmbeddingAndMeshStartAndCancelUseOwnedTaskIDs() async throws {
        let capabilities = try JSONDecoder().decode(TaskCapabilities.self, from: JSONSerialization.data(withJSONObject: Self.engineCapabilitiesFixture()))
        for kind in [TaskKind.embedding, .meshGeneration] {
            let model = Self.libraryModel(type: try XCTUnwrap(kind.modelTaskType))
            let base = try Self.taskRecordV2(id: "11111111-1111-4111-8111-111111111111", kind: kind.wireValue,
                modelPath: model.item.path, request: TaskArtifactReference(path: "/tasks/request.json", sha256: String(repeating: "a", count: 64), bytes: 1), input: nil)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? [String: Any])
            fields["state"] = "running"
            let record = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: fields))
            let api = FakeInferenceTaskAPI(record: record, capabilities: capabilities)
            let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
            coordinator.embeddingDraft.inputs = [EmbeddingTextDraft(text: "Embed this")]
            coordinator.meshGenerationDraft.imagePath = "/Inputs/object.png"
            await coordinator.start(kind: kind, model: model)
            XCTAssertNil(coordinator.error)
            XCTAssertEqual(coordinator.selectedTask?.id, record.id)
            XCTAssertTrue(coordinator.activeModelPaths.contains(model.item.path))
            let requests = await api.startEvidence()
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(requests.first?.kind, kind)
            XCTAssertEqual(requests.first?.schema, "task-request/2")
            await coordinator.cancel(id: record.id)
            let cancelled = await api.cancelledIDs()
            XCTAssertEqual(cancelled, [record.id])
        }
    }

    func testLargeMeshExportsWithoutRetainingPreviewBytesOrGeometry() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        var bytes = Self.meshGLB()
        let size = 100_000_004
        let jsonSize = bytes.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self))) }
        func replaceWord(at offset: Int, with value: Int) {
            var word = UInt32(value).littleEndian
            withUnsafeBytes(of: &word) { bytes.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        replaceWord(at: 8, with: size)
        replaceWord(at: 20 + jsonSize, with: size - 28 - jsonSize)
        let source = try fixture.write("output.glb", data: bytes)
        let file = try FileHandle(forWritingTo: source)
        try file.truncate(atOffset: UInt64(size))
        try file.close()
        func digest(_ url: URL) throws -> String {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256()
            while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
            return Data(hash.finalize()).map { String(format: "%02x", $0) }.joined()
        }
        let reference = TaskArtifactReference(path: source.path, sha256: try digest(source), bytes: size)
        let verified = try await TaskArtifactVerifier.verifyMesh(reference: reference, taskID: fixture.taskID, root: fixture.root)
        XCTAssertNil(verified.mesh)
        XCTAssertNil(verified.data)
        let destination = fixture.root.appendingPathComponent("exports/large.glb")
        try await TaskArtifactVerifier.exportMesh(reference: reference, taskID: fixture.taskID, root: fixture.root, to: destination)
        XCTAssertEqual(try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize, size)
        XCTAssertEqual(try digest(destination), reference.sha256)
    }

    private static func meshGLB() -> Data {
        let document = """
        {"asset":{"version":"2.0"},"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":12}],"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"},{"bufferView":1,"componentType":5125,"count":3,"type":"SCALAR"}]}
        """
        var json = Data(document.utf8)
        while json.count % 4 != 0 { json.append(0x20) }
        var binary = Data()
        for value: Float in [0, 0, 0, 1, 0, 0, 0, 1, 0] {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { binary.append(contentsOf: $0) }
        }
        for value: UInt32 in [0, 1, 2] {
            var bits = value.littleEndian
            withUnsafeBytes(of: &bits) { binary.append(contentsOf: $0) }
        }
        var data = Data()
        func append(_ word: UInt32) { var little = word.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        append(0x46546C67); append(2); append(UInt32(28 + json.count + binary.count))
        append(UInt32(json.count)); append(0x4E4F534A); data.append(json)
        append(UInt32(binary.count)); append(0x004E4942); data.append(binary)
        return data
    }

    func testOptInRealEngineMediaTaskAcceptance() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let kindValue = environment["MLX_WORKBENCH_TASK_ACCEPTANCE_KIND"],
              let modelPath = environment["MLX_WORKBENCH_TASK_ACCEPTANCE_MODEL"],
              let agentPath = environment["MLX_WORKBENCH_TASK_ACCEPTANCE_AGENT"],
              let evidenceValue = environment["MLX_WORKBENCH_TASK_ACCEPTANCE_EVIDENCE_ROOT"] else {
            throw XCTSkip("Set task kind, absolute model and engine paths, and an isolated evidence root to run local inference.")
        }
        let evidenceRoot = URL(fileURLWithPath: evidenceValue, isDirectory: true)
        guard evidenceRoot.path.hasPrefix("/"), modelPath.hasPrefix("/"), agentPath.hasPrefix("/") else {
            throw XCTSkip("Task acceptance paths must be explicit absolute paths.")
        }
        let kind: TaskKind
        let request: TaskRequest
        var ownedInput: URL?
        var suppliedInputDigest: String?
        switch kindValue {
        case "classification":
            kind = .classification
            request = TaskRequest(kind: kind, modelPath: modelPath, parameters: [
                "state": .string("A customer requests a refund for a duplicate monthly charge."),
                "questions": .object(["route": .object(["type": .string("choice"), "instructions": .string("Route the support request to the correct team."), "criteria": .array([.string("billing"), .string("other")])])]),
            ])
        case "music_generation":
            kind = .musicGeneration
            request = TaskRequest(kind: kind, modelPath: modelPath, parameters: ["caption": .string("A short quiet piano instrumental")])
        case "transcribe":
            kind = .transcribe
            guard let inputValue = environment["MLX_WORKBENCH_TASK_ACCEPTANCE_INPUT"] else {
                throw XCTSkip("Transcription acceptance requires an explicit absolute audio input path.")
            }
            let source = URL(fileURLWithPath: inputValue)
            let sourceValues = try source.resourceValues(forKeys: [.isRegularFileKey])
            guard source.path.hasPrefix("/"), sourceValues.isRegularFile == true else {
                throw XCTSkip("Transcription input must be an explicit absolute regular file.")
            }
            try FileManager.default.createDirectory(at: evidenceRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try Data(contentsOf: source)
            suppliedInputDigest = Self.sha256(data)
            let owned = evidenceRoot.appendingPathComponent("submitted-input.wav")
            try data.write(to: owned, options: .atomic)
            ownedInput = owned
            request = TaskRequest(kind: kind, modelPath: modelPath, parameters: ["audio_path": .string(owned.path)])
        case "speak":
            kind = .speak
            request = TaskRequest(kind: kind, modelPath: modelPath, parameters: ["text": .string("This is a short speech acceptance check.")])
        case "image_generation":
            kind = .imageGeneration
            request = TaskRequest(kind: kind, modelPath: modelPath, parameters: [
                "prompt": .string("A red ceramic cup on a plain white table"),
                "width": .number(512), "height": .number(512), "steps": .number(20), "seed": .number(42),
            ])
        case "image_understanding":
            kind = .imageUnderstanding
            guard let inputValue = environment["MLX_WORKBENCH_TASK_ACCEPTANCE_INPUT"] else {
                throw XCTSkip("Image understanding acceptance requires an explicit absolute PNG input path.")
            }
            let source = URL(fileURLWithPath: inputValue)
            let sourceValues = try source.resourceValues(forKeys: [.isRegularFileKey])
            guard source.path.hasPrefix("/"), source.pathExtension.lowercased() == "png", sourceValues.isRegularFile == true,
                  CGImageSourceCreateWithURL(source as CFURL, nil) != nil else {
                throw XCTSkip("Image understanding input must be an explicit absolute regular PNG file.")
            }
            try FileManager.default.createDirectory(at: evidenceRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try Data(contentsOf: source)
            suppliedInputDigest = Self.sha256(data)
            let owned = evidenceRoot.appendingPathComponent("submitted-input.png")
            try data.write(to: owned, options: .atomic)
            ownedInput = owned
            request = TaskRequest(kind: kind, modelPath: modelPath, parameters: [
                "image_path": .string(owned.path),
                "prompt": .string("Describe the main subject and its visible colors."),
            ])
        case "video_understanding":
            kind = .videoUnderstanding
            guard let inputValue = environment["MLX_WORKBENCH_TASK_ACCEPTANCE_INPUT"] else {
                throw XCTSkip("Video understanding acceptance requires an explicit absolute MP4 input path.")
            }
            let source = URL(fileURLWithPath: inputValue)
            let sourceValues = try source.resourceValues(forKeys: [.isRegularFileKey])
            guard source.path.hasPrefix("/"), source.pathExtension.lowercased() == "mp4", sourceValues.isRegularFile == true else {
                throw XCTSkip("Video understanding input must be an explicit absolute regular MP4 file.")
            }
            let sourceAsset = AVURLAsset(url: source)
            let sourceDuration = try await sourceAsset.load(.duration).seconds
            let sourceTracks = try await sourceAsset.loadTracks(withMediaType: .video)
            guard sourceDuration.isFinite, sourceDuration > 0, !sourceTracks.isEmpty else {
                throw XCTSkip("Video understanding input must contain a playable video track.")
            }
            try FileManager.default.createDirectory(at: evidenceRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try Data(contentsOf: source)
            suppliedInputDigest = Self.sha256(data)
            let owned = evidenceRoot.appendingPathComponent("submitted-input.mp4")
            try data.write(to: owned, options: .atomic)
            ownedInput = owned
            request = TaskRequest(kind: kind, modelPath: modelPath, parameters: [
                "video_path": .string(owned.path), "prompt": .string("Describe the visible motion."),
                "fps": .number(1), "temperature": .number(0), "max_tokens": .number(128), "max_pixels": .number(65_536),
            ])
        case "video_generation":
            kind = .videoGeneration
            request = TaskRequest(kind: kind, modelPath: modelPath, parameters: [
                "prompt": .string("A red balloon drifts slowly over a green field"),
                "width": .number(256), "height": .number(256), "frames": .number(17),
                "fps": .number(8), "steps": .number(8), "seed": .number(42),
            ])
        default:
            throw XCTSkip("Unsupported media task acceptance kind.")
        }
        let stateRoot = evidenceRoot.appendingPathComponent("task-state", isDirectory: true)
        try FileManager.default.createDirectory(at: evidenceRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agentPath, taskStateDirectory: stateRoot)
        let started = try await api.taskStart(request)
        XCTAssertEqual(started.kind, kind)
        let submittedInputPath = ownedInput?.path
        if let ownedInput {
            XCTAssertEqual(started.inputArtifact?.sha256, suppliedInputDigest,
                           "The task must retain the explicitly copied source before returning its ID.")
            XCTAssertNotEqual(started.inputArtifact?.path, ownedInput.path)
            try FileManager.default.removeItem(at: ownedInput)
            XCTAssertFalse(FileManager.default.fileExists(atPath: ownedInput.path), "The engine must retain its accepted input before Start returns.")
        }
        var receipt = TaskAcceptanceReceipt(kind: kindValue, modelPath: modelPath, agentPath: agentPath,
                                            taskID: started.id, state: started.state.wireValue,
                                            identity: started.identity, requestArtifact: started.request,
                                            resultArtifact: started.result, resultDigest: nil,
                                            outputArtifact: nil, outputDigest: nil, inputArtifact: started.inputArtifact,
                                            inputDigest: started.inputArtifact?.sha256, suppliedInputDigest: suppliedInputDigest,
                                            submittedInputPath: submittedInputPath, transcript: nil, audioMetadata: nil, terminal: false)
        try Self.write(receipt, to: evidenceRoot.appendingPathComponent("receipt-\(started.id).json"))
        let deadline = Date().addingTimeInterval(20 * 60)
        var current = started
        while current.state.isActive && Date() < deadline {
            try await Task.sleep(for: .seconds(2))
            current = try await api.taskStatus(id: started.id)
            receipt.state = current.state.wireValue
            receipt.identity = current.identity
            receipt.resultArtifact = current.result
            try Self.write(receipt, to: evidenceRoot.appendingPathComponent("receipt-\(started.id).json"))
        }
        if current.state.isActive {
            receipt.pendingFailure = "Task exceeded the 20-minute acceptance deadline; cancellation was requested and must settle before state cleanup."
            do {
                current = try await api.taskCancel(id: started.id)
                receipt.state = current.state.wireValue
                try Self.write(receipt, to: evidenceRoot.appendingPathComponent("receipt-\(started.id).json"))
            } catch {
                receipt.pendingFailure = "Task exceeded the deadline and cancellation could not settle: \(error.localizedDescription)"
                try Self.write(receipt, to: evidenceRoot.appendingPathComponent("receipt-\(started.id).json"))
                XCTFail(receipt.pendingFailure ?? "Cancellation did not settle")
                return
            }
            let cancelDeadline = Date().addingTimeInterval(60)
            while current.state.isActive && Date() < cancelDeadline {
                try await Task.sleep(for: .seconds(2))
                do { current = try await api.taskStatus(id: started.id) }
                catch {
                    receipt.pendingFailure = "Cancellation was requested but terminal status remains unknown: \(error.localizedDescription)"
                    try Self.write(receipt, to: evidenceRoot.appendingPathComponent("receipt-\(started.id).json"))
                    XCTFail(receipt.pendingFailure ?? "Cancellation status is unknown")
                    return
                }
                receipt.state = current.state.wireValue
                receipt.identity = current.identity
                receipt.resultArtifact = current.result
                try Self.write(receipt, to: evidenceRoot.appendingPathComponent("receipt-\(started.id).json"))
            }
            guard !current.state.isActive else {
                receipt.pendingFailure = "Cancellation was requested, but the engine still reports an active task. State was retained."
                try Self.write(receipt, to: evidenceRoot.appendingPathComponent("receipt-\(started.id).json"))
                XCTFail(receipt.pendingFailure ?? "Task cancellation remains active")
                return
            }
        }
        XCTAssertFalse(current.state.isActive, "Task \(started.id) did not reach a terminal state")
        XCTAssertEqual(current.state, .succeeded, current.error?.message ?? "Task failed without an engine error detail")
        let verifiedModel = try await api.taskVerifyModel(id: started.id)
        XCTAssertTrue(verifiedModel.matches)
        XCTAssertEqual(verifiedModel.modelPath, modelPath)

        let savedResult = try await api.taskResult(id: started.id)
        let verifiedJSON = try await TaskArtifactVerifier.verify(reference: savedResult.artifact, taskID: started.id, root: stateRoot)
        XCTAssertNotNil(verifiedJSON.json)
        receipt.resultArtifact = savedResult.artifact
        receipt.resultDigest = savedResult.artifact.sha256
        if kind == .transcribe {
            let text = try XCTUnwrap(savedResult.result?.objectValue?["text"]?.stringValue)
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let returned = try XCTUnwrap(savedResult.result?.objectValue?["input_artifact"])
            let returnedReference = try JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(returned))
            XCTAssertEqual(returnedReference, started.inputArtifact)
            let retained = try XCTUnwrap(started.inputArtifact)
            let verifiedInput = try await TaskArtifactVerifier.verify(reference: retained, taskID: started.id, root: stateRoot)
            XCTAssertEqual(verifiedInput.reference.sha256, retained.sha256)
            receipt.inputArtifact = retained
            receipt.inputDigest = retained.sha256
            receipt.transcript = text
        } else if kind == .musicGeneration || kind == .speak {
            let output = try XCTUnwrap(savedResult.result?.objectValue?["output_artifact"])
            let reference = try JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(output))
            let verifiedAudio = try await TaskArtifactVerifier.verify(reference: reference, taskID: started.id, root: stateRoot)
            XCTAssertEqual(verifiedAudio.url.pathExtension.lowercased(), "wav")
            let audioFile = try AVAudioFile(forReading: verifiedAudio.url)
            XCTAssertGreaterThan(audioFile.length, 0)
            XCTAssertGreaterThan(audioFile.processingFormat.sampleRate, 0)
            XCTAssertGreaterThan(audioFile.processingFormat.channelCount, 0)
            receipt.outputArtifact = reference
            receipt.outputDigest = reference.sha256
            receipt.audioMetadata = ["frames": Int(audioFile.length), "sample_rate": Int(audioFile.processingFormat.sampleRate), "channels": Int(audioFile.processingFormat.channelCount)]
        } else if kind == .imageUnderstanding {
            let text = try XCTUnwrap(savedResult.result?.objectValue?["text"]?.stringValue)
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let returned = try XCTUnwrap(savedResult.result?.objectValue?["input_artifact"])
            let returnedReference = try JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(returned))
            XCTAssertEqual(returnedReference, started.inputArtifact)
            let retained = try XCTUnwrap(started.inputArtifact)
            let verifiedInput = try await TaskArtifactVerifier.verifyPNG(reference: retained, taskID: started.id, root: stateRoot)
            XCTAssertEqual(verifiedInput.reference.sha256, suppliedInputDigest)
            receipt.inputArtifact = retained
            receipt.inputDigest = retained.sha256
            receipt.transcript = text
        } else if kind == .imageGeneration {
            let output = try XCTUnwrap(savedResult.result?.objectValue?["output_artifact"])
            let reference = try JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(output))
            let verifiedImage = try await TaskArtifactVerifier.verifyPNG(reference: reference, taskID: started.id, root: stateRoot)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(verifiedImage.url as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, 512)
            XCTAssertEqual(image.height, 512)
            receipt.outputArtifact = reference
            receipt.outputDigest = reference.sha256
            receipt.imageMetadata = ["width": image.width, "height": image.height]
        } else if kind == .videoUnderstanding {
            let text = try XCTUnwrap(savedResult.result?.objectValue?["text"]?.stringValue)
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let returned = try XCTUnwrap(savedResult.result?.objectValue?["input_artifact"])
            let returnedReference = try JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(returned))
            XCTAssertEqual(returnedReference, started.inputArtifact)
            let retained = try XCTUnwrap(started.inputArtifact)
            let verifiedInput = try await TaskArtifactVerifier.verifyVideo(reference: retained, taskID: started.id, root: stateRoot)
            XCTAssertEqual(verifiedInput.reference.sha256, suppliedInputDigest)
            receipt.inputArtifact = retained
            receipt.inputDigest = retained.sha256
            receipt.transcript = text
        } else if kind == .videoGeneration {
            let output = try XCTUnwrap(savedResult.result?.objectValue?["output_artifact"])
            let reference = try JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(output))
            let verifiedVideo = try await TaskArtifactVerifier.verifyVideo(reference: reference, taskID: started.id, root: stateRoot)
            let asset = AVURLAsset(url: verifiedVideo.url)
            let duration = try await asset.load(.duration).seconds
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let size = try await track.load(.naturalSize)
            XCTAssertGreaterThan(duration, 0)
            XCTAssertGreaterThan(size.width, 0)
            XCTAssertGreaterThan(size.height, 0)
            receipt.outputArtifact = reference
            receipt.outputDigest = reference.sha256
            receipt.videoMetadata = ["duration_seconds": duration, "width": Double(size.width), "height": Double(size.height)]
        } else if kind == .classification {
            let answer = try XCTUnwrap(savedResult.result?.objectValue?["answers"]?.objectValue?["route"]?.objectValue?["choice"]?.stringValue)
            XCTAssertEqual(answer, "billing")
        }
        receipt.state = current.state.wireValue
        receipt.identity = current.identity
        receipt.terminal = !current.state.isActive
        try Self.write(receipt, to: evidenceRoot.appendingPathComponent("receipt-\(started.id).json"))
    }

    private static func write(_ receipt: TaskAcceptanceReceipt, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(receipt).write(to: url, options: .atomic)
    }

    private static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func testVersionedTaskContractsDecodeAndPreserveUnsupportedValues() throws {
        let decoder = JSONDecoder()
        let capabilities = try decoder.decode(TaskCapabilities.self, from: Data(#"{"schema":"task-capabilities/1","request_schema":"task-request/1","run_schema":"task-run/1","tasks":[{"kind":"classification","result_schema":"decide/1","cancellation":true,"requires_local_model":true}]}"#.utf8))
        XCTAssertTrue(capabilities.isSupported)
        XCTAssertEqual(capabilities.tasks.first?.kind, .classification)

        let request = try decoder.decode(TaskRequest.self, from: Data(#"{"schema":"task-request/1","kind":"music_generation","model_path":"/Models/music","parameters":{"caption":"quiet piano","future_setting":{"x":1}}}"#.utf8))
        XCTAssertTrue(request.isSupported)
        XCTAssertEqual(request.kind, .musicGeneration)
        XCTAssertEqual(request.parameters["future_setting"], .object(["x": .number(1)]))

        let unsupported = try decoder.decode(TaskRequest.self, from: Data(#"{"schema":"task-request/9","kind":"future_task","model_path":"/Models/future","parameters":{}}"#.utf8))
        XCTAssertFalse(unsupported.isSupported)
        XCTAssertEqual(unsupported.kind, .unsupported("future_task"))

        let record = try decoder.decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        XCTAssertTrue(record.isSupported)
        XCTAssertEqual(record.id, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(record.state, .starting)

        let unknownRecord = Self.publicSummary
            .replacingOccurrences(of: "\"state\":\"starting\"", with: "\"state\":\"paused\"")
            .replacingOccurrences(of: "\"kind\":\"classification\"", with: "\"kind\":\"future_task\"")
        let decodedUnknown = try decoder.decode(TaskRecord.self, from: Data(unknownRecord.utf8))
        XCTAssertFalse(decodedUnknown.isSupported)
        XCTAssertEqual(decodedUnknown.state, .unsupported("paused"))
        XCTAssertEqual(decodedUnknown.kind, .unsupported("future_task"))

        let result = try decoder.decode(TaskResultResponse.self, from: Data(#"{"task":\#(Self.publicSummary),"artifact":{"path":"/tasks/artifacts/11111111-1111-4111-8111-111111111111/result.json","sha256":"\#(String(repeating: "a", count: 64))","bytes":9},"inline":true,"result":{"answers":{"future":{"type":"new","future_metric":2}}}}"#.utf8))
        XCTAssertTrue(result.inline)
        XCTAssertEqual(result.result?.objectValue?["answers"]?.objectValue?["future"]?.objectValue?["future_metric"], .number(2))
    }

    func testSpeechTaskCapabilitiesAndRequestsUsePerKindV2Schemas() throws {
        let json = #"{"schema":"task-capabilities/1","request_schema":"task-request/1","run_schema":"task-run/1","tasks":[{"kind":"classification","result_schema":"decide/1","cancellation":true,"requires_local_model":true},{"kind":"transcribe","result_schema":"transcribe/1","cancellation":true,"requires_local_model":true,"request_schema":"task-request/2","run_schema":"task-run/2"},{"kind":"speak","result_schema":"speak/1","cancellation":true,"requires_local_model":true,"request_schema":"task-request/2","run_schema":"task-run/2"}]}"#
        let capabilities = try JSONDecoder().decode(TaskCapabilities.self, from: Data(json.utf8))
        XCTAssertTrue(capabilities.isSupported)
        XCTAssertEqual(capabilities.requestSchema(for: .classification), "task-request/1")
        XCTAssertEqual(capabilities.runSchema(for: .classification), "task-run/1")
        XCTAssertEqual(capabilities.requestSchema(for: .transcribe), "task-request/2")
        XCTAssertEqual(capabilities.runSchema(for: .speak), "task-run/2")

        let transcribe = TaskRequest(kind: .transcribe, modelPath: "/Models/whisper", parameters: ["audio_path": .string("/tmp/input.wav")])
        XCTAssertEqual(transcribe.schema, "task-request/2")
        XCTAssertNoThrow(try transcribe.validate())
        let encodedTranscribe = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(transcribe)) as? [String: Any])
        let transcribeParameters = try XCTUnwrap(encodedTranscribe["parameters"] as? [String: Any])
        XCTAssertEqual(transcribeParameters["audio_path"] as? String, "/tmp/input.wav")
        XCTAssertNil(transcribeParameters["language"])

        let speak = TaskRequest(kind: .speak, modelPath: "/Models/tts", parameters: ["text": .string("A short test.")])
        XCTAssertEqual(speak.schema, "task-request/2")
        XCTAssertNoThrow(try speak.validate())
        let encodedSpeak = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(speak)) as? [String: Any])
        let speakParameters = try XCTUnwrap(encodedSpeak["parameters"] as? [String: Any])
        XCTAssertEqual(speakParameters["text"] as? String, "A short test.")
        XCTAssertNil(speakParameters["voice"])
        XCTAssertNil(speakParameters["speed"])
        XCTAssertNil(speakParameters["lang_code"])
    }

    func testImageTaskCapabilitiesAndRequestsUsePerKindV2Schemas() throws {
        let json = #"{"schema":"task-capabilities/1","request_schema":"task-request/1","run_schema":"task-run/1","tasks":[{"kind":"classification","result_schema":"decide/1","cancellation":true,"requires_local_model":true},{"kind":"image_generation","result_schema":"generate/1","cancellation":true,"requires_local_model":true,"request_schema":"task-request/2","run_schema":"task-run/2"},{"kind":"image_understanding","result_schema":"describe/1","cancellation":true,"requires_local_model":true,"request_schema":"task-request/2","run_schema":"task-run/2"}]}"#
        let capabilities = try JSONDecoder().decode(TaskCapabilities.self, from: Data(json.utf8))
        let generation = TaskKind.imageGeneration
        let understanding = TaskKind.imageUnderstanding
        XCTAssertEqual(capabilities.requestSchema(for: generation), "task-request/2")
        XCTAssertEqual(capabilities.runSchema(for: generation), "task-run/2")
        XCTAssertEqual(capabilities.requestSchema(for: understanding), "task-request/2")
        XCTAssertEqual(capabilities.runSchema(for: understanding), "task-run/2")

        let generate = try JSONDecoder().decode(TaskRequest.self, from: Data(#"{"schema":"task-request/2","kind":"image_generation","model_path":"/Models/qwen-image","parameters":{"prompt":"A red kite above a green field"}}"#.utf8))
        XCTAssertTrue(generate.isSupported)
        XCTAssertNoThrow(try generate.validate())
        XCTAssertEqual(generate.parameters, ["prompt": .string("A red kite above a green field")])

        let understand = try JSONDecoder().decode(TaskRequest.self, from: Data(#"{"schema":"task-request/2","kind":"image_understanding","model_path":"/Models/qwen-vl","parameters":{"image_path":"/Images/chart.png","prompt":"Read the chart title and values."}}"#.utf8))
        XCTAssertTrue(understand.isSupported)
        XCTAssertNoThrow(try understand.validate())
        XCTAssertEqual(Set(understand.parameters.keys), ["image_path", "prompt"])

        let invalid = try JSONDecoder().decode(TaskRequest.self, from: Data(#"{"schema":"task-request/2","kind":"image_understanding","model_path":"/Models/qwen-vl","parameters":{"image_path":"relative.png","prompt":"Describe it.","fps":1}}"#.utf8))
        XCTAssertThrowsError(try invalid.validate())
    }

    func testVideoTaskCapabilitiesAndRequestsUsePerKindV2Schemas() throws {
        let json = #"{"schema":"task-capabilities/1","request_schema":"task-request/1","run_schema":"task-run/1","tasks":[{"kind":"classification","result_schema":"decide/1","cancellation":true,"requires_local_model":true},{"kind":"video_understanding","result_schema":"describe/1","cancellation":true,"requires_local_model":true,"request_schema":"task-request/2","run_schema":"task-run/2"},{"kind":"video_generation","result_schema":"video/1","cancellation":true,"requires_local_model":true,"request_schema":"task-request/2","run_schema":"task-run/2"}]}"#
        let capabilities = try JSONDecoder().decode(TaskCapabilities.self, from: Data(json.utf8))
        XCTAssertTrue(capabilities.isSupported)
        XCTAssertEqual(capabilities.requestSchema(for: .classification), "task-request/1")
        XCTAssertEqual(capabilities.runSchema(for: .classification), "task-run/1")
        XCTAssertEqual(capabilities.requestSchema(for: .videoUnderstanding), "task-request/2")
        XCTAssertEqual(capabilities.runSchema(for: .videoGeneration), "task-run/2")
        let requestArtifact = TaskArtifactReference(path: "/tasks/artifacts/11111111-1111-4111-8111-111111111111/request.json",
                                                   sha256: String(repeating: "a", count: 64), bytes: 100)
        for kind in ["video_understanding", "video_generation"] {
            let record = try Self.taskRecordV2(id: "11111111-1111-4111-8111-111111111111", kind: kind,
                                               modelPath: "/Models/video", request: requestArtifact, input: nil)
            XCTAssertTrue(record.isSupported, "A valid task-run/2 \(kind) record must be supported by the native client.")
        }
        let v1VideoRecord = try Self.taskRecord(id: "11111111-1111-4111-8111-111111111112", kind: "video_generation",
                                                state: "succeeded", modelPath: "/Models/video", request: requestArtifact)
        XCTAssertFalse(v1VideoRecord.isSupported, "Video task kinds require task-run/2.")
        let unknownVideoRecord = try Self.taskRecordV2(id: "11111111-1111-4111-8111-111111111113", kind: "future_task",
                                                       modelPath: "/Models/video", request: requestArtifact, input: nil)
        XCTAssertFalse(unknownVideoRecord.isSupported, "Unknown kinds remain unsupported under task-run/2.")

        let understanding = VideoUnderstandingTaskDraft(videoPath: "/tmp/input.mp4", prompt: "Summarize the action.")
        let understandingRequest = try understanding.request(modelPath: "/Models/vlm")
        XCTAssertEqual(understandingRequest.schema, "task-request/2")
        XCTAssertNoThrow(try understandingRequest.validate())
        XCTAssertEqual(understandingRequest.parameters, ["video_path": .string("/tmp/input.mp4"), "prompt": .string("Summarize the action.")])
        var advanced = VideoUnderstandingTaskDraft(videoPath: "/tmp/input.mp4", prompt: "Summarize the action.", fps: "2.5", temperature: "0.25", maxTokens: "384", maxPixels: "640000")
        let advancedRequest = try advanced.request(modelPath: "/Models/vlm")
        XCTAssertEqual(advancedRequest.parameters["fps"], .number(2.5))
        XCTAssertEqual(advancedRequest.parameters["temperature"], .number(0.25))
        XCTAssertEqual(advancedRequest.parameters["max_tokens"], .number(384))
        XCTAssertEqual(advancedRequest.parameters["max_pixels"], .number(640000))
        try advanced.load(advancedRequest, retainedVideoPath: "/tasks/artifacts/11111111-1111-4111-8111-111111111111/input.mp4")
        XCTAssertEqual(advanced.videoPath, "/tasks/artifacts/11111111-1111-4111-8111-111111111111/input.mp4")
        XCTAssertEqual(advanced.prompt, "Summarize the action.")

        let generation = VideoGenerationTaskDraft(prompt: "A red kite flying over a beach")
        let generationRequest = try generation.request(modelPath: "/Models/video")
        XCTAssertEqual(generationRequest.schema, "task-request/2")
        XCTAssertNoThrow(try generationRequest.validate())
        XCTAssertEqual(generationRequest.parameters, ["prompt": .string("A red kite flying over a beach")])
        let customized = VideoGenerationTaskDraft(prompt: "A red kite flying over a beach", width: "416", height: "240", frames: "17", fps: "16", steps: "30", seed: "42")
        let customizedRequest = try customized.request(modelPath: "/Models/video")
        XCTAssertEqual(customizedRequest.parameters["width"], .number(416))
        XCTAssertEqual(customizedRequest.parameters["height"], .number(240))
        XCTAssertEqual(customizedRequest.parameters["frames"], .number(17))
        XCTAssertEqual(customizedRequest.parameters["fps"], .number(16))
        XCTAssertEqual(customizedRequest.parameters["steps"], .number(30))
        XCTAssertEqual(customizedRequest.parameters["seed"], .number(42))
    }

    func testConditionedMeshRecordIsSupported() throws {
        let id = "11111111-1111-4111-8111-111111111131"
        let request = TaskArtifactReference(path: "/tasks/artifacts/\(id)/request.json", sha256: String(repeating: "a", count: 64), bytes: 100)
        func reference(_ name: String) -> [String: Any] {
            ["path": "/tasks/artifacts/\(id)/\(name)", "sha256": String(repeating: "b", count: 64), "bytes": 32]
        }
        let named: [String: Any] = ["image_path": reference("input-0.png"),
                                    "views": [reference("input-1.png"), reference("input-2.png")],
                                    "guide": reference("input-3.glb")]
        let record = try Self.taskRecordV3(id: id, kind: "mesh_generation", modelPath: "/Models/mesh", request: request, inputs: named)
        XCTAssertEqual(record.schema, "task-run/3")
        XCTAssertTrue(record.isSupported)
        XCTAssertEqual(record.inputArtifacts?.summary, "input image, 2 view images, guide mesh")
        var withoutImage = named
        withoutImage.removeValue(forKey: "image_path")
        XCTAssertFalse(try Self.taskRecordV3(id: id, kind: "mesh_generation", modelPath: "/Models/mesh", request: request, inputs: withoutImage).isSupported)
        XCTAssertFalse(try Self.taskRecordV3(id: id, kind: "video_generation", modelPath: "/Models/mesh", request: request, inputs: named).isSupported)
    }

    func testConditionedVideoRecordIsSupported() throws {
        let id = "11111111-1111-4111-8111-111111111141"
        let request = TaskArtifactReference(path: "/tasks/artifacts/\(id)/request.json", sha256: String(repeating: "a", count: 64), bytes: 100)
        func reference(_ name: String) -> [String: Any] {
            ["path": "/tasks/artifacts/\(id)/\(name)", "sha256": String(repeating: "b", count: 64), "bytes": 32]
        }
        let named: [String: Any] = ["image": reference("input-0.png"), "audio": reference("input-1.wav")]
        let record = try Self.taskRecordV3(id: id, kind: "video_generation", modelPath: "/Models/video", request: request, inputs: named)
        XCTAssertEqual(record.schema, "task-run/3")
        XCTAssertTrue(record.isSupported)
        XCTAssertEqual(record.inputArtifacts?.summary, "image, audio")
        XCTAssertFalse(try Self.taskRecordV3(id: id, kind: "mesh_generation", modelPath: "/Models/video", request: request, inputs: named).isSupported)
        XCTAssertFalse(try Self.taskRecordV3(id: id, kind: "image_generation", modelPath: "/Models/video", request: request, inputs: named).isSupported)
    }

    @MainActor
    func testConditionedMeshHistoryOpensWithNamedInputsAndRefusesReuse() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let model = Self.libraryModel(type: .meshGeneration)
        let requestData = try JSONSerialization.data(withJSONObject: [
            "schema": "task-request/2", "kind": "mesh_generation", "model_path": model.item.path,
            "parameters": ["image_path": "/Inputs/front.png", "views": ["/Inputs/side.png"], "guide": "/Inputs/guide.glb"],
        ] as [String: Any])
        let requestURL = try fixture.write("request.json", data: requestData)
        let image = try Self.pngData()
        let mesh = Self.meshGLB()
        let front = fixture.reference(try fixture.write("input-0.png", data: image), data: image)
        let side = fixture.reference(try fixture.write("input-1.png", data: image), data: image)
        let guide = fixture.reference(try fixture.write("input-2.glb", data: mesh), data: mesh)
        let output = fixture.reference(try fixture.write("output.glb", data: mesh), data: mesh)
        func object(_ reference: TaskArtifactReference) -> [String: Any] {
            ["path": reference.path, "sha256": reference.sha256, "bytes": reference.bytes]
        }
        let named: [String: Any] = ["image_path": object(front), "views": [object(side)], "guide": object(guide)]
        let record = try Self.taskRecordV3(id: fixture.taskID, kind: "mesh_generation", modelPath: model.item.path,
                                          request: fixture.reference(requestURL, data: requestData), inputs: named)
        func response(named: [String: Any], file: String) throws -> TaskResultResponse {
            let payload = try JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: [
                "schema": "mesh/1", "output_artifact": object(output), "input_artifacts": named,
            ] as [String: Any]))
            let data = try JSONEncoder().encode(payload)
            return TaskResultResponse(task: record, artifact: fixture.reference(try fixture.write(file, data: data), data: data), inline: true, result: payload)
        }
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record],
                                       resultResponse: try response(named: named, file: "result.json"))
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)
        await coordinator.refreshRecent()
        await coordinator.inspect(id: record.id)
        XCTAssertNil(coordinator.readError)
        XCTAssertEqual(coordinator.verifiedInput?.reference, front)
        XCTAssertEqual(coordinator.verifiedOutput?.mesh?.indices, [0, 1, 2])
        await coordinator.reuse(id: record.id, for: model)
        XCTAssertEqual(coordinator.error, "Reuse is unavailable for tasks with conditioning inputs. The saved result remains available.")
        XCTAssertEqual(coordinator.meshGenerationDraft.imagePath, "")

        var changed = named
        changed.removeValue(forKey: "guide")
        let tampered = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record],
                                            resultResponse: try response(named: changed, file: "changed.json"))
        let refusing = InferenceTaskCoordinator(api: tampered, artifactRoot: fixture.root)
        await refusing.inspect(id: record.id)
        XCTAssertNotNil(refusing.readError, "A result naming other inputs than its record must not open")
        XCTAssertNil(refusing.verifiedOutput)
    }

    @MainActor
    func testCoordinatorAcceptsV2VideoTaskRecords() async throws {
        let requestArtifact = TaskArtifactReference(path: "/tasks/artifacts/11111111-1111-4111-8111-111111111111/request.json",
                                                   sha256: String(repeating: "a", count: 64), bytes: 100)
        let capabilities = try JSONDecoder().decode(TaskCapabilities.self, from: Data(#"{"schema":"task-capabilities/1","request_schema":"task-request/1","run_schema":"task-run/1","tasks":[{"kind":"video_generation","result_schema":"video/1","cancellation":true,"requires_local_model":true,"request_schema":"task-request/2","run_schema":"task-run/2"},{"kind":"video_understanding","result_schema":"describe/1","cancellation":true,"requires_local_model":true,"request_schema":"task-request/2","run_schema":"task-run/2"}]}"#.utf8))
        for (index, kind, recordKind, modelType) in [("1", TaskKind.videoGeneration, "video_generation", ModelTaskType.videoGeneration),
                                                     ("2", TaskKind.videoUnderstanding, "video_understanding", ModelTaskType.visionLanguage)] {
            let id = "11111111-1111-4111-8111-11111111111\(index)"
            let modelPath = "/Models/video-\(index)"
            let record = try Self.taskRecordV2(id: id, kind: recordKind, modelPath: modelPath,
                                               request: requestArtifact, input: nil)
            let api = FakeInferenceTaskAPI(record: record, capabilities: capabilities)
            let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
            if kind == .videoGeneration {
                coordinator.videoGenerationDraft.prompt = "A short moving scene"
            } else {
                coordinator.videoUnderstandingDraft.videoPath = "/tmp/input.mp4"
                coordinator.videoUnderstandingDraft.prompt = "Describe the scene"
            }

            await coordinator.start(kind: kind, model: Self.libraryModel(type: modelType, path: modelPath))

            XCTAssertEqual(coordinator.selectedTask?.id, id)
            let inspectedIDs = await api.resultRequestIDs()
            XCTAssertEqual(inspectedIDs, [id], "The coordinator must pass record validation and inspect the accepted video task.")
        }
    }

    func testVideoTaskDraftsRejectMalformedValuesAndLeaveFrameAlignmentToEngine() throws {
        XCTAssertThrowsError(try VideoUnderstandingTaskDraft(videoPath: "relative.mp4", prompt: "Summarize").request(modelPath: "/Models/vlm"))
        XCTAssertThrowsError(try VideoUnderstandingTaskDraft(videoPath: "/tmp/input.mp4", prompt: " ").request(modelPath: "/Models/vlm"))
        XCTAssertThrowsError(try VideoUnderstandingTaskDraft(videoPath: "/tmp/input.mp4", prompt: "Summarize", fps: "not-a-number").request(modelPath: "/Models/vlm"))
        XCTAssertThrowsError(try VideoGenerationTaskDraft(prompt: "A kite", frames: "1.5").request(modelPath: "/Models/video"))
        XCTAssertThrowsError(try VideoGenerationTaskDraft(prompt: " ").request(modelPath: "/Models/video"))
        let unusualButStructurallyValid = try VideoGenerationTaskDraft(prompt: "A kite", frames: "2").request(modelPath: "/Models/video")
        XCTAssertNoThrow(try unusualButStructurallyValid.validate(), "The native form forwards numeric settings; planner-specific frame alignment remains engine-owned.")
    }

    @MainActor
    func testVideoUnderstandingVerifiesRetainedInputAndPreservesCompleteAnswerOnReuse() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let generated = try await ComparisonMediaFixtures.generateInput(
            for: PromptEntry(id: "moving-square", text: "A red square moving across a white background", builtinInput: "red-square-right"),
            into: fixture.root)
        let bytes = try Data(contentsOf: generated)
        let inputURL = try fixture.write("input.mp4", data: bytes)
        let input = fixture.reference(inputURL, data: bytes)
        _ = try await TaskArtifactVerifier.verifyVideo(reference: input, taskID: fixture.taskID, root: fixture.root)
        for extensionName in ["mov", "m4v"] {
            let alternateURL = try fixture.write("input.\(extensionName)", data: bytes)
            let alternate = fixture.reference(alternateURL, data: bytes)
            let verifiedAlternate = try await TaskArtifactVerifier.verifyVideo(reference: alternate, taskID: fixture.taskID, root: fixture.root)
            XCTAssertEqual(verifiedAlternate.reference, alternate)
        }

        let request = TaskRequest(kind: .videoUnderstanding, modelPath: "/Models/vlm", parameters: [
            "video_path": .string("/private/source/clip.mp4"), "prompt": .string("Describe the motion.")
        ])
        let requestData = try JSONEncoder().encode(request)
        let requestURL = try fixture.write("request.json", data: requestData)
        let requestReference = fixture.reference(requestURL, data: requestData)
        let record = try Self.taskRecordV2(id: fixture.taskID, kind: "video_understanding", modelPath: request.modelPath,
                                           request: requestReference, input: input)
        let answer = String(repeating: "The red square moves steadily from left to right. ", count: 50)
        let payload = JSONValue.object(["schema": .string("describe/1"), "text": .string(answer),
                                        "input_artifact": try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(input))])
        let resultData = try JSONEncoder().encode(payload)
        let resultURL = try fixture.write("result.json", data: resultData)
        let response = TaskResultResponse(task: record, artifact: fixture.reference(resultURL, data: resultData), inline: true, result: payload)
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record], resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)

        await coordinator.refreshRecent()
        await coordinator.inspect(id: record.id)
        XCTAssertEqual(coordinator.verifiedInput?.reference, input)
        XCTAssertEqual(coordinator.verifiedResult?.json?.objectValue?["text"], .string(answer))
        await coordinator.reuse(id: record.id, for: Self.libraryModel(type: .visionLanguage, path: record.modelPath))
        XCTAssertEqual(coordinator.videoUnderstandingDraft.videoPath, input.path)
        XCTAssertEqual(coordinator.videoUnderstandingDraft.prompt, "Describe the motion.")
        XCTAssertEqual(coordinator.lastReusedTaskKind, .videoUnderstanding)
    }

    @MainActor
    func testVideoGenerationInspectsAndExportsOnlyVerifiedTaskOwnedMP4() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let generated = try await ComparisonMediaFixtures.generateInput(
            for: PromptEntry(id: "moving-square", text: "A red square moving across a white background", builtinInput: "red-square-right"),
            into: fixture.root)
        let bytes = try Data(contentsOf: generated)
        let outputURL = try fixture.write("output.mp4", data: bytes)
        let output = fixture.reference(outputURL, data: bytes)
        let request = TaskRequest(kind: .videoGeneration, modelPath: "/Models/video", parameters: ["prompt": .string("A red square moves right.")])
        let requestData = try JSONEncoder().encode(request)
        let requestURL = try fixture.write("request.json", data: requestData)
        let requestReference = fixture.reference(requestURL, data: requestData)
        let record = try Self.taskRecordV2(id: fixture.taskID, kind: "video_generation", modelPath: request.modelPath,
                                           request: requestReference, input: nil)
        let payload = JSONValue.object(["schema": .string("video/1"), "frames": .number(16),
                                        "output_artifact": try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(output))])
        let resultData = try JSONEncoder().encode(payload)
        let resultURL = try fixture.write("result.json", data: resultData)
        let response = TaskResultResponse(task: record, artifact: fixture.reference(resultURL, data: resultData), inline: true, result: payload)
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)

        await coordinator.inspect(id: record.id)

        XCTAssertEqual(coordinator.verifiedOutput?.reference, output)
        let destination = fixture.root.appendingPathComponent("exports/verified.mp4")
        try await coordinator.exportVideo(id: record.id, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        do {
            try await coordinator.exportImage(id: record.id, to: fixture.root.appendingPathComponent("exports/wrong.png"))
            XCTFail("An MP4 task must not be exported as an image.")
        } catch { }

        let corrupt = try fixture.write("corrupt.mp4", data: Data("not a video".utf8))
        await assertRejectedVideo(fixture.reference(corrupt, data: Data("not a video".utf8)), taskID: fixture.taskID, root: fixture.root)
    }

    func testImageTaskDraftsOmitUnsetPlannerSettingsAndReuseRetainedInput() throws {
        let generation = try ImageGenerationTaskDraft(prompt: "A red kite above a green field", width: "", height: "", steps: "", seed: "")
            .request(modelPath: "/Models/qwen-image")
        XCTAssertEqual(generation.parameters, ["prompt": .string("A red kite above a green field")])
        let configuredGeneration = try ImageGenerationTaskDraft(prompt: "A landscape", width: "512", height: "768", steps: "20", seed: "42")
            .request(modelPath: "/Models/qwen-image")
        XCTAssertEqual(configuredGeneration.parameters, [
            "prompt": .string("A landscape"), "width": .number(512), "height": .number(768),
            "steps": .number(20), "seed": .number(42),
        ])

        let imagePath = "/private/retained/input.png"
        let understanding = try ImageUnderstandingTaskDraft(imagePath: "/private/source/chart.png", prompt: "Read the chart.")
            .request(modelPath: "/Models/qwen-vl")
        XCTAssertEqual(understanding.parameters, [
            "image_path": .string("/private/source/chart.png"), "prompt": .string("Read the chart."),
        ])
        var reused = ImageUnderstandingTaskDraft()
        try reused.load(understanding, retainedImagePath: imagePath)
        XCTAssertEqual(reused.imagePath, imagePath)
        XCTAssertEqual(try reused.request(modelPath: "/Models/qwen-vl").parameters, [
            "image_path": .string(imagePath), "prompt": .string("Read the chart."),
        ])
    }

    @MainActor
    func testActiveTaskModelPathsRemainOccupiedUntilTerminal() async throws {
        let active = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let terminalJSON = Self.publicSummary
            .replacingOccurrences(of: "\"state\":\"starting\"", with: "\"state\":\"succeeded\"")
            .replacingOccurrences(of: "\"completed_at\":null", with: "\"completed_at\":\"2026-10-17T12:01:00+00:00\"")
        let terminal = try JSONDecoder().decode(TaskRecord.self, from: Data(terminalJSON.utf8))
        let api = FakeInferenceTaskAPI(record: active, capabilities: Self.taskCapabilities, listedRecords: [active])
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tmp/task-occupancy"))
        await coordinator.refreshRecent()
        XCTAssertEqual(coordinator.activeModelPaths, [active.modelPath])

        let completedAPI = FakeInferenceTaskAPI(record: terminal, capabilities: Self.taskCapabilities, listedRecords: [terminal])
        let completed = InferenceTaskCoordinator(api: completedAPI, artifactRoot: URL(fileURLWithPath: "/tmp/task-occupancy"))
        await completed.refreshRecent()
        XCTAssertTrue(completed.activeModelPaths.isEmpty)
    }

    func testArtifactVerifierDecodesOnlyTaskOwnedPNG() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let validData = try Self.pngData()
        let validURL = try fixture.write("output.png", data: validData)
        let valid = try await TaskArtifactVerifier.verifyPNG(reference: fixture.reference(validURL, data: validData), taskID: fixture.taskID, root: fixture.root)
        XCTAssertEqual(valid.url, validURL)

        let invalidData = Data("not a PNG".utf8)
        let invalidURL = try fixture.write("input.png", data: invalidData)
        await assertRejectedPNG(fixture.reference(invalidURL, data: invalidData), taskID: fixture.taskID, root: fixture.root)

        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: validData))
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        let jpegURL = try fixture.write("input.jpg", data: jpeg)
        let verifiedJPEG = try await TaskArtifactVerifier.verifyImage(reference: fixture.reference(jpegURL, data: jpeg), taskID: fixture.taskID, root: fixture.root)
        XCTAssertEqual(verifiedJPEG.url, jpegURL)
        let mislabeledURL = try fixture.write("mislabeled.png", data: jpeg)
        await assertRejectedPNG(fixture.reference(mislabeledURL, data: jpeg), taskID: fixture.taskID, root: fixture.root)
    }

    @MainActor
    func testTaskImageArtifactRefusalAndExportProjection() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let request = TaskRequest(kind: .imageGeneration, modelPath: "/Models/qwen-image", parameters: ["prompt": .string("A lighthouse")])
        let requestData = try JSONEncoder().encode(request)
        let requestURL = try fixture.write("request.json", data: requestData)
        let requestRef = fixture.reference(requestURL, data: requestData)
        let record = try Self.taskRecordV2(id: fixture.taskID, kind: "image_generation", modelPath: request.modelPath, request: requestRef, input: nil)

        let png = try Self.pngData()
        let outputURL = try fixture.write("output.png", data: png)
        let outputRef = fixture.reference(outputURL, data: png)
        let outputValue = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(outputRef))
        let payload = JSONValue.object([
            "schema": .string("generate/1"), "width": .number(1), "height": .number(1),
            "prompt": .string("A lighthouse"), "output_artifact": outputValue,
        ])
        let resultData = try JSONEncoder().encode(payload)
        let resultURL = try fixture.write("result.json", data: resultData)
        let response = TaskResultResponse(task: record, artifact: fixture.reference(resultURL, data: resultData), inline: true, result: payload)
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)

        await coordinator.inspect(id: record.id)
        let verifiedOutputURL = coordinator.verifiedOutput?.url
        XCTAssertEqual(verifiedOutputURL, outputURL)

        let exportedURL = fixture.root.appendingPathComponent("exports/image.png")
        try await coordinator.exportImage(id: record.id, to: exportedURL)
        XCTAssertEqual(try Data(contentsOf: exportedURL), png)
        let jsonURL = fixture.root.appendingPathComponent("exports/result.json")
        try await coordinator.export(id: record.id, to: jsonURL)
        let exported = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: jsonURL))
        XCTAssertEqual(exported.objectValue?["width"], .number(1))
        XCTAssertNil(exported.objectValue?["prompt"])
        XCTAssertNil(exported.objectValue?["output_artifact"])

        let forgedInput = fixture.reference(fixture.artifactDirectory.appendingPathComponent("input.png"), data: png)
        let forgedValue = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(forgedInput))
        let wrongPayload = JSONValue.object(["output_artifact": forgedValue])
        let wrongData = try JSONEncoder().encode(wrongPayload)
        let wrongURL = try fixture.write("wrong-result.json", data: wrongData)
        let wrongResponse = TaskResultResponse(task: record, artifact: fixture.reference(wrongURL, data: wrongData), inline: true, result: wrongPayload)
        let wrongCoordinator = InferenceTaskCoordinator(api: FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, resultResponse: wrongResponse), artifactRoot: fixture.root)
        do {
            try await wrongCoordinator.exportImage(id: record.id, to: fixture.root.appendingPathComponent("exports/forged.png"))
            XCTFail("An image-generation task cannot export its input as generated output")
        } catch { }
    }

    @MainActor
    func testImageUnderstandingRequiresMatchingRetainedPNGAndKeepsFullAnswer() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let request = TaskRequest(kind: .imageUnderstanding, modelPath: "/Models/qwen-vl", parameters: [
            "image_path": .string("/incoming/chart.png"), "prompt": .string("Read every visible chart label."),
        ])
        let requestData = try JSONEncoder().encode(request)
        let requestRef = fixture.reference(try fixture.write("request.json", data: requestData), data: requestData)
        let imageData = try Self.pngData()
        let inputRef = fixture.reference(try fixture.write("input.png", data: imageData), data: imageData)
        let record = try Self.taskRecordV2(id: fixture.taskID, kind: "image_understanding", modelPath: request.modelPath,
                                           request: requestRef, input: inputRef)
        let inputValue = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(inputRef))
        let answer = "The chart title is Revenue. Values rise from 12 to 18 across the two visible quarters."
        let payload = JSONValue.object(["schema": .string("describe/1"), "text": .string(answer), "input_artifact": inputValue])
        let resultData = try JSONEncoder().encode(payload)
        let resultRef = fixture.reference(try fixture.write("result.json", data: resultData), data: resultData)
        let response = TaskResultResponse(task: record, artifact: resultRef, inline: true, result: payload)
        let coordinator = InferenceTaskCoordinator(api: FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities,
                                                                               resultResponse: response), artifactRoot: fixture.root)

        await coordinator.inspect(id: record.id)

        XCTAssertNil(coordinator.readError)
        XCTAssertEqual(coordinator.verifiedInput?.url, URL(fileURLWithPath: inputRef.path))
        XCTAssertEqual(coordinator.verifiedResult?.json?.objectValue?["text"]?.stringValue, answer)

        let mismatchedPayload = JSONValue.object(["schema": .string("describe/1"), "text": .string("unverified"),
                                                   "input_artifact": .object(["path": .string("/outside/input.png")])])
        let mismatchedData = try JSONEncoder().encode(mismatchedPayload)
        let mismatchedRef = fixture.reference(try fixture.write("mismatched-result.json", data: mismatchedData), data: mismatchedData)
        let mismatchedResponse = TaskResultResponse(task: record, artifact: mismatchedRef, inline: true, result: mismatchedPayload)
        let mismatch = InferenceTaskCoordinator(api: FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities,
                                                                            resultResponse: mismatchedResponse), artifactRoot: fixture.root)
        await mismatch.inspect(id: record.id)
        XCTAssertNil(mismatch.selectedResult)
        XCTAssertNil(mismatch.verifiedResult)
        XCTAssertNotNil(mismatch.readError)
    }

    func testSpeechDraftsOmitUnsetSettingsAndTranscribeReuseUsesRetainedInput() throws {
        let transcribe = try TranscribeTaskDraft(audioPath: "/private/source.wav").request(modelPath: "/Models/whisper")
        XCTAssertEqual(transcribe.parameters, ["audio_path": .string("/private/source.wav")])
        let speak = try SpeakTaskDraft(text: "Read this.").request(modelPath: "/Models/tts")
        XCTAssertEqual(speak.parameters, ["text": .string("Read this.")])

        let recorded = TaskRequest(kind: .transcribe, modelPath: "/Models/whisper", parameters: [
            "audio_path": .string("/private/source.wav"), "language": .string("en"),
        ])
        var reused = TranscribeTaskDraft(audioPath: "/other.wav")
        try reused.load(recorded, retainedAudioPath: "/state/artifacts/11111111-1111-4111-8111-111111111111/input.wav")
        XCTAssertEqual(reused.audioPath, "/state/artifacts/11111111-1111-4111-8111-111111111111/input.wav")
        XCTAssertEqual(reused.language, "en")
    }

    func testUntouchedSpeechFormsHaveNoInputToValidate() {
        XCTAssertFalse(SpeakTaskDraft().hasInput)
        XCTAssertNotNil(SpeakTaskDraft().validationError)
        XCTAssertTrue(SpeakTaskDraft(voice: "af_heart").hasInput)
        XCTAssertTrue(TranscribeTaskDraft().audioPath.isEmpty)
    }

    func testTaskRunV2DecodesCanonicalNullableInputArtifactAndKeepsV1Support() throws {
        let recordV2 = Self.publicSummary
            .replacingOccurrences(of: "task-run/1", with: "task-run/2")
            .replacingOccurrences(of: "classification", with: "transcribe")
            .replacingOccurrences(of: "\"execution_unresolved\":false", with: "\"execution_unresolved\":false,\"input_artifact\":{\"path\":\"/tasks/artifacts/11111111-1111-4111-8111-111111111111/input.wav\",\"sha256\":\"\(String(repeating: "b", count: 64))\",\"bytes\":32}")
        let decoded = try JSONDecoder().decode(TaskRecord.self, from: Data(recordV2.utf8))
        XCTAssertTrue(decoded.isSupported)
        XCTAssertEqual(decoded.schema, "task-run/2")
        XCTAssertEqual(decoded.inputArtifact?.bytes, 32)
        XCTAssertTrue(try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8)).isSupported)
    }

    func testResultProjectionKeepsUnknownFieldsAndMissingMetricsUnknown() throws {
        let raw = JSONValue.object([
            "answers": .object([
                "route": .object(["type": .string("choice"), "choice": .string("billing"), "confidence": .number(0.8),
                                  "probabilities": .object(["billing": .number(0.8)]), "future_metric": .number(0.7)]),
                "rating": .object(["type": .string("score"), "score": .number(2.5), "legend": .object(["0": .string("low")]), "probabilities": .object(["0": .number(0.4)])]),
            ]),
            "future_top_level": .array([.string("preserved")]),
        ])
        let projection = TaskResultProjection(raw: raw)
        XCTAssertEqual(projection.raw, raw)
        XCTAssertEqual(projection.answers["route"]?.type, "choice")
        XCTAssertEqual(projection.answers["route"]?.choice, "billing")
        XCTAssertEqual(projection.answers["route"]?.confidence, 0.8)
        XCTAssertEqual(projection.answers["route"]?.probabilities?["billing"], .number(0.8))
        XCTAssertEqual(projection.answers["rating"]?.score, 2.5)
        XCTAssertNil(projection.answers["rating"]?.confidence)
        XCTAssertEqual(projection.answers["rating"]?.legend?["0"], .string("low"))
        XCTAssertEqual(projection.raw.objectValue?["future_top_level"], .array([.string("preserved")]))
    }

    func testClassificationDraftSerializesOrderedChoiceScoreAndNoulQuestions() throws {
        var draft = ClassificationDraft(state: "Refund request", questions: [])
        draft.questions = [
            ClassificationQuestionDraft(name: "route", instructions: "Choose a team", type: .choice, options: ["billing", "support"]),
            ClassificationQuestionDraft(name: "urgency", instructions: "Rate the urgency", type: .score, options: ["low", "medium", "high"]),
            ClassificationQuestionDraft(name: "duplicate", instructions: "Is this duplicated?", type: .noul,
                                        falseDescription: "No duplicate", trueDescription: "Duplicate charge"),
        ]
        let request = try draft.request(modelPath: "/Models/laya")
        XCTAssertEqual(request.parameters["state"], .string("Refund request"))
        let questions = try XCTUnwrap(request.parameters["questions"]?.objectValue)
        // Choice criteria are an object of label to description; every classification backend accepts it.
        XCTAssertEqual(questions["route"]?.objectValue?["criteria"], .object(["billing": .null, "support": .null]))
        XCTAssertEqual(questions["urgency"]?.objectValue?["criteria"], .array([.string("low"), .string("medium"), .string("high")]))
        XCTAssertEqual(questions["duplicate"]?.objectValue?["criteria"]?.objectValue?["true"], .string("Duplicate charge"))
    }

    @MainActor
    func testFreshClassificationPanelLoadsFirstBuiltinSetEntryAndStartsWithoutTyping() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        let set = try XCTUnwrap((BuiltinPromptSets.all + ComparisonMediaFixtures.all).first { $0.effectiveMode == .classification })
        let entry = try XCTUnwrap(set.prompts.first)
        XCTAssertNil(coordinator.classificationDraft.validationError)
        XCTAssertEqual(coordinator.classificationDraft.state, entry.text)
        await coordinator.start(kind: .classification, model: Self.libraryModel(type: .classification))
        let evidence = await api.startEvidence()
        XCTAssertEqual(evidence.count, 1)
        XCTAssertEqual(evidence.first?.parameters["state"], .string(entry.text))
        let sent = evidence.first?.parameters["questions"]?.objectValue ?? [:]
        XCTAssertEqual(Set(sent.keys), Set(entry.decisionQuestions?.map(\.name) ?? []))
    }

    private static let savedRoutingQuestions = [
        DecisionQuestion(name: "team", kind: .choice, instructions: "Which team?",
                         options: [.init(label: "billing", detail: "payments"), .init(label: "other")], expected: "billing"),
        DecisionQuestion(name: "urgency", kind: .score, instructions: "How urgent?", options: [.init(label: "low"), .init(label: "high")]),
        DecisionQuestion(name: "refund", kind: .noul, instructions: "Refund?", trueText: "asks for money back", falseText: "no refund"),
    ]

    private static let savedRoutingSet = PromptSet(
        id: "saved-routing", name: "Saved routing", useCase: nil,
        prompts: [PromptEntry(id: "first", text: "First ticket", decisionQuestions: savedRoutingQuestions),
                  PromptEntry(id: "second", text: "Charged twice, refund please", decisionQuestions: savedRoutingQuestions)],
        origin: .userCreated, mode: .classification)

    func testClassificationTestSetsListBuiltinSetsBeforeSavedClassificationSets() {
        let chat = PromptSet(id: "saved-chat", name: "Chat", useCase: nil, prompts: [PromptEntry(id: "p", text: "Hi")], origin: .userCreated)
        let sets = ClassificationSets.sets([Self.savedRoutingSet, chat] + ComparisonMediaFixtures.all)
        XCTAssertTrue(sets.contains { $0.id == ComparisonMediaFixtures.supportRoutingSet.id })
        XCTAssertEqual(sets.last?.id, Self.savedRoutingSet.id)
        XCTAssertEqual(sets.filter { $0.id == Self.savedRoutingSet.id }.count, 1)
        XCTAssertEqual(sets.prefix { $0.origin == .builtin }.count, sets.count - 1)
        XCTAssertTrue(sets.allSatisfy { $0.effectiveMode == .classification })
    }

    func testClassificationSetEntryLoadsAnEngineRequestAndEditingSwitchesToCustom() throws {
        var draft = ClassificationDraft()
        XCTAssertTrue(draft.load(Self.savedRoutingSet, entryID: "second"))
        XCTAssertEqual(draft.source, ClassificationDraft.Source(setID: "saved-routing", entryID: "second"))
        let request = try draft.request(modelPath: "/Models/kev")
        XCTAssertEqual(request.parameters["state"], .string("Charged twice, refund please"))
        let sent = try XCTUnwrap(request.parameters["questions"]?.objectValue)
        XCTAssertEqual(sent["team"], .object(["type": .string("choice"), "instructions": .string("Which team?"),
                                              "criteria": .object(["billing": .string("payments"), "other": .null])]))
        XCTAssertEqual(sent["urgency"]?.objectValue?["criteria"], .array([.string("low"), .string("high")]))
        XCTAssertEqual(sent["refund"]?.objectValue?["criteria"], .object(["true": .string("asks for money back"), "false": .string("no refund")]))

        var reused = ClassificationDraft()
        try reused.load(request)
        XCTAssertEqual(reused.questions.first { $0.name == "team" }?.options.map(\.detail), ["payments", nil])
        XCTAssertNil(reused.source)

        draft.questions[0].instructions = "Pick a team"
        XCTAssertNil(draft.source)
        XCTAssertEqual(draft.state, "Charged twice, refund please")
        XCTAssertFalse(draft.load(Self.savedRoutingSet, entryID: "missing"))
    }

    @MainActor
    func testClassificationErrorsAppearOnlyAfterAnEditOrAStartAttempt() async throws {
        var draft = ClassificationDraft()
        XCTAssertNotNil(draft.validationError)
        XCTAssertNil(draft.displayedError)
        draft.state = "Refund please"
        XCTAssertEqual(draft.displayedError, "Add a name and instructions.")

        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        coordinator.classificationDraft = ClassificationDraft()
        XCTAssertNil(coordinator.classificationDraft.displayedError)
        await coordinator.start(kind: .classification, model: Self.libraryModel(type: .classification))
        XCTAssertEqual(coordinator.classificationDraft.displayedError, "Describe the state or support request to classify.")
        let evidence = await api.startEvidence()
        XCTAssertTrue(evidence.isEmpty)
    }

    func testReuseRefusesUnsupportedStructuredStateWithoutReplacingDraft() throws {
        let originalState = "keep this draft"
        var draft = ClassificationDraft(state: originalState)
        let request = TaskRequest(kind: .classification, modelPath: "/Models/laya", parameters: [
            "state": .object(["ticket": .string("refund")]),
            "questions": .object(["route": .object(["type": .string("choice"), "instructions": .string("Route"), "criteria": .array([.string("billing"), .string("other")])])]),
        ])
        XCTAssertThrowsError(try draft.load(request))
        XCTAssertEqual(draft.state, originalState)
        let unknownQuestionValue = TaskRequest(kind: .classification, modelPath: "/Models/laya", parameters: [
            "state": .string("ticket"),
            "questions": .object(["route": .object(["type": .string("choice"), "instructions": .string("Route"), "criteria": .array([.string("billing"), .string("other")]), "future_semantics": .object(["weight": .number(2)])])]),
        ])
        XCTAssertThrowsError(try draft.load(unknownQuestionValue))
        XCTAssertEqual(draft.state, originalState)
    }

    func testMusicDraftUsesEngineInstrumentalDefaultsAndValidatesRanges() throws {
        var draft = MusicTaskDraft(caption: "Quiet piano")
        let request = try draft.request(modelPath: "/Models/music")
        XCTAssertNil(request.parameters["lyrics"])
        XCTAssertEqual(request.parameters["duration"], .number(15))
        XCTAssertEqual(request.parameters["steps"], .number(30))
        XCTAssertEqual(request.parameters["seed"], .number(42))
        draft.duration = 361
        XCTAssertThrowsError(try draft.request(modelPath: "/Models/music"))
    }

    func testSharedAudioPurposesUseMusicContractAndRoundTrip() throws {
        for purpose in [AudioGenerationPurpose.soundEffects, .ambience] {
            var draft = MusicTaskDraft(caption: "Ocean waves", lyrics: "Hidden lyrics")
            draft.purpose = purpose
            let request = try draft.request(modelPath: "/Models/music")
            XCTAssertEqual(request.kind, .musicGeneration)
            XCTAssertEqual(request.parameters["caption"], .string(purpose.caption("Ocean waves")))
            XCTAssertEqual(request.parameters["lyrics"], .string("[instrumental]"))
            XCTAssertNil(request.parameters["purpose"])
            var reused = MusicTaskDraft()
            try reused.load(request)
            XCTAssertEqual(reused.purpose, purpose)
            XCTAssertEqual(reused.caption, "Ocean waves")
        }
    }

    func testInvalidMusicReuseLeavesExistingDraftUntouched() throws {
        var draft = MusicTaskDraft(caption: "Keep this setup", lyrics: "Keep these words", duration: 8, steps: 12, seed: 7)
        let invalid = TaskRequest(kind: .musicGeneration, modelPath: "/Models/music", parameters: [
            "caption": .string("Invalid recorded setup"), "duration": .number(361),
        ])
        XCTAssertThrowsError(try draft.load(invalid))
        XCTAssertEqual(draft.caption, "Keep this setup")
        XCTAssertEqual(draft.lyrics, "Keep these words")
        XCTAssertEqual(draft.duration, 8)
        XCTAssertEqual(draft.steps, 12)
        XCTAssertEqual(draft.seed, 7)
    }

    func testInferenceSettingsTreatBlankAsEngineDefaultAndEnforceBounds() throws {
        XCTAssertNil(try InferenceSettings.ImageGeneration.size.value("  "))
        XCTAssertEqual(try InferenceSettings.ImageGeneration.size.value(" 2048 "), 2048)
        XCTAssertThrowsError(try InferenceSettings.ImageGeneration.size.value("2064"))
        XCTAssertThrowsError(try InferenceSettings.VideoGeneration.fps.value("16.0"))
        XCTAssertEqual(try InferenceSettings.Understanding.videoFPS.value("0.1"), 0.1)
        XCTAssertThrowsError(try InferenceSettings.Understanding.videoFPS.value("inf"))
        XCTAssertEqual(try InferenceSettings.Music.duration.value("360"), 360)
        XCTAssertThrowsError(try InferenceSettings.Music.duration.value("0")) {
            XCTAssertEqual($0.localizedDescription, "Duration must be greater than 0 and at most 360 seconds.")
        }
        XCTAssertTrue(InferenceSettings.seed.accepts(4_294_967_295))
        XCTAssertFalse(InferenceSettings.seed.accepts(4_294_967_296))
        XCTAssertTrue(InferenceSettings.Speech.text.accepts("Line one\n\tLine two"))
        XCTAssertFalse(InferenceSettings.Speech.text.accepts(String(repeating: "a", count: 2001)))
        XCTAssertFalse(InferenceSettings.Music.caption.accepts("bell\u{7}"))
    }

    func testLibraryDraftsAndComparePromptsShareEngineSettingRules() throws {
        func comparePrompt(_ mode: ComparisonMode, _ edit: (inout PromptSetDraft.Prompt) -> Void) -> String? {
            var prompt = PromptSetDraft.Prompt(
                PromptEntry(id: "p", text: "A red kite", inputKind: mode.inputKind,
                            builtinInput: mode.inputKind == nil ? nil : "red-square"), mode: mode)
            edit(&prompt)
            return prompt.validationError(for: mode)
        }
        let tokens = "Token limit must be a whole number from 1 to 4096."
        XCTAssertEqual(ImageUnderstandingTaskDraft(imagePath: "/tmp/in.png", prompt: "What color?", maxTokens: "5000").validationError, tokens)
        XCTAssertEqual(VideoUnderstandingTaskDraft(videoPath: "/tmp/in.mp4", prompt: "What moves?", maxTokens: "5000").validationError, tokens)
        XCTAssertEqual(comparePrompt(.vision) { $0.maxTokens = "5000" }, tokens)

        let frameRate = "Frame rate must be a whole number from 1 to 60."
        XCTAssertEqual(VideoGenerationTaskDraft(prompt: "A red kite", fps: "2.5").validationError, frameRate)
        XCTAssertEqual(comparePrompt(.videoGeneration) { $0.fps = "2.5" }, frameRate)

        XCTAssertEqual(ImageGenerationTaskDraft(prompt: "A red kite", width: "4000").validationError,
                       "Width must be a whole number from 256 to 2048.")
        XCTAssertEqual(ImageGenerationTaskDraft(prompt: "A red kite", height: "1000").validationError,
                       "Height must be a multiple of 16 pixels.")
        XCTAssertEqual(comparePrompt(.imageGeneration) { $0.size = "1000" }, "Image size must be a multiple of 16 pixels.")

        let music = comparePrompt(.musicGeneration) { $0.steps = "65" }
        XCTAssertEqual(MusicTaskDraft(caption: "Quiet piano", steps: 65).validationError, music)
        XCTAssertEqual(music, "Steps must be a whole number from 1 to 64.")

        XCTAssertEqual(SpeakTaskDraft(text: "Read this.", speed: "3").validationError, "Speed must be a number from 0.5 to 2.")
        XCTAssertEqual(VideoUnderstandingTaskDraft(videoPath: "/tmp/in.mp4", prompt: "What moves?", fps: "2.5").validationError, nil)
    }

    @MainActor
    func testCoordinatorStartsOnlyReadyMatchingModelAndRetainsDraft() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        coordinator.classificationDraft.state = "Refund request"
        coordinator.classificationDraft.questions[0].instructions = "Choose the correct team"
        let model = Self.libraryModel(type: .classification)
        await coordinator.start(kind: .classification, model: model)
        let evidence = await api.startEvidence()
        XCTAssertEqual(evidence.count, 1)
        XCTAssertEqual(evidence.first?.parameters["state"], .string("Refund request"))
        let selectedID = coordinator.selectedTask?.id
        let retainedState = coordinator.classificationDraft.state
        XCTAssertEqual(selectedID, record.id)
        XCTAssertEqual(retainedState, "Refund request")

        let wrongType = Self.libraryModel(type: .musicGeneration)
        await coordinator.start(kind: .classification, model: wrongType)
        let afterWrongType = await api.startEvidence()
        XCTAssertEqual(afterWrongType.count, 1)
    }

    func testImageGenerationOnlyNeedsAPromptAndSendsVisibleDefaults() throws {
        let draft = ImageGenerationTaskDraft(prompt: "A dog riding a unicycle while juggling")
        let request = try draft.request(modelPath: "/Models/image")
        XCTAssertEqual(request.parameters, ["prompt": .string("A dog riding a unicycle while juggling"),
            "width": .number(1024), "height": .number(1024), "steps": .number(40), "seed": .number(42)])
    }

    @MainActor
    func testMissingImageCapabilityPreservesPromptAndExplainsEngineRecovery() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        coordinator.imageGenerationDraft.prompt = "A dog riding a unicycle while juggling"
        await coordinator.start(kind: .imageGeneration, model: Self.libraryModel(type: .imageGeneration))
        let started = await api.startEvidence()
        XCTAssertTrue(started.isEmpty)
        XCTAssertEqual(coordinator.imageGenerationDraft.prompt, "A dog riding a unicycle while juggling")
        XCTAssertTrue(coordinator.error?.contains("Open Health") == true)
        XCTAssertTrue(coordinator.error?.contains("setup assistant") == true)
        XCTAssertTrue(coordinator.needsEngineSetup)
        XCTAssertNil(coordinator.selectedTask)
    }

    @MainActor
    func testCoordinatorKeepsUnknownStartUnownedUntilExplicitRefresh() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, startUnknown: true)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        coordinator.classificationDraft.state = "Refund request"
        coordinator.classificationDraft.questions[0].instructions = "Choose the correct team"
        await coordinator.start(kind: .classification, model: Self.libraryModel(type: .classification))
        let unknownBeforeRefresh = coordinator.startOutcomeUnknown
        let selectedBeforeRefresh = coordinator.selectedTask
        let recentBeforeRefresh = coordinator.recent
        XCTAssertTrue(unknownBeforeRefresh)
        XCTAssertNil(selectedBeforeRefresh)
        XCTAssertTrue(recentBeforeRefresh.isEmpty)
        await coordinator.refreshRecent()
        let unknownAfterRefresh = coordinator.startOutcomeUnknown
        let recentAfterRefresh = coordinator.recent
        XCTAssertFalse(unknownAfterRefresh)
        XCTAssertTrue(recentAfterRefresh.isEmpty)
    }

    @MainActor
    func testBoundedHistoryClearsUnknownOnlyWhenItCoversTheStart() async throws {
        for (coversStart, completeActiveList) in [(true, false), (false, false), (false, true)] {
            let formatter = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            let timestamp = formatter.format(Date().addingTimeInterval(coversStart ? -3600 : 3600))
                .replacingOccurrences(of: "Z", with: "+00:00")
            let json = Self.publicSummary
                .replacingOccurrences(of: "2026-10-17T12:00:00+00:00", with: timestamp)
                .replacingOccurrences(of: "\"starting\"", with: "\"failed\"")
            let record = try JSONDecoder().decode(TaskRecord.self, from: Data(json.utf8))
            let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, startUnknown: true,
                                           listedRecords: [record], historyHasMore: true, activeRecords: completeActiveList ? [] : nil)
            let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
            await coordinator.beginActiveTaskRecovery()?.value
            XCTAssertNil(coordinator.activity.statusError)
            XCTAssertEqual(coordinator.activity.recoveryCoverageNote == nil, completeActiveList)

            let model = Self.libraryModel(type: .classification, path: record.modelPath)
            await coordinator.start(kind: .classification, model: model)
            XCTAssertTrue(coordinator.startOutcomeUnknown)
            let submissionID = try XCTUnwrap(coordinator.activity.submission?.id)
            XCTAssertFalse(coordinator.allowAnotherSubmission(afterReview: submissionID))
            await coordinator.refreshRecent()

            let reconciliationIsComplete = coversStart || completeActiveList
            XCTAssertEqual(coordinator.startOutcomeUnknown, !reconciliationIsComplete)
            XCTAssertEqual(coordinator.canStart, reconciliationIsComplete)
            XCTAssertEqual(coordinator.activity.submission != nil, !reconciliationIsComplete)
            XCTAssertNil(coordinator.activity.statusError)
            if reconciliationIsComplete {
                XCTAssertNil(coordinator.error)
                XCTAssertNil(coordinator.reviewableUncertainSubmissionID)
            } else {
                XCTAssertTrue(coordinator.error?.contains("does not reach the attempted start") == true)
                XCTAssertEqual(coordinator.reviewableUncertainSubmissionID, submissionID)
                XCTAssertFalse(coordinator.allowAnotherSubmission(afterReview: UUID()))
                XCTAssertTrue(coordinator.allowAnotherSubmission(afterReview: submissionID))
                XCTAssertTrue(coordinator.canStart)
            }
            let requests = await api.startEvidence()
            XCTAssertEqual(requests.count, 1)
        }
    }

    @MainActor
    func testOneOffStartRejectsRepeatWhileAcceptedRecordIsActive() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        let model = Self.libraryModel(type: .classification, path: record.modelPath)

        await coordinator.start(kind: .classification, model: model)
        await coordinator.start(kind: .classification, model: Self.libraryModel(type: .classification, path: "/Models/another"))

        let started = await api.startEvidence()
        XCTAssertEqual(started.count, 1)
        XCTAssertFalse(coordinator.canStart)
        XCTAssertEqual(coordinator.activity.records.map(\.id), [record.id])
    }

    @MainActor
    func testCancelBeforeOneOffSubmissionDoesNotCallTheEngineMutation() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, gateFirstCapabilities: true)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        let attempt = Task { await coordinator.start(kind: .classification, model: Self.libraryModel(type: .classification, path: record.modelPath)) }
        await api.waitForFirstCapabilities()
        coordinator.requestCancelDuringStart()
        await api.releaseFirstCapabilities()
        await attempt.value

        let started = await api.startEvidence()
        let cancelled = await api.cancelledIDs()
        XCTAssertTrue(started.isEmpty)
        XCTAssertTrue(cancelled.isEmpty)
    }

    @MainActor
    func testSelectingFailedOrCancelledTasksSkipsResultRead() async throws {
        for state in ["failed", "cancelled"] {
            let json = Self.publicSummary.replacingOccurrences(of: "\"starting\"", with: "\"\(state)\"")
            let record = try JSONDecoder().decode(TaskRecord.self, from: Data(json.utf8))
            let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record])
            let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
            await coordinator.refreshRecent()
            await coordinator.selectTask(id: record.id)

            let resultIDs = await api.resultRequestIDs()
            XCTAssertEqual(coordinator.selectedTask?.id, record.id)
            XCTAssertTrue(resultIDs.isEmpty, "A \(state) task has no success result to read")
        }
    }

    @MainActor
    func testCancelIntentIsClearedWhenCapabilitiesRejectOrFailBeforeStart() async throws {
        let rejected = try JSONDecoder().decode(TaskCapabilities.self, from: Data(#"{"schema":"task-capabilities/1","request_schema":"task-request/1","run_schema":"task-run/1","tasks":[]}"#.utf8))
        let activeRecord = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        for failure in [FakeInferenceTaskAPI.FirstCapabilityOutcome.rejected, .failed] {
            let api = FakeInferenceTaskAPI(record: activeRecord, capabilities: Self.taskCapabilities,
                                           firstCapabilities: rejected, firstCapabilityOutcome: failure,
                                           gateFirstCapabilities: true)
            let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
            coordinator.classificationDraft.state = "Refund request"
            coordinator.classificationDraft.questions[0].instructions = "Choose the correct team"
            let model = Self.libraryModel(type: .classification)
            let attempt = Task { await coordinator.start(kind: .classification, model: model) }
            await api.waitForFirstCapabilities()
            coordinator.requestCancelDuringStart()
            await api.releaseFirstCapabilities()
            await attempt.value

            let pendingAfterFailure = coordinator.cancellationPending
            XCTAssertFalse(pendingAfterFailure)
            let nextAttempt = Task { await coordinator.start(kind: .classification, model: model) }
            await nextAttempt.value
            let cancelledIDs = await api.cancelledIDs()
            XCTAssertTrue(cancelledIDs.isEmpty)
        }
    }

    @MainActor
    func testCancelDuringStartUsesOnlyTheReturnedTaskID() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let gate = InferenceTaskGate("the start request was sent")
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, startGate: gate)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        coordinator.classificationDraft.state = "Refund request"
        coordinator.classificationDraft.questions[0].instructions = "Choose the correct team"
        let attempt = Task { await coordinator.start(kind: .classification, model: Self.libraryModel(type: .classification, path: record.modelPath)) }
        await fulfillment(of: [gate.reached], timeout: 2)
        let submission = coordinator.activity.submission
        coordinator.requestCancelDuringStart()
        await gate.release()
        await attempt.value

        let cancelledIDs = await api.cancelledIDs()
        XCTAssertEqual(cancelledIDs, [record.id])
        XCTAssertEqual(submission.flatMap { coordinator.activity.acceptedTaskIDs[$0.id] }, record.id)
        XCTAssertNil(coordinator.activity.submission)
    }

    @MainActor
    func testReuseUsesTheClickedRecentRecordWithoutASelectedTask() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let model = Self.libraryModel(type: .classification)
        let request = TaskRequest(kind: .classification, modelPath: model.item.path, parameters: [
            "state": .string("Refund request from the history row"),
            "questions": .object(["route": .object(["type": .string("choice"), "instructions": .string("Choose a team"), "criteria": .array([.string("billing"), .string("support")])])]),
        ])
        let requestData = try JSONEncoder().encode(request)
        let requestURL = try fixture.write("request.json", data: requestData)
        let reference = fixture.reference(requestURL, data: requestData)
        let record = try Self.taskRecord(id: fixture.taskID, kind: "classification", state: "succeeded",
                                         modelPath: model.item.path, request: reference)
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record])
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)
        await coordinator.refreshRecent()
        let selectionBeforeReuse = coordinator.selectedTask
        XCTAssertNil(selectionBeforeReuse)

        await coordinator.reuse(id: record.id, for: model)

        let reusedState = coordinator.classificationDraft.state
        let error = coordinator.error
        XCTAssertEqual(reusedState, "Refund request from the history row")
        XCTAssertNil(error)
    }

    func testRecentTaskHistoryIsGlobalInToolbarAndScopedInInspector() throws {
        let decoder = JSONDecoder()
        let first = try decoder.decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let secondJSON = Self.publicSummary
            .replacingOccurrences(of: first.id, with: "22222222-2222-4222-8222-222222222222")
            .replacingOccurrences(of: "/Models/laya", with: "/Models/other")
        let second = try decoder.decode(TaskRecord.self, from: Data(secondJSON.utf8))
        let records = [first, second]
        let selectedModel = Self.libraryModel(type: .classification, path: first.modelPath)

        let toolbarTasks = RecentTaskList.visibleTasks(in: records, for: nil)
        let inspectorTasks = RecentTaskList.visibleTasks(in: records, for: selectedModel)

        XCTAssertEqual(toolbarTasks.map(\.id), [first.id, second.id])
        XCTAssertEqual(inspectorTasks.map(\.id), [first.id])
        XCTAssertNil(RecentTaskList.visibleSelectedTask(second, in: inspectorTasks))
        XCTAssertEqual(RecentTaskList.visibleSelectedTask(first, in: inspectorTasks)?.id, first.id)
    }

    @MainActor
    func testStatusReadFailureKeepsLastKnownTaskAndShowsReadError() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record], statusFails: true)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        await coordinator.refreshRecent()
        await coordinator.selectTask(id: record.id)

        let selectedID = coordinator.selectedTask?.id
        let readError = coordinator.selectedStatusError
        XCTAssertEqual(selectedID, record.id)
        XCTAssertNotNil(readError)
        await api.allowStatusReads()
        await coordinator.refresh(id: record.id)
        let recoveredError = coordinator.selectedStatusError
        XCTAssertNil(recoveredError)
    }

    @MainActor
    func testHistoryReadFailureKeepsLastKnownRowsAndCanRetry() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record])
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        await coordinator.refreshRecent()
        await api.failListReads()
        await coordinator.refreshRecent()
        let staleRows = coordinator.recent
        let readError = coordinator.historyError
        XCTAssertEqual(staleRows.map(\.id), [record.id])
        XCTAssertNotNil(readError)
        await api.allowListReads()
        await coordinator.refreshRecent()
        let recoveredRows = coordinator.recent
        let recoveredError = coordinator.historyError
        XCTAssertEqual(recoveredRows.map(\.id), [record.id])
        XCTAssertNil(recoveredError)
    }

    @MainActor
    func testServedPollingStopsAfterExplicitDeactivation() async throws {
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, listedRecords: [record])
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"),
                                                   pollInterval: .milliseconds(1), clearsUncertainStartOnRefresh: false)
        await coordinator.refreshRecent()
        await coordinator.selectTask(id: record.id)
        let callsBeforePolling = await api.statusCallCount()
        coordinator.startPolling(id: record.id, owner: "model-inspector")
        await api.waitForStatusCall(after: callsBeforePolling)
        coordinator.startPolling(id: record.id, owner: "recent-task-sheet")
        coordinator.stopPolling(owner: "recent-task-sheet")
        let callsAfterSheetCloses = await api.statusCallCount()
        await api.waitForStatusCall(after: callsAfterSheetCloses)
        let callsAfterInspectorContinues = await api.statusCallCount()
        XCTAssertGreaterThan(callsAfterInspectorContinues, callsAfterSheetCloses)
        coordinator.stopPolling(owner: "model-inspector")
        let callsAtStop = await api.statusCallCount()
        try await Task.sleep(for: .milliseconds(20))
        let callsAfterStop = await api.statusCallCount()
        XCTAssertEqual(callsAfterStop, callsAtStop)
    }

    @MainActor
    func testFailedActiveDiscoveryCanRetryAndStopsReadingAfterRecovery() async throws {
        let active = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let api = FakeInferenceTaskAPI(record: active, capabilities: Self.taskCapabilities, listedRecords: [active])
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        await api.failListReads()
        await coordinator.beginActiveTaskRecovery()?.value
        XCTAssertNotNil(coordinator.activity.statusError)
        XCTAssertTrue(coordinator.activeModelPaths.isEmpty)

        await api.allowListReads()
        await coordinator.retryFailedActiveTaskDiscovery()
        XCTAssertNil(coordinator.activity.statusError)
        XCTAssertEqual(coordinator.activity.records.map(\.id), [active.id])
        XCTAssertEqual(coordinator.activeModelPaths, [active.modelPath])

        await coordinator.retryFailedActiveTaskDiscovery()
        let discoveryReads = await api.activeInventoryReadCount()
        XCTAssertEqual(discoveryReads, 2)
    }

    @MainActor
    func testRecoveredOneOffPollsWithoutSelectionAndCoalescesManualRefreshUntilTerminal() async throws {
        let active = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let failedJSON = Self.publicSummary.replacingOccurrences(of: "\"starting\"", with: "\"failed\"")
        let failed = try JSONDecoder().decode(TaskRecord.self, from: Data(failedJSON.utf8))
        let gate = InferenceTaskGate("the recovered job was polled")
        let api = FakeInferenceTaskAPI(record: failed, capabilities: Self.taskCapabilities, activeRecords: [active], statusGate: gate)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"), pollInterval: .milliseconds(5))

        await coordinator.beginActiveTaskRecovery()?.value
        XCTAssertNil(coordinator.selectedTask)
        XCTAssertFalse(coordinator.canStart)
        XCTAssertEqual(coordinator.activeModelPaths, [active.modelPath])
        await fulfillment(of: [gate.reached], timeout: 2)
        let manualStarted = expectation(description: "manual refresh joined the outstanding status read")
        let manual = Task { @MainActor in
            manualStarted.fulfill()
            await coordinator.refresh(id: active.id)
        }
        await fulfillment(of: [manualStarted], timeout: 2)
        await gate.release()
        await manual.value

        XCTAssertTrue(coordinator.canStart)
        XCTAssertTrue(coordinator.activeModelPaths.isEmpty)
        XCTAssertNil(coordinator.selectedTask)
        XCTAssertEqual(coordinator.activity.records.first?.state, .failed)
        try await Task.sleep(for: .milliseconds(30))
        let statusCalls = await api.statusCallCount()
        let results = await api.resultRequestIDs()
        XCTAssertEqual(statusCalls, 1)
        XCTAssertTrue(results.isEmpty)
    }

    @MainActor
    func testLateActiveStatusCannotUndoAnExactCancellation() async throws {
        let active = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
        let cancelledJSON = Self.publicSummary.replacingOccurrences(of: "\"starting\"", with: "\"cancelled\"")
        let cancelled = try JSONDecoder().decode(TaskRecord.self, from: Data(cancelledJSON.utf8))
        let gate = InferenceTaskGate("the old status read was outstanding before cancellation")
        let api = FakeInferenceTaskAPI(record: active, capabilities: Self.taskCapabilities, listedRecords: [active],
                                       statusGate: gate, cancelResponse: cancelled)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        await coordinator.refreshRecent()

        let read = Task { await coordinator.refresh(id: active.id) }
        await fulfillment(of: [gate.reached], timeout: 2)
        await coordinator.cancel(id: active.id)
        await gate.release()
        await read.value

        XCTAssertEqual(coordinator.activity.records.first?.state, .cancelled)
        XCTAssertTrue(coordinator.canStart)
        XCTAssertNil(coordinator.selectedTask)
        let cancelledIDs = await api.cancelledIDs()
        let resultIDs = await api.resultRequestIDs()
        XCTAssertEqual(cancelledIDs, [active.id])
        XCTAssertTrue(resultIDs.isEmpty)
    }

    @MainActor
    func testLateInspectionKeepsTheNewerTaskSelection() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let json = Data(#"{"answers":{}}"#.utf8)
        let file = try fixture.write("result.json", data: json)
        let artifact = fixture.reference(file, data: json)
        let succeeded = try Self.taskRecord(id: fixture.taskID, kind: "classification", state: "succeeded",
                                            modelPath: "/Models/laya", request: artifact)
        let failedJSON = Self.publicSummary
            .replacingOccurrences(of: fixture.taskID, with: "22222222-2222-4222-8222-222222222222")
            .replacingOccurrences(of: "\"starting\"", with: "\"failed\"")
        let failed = try JSONDecoder().decode(TaskRecord.self, from: Data(failedJSON.utf8))
        let response = TaskResultResponse(task: succeeded, artifact: artifact, inline: false, result: nil)
        let gate = InferenceTaskGate("the original selection was reading its result")
        let api = FakeInferenceTaskAPI(record: succeeded, capabilities: Self.taskCapabilities, listedRecords: [succeeded, failed],
                                       resultResponse: response, resultGate: gate)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)
        await coordinator.refreshRecent()

        let inspection = Task { await coordinator.selectTask(id: succeeded.id) }
        await fulfillment(of: [gate.reached], timeout: 2)
        await coordinator.selectTask(id: failed.id)
        XCTAssertEqual(coordinator.selectedTask?.state, .failed)
        await gate.release()
        await inspection.value

        XCTAssertEqual(coordinator.selectedTask?.id, failed.id)
        XCTAssertNil(coordinator.selectedResult)
        XCTAssertNil(coordinator.verifiedResult)
        XCTAssertNil(coordinator.resultReadError)
    }

    func testTaskStatusDecodesOptionalProgressWithoutChangingOwnershipState() async throws {
        let valid = #"{"schema":"task-progress/1","phase":"generating","completed_steps":3,"total_steps":8,"elapsed_seconds":1.5}"#
        let finalizing = #"{"schema":"task-progress/1","phase":"finalizing","completed_steps":8,"total_steps":8,"elapsed_seconds":4.25}"#
        let invalid = [
            valid.replacingOccurrences(of: "task-progress/1", with: "task-progress/2"),
            valid.replacingOccurrences(of: "generating", with: "finalizing"),
            valid.replacingOccurrences(of: "\"completed_steps\":3", with: "\"completed_steps\":9"),
            valid.replacingOccurrences(of: "1.5", with: "-1.5"),
            "[]", "null",
        ]
        let cases: [(String, TaskProgress.Phase?)] = [(valid, .generating), (finalizing, .finalizing)] + invalid.map { ($0, nil) }
        for (payload, expectedPhase) in cases {
            let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", taskEnvelopeCommand: { _, _, _ in
                let envelope = #"{"status":"ok","data":{"task":\#(Self.publicSummary),"progress":\#(payload)}}"#
                return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(envelope.utf8)) as? [String: Any])
            })
            let record = try await api.taskStatus(id: "11111111-1111-4111-8111-111111111111")
            XCTAssertEqual(record.state, .starting)
            XCTAssertEqual(record.progress?.phase, expectedPhase)
            if expectedPhase == .generating {
                XCTAssertEqual(record.progress?.completedSteps, 3)
                XCTAssertEqual(record.progress?.totalSteps, 8)
                XCTAssertEqual(record.progress?.elapsedSeconds, 1.5)
            }
        }
    }

    @MainActor
    func testSettledActivityRetainsTheLastReportedProgressAfterATelemetryGap() async throws {
        let json = Self.publicSummary.replacingOccurrences(of: "\"starting\"", with: "\"running\"")
        let running = try JSONDecoder().decode(TaskRecord.self, from: Data(json.utf8))
        var reported = running
        let progress = #"{"schema":"task-progress/1","phase":"generating","completed_steps":3,"total_steps":8,"elapsed_seconds":1.5}"#
        reported.progress = try JSONDecoder().decode(TaskProgress.self, from: Data(progress.utf8))
        let completed = try JSONDecoder().decode(TaskRecord.self,
            from: Data(json.replacingOccurrences(of: "\"running\"", with: "\"succeeded\"").utf8))
        let api = FakeInferenceTaskAPI(record: reported, capabilities: Self.taskCapabilities, listedRecords: [running])
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
        await coordinator.refreshRecent()
        await coordinator.refresh(id: running.id)
        XCTAssertEqual(coordinator.activity.records.first?.progress?.completedSteps, 3)

        await api.setStatusResponse(running)
        await coordinator.refresh(id: running.id)
        XCTAssertNil(coordinator.activity.records.first?.progress)

        await api.setStatusResponse(completed)
        await coordinator.refresh(id: running.id)
        XCTAssertEqual(coordinator.activity.records.first?.state, .succeeded)
        XCTAssertEqual(coordinator.activity.records.first?.progress, reported.progress)
        XCTAssertTrue(coordinator.canStart)
    }

    @MainActor
    func testExportAudioCopiesOnlyVerifiedTaskOwnedWAV() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let request = TaskRequest(kind: .musicGeneration, modelPath: "/Models/music", parameters: ["caption": .string("Quiet piano")])
        let requestData = try JSONEncoder().encode(request)
        let requestURL = try fixture.write("request.json", data: requestData)
        let requestReference = fixture.reference(requestURL, data: requestData)
        let record = try Self.taskRecord(id: fixture.taskID, kind: "music_generation", state: "succeeded",
                                         modelPath: request.modelPath, request: requestReference)
        let audioData = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00, 0x57, 0x41, 0x56, 0x45])
        let audioURL = try fixture.write("output.wav", data: audioData)
        let audioReference = fixture.reference(audioURL, data: audioData)
        let encodedReference = try JSONEncoder().encode(audioReference)
        let outputValue = try JSONDecoder().decode(JSONValue.self, from: encodedReference)
        let resultData = try JSONEncoder().encode(JSONValue.object(["output_artifact": outputValue]))
        let resultURL = try fixture.write("result.json", data: resultData)
        let resultReference = fixture.reference(resultURL, data: resultData)
        let response = TaskResultResponse(task: record, artifact: resultReference, inline: true,
                                          result: .object(["output_artifact": outputValue]))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)
        let destination = fixture.root.appendingPathComponent("exports/result.wav")

        try await coordinator.exportAudio(id: record.id, to: destination)

        XCTAssertEqual(try Data(contentsOf: destination), audioData)
    }

    @MainActor
    func testTaskResultExportOmitsSourcePathsAndArtifactReferences() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let requestData = Data(#"{"schema":"task-request/1","kind":"music_generation","model_path":"/Models/music","parameters":{"caption":"quiet piano"}}"#.utf8)
        let requestURL = try fixture.write("request.json", data: requestData)
        let requestReference = fixture.reference(requestURL, data: requestData)
        let record = try Self.taskRecord(id: fixture.taskID, kind: "music_generation", state: "succeeded", modelPath: "/Models/music", request: requestReference)
        let payload = JSONValue.object([
            "schema": .string("speak/1"), "text": .string("hello"), "seconds": .number(1.2),
            "audio": .string("/private/tasks/artifacts/\(fixture.taskID)/input.wav"),
            "model": .string("/private/model"), "path": .string("/private/output.wav"),
            "prompt": .string("private input"), "request": .object(["text": .string("private input")]),
            "input_artifact": .object(["path": .string("/private/input.wav")]),
            "output_artifact": .object(["path": .string("/private/output.wav")]),
        ])
        let resultData = try JSONEncoder().encode(payload)
        let resultURL = try fixture.write("result.json", data: resultData)
        let reference = fixture.reference(resultURL, data: resultData)
        let response = TaskResultResponse(task: record, artifact: reference, inline: true, result: payload)
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)
        let destination = fixture.root.appendingPathComponent("exports/result.json")

        try await coordinator.export(id: record.id, to: destination)

        let exported = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: destination))
        XCTAssertEqual(exported.objectValue?["text"], .string("hello"))
        XCTAssertEqual(exported.objectValue?["seconds"], .number(1.2))
        XCTAssertNil(exported.objectValue?["path"])
        XCTAssertNil(exported.objectValue?["model"])
        XCTAssertNil(exported.objectValue?["input_artifact"])
        XCTAssertNil(exported.objectValue?["output_artifact"])
        XCTAssertNil(exported.objectValue?["prompt"])
        XCTAssertNil(exported.objectValue?["request"])
        XCTAssertNil(exported.objectValue?["audio"])
    }

    @MainActor
    func testInspectRejectsInlineResultThatDiffersFromVerifiedArtifact() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let requestData = Data(#"{"schema":"task-request/1","kind":"music_generation","model_path":"/Models/music","parameters":{"caption":"quiet piano"}}"#.utf8)
        let requestURL = try fixture.write("request.json", data: requestData)
        let requestReference = fixture.reference(requestURL, data: requestData)
        let record = try Self.taskRecord(id: fixture.taskID, kind: "music_generation", state: "succeeded",
                                         modelPath: "/Models/music", request: requestReference)
        let verifiedPayload = JSONValue.object(["text": .string("Verified transcript")])
        let resultData = try JSONEncoder().encode(verifiedPayload)
        let resultURL = try fixture.write("result.json", data: resultData)
        let resultReference = fixture.reference(resultURL, data: resultData)
        let response = TaskResultResponse(task: record, artifact: resultReference, inline: true,
                                          result: .object(["text": .string("Forged transcript")]))
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)

        await coordinator.inspect(id: record.id)

        XCTAssertNil(coordinator.selectedResult)
        XCTAssertNil(coordinator.verifiedResult)
        XCTAssertNotNil(coordinator.readError)
    }

    @MainActor
    func testTranscribeInputArtifactCannotBePresentedOrExportedAsGeneratedOutput() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let request = TaskRequest(kind: .transcribe, modelPath: "/Models/whisper", parameters: ["audio_path": .string("/incoming/input.wav")])
        let requestData = try JSONEncoder().encode(request)
        let requestURL = try fixture.write("request.json", data: requestData)
        let requestReference = fixture.reference(requestURL, data: requestData)
        let inputData = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00, 0x57, 0x41, 0x56, 0x45])
        let inputURL = try fixture.write("input.wav", data: inputData)
        let inputReference = fixture.reference(inputURL, data: inputData)
        let v1Record = try Self.taskRecord(id: fixture.taskID, kind: "transcribe", state: "succeeded",
                                           modelPath: request.modelPath, request: requestReference)
        var recordObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(v1Record)) as? [String: Any])
        recordObject["schema"] = "task-run/2"
        recordObject["input_artifact"] = ["path": inputReference.path, "sha256": inputReference.sha256, "bytes": inputReference.bytes]
        let record = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: recordObject))
        let inputValue = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(inputReference))
        let resultPayload = JSONValue.object([
            "text": .string("A retained transcript"),
            "input_artifact": inputValue,
            "output_artifact": inputValue,
        ])
        let resultData = try JSONEncoder().encode(resultPayload)
        let resultURL = try fixture.write("result.json", data: resultData)
        let resultReference = fixture.reference(resultURL, data: resultData)
        let response = TaskResultResponse(task: record, artifact: resultReference, inline: true, result: resultPayload)
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)

        await coordinator.inspect(id: record.id)

        XCTAssertNotNil(coordinator.verifiedInput)
        XCTAssertNil(coordinator.verifiedOutput)
        do {
            try await coordinator.exportAudio(id: record.id, to: fixture.root.appendingPathComponent("exports/output.wav"))
            XCTFail("Transcription input audio must not be exported as generated audio")
        } catch { }
    }

    @MainActor
    func testCurrentEngineAndFutureKindsDoNotBlockClassificationStart() async throws {
        let fixture = try Self.engineCapabilitiesFixture()
        var future = fixture
        var tasks = try XCTUnwrap(future["tasks"] as? [[String: Any]])
        tasks.append(["kind": "future_task", "result_schema": "future/9", "cancellation": false,
                      "requires_local_model": true, "request_schema": "task-request/9", "run_schema": "task-run/9"])
        future["tasks"] = tasks
        for payload in [fixture, future] {
            let capabilities = try JSONDecoder().decode(TaskCapabilities.self, from: JSONSerialization.data(withJSONObject: payload))
            let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
            let coordinator = InferenceTaskCoordinator(api: FakeInferenceTaskAPI(record: record, capabilities: capabilities),
                                                     artifactRoot: URL(fileURLWithPath: "/tasks"))
            coordinator.classificationDraft.state = "Refund request"
            coordinator.classificationDraft.questions[0].instructions = "Choose the correct team"
            await coordinator.start(kind: .classification, model: Self.libraryModel(type: .classification, path: record.modelPath))
            XCTAssertEqual(coordinator.selectedTask?.id, record.id)
            XCTAssertFalse(coordinator.needsEngineSetup)
            XCTAssertNil(coordinator.error)
        }
    }

    @MainActor
    func testSelectedTaskContractRefusalsPreserveDraftAndIdentifyTheMismatch() async throws {
        let fixture = try Self.engineCapabilitiesFixture()
        let cases: [(field: String, value: Any, detail: String)] = [
            ("schema", "task-capabilities/9", "task-capabilities/9"),
            ("request_schema", "task-request/9", "task-request/9"),
            ("run_schema", "task-run/9", "task-run/9"),
            ("missing", true, "classification"),
            ("requires_local_model", false, "local model"),
            ("task.request_schema", "task-request/9", "task-request/9"),
            ("task.run_schema", "task-run/9", "task-run/9")
        ]
        for example in cases {
            var payload = fixture
            // Keep unrelated future kinds out of this test: rejection must be
            // caused by the selected contract, not the former global gate.
            var tasks = try XCTUnwrap(payload["tasks"] as? [[String: Any]])
                .filter { $0["kind"] as? String == "classification" }
            if example.field == "missing" { tasks = [] }
            else if example.field == "requires_local_model" { tasks[0][example.field] = example.value }
            else if example.field.hasPrefix("task.") { tasks[0][String(example.field.dropFirst(5))] = example.value }
            else { payload[example.field] = example.value }
            payload["tasks"] = tasks
            let capabilities = try JSONDecoder().decode(TaskCapabilities.self, from: JSONSerialization.data(withJSONObject: payload))
            let record = try JSONDecoder().decode(TaskRecord.self, from: Data(Self.publicSummary.utf8))
            let api = FakeInferenceTaskAPI(record: record, capabilities: capabilities)
            let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: URL(fileURLWithPath: "/tasks"))
            coordinator.classificationDraft.state = "Refund request"
            coordinator.classificationDraft.questions[0].instructions = "Choose the correct team"
            await coordinator.start(kind: .classification, model: Self.libraryModel(type: .classification, path: record.modelPath))
            let starts = await api.startEvidence()
            XCTAssertTrue(starts.isEmpty, example.field)
            XCTAssertNil(coordinator.selectedTask, example.field)
            XCTAssertEqual(coordinator.classificationDraft.state, "Refund request", example.field)
            XCTAssertTrue(coordinator.needsEngineSetup, example.field)
            XCTAssertTrue(coordinator.error?.contains(example.detail) == true, example.field)
        }
    }

    private static func engineCapabilitiesFixture() throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("tests/fixtures/task-capabilities.json"))) as? [String: Any])
    }

    private static let taskCapabilities = try! JSONDecoder().decode(TaskCapabilities.self, from: Data(#"{"schema":"task-capabilities/1","request_schema":"task-request/1","run_schema":"task-run/1","tasks":[{"kind":"classification","result_schema":"decide/1","cancellation":true,"requires_local_model":true,"model_verification":true},{"kind":"music_generation","result_schema":"music/1","cancellation":true,"requires_local_model":true,"model_verification":true}]}"#.utf8))

    private static func libraryModel(type: ModelTaskType, path: String? = nil, architecture: String? = nil,
                                     musicIsTurbo: Bool? = nil) -> LibraryModel {
        var item = ModelItem(path: path ?? "/Models/\(type.rawValue)", name: "local-model", bytes: 100, modifiedAt: nil,
                             shard: nil, modelKey: nil, architecture: architecture, quantization: nil, parameters: nil,
                             structure: nil, signature: nil, companion: nil, readable: true, status: "ready",
                             outputs: [], tensorCount: nil, error: nil,
                             task: ModelTask(type: type, useCases: [], source: "test", confidence: "high"))
        item.musicIsTurbo = musicIsTurbo
        return LibraryModel(item: item, readiness: .ready)
    }

    private static func taskRecord(id: String, kind: String, state: String, modelPath: String,
                                   request: TaskArtifactReference) throws -> TaskRecord {
        let summary = #"{"schema":"task-run/1","id":"\#(id)","kind":"\#(kind)","state":"\#(state)","model_path":"\#(modelPath)","created_at":"2026-10-17T12:00:00+00:00","started_at":null,"completed_at":"2026-10-17T12:01:00+00:00","cancel_requested":false,"identity":{"backend":"mlx-embeddings","backend_version":"1.0.0","engine_version":"0.7.0","python_version":"3.12.0","model_fingerprint":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"request":{"path":"\#(request.path)","sha256":"\#(request.sha256)","bytes":\#(request.bytes)},"result":null,"error":null,"supervisor":null,"execution":null,"execution_unresolved":false}"#
        return try JSONDecoder().decode(TaskRecord.self, from: Data(summary.utf8))
    }

    private static func taskRecordV2(id: String, kind: String, modelPath: String, request: TaskArtifactReference,
                                     input: TaskArtifactReference?) throws -> TaskRecord {
        let base = try taskRecord(id: id, kind: kind, state: "succeeded", modelPath: modelPath, request: request)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? [String: Any])
        object["schema"] = "task-run/2"
        object["input_artifact"] = input.map { ["path": $0.path, "sha256": $0.sha256, "bytes": $0.bytes] as [String: Any] } ?? NSNull()
        return try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func taskRecordV3(id: String, kind: String, modelPath: String, request: TaskArtifactReference,
                                     inputs: [String: Any]) throws -> TaskRecord {
        let base = try taskRecord(id: id, kind: kind, state: "succeeded", modelPath: modelPath, request: request)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? [String: Any])
        object["schema"] = "task-run/3"
        object["input_artifacts"] = inputs
        return try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func pngData() throws -> Data {
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                  isPlanar: false, colorSpaceName: .deviceRGB,
                                                  bytesPerRow: 4, bitsPerPixel: 32))
        image.setColor(.systemRed, atX: 0, y: 0)
        return try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }

    private func assertRejectedPNG(_ reference: TaskArtifactReference, taskID: String, root: URL,
                                   file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await TaskArtifactVerifier.verifyPNG(reference: reference, taskID: taskID, root: root)
            XCTFail("Expected a corrupt PNG to be rejected", file: file, line: line)
        } catch { }
    }

    private func assertRejectedVideo(_ reference: TaskArtifactReference, taskID: String, root: URL,
                                     file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await TaskArtifactVerifier.verifyVideo(reference: reference, taskID: taskID, root: root)
            XCTFail("Expected an invalid or non-video artifact to be rejected", file: file, line: line)
        } catch { }
    }

    func testArtifactVerifierAcceptsTaskOwnedJSONAndAudioAndDecodesRequest() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let request = Data(#"{"schema":"task-request/1","kind":"classification","model_path":"/Models/laya","parameters":{"state":"refund request","questions":{"route":{"type":"choice","instructions":"Route this request","criteria":["billing","other"]}}}}"#.utf8)
        let result = Data(#"{"answers":{"route":{"type":"choice","choice":"billing","future":true}}}"#.utf8)
        let audio = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00, 0x57, 0x41, 0x56, 0x45])
        let requestURL = try fixture.write("request.json", data: request)
        let resultURL = try fixture.write("result.json", data: result)
        let audioURL = try fixture.write("output.wav", data: audio)

        let verifiedRequest = try await TaskArtifactVerifier.verify(reference: fixture.reference(requestURL, data: request), taskID: fixture.taskID, root: fixture.root)
        XCTAssertEqual(verifiedRequest.request?.kind, .classification)
        XCTAssertEqual(verifiedRequest.data, request)
        let verifiedResult = try await TaskArtifactVerifier.verify(reference: fixture.reference(resultURL, data: result), taskID: fixture.taskID, root: fixture.root)
        XCTAssertEqual(verifiedResult.json?.objectValue?["answers"]?.objectValue?["route"]?.objectValue?["future"], .bool(true))
        let verifiedAudio = try await TaskArtifactVerifier.verify(reference: fixture.reference(audioURL, data: audio), taskID: fixture.taskID, root: fixture.root)
        XCTAssertEqual(verifiedAudio.url, audioURL)
        XCTAssertNil(verifiedAudio.json)
    }

    func testArtifactVerifierRejectsUnownedPathsChangedBytesAndInvalidRequests() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let valid = Data(#"{"schema":"task-request/1","kind":"music_generation","model_path":"/Models/music","parameters":{"caption":"music"}}"#.utf8)
        let path = try fixture.write("request.json", data: valid)
        let reference = fixture.reference(path, data: valid)

        await assertRejected(TaskArtifactReference(path: path.path + "/../request.json", sha256: reference.sha256, bytes: reference.bytes), taskID: fixture.taskID, root: fixture.root)
        await assertRejected(reference, taskID: "../\(fixture.taskID)", root: fixture.root)
        await assertRejected(TaskArtifactReference(path: path.path, sha256: String(repeating: "0", count: 64), bytes: reference.bytes), taskID: fixture.taskID, root: fixture.root)
        await assertRejected(TaskArtifactReference(path: path.path, sha256: reference.sha256, bytes: reference.bytes + 1), taskID: fixture.taskID, root: fixture.root)
        await assertRejected(TaskArtifactReference(path: fixture.root.appendingPathComponent("outside.json").path, sha256: reference.sha256, bytes: reference.bytes), taskID: fixture.taskID, root: fixture.root)

        let invalidRequest = Data(#"{"schema":"task-request/1","kind":"music_generation","model_path":"relative","parameters":{}}"#.utf8)
        try invalidRequest.write(to: path)
        await assertRejected(fixture.reference(path, data: invalidRequest), taskID: fixture.taskID, root: fixture.root)

        let extraMember = Data(#"{"schema":"task-request/1","kind":"music_generation","model_path":"/Models/music","parameters":{"caption":"music"},"future_semantics":{"mode":"x"}}"#.utf8)
        try extraMember.write(to: path)
        await assertRejected(fixture.reference(path, data: extraMember), taskID: fixture.taskID, root: fixture.root)

        let missing = fixture.root.appendingPathComponent("artifacts/\(fixture.taskID)/missing.json")
        await assertRejected(TaskArtifactReference(path: missing.path, sha256: String(repeating: "a", count: 64), bytes: 0), taskID: fixture.taskID, root: fixture.root)
    }

    func testArtifactVerifierRejectsSymlinkAndNonRegularArtifact() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let data = Data("payload".utf8)
        let external = fixture.root.appendingPathComponent("outside")
        try data.write(to: external)
        let link = fixture.artifactDirectory.appendingPathComponent("linked.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        await assertRejected(fixture.reference(link, data: data), taskID: fixture.taskID, root: fixture.root)

        let directory = fixture.artifactDirectory.appendingPathComponent("directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        await assertRejected(TaskArtifactReference(path: directory.path, sha256: String(repeating: "a", count: 64), bytes: 0), taskID: fixture.taskID, root: fixture.root)

        let pipe = fixture.artifactDirectory.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        await assertRejected(TaskArtifactReference(path: pipe.path, sha256: String(repeating: "a", count: 64), bytes: 0), taskID: fixture.taskID, root: fixture.root)

        let intermediate = fixture.root.appendingPathComponent("artifacts/\(fixture.taskID)-link")
        try FileManager.default.createSymbolicLink(at: intermediate, withDestinationURL: fixture.artifactDirectory)
        let throughDirectoryLink = intermediate.appendingPathComponent("linked.json")
        await assertRejected(fixture.reference(throughDirectoryLink, data: data), taskID: fixture.taskID, root: fixture.root)
    }

    private func assertRejected(_ reference: TaskArtifactReference, taskID: String, root: URL, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await TaskArtifactVerifier.verify(reference: reference, taskID: taskID, root: root)
            XCTFail("Expected unsafe or invalid artifact to be rejected", file: file, line: line)
        } catch { }
    }

    private static let publicSummary = #"{"schema":"task-run/1","id":"11111111-1111-4111-8111-111111111111","kind":"classification","state":"starting","model_path":"/Models/laya","created_at":"2026-10-17T12:00:00+00:00","started_at":null,"completed_at":null,"cancel_requested":false,"identity":{"backend":"mlx-embeddings","backend_version":"1.0.0","engine_version":"0.7.0","python_version":"3.12.0","model_fingerprint":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"request":{"path":"/tasks/artifacts/11111111-1111-4111-8111-111111111111/request.json","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","bytes":100},"result":null,"error":null,"supervisor":null,"execution":null,"execution_unresolved":false}"#
}

private actor InferenceTaskGate {
    let reached: XCTestExpectation
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(_ description: String) { reached = XCTestExpectation(description: description) }

    func pause() async {
        reached.fulfill()
        if !released { await withCheckedContinuation { waiter = $0 } }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private actor FakeInferenceTaskAPI: InferenceTaskAPI {
    enum FirstCapabilityOutcome { case rejected, failed }

    private let record: TaskRecord
    private var capabilities: TaskCapabilities
    private let startUnknown: Bool
    private let firstCapabilities: TaskCapabilities?
    private let firstCapabilityOutcome: FirstCapabilityOutcome?
    private let gateFirstCapabilities: Bool
    private let listedRecords: [TaskRecord]
    private let historyHasMore: Bool
    private let activeRecords: [TaskRecord]?
    private var statusFails: Bool
    private var statusResponse: TaskRecord?
    private var listFails = false
    private let resultResponse: TaskResultResponse?
    private let startGate: InferenceTaskGate?
    private let statusGate: InferenceTaskGate?
    private let resultGate: InferenceTaskGate?
    private let cancelResponse: TaskRecord?
    private var requests: [TaskRequest] = []
    private var resultIDs: [String] = []
    private var activeInventoryReads = 0
    private var capabilityCalls = 0
    private var firstCapabilitiesReached = false
    private var firstCapabilitiesWaiter: CheckedContinuation<Void, Never>?
    private var firstCapabilitiesRelease: CheckedContinuation<Void, Never>?
    private var statusCalls = 0
    private var statusWaiter: CheckedContinuation<Void, Never>?
    private var statusWaitAfter = 0
    private var cancelled: [String] = []

    init(record: TaskRecord, capabilities: TaskCapabilities, startUnknown: Bool = false,
         firstCapabilities: TaskCapabilities? = nil, firstCapabilityOutcome: FirstCapabilityOutcome? = nil,
         gateFirstCapabilities: Bool = false, listedRecords: [TaskRecord] = [], historyHasMore: Bool = false, statusFails: Bool = false,
         resultResponse: TaskResultResponse? = nil, activeRecords: [TaskRecord]? = nil,
         startGate: InferenceTaskGate? = nil, statusGate: InferenceTaskGate? = nil, resultGate: InferenceTaskGate? = nil,
         cancelResponse: TaskRecord? = nil) {
        self.record = record
        self.capabilities = capabilities
        self.startUnknown = startUnknown
        self.firstCapabilities = firstCapabilities
        self.firstCapabilityOutcome = firstCapabilityOutcome
        self.gateFirstCapabilities = gateFirstCapabilities
        self.listedRecords = listedRecords
        self.historyHasMore = historyHasMore
        self.activeRecords = activeRecords
        self.statusFails = statusFails
        self.resultResponse = resultResponse
        self.startGate = startGate
        self.statusGate = statusGate
        self.resultGate = resultGate
        self.cancelResponse = cancelResponse
    }

    func taskCapabilities() async throws -> TaskCapabilities {
        capabilityCalls += 1
        if capabilityCalls == 1 && gateFirstCapabilities {
            firstCapabilitiesReached = true
            firstCapabilitiesWaiter?.resume()
            firstCapabilitiesWaiter = nil
            await withCheckedContinuation { firstCapabilitiesRelease = $0 }
        }
        if capabilityCalls == 1, let firstCapabilityOutcome {
            switch firstCapabilityOutcome {
            case .rejected: return firstCapabilities ?? capabilities
            case .failed: throw TaskProtocolError.unsupportedCapability
            }
        }
        return capabilities
    }
    func setCapabilities(_ value: TaskCapabilities) { capabilities = value }
    func taskStart(_ request: TaskRequest) async throws -> TaskRecord {
        requests.append(request)
        if requests.count == 1 { await startGate?.pause() }
        if startUnknown { throw TaskStartOutcomeUnknown() }
        return record
    }
    func taskStatus(id: String) async throws -> TaskRecord {
        statusCalls += 1
        if statusCalls > statusWaitAfter { statusWaiter?.resume(); statusWaiter = nil }
        if statusCalls == 1 { await statusGate?.pause() }
        if statusFails { throw TaskProtocolError.unsupportedCapability }
        return statusResponse ?? record
    }
    func taskList(limit: Int) async throws -> TaskPage {
        if listFails { throw TaskProtocolError.unsupportedCapability }
        return TaskPage(tasks: listedRecords, hasMore: historyHasMore)
    }
    func taskActiveList() async throws -> TaskPage {
        activeInventoryReads += 1
        if let activeRecords { return TaskPage(tasks: activeRecords, hasMore: false) }
        return try await taskList(limit: 100)
    }
    func taskResult(id: String) async throws -> TaskResultResponse {
        resultIDs.append(id)
        if resultIDs.count == 1 { await resultGate?.pause() }
        guard let resultResponse else { throw TaskProtocolError.unsupportedCapability }
        return resultResponse
    }
    func taskCancel(id: String) async throws -> TaskRecord { cancelled.append(id); return cancelResponse ?? record }
    func taskVerifyModel(id: String) async throws -> TaskModelVerification {
        TaskModelVerification(id: id, modelPath: record.modelPath, modelFingerprint: "test", matches: true)
    }
    func startEvidence() -> [TaskRequest] { requests }
    func resultRequestIDs() -> [String] { resultIDs }
    func cancelledIDs() -> [String] { cancelled }
    func waitForFirstCapabilities() async {
        if firstCapabilitiesReached { return }
        await withCheckedContinuation { firstCapabilitiesWaiter = $0 }
    }
    func releaseFirstCapabilities() { firstCapabilitiesRelease?.resume(); firstCapabilitiesRelease = nil }
    func waitForStatusCall(after previousCount: Int) async {
        if statusCalls > previousCount { return }
        statusWaitAfter = previousCount
        await withCheckedContinuation { statusWaiter = $0 }
    }
    func statusCallCount() -> Int { statusCalls }
    func activeInventoryReadCount() -> Int { activeInventoryReads }
    func setStatusResponse(_ record: TaskRecord) { statusResponse = record }
    func allowStatusReads() { statusFails = false }
    func failListReads() { listFails = true }
    func allowListReads() { listFails = false }
}

private struct TaskAcceptanceReceipt: Codable {
    let kind: String
    let modelPath: String
    let agentPath: String
    let taskID: String
    var state: String
    var identity: TaskIdentitySummary
    let requestArtifact: TaskArtifactReference
    var resultArtifact: TaskArtifactReference?
    var resultDigest: String?
    var outputArtifact: TaskArtifactReference?
    var outputDigest: String?
    var inputArtifact: TaskArtifactReference?
    var inputDigest: String?
    let suppliedInputDigest: String?
    let submittedInputPath: String?
    var transcript: String?
    var audioMetadata: [String: Int]?
    var imageMetadata: [String: Int]?
    var videoMetadata: [String: Double]?
    var terminal: Bool
    var pendingFailure: String?

    init(kind: String, modelPath: String, agentPath: String, taskID: String, state: String,
         identity: TaskIdentitySummary, requestArtifact: TaskArtifactReference,
         resultArtifact: TaskArtifactReference?, resultDigest: String?, outputArtifact: TaskArtifactReference?,
         outputDigest: String?, inputArtifact: TaskArtifactReference?, inputDigest: String?,
         suppliedInputDigest: String?, submittedInputPath: String?, transcript: String?, audioMetadata: [String: Int]?, imageMetadata: [String: Int]? = nil, videoMetadata: [String: Double]? = nil,
         terminal: Bool, pendingFailure: String? = nil) {
        self.kind = kind
        self.modelPath = modelPath
        self.agentPath = agentPath
        self.taskID = taskID
        self.state = state
        self.identity = identity
        self.requestArtifact = requestArtifact
        self.resultArtifact = resultArtifact
        self.resultDigest = resultDigest
        self.outputArtifact = outputArtifact
        self.outputDigest = outputDigest
        self.inputArtifact = inputArtifact
        self.inputDigest = inputDigest
        self.suppliedInputDigest = suppliedInputDigest
        self.submittedInputPath = submittedInputPath
        self.transcript = transcript
        self.audioMetadata = audioMetadata
        self.imageMetadata = imageMetadata
        self.videoMetadata = videoMetadata
        self.terminal = terminal
        self.pendingFailure = pendingFailure
    }
}

private struct ArtifactFixture {
    let root: URL
    let taskID = "11111111-1111-4111-8111-111111111111"
    let artifactDirectory: URL

    init() throws {
        root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/mlx-workbench-tests", isDirectory: true)
            .appendingPathComponent("mlx-task-artifact-test-\(UUID().uuidString)", isDirectory: true)
        artifactDirectory = root.appendingPathComponent("artifacts/\(taskID)", isDirectory: true)
        try FileManager.default.createDirectory(at: artifactDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func write(_ name: String, data: Data) throws -> URL {
        let path = artifactDirectory.appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: path.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return path
    }

    func reference(_ path: URL, data: Data) -> TaskArtifactReference {
        TaskArtifactReference(path: path.path, sha256: data.sha256Hex, bytes: data.count)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private extension Data {
    var sha256Hex: String { SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}

extension InferenceTaskTests {
    private func reviewedTask(_ fixture: ArtifactFixture, request: TaskRequest, payload: JSONValue,
                              cancelled: Bool = false) throws -> TaskRecord {
        let data = try JSONEncoder().encode(request)
        let requestURL = try fixture.write("request.json", data: data)
        let record = try Self.taskRecord(id: fixture.taskID, kind: request.kind.wireValue, state: "succeeded",
                                         modelPath: request.modelPath, request: fixture.reference(requestURL, data: data))
        let result = try JSONEncoder().encode(payload)
        let resultURL = try fixture.write("result.json", data: result)
        let reference = fixture.reference(resultURL, data: result)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        fields["result"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference))
        fields["cancel_requested"] = cancelled
        return try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    @MainActor
    func testClassificationRecipeReopensChecksChoicesAndRejectsChangedInput() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let question = ClassificationQuestionDraft(name: "route", instructions: "Choose team", type: .choice,
                                                   options: ["billing", "support"])
        let request = try ClassificationDraft(state: "Refund request", questions: [question]).request(modelPath: "/Models/router")
        let payload = JSONValue.object(["answers": .object(["route": .object(["choice": .string("billing")])])])
        let record = try reviewedTask(fixture, request: request, payload: payload)
        let response = TaskResultResponse(task: record, artifact: try XCTUnwrap(record.result), inline: true, result: payload)
        let api = FakeInferenceTaskAPI(record: record, capabilities: Self.taskCapabilities, resultResponse: response)
        let coordinator = InferenceTaskCoordinator(api: api, artifactRoot: fixture.root)
        await coordinator.inspect(id: record.id)
        let input = try await coordinator.reviewInput(for: record)
        let correct = TaskReview(evidence: input.evidence, question: "route", expected: "billing", rating: nil)
        let wrong = TaskReview(evidence: input.evidence, question: "route", expected: "support", rating: nil)
        XCTAssertEqual(try input.verdict(correct), "Match · billing")
        XCTAssertTrue(try input.verdict(wrong).hasPrefix("Mismatch"))
        let file = fixture.root.appendingPathComponent("reviews.json")
        try await TaskReviewStore(file: file).save(correct, for: input, replacing: nil)
        let restored = try await TaskReviewStore(file: file).load(for: input)
        XCTAssertEqual(restored, correct)
        do {
            try await TaskReviewStore(file: file).save(wrong, for: input, replacing: nil)
            XCTFail("Overwrote another review")
        } catch TaskRecipeError.stale {}
        let recipe = TaskRecipe(request, question: "route", expected: "billing")
        let bytes = try recipe.encoded()
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(request.modelPath))
        let decoded = try TaskRecipe.decode(bytes, kind: .classification, modelPath: "/Models/other")
        try coordinator.stageRecipe(decoded, modelPath: "/Models/other")
        XCTAssertEqual(try coordinator.classificationDraft.request(modelPath: "/Models/other").parameters, request.parameters)
        XCTAssertEqual(coordinator.importedClassification?.expected, "billing")
        XCTAssertThrowsError(try TaskRecipe.decode(bytes, kind: .musicGeneration, modelPath: request.modelPath))
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        raw["ignored"] = true
        XCTAssertThrowsError(try TaskRecipe.decode(JSONSerialization.data(withJSONObject: raw),
                                                  kind: .classification, modelPath: request.modelPath))
        try Data("changed".utf8).write(to: URL(fileURLWithPath: record.request.path))
        do { _ = try await coordinator.reviewInput(for: record); XCTFail("Accepted an edited request") }
        catch TaskArtifactVerificationError.changed {}
    }

    func testMusicReviewReopensOnlyForTheOriginalAudioAndNeverTransfersScore() async throws {
        let fixture = try ArtifactFixture()
        defer { fixture.remove() }
        let request = try MusicTaskDraft(caption: "Slow piano").request(modelPath: "/Models/music")
        let audio = Data("RIFF".utf8) + Data([40, 0, 0, 0]) + Data("WAVEfmt ".utf8)
            + Data([16,0,0,0,1,0,1,0,64,31,0,0,128,62,0,0,2,0,16,0])
            + Data("data".utf8) + Data([4,0,0,0,0,0,0,0])
        let url = try fixture.write("output.wav", data: audio)
        let reference = fixture.reference(url, data: audio)
        let output = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(reference))
        let payload = JSONValue.object(["output_artifact": output])
        let task = try reviewedTask(fixture, request: request, payload: payload)
        let input = try await TaskReviewInput.verify(task, root: fixture.root)
        XCTAssertEqual(input.evidence.audioHash, reference.sha256)
        let review = TaskReview(evidence: input.evidence, question: nil, expected: nil, rating: 4)
        let urlStore = fixture.root.appendingPathComponent("reviews.json")
        try await TaskReviewStore(file: urlStore).save(review, for: input, replacing: nil)
        let reopened = try await TaskReviewInput.verify(task, root: fixture.root)
        let saved = try await TaskReviewStore(file: urlStore).load(for: reopened)
        XCTAssertEqual(saved, review)
        XCTAssertTrue(try reopened.verdict(review).contains("4/5"))
        let bytes = try TaskRecipe(request).encoded()
        let recipe = try TaskRecipe.decode(bytes, kind: .musicGeneration, modelPath: request.modelPath)
        XCTAssertEqual(try recipe.request(request.modelPath), request)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("rating"))
        let changed = try reviewedTask(fixture, request: MusicTaskDraft(caption: "Organ").request(modelPath: request.modelPath),
                                       payload: payload)
        let resumed = try await TaskReviewInput.verify(changed, root: fixture.root)
        do { _ = try await TaskReviewStore(file: urlStore).load(for: resumed); XCTFail("Reused a stale score") }
        catch TaskRecipeError.stale {}
        let cancelled = try reviewedTask(fixture, request: request, payload: payload, cancelled: true)
        do { _ = try await TaskReviewInput.verify(cancelled, root: fixture.root); XCTFail("Accepted cancellation") }
        catch TaskRecipeError.changed {}
        try FileManager.default.removeItem(at: url)
        do { _ = try await TaskReviewInput.verify(task, root: fixture.root); XCTFail("Missing WAV") } catch {}
    }

    func testSourceSeparationDraftValidatesSAMAudioAnchorsAndPartRoundTrip() throws {
        var draft = SourceSeparationTaskDraft(
            audioPath: "/Audio/mix.wav",
            part: .rest,
            prompt: "drums",
            anchors: [
                SeparationAnchorDraft(include: true, start: "0.5", end: "2.5"),
                SeparationAnchorDraft(include: false, start: "4.0", end: "6.0"),
            ]
        )
        let request = try draft.request(modelPath: "/Models/sam-audio", requiresPrompt: true)
        XCTAssertEqual(request.kind, .sourceSeparation)
        XCTAssertEqual(request.schema, "task-request/2")
        XCTAssertEqual(request.parameters["part"], .string("rest"))
        XCTAssertEqual(request.parameters["prompt"], .string("drums"))
        XCTAssertEqual(request.parameters["anchors"]?.arrayValue?.count, 2)

        let vocalRequest = try draft.request(modelPath: "/Models/vocals", requiresPrompt: false)
        XCTAssertNil(vocalRequest.parameters["prompt"])
        XCTAssertNil(vocalRequest.parameters["anchors"])
        var unsupportedFile = draft
        unsupportedFile.audioPath = "/Audio/mix.m4a"
        XCTAssertThrowsError(try unsupportedFile.request(modelPath: "/Models/vocals", requiresPrompt: false))

        var reloaded = SourceSeparationTaskDraft()
        try reloaded.load(request, retainedAudioPath: "/Audio/retained.wav")
        XCTAssertEqual(reloaded.part, .rest)
        XCTAssertEqual(reloaded.prompt, "drums")
        XCTAssertEqual(reloaded.anchors.count, 2)
        XCTAssertEqual(reloaded.anchors[0].include, true)
        XCTAssertEqual(reloaded.anchors[1].include, false)

        // Overlapping spans and out-of-range spans fail closed.
        draft.anchors = [
            SeparationAnchorDraft(include: true, start: "0", end: "3"),
            SeparationAnchorDraft(include: false, start: "2", end: "5"),
        ]
        XCTAssertNotNil(draft.validationError(requiresPrompt: true))
        XCTAssertThrowsError(try draft.request(modelPath: "/Models/sam-audio", requiresPrompt: true))

        draft.anchors = [SeparationAnchorDraft(include: true, start: "0", end: "11")]
        XCTAssertNotNil(draft.validationError(requiresPrompt: true))

        draft.anchors = []
        draft.prompt = ""
        XCTAssertNotNil(draft.validationError(requiresPrompt: true))
        XCTAssertNil(draft.validationError(requiresPrompt: false))
    }

    func testImageSegmentationDraftValidatesBoxPointsAndRoundTrips() throws {
        var draft = ImageSegmentationTaskDraft(
            imagePath: "/Images/photo.png",
            x1: "10", y1: "20", x2: "300", y2: "400",
            maskThreshold: "0.25",
            points: [
                SegmentationPointDraft(x: "120", y: "180", include: true),
                SegmentationPointDraft(x: "20", y: "30", include: false),
            ]
        )
        let request = try draft.request(modelPath: "/Models/sam2")
        XCTAssertEqual(request.kind, .imageSegmentation)
        XCTAssertEqual(request.schema, "task-request/2")
        XCTAssertEqual(request.parameters["labels"], .array([.number(1), .number(0)]))

        var reloaded = ImageSegmentationTaskDraft()
        try reloaded.load(request, retainedImagePath: "/Images/retained.png")
        XCTAssertEqual(reloaded.x1, "10")
        XCTAssertEqual(reloaded.y2, "400")
        XCTAssertEqual(reloaded.points.count, 2)
        XCTAssertEqual(reloaded.points[0].include, true)
        XCTAssertEqual(reloaded.points[1].include, false)

        draft.x2 = "5"
        XCTAssertThrowsError(try draft.request(modelPath: "/Models/sam2"))
    }

    func testMusicDraftSupportsAceStepModesStructureAndInstrumentalToggle() throws {
        var draft = MusicTaskDraft(caption: "Acoustic guitar ballad")
        draft.instrumental = true
        draft.task = .complete
        draft.sourcePath = "/Audio/vocals.wav"
        draft.selectedTracks = ["guitar", "drums"]
        draft.bpm = "112"
        draft.timeSignature = 3
        draft.key = "F# minor"
        draft.steps = 48
        draft.guidance = "7.5"
        draft.plannerMode = .auto
        let request = try draft.request(modelPath: "/Models/acestep")
        XCTAssertEqual(request.parameters["lyrics"], .string("[instrumental]"))
        XCTAssertEqual(request.parameters["task"], .string("complete"))
        XCTAssertEqual(request.parameters["tracks"], .array([.string("drums"), .string("guitar")]))
        XCTAssertEqual(request.parameters["bpm"], .number(112))
        XCTAssertEqual(request.parameters["time_signature"], .number(3))
        XCTAssertEqual(request.parameters["steps"], .number(48))

        var reloaded = MusicTaskDraft()
        try reloaded.load(request)
        XCTAssertTrue(reloaded.instrumental)
        XCTAssertEqual(reloaded.task, .complete)
        XCTAssertEqual(reloaded.selectedTracks, ["drums", "guitar"])
        XCTAssertEqual(reloaded.bpm, "112")
        XCTAssertEqual(reloaded.timeSignature, 3)
        XCTAssertEqual(reloaded.key, "F# minor")
    }

    func testRepaintRequiresAnExplicitEngineWindow() throws {
        var draft = MusicTaskDraft(caption: "Acoustic guitar", task: .repaint, sourcePath: "/Audio/source.wav")
        let path = "/Models/acestep-v15-base"
        XCTAssertThrowsError(try draft.request(modelPath: path))
        draft.repaintStart = "0"
        XCTAssertThrowsError(try draft.request(modelPath: path))
        draft.repaintEnd = "601"
        XCTAssertThrowsError(try draft.request(modelPath: path))
        draft.repaintEnd = "600"
        let request = try draft.request(modelPath: path)
        XCTAssertEqual(request.parameters["repaint_start"], .number(0))
        XCTAssertEqual(request.parameters["repaint_end"], .number(600))
    }

    func testSwitchingMusicModelsUsesTheirModesAndStepLimits() throws {
        let base = Self.libraryModel(type: .musicGeneration, path: "/Models/acestep-v15-xl-base", architecture: "acestep")
        let turbo = Self.libraryModel(type: .musicGeneration, path: "/Models/acestep-v15-turbo", architecture: "acestep", musicIsTurbo: true)
        let sft = Self.libraryModel(type: .musicGeneration, path: "/Models/acestep-v15-sft", architecture: "acestep")
        let other = Self.libraryModel(type: .musicGeneration, path: "/Models/minimax", architecture: "minimax_music3")
        var draft = MusicTaskDraft(caption: "Acoustic guitar", task: .complete, sourcePath: "/Audio/source.wav",
                                   referencePath: "/Audio/reference.wav", selectedTracks: ["guitar"], bpm: "112", guidance: "7.5")
        let baseRequest = try draft.forModel(base).request(modelPath: base.item.path, maximumSteps: base.musicStepLimit)
        XCTAssertEqual(baseRequest.parameters["task"], .string("complete"))
        XCTAssertFalse(sft.musicModes.contains(.complete))
        let turboRequest = try draft.forModel(turbo).request(modelPath: turbo.item.path, maximumSteps: turbo.musicStepLimit)
        XCTAssertNil(turboRequest.parameters["task"])
        XCTAssertEqual(turboRequest.parameters["steps"], .number(20))
        let otherRequest = try draft.forModel(other).request(modelPath: other.item.path, maximumSteps: other.musicStepLimit)
        XCTAssertEqual(Set(otherRequest.parameters.keys), ["caption", "duration", "steps", "seed"])
        draft.steps = 31
        XCTAssertThrowsError(try draft.forModel(other).request(modelPath: other.item.path, maximumSteps: other.musicStepLimit))
        XCTAssertThrowsError(try draft.forModel(turbo).request(modelPath: turbo.item.path, maximumSteps: turbo.musicStepLimit))
    }

    func testSpeakTranscribeVideoAndMeshDraftsSupportRealEngineParameters() throws {
        var clone = SpeakTaskDraft(mode: .clone, text: "Hello world")
        clone.refAudioPath = "/Audio/ref.wav"
        clone.refText = "Reference phrase"
        clone.temperature = "0.6"
        clone.topP = "0.9"
        clone.seed = "7"
        let cloneReq = try clone.request(modelPath: "/Models/tts")
        XCTAssertEqual(cloneReq.parameters["ref_audio"], .string("/Audio/ref.wav"))
        XCTAssertEqual(cloneReq.parameters["ref_text"], .string("Reference phrase"))
        var cloneLoaded = SpeakTaskDraft()
        try cloneLoaded.load(cloneReq)
        XCTAssertEqual(cloneLoaded.mode, .clone)
        cloneLoaded.mode = .standard
        XCTAssertNil(try cloneLoaded.request(modelPath: "/Models/tts").parameters["ref_text"])
        cloneLoaded.mode = .design
        cloneLoaded.instruct = "Warm calm narrator"
        XCTAssertNil(try cloneLoaded.request(modelPath: "/Models/tts").parameters["ref_text"])

        var design = SpeakTaskDraft(mode: .design, text: "Hello", instruct: "Warm calm narrator")
        let designReq = try design.request(modelPath: "/Models/tts")
        XCTAssertEqual(designReq.parameters["instruct"], .string("Warm calm narrator"))
        design.instruct = ""
        XCTAssertThrowsError(try design.request(modelPath: "/Models/tts"))

        var transcribe = TranscribeTaskDraft(audioPath: "/Audio/clip.wav", language: "en")
        transcribe.words = true
        transcribe.prompt = "MLX Workbench"
        transcribe.temperature = "0.2"
        transcribe.delayMs = "500"
        transcribe.frameLen = "1.5"
        let trReq = try transcribe.request(modelPath: "/Models/whisper")
        XCTAssertEqual(trReq.parameters["words"], .bool(true))
        XCTAssertEqual(trReq.parameters["delay_ms"], .number(500))

        var video = VideoGenerationTaskDraft(prompt: "Camera orbits lighthouse")
        video.imagePath = "/Images/first.png"
        video.audioPath = "/Audio/score.wav"
        video.audioStart = "2.5"
        let vidReq = try video.request(modelPath: "/Models/ltx")
        XCTAssertEqual(vidReq.parameters["image"], .string("/Images/first.png"))
        XCTAssertEqual(vidReq.parameters["audio"], .string("/Audio/score.wav"))
        XCTAssertEqual(vidReq.parameters["audio_start"], .number(2.5))
        let textOnly = Self.libraryModel(type: .videoGeneration, path: "/Models/wan", architecture: "wan")
        let textOnlyRequest = try video.forModel(textOnly).request(modelPath: textOnly.item.path)
        XCTAssertEqual(textOnlyRequest.parameters, ["prompt": .string(video.prompt)])
        let ltx = Self.libraryModel(type: .videoGeneration, path: "/Models/ltx", architecture: "ltx2")
        XCTAssertEqual(try video.forModel(ltx).request(modelPath: ltx.item.path), vidReq)
        video.audioPath = ""
        let imageOnlyRequest = try video.forModel(ltx).request(modelPath: ltx.item.path)
        XCTAssertNil(imageOnlyRequest.parameters["audio"])
        XCTAssertNil(imageOnlyRequest.parameters["audio_start"])

        var mesh = MeshGenerationTaskDraft(imagePath: "/Images/obj.png")
        mesh.noTexture = true
        mesh.decimateAggression = "5"
        mesh.ssSteps = "12"
        mesh.slatGuidance = "4.5"
        let meshReq = try mesh.request(modelPath: "/Models/trellis")
        XCTAssertEqual(meshReq.parameters["no_texture"], .bool(true))
        XCTAssertEqual(meshReq.parameters["decimate_aggression"], .number(5))
        XCTAssertEqual(meshReq.parameters["ss_steps"], .number(12))
        XCTAssertEqual(meshReq.parameters["slat_guidance"], .number(4.5))
    }
}
