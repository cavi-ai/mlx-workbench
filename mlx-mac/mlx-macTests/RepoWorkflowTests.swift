import Foundation
import XCTest

@testable import mlx_workbench

@MainActor
final class RepoWorkflowTests: XCTestCase {
    private var repoCalls: [RepoConversionRequest] = []
    private var repoStarts: [RepoConversionRequest] = []
    private var beforeRepoPreviewReturns: (() -> Void)?

    private func resolution(verdict: IntakeVerdict = .convertible, backend: String? = "mlx-audio") throws -> IntakeResolution {
        let json = """
        {"schema":"intake/1","source":{"input":"openai/whisper-tiny","repo":"openai/whisper-tiny","revision":"main","file":null,"url":"https://huggingface.co/openai/whisper-tiny"},
         "verdict":"\(verdict.rawValue)","reasons":[],"backend":\(backend.map { "\"\($0)\"" } ?? "null"),"backend_installed":true,"model_type":"whisper",
         "components":[],"task":{"type":"speech_to_text","use_cases":["transcription"],"source":"pipeline_tag","confidence":"confirmed"},
         "custom_code":false,"gated":false,"library_name":"transformers","pipeline_tag":"automatic-speech-recognition","transformers_version":null,
         "bytes":151000000,"q_bits":[4,8],"files":{"safetensors":1,"gguf":[],"python":[]},"warnings":[]}
        """
        return try JSONDecoder().decode(IntakeResolution.self, from: Data(json.utf8))
    }

    private func coordinator() -> ModelWorkflowCoordinator {
        var api = ModelWorkflowAPI(
            convertPreview: { _, _, _ in XCTFail("GGUF preview must not run for a repo source"); return [:] },
            convertStart: { _, _, _, _ in XCTFail("GGUF start must not run for a repo source"); return [:] },
            convertStatus: { [weak self] in
                (self?.repoStarts ?? []).map {
                    Job(receipt: "repo-receipt", repo: $0.repo, source: nil, qBits: $0.qBits, out: $0.output, pid: 42,
                        logPath: nil, startedAt: nil, completedAt: nil, state: "running")
                }
            },
            servePreview: { _, _, _ in [:] },
            serveStart: { _, _, _, _ in [:] },
            serveStatus: { [] },
            serveStop: { _ in [:] }
        )
        api.convertRepoPreview = { [weak self] request in
            self?.repoCalls.append(request)
            self?.beforeRepoPreviewReturns?()
            return ["preview_hash": "repo-hash"]
        }
        api.convertRepoStart = { [weak self] request, _ in
            self?.repoStarts.append(request)
            return ["receipt": ["pid": 42]]
        }
        return ModelWorkflowCoordinator(api: api, persistence: ModelWorkflowPersistence(load: { [] }, upsert: { _ in }))
    }

    func testRepoWorkflowPreviewsAndConfirmsThroughTheBackend() async throws {
        let workflow = coordinator()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("intake-\(UUID().uuidString)").path
        workflow.inspect(intake: try resolution(), outputDirectory: output, qBits: 4, snapshot: nil)
        XCTAssertEqual(workflow.workflow.sourceRepo, "openai/whisper-tiny")
        XCTAssertEqual(workflow.workflow.backend, "mlx-audio")
        XCTAssertEqual(workflow.workflow.outputPath, output + "/whisper-tiny-MLX-4bit")
        await workflow.preview(qBits: 4, out: nil)
        XCTAssertEqual(workflow.workflow.state, .readyToConfirm)
        XCTAssertEqual(repoCalls.first?.repo, "openai/whisper-tiny")
        XCTAssertEqual(repoCalls.first?.backend, "mlx-audio")
        XCTAssertEqual(repoCalls.first?.modelType, "whisper")
        XCTAssertNil(repoCalls.first?.subfolder)
        await workflow.confirm(qBits: 4)
        XCTAssertEqual(workflow.workflow.state, .queued)
        XCTAssertEqual(repoStarts.first?.modelType, "whisper")
        XCTAssertEqual(workflow.workflow.jobReceipt, "repo-receipt")
        XCTAssertEqual(workflow.workflow.sourceRepo, "openai/whisper-tiny")
    }

    /// The destination opened at the configured bit width; an 8-bit preview
    /// must name its own folder, not write 8-bit weights into "-MLX-4bit".
    /// Laya's multilingual folder keeps the requested width until a supported one is selected;
    /// preview and confirm carry the folder and model type.
    func testSubfolderSourceNamesItsDestinationAndKeepsThePortBitLimit() async throws {
        let workflow = coordinator()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("intake-\(UUID().uuidString)").path
        let json = """
        {"schema":"intake/1","source":{"input":"convaiinnovations/laya/multilingual","repo":"convaiinnovations/laya","revision":"main","file":null,
         "subfolder":"multilingual","url":"u"},"verdict":"convertible","reasons":[],"backend":"mlx-embeddings","backend_installed":true,
         "model_type":"laya","components":[],"task":{"type":"classification","use_cases":["classification"],"source":"pipeline_tag","confidence":"confirmed"},
         "custom_code":false,"gated":false,"library_name":"transformers","pipeline_tag":"text-classification","transformers_version":null,
         "bytes":678201636,"download_bytes":678201636,"estimated_output_bytes":{"4":507061436,"8":569287868},"q_bits":[8],
         "files":{"safetensors":1,"gguf":[],"python":[]},"warnings":[]}
        """
        let intake = try JSONDecoder().decode(IntakeResolution.self, from: Data(json.utf8))
        workflow.inspect(intake: intake, outputDirectory: output, qBits: 4, snapshot: nil)
        XCTAssertEqual(workflow.workflow.outputPath, output + "/laya-multilingual-MLX-4bit")
        XCTAssertEqual(workflow.workflow.sourcePath, "hf://convaiinnovations/laya/multilingual")
        let presentation = PrepareWorkflowPresentation(workflow: workflow.workflow)
        XCTAssertEqual(presentation.bitWidths, [8])
        XCTAssertNil(presentation.highlightedBits(selected: 4))
        XCTAssertEqual(presentation.sourceDisplay, "convaiinnovations/laya/multilingual")
        workflow.selectRepoBits(4)
        XCTAssertEqual(workflow.workflow.outputPath, output + "/laya-multilingual-MLX-4bit")
        workflow.selectRepoBits(8)
        XCTAssertEqual(workflow.workflow.outputPath, output + "/laya-multilingual-MLX-8bit")
        await workflow.preview(qBits: 8, out: nil)
        XCTAssertEqual(repoCalls.first, RepoConversionRequest(
            repo: "convaiinnovations/laya", backend: "mlx-embeddings", qBits: 8,
            output: output + "/laya-multilingual-MLX-8bit", modelType: "laya", subfolder: "multilingual"
        ))
        await workflow.confirm(qBits: 8)
        XCTAssertEqual(repoStarts.first?.subfolder, "multilingual")
        XCTAssertEqual(workflow.workflow.state, .queued)
    }

    func testRepoPreviewNamesTheDestinationForTheChosenBits() async throws {
        let workflow = coordinator()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("intake-\(UUID().uuidString)").path
        workflow.inspect(intake: try resolution(), outputDirectory: output, qBits: 4, snapshot: nil)
        await workflow.preview(qBits: 8, out: nil)
        XCTAssertEqual(workflow.workflow.state, .readyToConfirm)
        XCTAssertEqual(repoCalls.first?.qBits, 8)
        XCTAssertEqual(repoCalls.first?.output, output + "/whisper-tiny-MLX-8bit")
        XCTAssertEqual(workflow.workflow.outputPath, output + "/whisper-tiny-MLX-8bit")
        await workflow.confirm(qBits: 8)
        XCTAssertEqual(workflow.workflow.state, .queued)
    }

    /// A 4-bit output already in the library must not block an 8-bit
    /// conversion: the picker moves the destination, and moving back offers
    /// the existing model again.
    func testBitPickerOffersAnotherWidthWhenOneIsConverted() async throws {
        let workflow = coordinator()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("intake-\(UUID().uuidString)").path
        let existing = directory + "/whisper-tiny-MLX-4bit"
        workflow.inspect(intake: try resolution(), outputDirectory: directory, qBits: 4, snapshot: Self.snapshot(output: existing, type: .speechToText))
        XCTAssertEqual(workflow.workflow.state, .existingModelFound)
        let id = workflow.workflow.id

        workflow.selectRepoBits(8)
        XCTAssertEqual(workflow.workflow.state, .inspectingSource)
        XCTAssertEqual(workflow.workflow.outputPath, directory + "/whisper-tiny-MLX-8bit")
        XCTAssertNil(workflow.workflow.completedModelPath)
        XCTAssertEqual(workflow.workflow.id, id)
        await workflow.preview(qBits: 8, out: nil)
        XCTAssertEqual(workflow.workflow.state, .readyToConfirm)
        XCTAssertEqual(repoCalls.first?.output, directory + "/whisper-tiny-MLX-8bit")

        workflow.selectRepoBits(4)
        XCTAssertEqual(workflow.workflow.state, .readyToConfirm, "a previewed intent is not rewritten by the picker")
        let fresh = coordinator()
        fresh.inspect(intake: try resolution(), outputDirectory: directory, qBits: 8, snapshot: Self.snapshot(output: existing, type: .speechToText))
        fresh.selectRepoBits(4)
        XCTAssertEqual(fresh.workflow.state, .existingModelFound)
        XCTAssertEqual(fresh.workflow.completedModelPath, existing)
    }

    func testRepoPreviewRefusesAnOccupiedDestination() async throws {
        let workflow = coordinator()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("intake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: output.appendingPathComponent("whisper-tiny-MLX-4bit"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: output) }
        workflow.inspect(intake: try resolution(), outputDirectory: output.path, qBits: 4, snapshot: nil)
        await workflow.preview(qBits: 4, out: nil)
        XCTAssertEqual(workflow.workflow.state, .failed)
        XCTAssertTrue(repoCalls.isEmpty)
    }

    func testRepoPreviewCannotArmAReplacementWorkflow() async throws {
        let workflow = coordinator()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("intake-\(UUID().uuidString)")
        let intake = try resolution()
        let first = root.appendingPathComponent("first").path
        let second = root.appendingPathComponent("second").path
        workflow.inspect(intake: intake, outputDirectory: first, qBits: 4, snapshot: nil)
        let originalID = workflow.workflow.id
        beforeRepoPreviewReturns = { [weak workflow] in
            workflow?.inspect(intake: intake, outputDirectory: second, qBits: 8, snapshot: nil)
        }

        await workflow.preview(qBits: 4, out: nil)

        XCTAssertNotEqual(workflow.workflow.id, originalID)
        XCTAssertEqual(workflow.workflow.state, .inspectingSource)
        XCTAssertNil(workflow.workflow.previewHash)
        XCTAssertEqual(workflow.workflow.outputPath, second + "/whisper-tiny-MLX-8bit")
    }

    func testCompletionRunsTheCanaryOnlyForTypesThatHaveOne() async throws {
        let verifier = RecordingVerifier()
        for (type, expected, calls) in [
            (ModelTaskType.textToSpeech, ConversionWorkflowState.completed, 0),
            (.speechToText, .verifying, 1),
            (.textLLM, .verifying, 1),
            (.classification, .verifying, 1),
            (.imageGeneration, .verifying, 1),
        ] {
            let workflow = coordinator()
            workflow.completionVerifier = verifier
            verifier.calls = 0
            let output = "/models/mlx/out-\(type.rawValue)"
            workflow.restore(Self.record(output: output))
            await workflow.resolveCompletionAfterFreshScan(snapshot: Self.snapshot(output: output, type: type))
            XCTAssertEqual(workflow.workflow.state, expected, type.rawValue)
            XCTAssertEqual(verifier.calls, calls, type.rawValue)
            if type == .textToSpeech {
                XCTAssertTrue(workflow.workflow.message?.contains("Text-to-speech") ?? false)
            }
        }
    }

    func testScanRootsIncludeTheOutputDirectoryOnce() {
        var config = Config.defaults()
        let gguf = ["/models/gguf"]
        config.mlxRoots = ["/models/mlx", "/models/other"]
        config.outputDir = "/models/mlx"
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: gguf), ["/models/mlx", "/models/other"])
        config.outputDir = "/models/converted"
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: gguf), ["/models/mlx", "/models/other", "/models/converted"])
        config.outputDir = ""
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: gguf), ["/models/mlx", "/models/other"])
    }

    /// GGUF selections do not widen the MLX scope; the managed destination
    /// remains eligible without selecting any other folder.
    func testEmptyMLXRootsIncludeOnlyTheManagedOutput() {
        var config = Config.defaults()
        config.mlxRoots = []
        config.outputDir = "/models/converted"
        let gguf = ["/models/gguf", "/cache/hub"]
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: gguf), ["/models/converted"])
        config.outputDir = ""
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: gguf), [])
    }

    /// An output directory under a scanned root is already covered; a second
    /// root for it listed every converted model twice. Containment is by file
    /// identity, so a case-variant spelling of the root counts as that root.
    func testOutputInsideARootIsNotScannedTwice() {
        var config = Config.defaults()
        config.mlxRoots = ["/Users/f/Models", "/cache/hub"]
        config.outputDir = "/Users/f/models/mlx"
        let sameDirectory = NSString(string: "inode-1")
        let identity: (String) -> NSObject? = { ["/Users/f/Models": sameDirectory, "/Users/f/models": sameDirectory][$0] }
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: ["/Users/f/Models", "/cache/hub"], fileIdentity: identity), ["/Users/f/Models", "/cache/hub"])
        config.mlxRoots = ["/models/gguf"]
        config.outputDir = "/models/gguf/mlx"
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: ["/models/gguf"]), ["/models/gguf"])
        config.outputDir = "/models/ggufs"
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: ["/models/gguf"]), ["/models/gguf", "/models/ggufs"])
    }

    func testFileIdentityTreatsACaseVariantAsTheSameRoot() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("scan-roots-\(UUID().uuidString)")
        let root = base.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("mlx"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let variant = base.appendingPathComponent("models").path
        try XCTSkipUnless(FileManager.default.fileExists(atPath: variant), "case-sensitive volume")
        var config = Config.defaults()
        config.mlxRoots = [root.path]
        config.outputDir = variant + "/mlx"
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: [root.path]), [root.path])
    }

    func testContainmentFollowsASymlinkedSpellingOfEitherPath() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("scan-roots-\(UUID().uuidString)")
        let root = base.appendingPathComponent("models")
        let inside = root.appendingPathComponent("lms")
        let sibling = base.appendingPathComponent("other")
        try fm.createDirectory(at: inside, withIntermediateDirectories: true)
        try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let alias = base.appendingPathComponent("alias")
        let shelf = base.appendingPathComponent("shelf")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        try fm.createSymbolicLink(at: shelf, withDestinationURL: inside)
        let within = { (path: String, root: String) in AppHost.isPath(path, within: root, fileIdentity: AppHost.fileIdentity) }

        XCTAssertTrue(within(alias.path, root.path), "a symlink to the root")
        XCTAssertTrue(within(alias.path + "/lms", root.path), "a folder spelled through a symlink to the root")
        XCTAssertTrue(within(shelf.path, root.path), "a symlink to a folder inside the root")
        XCTAssertTrue(within(inside.path, alias.path), "a root spelled through a symlink")
        XCTAssertFalse(within(sibling.path, root.path))
        XCTAssertFalse(within(root.path, shelf.path))

        var config = Config.defaults()
        config.mlxRoots = [root.path]
        config.outputDir = alias.path + "/mlx"
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: [root.path]), [root.path])
    }

    /// The agent's walk prunes hidden and skipped folders and never descends a symlinked folder.
    func testContainmentStopsWhereTheAgentsWalkStops() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("scan-roots-\(UUID().uuidString)")
        let root = base.appendingPathComponent("models")
        let hidden = root.appendingPathComponent(".cache/out")
        let outside = base.appendingPathComponent("drive/mlx")
        try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("lms"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let linkedOut = root.appendingPathComponent("linked")
        let hiddenAlias = base.appendingPathComponent("out")
        let linkedIn = root.appendingPathComponent("shortcut")
        try fm.createSymbolicLink(at: linkedOut, withDestinationURL: outside)
        try fm.createSymbolicLink(at: hiddenAlias, withDestinationURL: hidden)
        try fm.createSymbolicLink(at: linkedIn, withDestinationURL: root.appendingPathComponent("lms"))
        let within = { (path: String, root: String) in AppHost.isPath(path, within: root, fileIdentity: AppHost.fileIdentity) }

        XCTAssertFalse(within(linkedOut.path, root.path), "a symlinked folder below the root that leaves it")
        XCTAssertFalse(within(linkedOut.path + "/new", root.path))
        XCTAssertFalse(within(hidden.path, root.path), "a hidden folder below the root")
        XCTAssertFalse(within(hiddenAlias.path, root.path), "a symlink into a hidden folder below the root")
        XCTAssertTrue(within(linkedIn.path, root.path), "a symlinked folder below the root that stays in it")
        XCTAssertTrue(within(hidden.path, root.appendingPathComponent(".cache").path))

        var config = Config.defaults()
        config.mlxRoots = [root.path]
        config.outputDir = linkedOut.path
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: []), [root.path, linkedOut.path])
        config.outputDir = hiddenAlias.path
        XCTAssertEqual(AppHost.scanMLXRoots(config, ggufRoots: []), [root.path, hiddenAlias.path])
    }

    func testContainmentFollowsACaseVariantSymlinkAndFallsBackToSpellingForMissingPaths() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("scan-roots-\(UUID().uuidString)")
        let root = base.appendingPathComponent("models")
        try fm.createDirectory(at: root.appendingPathComponent("lms"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createSymbolicLink(at: base.appendingPathComponent("alias"), withDestinationURL: root)
        let within = { (path: String, root: String) in AppHost.isPath(path, within: root, fileIdentity: AppHost.fileIdentity) }

        let missing = base.appendingPathComponent("gone").path
        XCTAssertTrue(within(missing + "/a/b", missing))
        XCTAssertTrue(within(missing + "/a/../b", missing + "/"))
        XCTAssertFalse(within(missing + "s/a", missing))
        XCTAssertFalse(within(missing, root.path))
        XCTAssertTrue(within(base.appendingPathComponent("alias/new/mlx").path, root.path), "a missing folder below a symlink to the root")

        let loop = base.appendingPathComponent("loop")
        try fm.createSymbolicLink(at: loop, withDestinationURL: loop)
        XCTAssertFalse(within(loop.path + "/x", root.path))
        XCTAssertTrue(within(loop.path + "/x", base.path))

        let variant = base.appendingPathComponent("ALIAS").path
        try XCTSkipUnless(fm.fileExists(atPath: variant), "case-sensitive volume")
        XCTAssertTrue(within(variant + "/lms", root.path))
        XCTAssertTrue(within(root.path + "/lms", variant))
    }

    func testPrepareRefreshesStatusOnlyWhileAConversionIsInFlight() {
        let inFlight = [ConversionWorkflowState.queued, .running, .verifying]
        for state in [ConversionWorkflowState.idle, .inspectingSource, .existingModelFound, .previewingConversion, .readyToConfirm,
                      .queued, .running, .completed, .verifying, .verified, .verificationFailed, .failed] {
            XCTAssertEqual(state.isInFlight, inFlight.contains(state), state.rawValue)
        }
    }

    func testPrepareServeRefusesUnsupportedModel() throws {
        let workflow = coordinator()
        let snapshot = Self.snapshot(output: "/models/mlx/asr", type: .other)
        let model = try XCTUnwrap(snapshot.models.first)
        workflow.prepareServe(model: model)
        XCTAssertEqual(workflow.workflow.serveState, .failed)
        XCTAssertTrue(workflow.workflow.errorMessage?.contains("Other") ?? false)
    }

    func testCompareCandidatesExcludeNonServable() throws {
        let asr = try XCTUnwrap(Self.snapshot(output: "/m/asr", type: .speechToText).models.first)
        let chat = try XCTUnwrap(Self.snapshot(output: "/m/chat", type: .textLLM).models.first)
        XCTAssertEqual(ComparePresentation.candidates(from: [asr, chat]).map(\.item.path), ["/m/chat"])
    }

    private static func record(output: String) -> ConversionWorkflow {
        ConversionWorkflow(
            id: UUID(), sourcePath: "hf://org/model", sourceModelKey: nil, sourceSignature: nil,
            outputPath: output, previewHash: "h", jobReceipt: "r", completedModelPath: nil,
            state: .running, serveState: .idle, message: nil, errorMessage: nil,
            createdAt: Date(), updatedAt: Date(), lastKnownAgentState: "running",
            sourceRepo: "org/model", backend: "mlx-audio"
        )
    }

    private static func snapshot(output: String, type: ModelTaskType) -> LibrarySnapshot {
        let task = ModelTask(type: type, useCases: [], source: "registry", confidence: "confirmed")
        let scan = ScanResult(
            roots: nil, models: [],
            outputs: [MLXOutput(path: output, name: "out", modelKey: "out", quantization: QuantInfo(bits: 4, groupSize: 64, modelType: nil), provenance: nil, task: task)],
            pending: [], duplicates: [],
            totals: ScanTotals(gguf: 0, pending: 0, converted: 0, unreadable: 0, bytes: 0, reclaimableBytes: 0)
        )
        return ModelLibraryBuilder.build(scan: scan, hardware: HardwareProfile.current(), now: Date())
    }
}

private final class RecordingVerifier: ConversionCompletionVerifying {
    var calls = 0
    func beginVerification(recordID: UUID, modelPath: String, signature: String?) { calls += 1 }
}
