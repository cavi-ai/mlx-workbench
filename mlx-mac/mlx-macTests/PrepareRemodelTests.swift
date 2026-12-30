import Foundation
import AppKit
import SwiftUI
import XCTest

@testable import mlx_workbench

/// Pure presentation behind the remodeled Prepare route: quantization tiles,
/// the fit verdict, the lock, the pipeline track, the action matrix, the
/// subtitle and the toolbar badge.
final class PrepareRemodelTests: XCTestCase {
    private let stamp = Date(timeIntervalSinceReferenceDate: 1_000_000_000)
    private let hardware = HardwareProfile(chip: "M5", model: nil, memoryBytes: 32_000_000_000, macOSVersion: nil)
    private let allStates: [ConversionWorkflowState] = [
        .idle, .inspectingSource, .existingModelFound, .previewingConversion, .readyToConfirm, .queued,
        .running, .completed, .verifying, .verified, .verificationFailed, .failed,
    ]

    func testAlternativesPrioritizeLinkedReadyModelsAndExcludeUnrelatedItems() {
        func item(_ path: String, _ name: String, status: String = "ready", key: String? = nil,
                  outputs: [String] = [], companion: Bool = false, draft: ModelDraft? = nil) -> LibraryModel {
            LibraryModel(item: ModelItem(path: path, name: name, bytes: 100, modifiedAt: nil, shard: nil,
                modelKey: key, architecture: "qwen35", quantization: "q4", parameters: "27B", structure: nil,
                signature: nil, companion: companion, readable: true, status: status, outputs: outputs,
                tensorCount: nil, error: nil, draft: draft))
        }
        let source = item("/source.gguf", "Qwen3.8-27B-Source", status: "pending", outputs: ["/linked"])
        let linked = item("/linked", "Unrelated linked output")
        let related = item("/related", "Qwen3.8-27B-Other")
        let other = item("/other", "Other-27B-Model")
        let pending = item("/pending", "Qwen3.8-27B-Pending", status: "pending")
        let companion = item("/companion", "Qwen3.8-27B-Vision", companion: true)
        let drafter = item("/drafter", "Qwen3.8-27B-Drafter", draft: ModelDraft(port: nil, target: "target", blockSize: nil))
        let result = PrepareAlternatives.find(source: source, models: [source, related, other, pending, companion, drafter, linked, linked])
        XCTAssertEqual(result.map(\.id), ["/linked", "/related"])
        XCTAssertEqual(result.map(\.linked), [true, false])
        XCTAssertTrue(PrepareAlternatives.find(source: nil, models: [linked]).isEmpty)
        XCTAssertEqual(PrepareAlternatives.find(source: nil, repoID: "org/Qwen3.8-27B-Instruct", models: [related, other]).map(\.id), ["/related"])
        let noCohort = item("/a", "Unknown", status: "pending", key: "qwen35")
        let broadArchitecture = item("/b", "Other", key: "qwen35")
        XCTAssertTrue(PrepareAlternatives.find(source: noCohort, models: [broadArchitecture]).isEmpty)
    }

    func testFloatPrecisionLabelsAreExplicit() {
        XCTAssertEqual(PrepareTile(bits: 16, size: .unknown).widthLabel, "FP16")
        XCTAssertEqual(PrepareTile(bits: 32, size: .unknown).widthLabel, "FP32")
        XCTAssertEqual(PrepareTile(bits: 3, size: .unknown).widthLabel, "3-bit")
    }

    // MARK: - Size per state

    func testRepoTilesCarryTheIntakeEstimatePerWidth() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(
            sourcePath: "hf://org/thing", outputPath: "/models/mlx/thing-MLX-4bit", state: .inspectingSource,
            sourceRepo: "org/thing", estimates: ["4": 400, "8": 800]
        ))
        let tiles = presentation.tiles(actualBytes: nil)
        XCTAssertEqual(tiles.map(\.bits), [4, 8])
        XCTAssertEqual(tiles.map(\.size), [.estimated(400), .estimated(800)])
        XCTAssertTrue(tiles[0].size.text.hasSuffix(" est."))
    }

    func testGGUFTilesHaveNoSize() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(state: .inspectingSource))
        XCTAssertEqual(presentation.tiles(actualBytes: nil).map(\.size), [.unknown, .unknown])
        XCTAssertEqual(PrepareTile.Size.unknown.text, "Size unknown")
    }

    func testVerifiedOutputShowsActualBytesOnlyOnTheConvertedWidth() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(
            sourcePath: "hf://org/thing", outputPath: "/models/mlx/thing-MLX-4bit", state: .verified,
            sourceRepo: "org/thing", estimates: ["4": 400, "8": 800]
        ))
        let tiles = presentation.tiles(actualBytes: 390)
        XCTAssertEqual(tiles[0].size, .actual(390), "actual replaces the estimate on the converted width")
        XCTAssertEqual(tiles[1].size, .estimated(800), "other widths keep their estimate")
        XCTAssertTrue(tiles[0].size.text.hasSuffix("actual"))
    }

    func testActualBytesNeedAKnownConvertedWidth() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(state: .verified))
        XCTAssertNil(presentation.destinationBits)
        XCTAssertEqual(presentation.tiles(actualBytes: 390).map(\.size), [.unknown, .unknown])
    }

    func testRestoredRecordWithoutEstimatesIsUnknown() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(
            sourcePath: "hf://org/thing", outputPath: "/models/mlx/thing-MLX-8bit", state: .readyToConfirm,
            sourceRepo: "org/thing", estimates: nil
        ))
        XCTAssertEqual(presentation.tiles(actualBytes: nil).map(\.size), [.unknown, .unknown])
    }

    func testEstimateIsGeneralizedPerWidthAndKeepsTheDestinationOutput() {
        let record = workflow(outputPath: "/models/mlx/thing-MLX-8bit", estimates: ["4": 400, "8": 800])
        XCTAssertEqual(ConversionProgressSnapshot.estimate(for: record), 800)
        XCTAssertEqual(ConversionProgressSnapshot.estimate(for: record, bits: 4), 400)
        XCTAssertNil(ConversionProgressSnapshot.estimate(for: record, bits: 6))
        XCTAssertNil(ConversionProgressSnapshot.estimate(for: workflow(estimates: ["4": 400])))
    }

    func testActualBytesComeFromTheLibraryOutputOnlyOnceConverted() {
        let output = model(bytes: 390, parameters: "7B", type: .textLLM, path: "/models/mlx/thing-MLX-4bit")
        let snapshot = LibrarySnapshot(models: [output], groups: [], hardware: hardware, generatedAt: stamp)
        var record = workflow(outputPath: "/models/mlx/thing-MLX-4bit", state: .verified)
        record.completedModelPathOverride("/models/mlx/thing-MLX-4bit")
        let done = PrepareWorkflowPresentation(workflow: record)
        XCTAssertEqual(done.actualBytes(outputModel: done.outputModel(in: snapshot)), 390)
        let running = PrepareWorkflowPresentation(workflow: workflow(outputPath: "/models/mlx/thing-MLX-4bit", state: .running))
        XCTAssertNil(running.actualBytes(outputModel: running.outputModel(in: snapshot)))
    }

    // MARK: - Fit verdict

    func testTileVerdictMatchesTheLibraryVerdictForTheSameInputs() {
        let memory = MemorySnapshot(totalBytes: 32_000_000_000, availableBytes: 20_000_000_000)
        for bytes in [Int64(4_000_000_000), 11_000_000_000, 40_000_000_000] {
            let library = LibraryFitPresentation.make(
                model: model(bytes: bytes, parameters: "7B", type: .textLLM), memory: memory,
                hasProbed: true, contextTokens: 8192, reserveGB: 4, hardware: hardware
            )
            let tile = tileFit(.estimated(bytes), parameters: "7B", task: .textLLM, memory: memory)
            XCTAssertEqual(tile.state, .estimated)
            XCTAssertEqual(tile.word, library.word)
            XCTAssertEqual(tile.tone, library.tone)
        }
    }

    func testBytesEntryPointMatchesTheModelEntryPoint() {
        let memory = MemorySnapshot(totalBytes: 32_000_000_000, availableBytes: 20_000_000_000)
        let item = model(bytes: 11_000_000_000, parameters: "7B", type: .textLLM)
        let byModel = ModelBudgetPresentation(memory: memory, reserveGB: 4, contextTokens: 8192, model: item, hardware: hardware)
        let bySubject = ModelBudgetPresentation(
            memory: memory, reserveGB: 4, contextTokens: 8192,
            subject: .init(bytes: 11_000_000_000, parameters: "7B", task: .textLLM), hardware: hardware
        )
        XCTAssertEqual(byModel, bySubject)
    }

    func testNonServableTaskIsNotEstimatedWithTheSharedSentence() {
        let memory = MemorySnapshot(totalBytes: 32_000_000_000, availableBytes: 20_000_000_000)
        let fit = tileFit(.actual(4_000_000_000), parameters: nil, task: .imageGeneration, memory: memory)
        XCTAssertEqual(fit.state, .notEstimated)
        XCTAssertEqual(fit.help, "Fit not estimated for image generation models")
        XCTAssertEqual(fit.word, "Fit not estimated for image generation models", "the tile names what the product judges")
    }

    func testFinishedConversionKeepsItsMessageOutOfTheVisibleStatus() {
        for state in [ConversionWorkflowState.verified, .completed] {
            XCTAssertTrue(PrepareWorkflowPresentation(workflow: makeFinishedWorkflow(state: state)).isFinished)
        }
        for state in [ConversionWorkflowState.running, .failed, .readyToConfirm, .verificationFailed] {
            XCTAssertFalse(PrepareWorkflowPresentation(workflow: makeFinishedWorkflow(state: state)).isFinished)
        }
    }

    private func makeFinishedWorkflow(state: ConversionWorkflowState) -> ConversionWorkflow {
        ConversionWorkflow(
            id: UUID(), sourcePath: "/m/source.gguf", sourceModelKey: nil, sourceSignature: nil,
            outputPath: "/m/out", previewHash: nil, jobReceipt: nil, completedModelPath: nil,
            state: state, serveState: .idle, message: "Verification passed.", errorMessage: nil,
            createdAt: Date(), updatedAt: Date(), lastKnownAgentState: nil
        )
    }

    func testUnlabelledSourceWithoutALibraryModelGetsNoVerdict() {
        let memory = MemorySnapshot(totalBytes: 32_000_000_000, availableBytes: 20_000_000_000)
        let fit = tileFit(.estimated(4_000_000_000), parameters: nil, task: nil, taskIsLabelled: false, memory: memory)
        XCTAssertEqual(fit.state, .notEstimated)
        XCTAssertEqual(fit.help, "Fit not estimated for these models")
    }

    func testUnknownSizeIsNotEstimated() {
        let memory = MemorySnapshot(totalBytes: 32_000_000_000, availableBytes: 20_000_000_000)
        let fit = tileFit(.unknown, parameters: "7B", task: .textLLM, memory: memory)
        XCTAssertEqual(fit.state, .notEstimated)
        XCTAssertEqual(fit.help, "Fit not estimated: model size unavailable")
    }

    func testMemoryUnavailableAfterProbeHasNoFallbackVerdict() {
        let fit = tileFit(.estimated(4_000_000_000), parameters: "7B", task: .textLLM, memory: nil, hasProbed: true)
        XCTAssertEqual(fit.state, .unavailable)
        XCTAssertEqual(fit.word, "Memory reading unavailable")
        XCTAssertEqual(fit.tone, .neutral)
    }

    func testBeforeTheFirstProbeTheVerdictIsAPlaceholder() {
        let fit = tileFit(.estimated(4_000_000_000), parameters: "7B", task: .textLLM, memory: nil, hasProbed: false)
        XCTAssertEqual(fit.state, .redacted)
        XCTAssertEqual(fit.tone, .neutral)
    }

    func testUnknownParametersSayTheKVFigureIsTheDefaultAssumption() {
        let memory = MemorySnapshot(totalBytes: 32_000_000_000, availableBytes: 20_000_000_000)
        let unknown = tileFit(.estimated(4_000_000_000), parameters: nil, task: .textLLM, memory: memory)
        XCTAssertTrue(unknown.help.contains("default 8B-class assumption"), unknown.help)
        let known = tileFit(.estimated(4_000_000_000), parameters: "7B", task: .textLLM, memory: memory)
        XCTAssertFalse(known.help.contains("default 8B-class assumption"), known.help)
    }

    func testTileVerdictIsOneWordWithTheLibraryVocabulary() {
        let memory = MemorySnapshot(totalBytes: 32_000_000_000, availableBytes: 20_000_000_000)
        XCTAssertEqual(tileFit(.estimated(4_000_000_000), parameters: "7B", task: .textLLM, memory: memory).word, "Fits")
        XCTAssertEqual(tileFit(.estimated(11_000_000_000), parameters: "7B", task: .textLLM, memory: memory).word, "Tight")
        XCTAssertEqual(tileFit(.estimated(40_000_000_000), parameters: "7B", task: .textLLM, memory: memory).word, "Won't fit")
    }

    // MARK: - Lock

    func testLockedTilesHighlightTheWidthTheDestinationNames() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(
            outputPath: "/models/mlx/thing-MLX-4bit", previewHash: "hash", state: .readyToConfirm
        ))
        XCTAssertTrue(presentation.isQuantizationLocked)
        XCTAssertEqual(presentation.highlightedBits(selected: 8), 4, "the configured width is never presented as the converted one")
    }

    func testLockedWithAnUnknownWidthHighlightsNothing() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(
            outputPath: "/models/atlas-mlx", previewHash: "hash", state: .completed
        ))
        XCTAssertNil(presentation.destinationBits)
        XCTAssertNil(presentation.highlightedBits(selected: 4))
    }

    func testUnlockedTilesHighlightTheSelection() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(state: .inspectingSource))
        XCTAssertFalse(presentation.isQuantizationLocked)
        XCTAssertEqual(presentation.highlightedBits(selected: 8), 8)
    }

    func testPreviewInFlightLocksPrecisionBeforeHashArrives() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(state: .previewingConversion))
        XCTAssertTrue(presentation.isQuantizationLocked)
    }

    func testUnsupportedSelectionIsNotHighlighted() {
        var record = workflow(state: .inspectingSource)
        record.allowedBits = [4, 8]
        let presentation = PrepareWorkflowPresentation(workflow: record)
        XCTAssertNil(presentation.highlightedBits(selected: 16))
        XCTAssertEqual(presentation.highlightedBits(selected: 4), 4)
    }

    // MARK: - Pipeline track

    func testStageMappingCoversAllTwelveStates() {
        typealias S = ModelFlightStageState
        let expected: [ConversionWorkflowState: [S]] = [
            .idle: [.pending, .pending, .pending, .pending, .pending],
            .inspectingSource: [.active, .pending, .pending, .pending, .pending],
            .existingModelFound: [.complete, .pending, .pending, .pending, .pending],
            .previewingConversion: [.complete, .active, .pending, .pending, .pending],
            .readyToConfirm: [.complete, .complete, .pending, .pending, .pending],
            .queued: [.complete, .complete, .active, .pending, .pending],
            .running: [.complete, .complete, .active, .pending, .pending],
            .completed: [.complete, .complete, .complete, .pending, .pending],
            .verifying: [.complete, .complete, .complete, .active, .pending],
            .verified: [.complete, .complete, .complete, .complete, .complete],
            .verificationFailed: [.complete, .complete, .complete, .failed, .pending],
            .failed: [.failed, .pending, .pending, .pending, .pending],
        ]
        XCTAssertEqual(Set(expected.keys), Set(allStates))
        for state in allStates {
            let presentation = PrepareWorkflowPresentation(workflow: workflow(state: state))
            XCTAssertEqual(presentation.stageStates(hasVerificationEvidence: false), expected[state], "\(state)")
        }
    }

    func testFailedStageComesOnlyFromPersistedFields() {
        let source = PrepareWorkflowPresentation(workflow: workflow(state: .failed))
        XCTAssertEqual(source.stageStates(hasVerificationEvidence: false)[0], .failed)
        let preview = PrepareWorkflowPresentation(workflow: workflow(previewHash: "hash", state: .failed))
        XCTAssertEqual(preview.stageStates(hasVerificationEvidence: false), [.complete, .failed, .pending, .pending, .pending])
        let convert = PrepareWorkflowPresentation(workflow: workflow(previewHash: "hash", jobReceipt: "job-1", state: .failed))
        XCTAssertEqual(convert.stageStates(hasVerificationEvidence: false), [.complete, .complete, .failed, .pending, .pending])
    }

    func testVerifyCompletesOnlyWithEvidence() {
        let completed = PrepareWorkflowPresentation(workflow: workflow(state: .completed))
        XCTAssertEqual(completed.stageStates(hasVerificationEvidence: false)[3], .pending)
        XCTAssertEqual(completed.stageStates(hasVerificationEvidence: false)[4], .pending)
        XCTAssertEqual(completed.stageStates(hasVerificationEvidence: true), Array(repeating: .complete, count: 5))

        XCTAssertFalse(PrepareWorkflowPresentation.hasVerificationEvidence(state: .completed, status: nil))
        XCTAssertFalse(PrepareWorkflowPresentation.hasVerificationEvidence(state: .completed, status: .unverified))
        XCTAssertFalse(PrepareWorkflowPresentation.hasVerificationEvidence(state: .completed, status: .inProgress))
        XCTAssertTrue(PrepareWorkflowPresentation.hasVerificationEvidence(state: .verified, status: nil))
        XCTAssertTrue(PrepareWorkflowPresentation.hasVerificationEvidence(state: .completed, status: .verified(report(passed: true))))
        XCTAssertFalse(PrepareWorkflowPresentation.hasVerificationEvidence(state: .completed, status: .failed(report(passed: false))))
    }

    func testOnlyInFlightStatesPulse() {
        for state in allStates {
            let presentation = PrepareWorkflowPresentation(workflow: workflow(state: state))
            let pulses = presentation.stageNodes(hasVerificationEvidence: false).filter(\.pulses)
            let inFlight: Set<ConversionWorkflowState> = [.previewingConversion, .queued, .running, .verifying]
            XCTAssertEqual(presentation.pulsesActiveStage, inFlight.contains(state), "\(state)")
            XCTAssertEqual(pulses.count, inFlight.contains(state) ? 1 : 0, "\(state)")
            XCTAssertTrue(pulses.allSatisfy { $0.state == .active }, "\(state)")
        }
    }

    func testTrackNodesReadStageAndState() {
        let presentation = PrepareWorkflowPresentation(workflow: workflow(state: .running))
        let labels = presentation.stageNodes(hasVerificationEvidence: false).map(FlightTrackView.accessibilityLabel(for:))
        XCTAssertEqual(labels, ["Source: Complete", "Preview: Complete", "Convert: In progress", "Verify: Pending", "Ready: Pending"])
        let overview = FlightTrackNode(id: "prepared", title: "Prepared", symbol: "shippingbox", state: .complete, detail: "Ready.", pulses: false)
        XCTAssertEqual(FlightTrackView.accessibilityLabel(for: overview), "Prepared: Complete. Ready.", "Overview labels are unchanged")
    }

    // MARK: - Actions

    func testNoStateHasMoreThanOneProminentOrADisabledProminent() {
        for state in allStates {
            for hash in [nil, "hash"] as [String?] {
                for submitting in [false, true] {
                    let presentation = PrepareWorkflowPresentation(workflow: workflow(previewHash: hash, state: state))
                    let plan = PrepareActionPlan.make(presentation: presentation, onward: [], existing: nil, isSubmitting: submitting)
                    XCTAssertLessThanOrEqual(plan.prominentCount, 1, "\(state) hash=\(String(describing: hash))")
                    XCTAssertTrue(plan.items.filter(\.isProminent).allSatisfy(\.isEnabled), "\(state)")
                }
            }
        }
    }

    func testActionMatrixPerState() {
        func plan(_ state: ConversionWorkflowState, hash: String? = nil, existing: PrepareExistingModel? = nil, onward: [ActivityWorkflowAction] = [], error: String? = nil, submitting: Bool = false) -> PrepareActionPlan {
            PrepareActionPlan.make(
                presentation: PrepareWorkflowPresentation(workflow: workflow(previewHash: hash, state: state, errorMessage: error)),
                onward: onward, existing: existing, isSubmitting: submitting
            )
        }
        XCTAssertEqual(plan(.inspectingSource).items.first, .init(action: .preview, isProminent: true, isEnabled: true))
        XCTAssertEqual(plan(.inspectingSource).items.last, .init(action: .confirm, isProminent: false, isEnabled: false))
        XCTAssertEqual(plan(.readyToConfirm, hash: "hash").items.first, .init(action: .confirm, isProminent: true, isEnabled: true))
        XCTAssertEqual(plan(.readyToConfirm, hash: "hash").items.last, .init(action: .preview, isProminent: false, isEnabled: true))
        XCTAssertEqual(plan(.readyToConfirm, hash: "hash", submitting: true).prominentCount, 0)
        XCTAssertEqual(plan(.previewingConversion).prominentCount, 0)
        XCTAssertEqual(plan(.failed, error: "Destination already exists and is not an equivalent MLX model.").prominentCount, 0)
        XCTAssertEqual(plan(.existingModelFound, existing: .init(path: "/m", isServable: true)).items, [.init(action: .runExisting, isProminent: true, isEnabled: true)])
        XCTAssertEqual(plan(.existingModelFound, existing: .init(path: "/m", isServable: false)).items, [.init(action: .openExistingInLibrary("/m"), isProminent: true, isEnabled: true)])
        XCTAssertEqual(plan(.existingModelFound).items, [.init(action: .rescan, isProminent: true, isEnabled: true)])
        for state in [ConversionWorkflowState.queued, .running, .verifying] {
            XCTAssertEqual(plan(state).items, [.init(action: .openActivity, isProminent: false, isEnabled: true)], "\(state)")
        }
        XCTAssertTrue(PrepareActionPlan.make(presentation: PrepareWorkflowPresentation(workflow: workflow(sourcePath: "", state: .idle)), onward: [], existing: nil, isSubmitting: false).items.isEmpty)
    }

    func testOnwardActionsComeFromTheActivityCardOwner() {
        let output = model(bytes: 390, parameters: "7B", type: .textLLM, path: "/models/mlx/thing-MLX-4bit")
        let snapshot = LibrarySnapshot(models: [output], groups: [], hardware: hardware, generatedAt: stamp)
        for state in [ConversionWorkflowState.completed, .verified] {
            var record = workflow(outputPath: "/models/mlx/thing-MLX-4bit", state: state)
            record.completedModelPathOverride("/models/mlx/thing-MLX-4bit")
            let owner = ActivityWorkflowCardPresentation(workflow: record, job: nil, snapshot: snapshot).actions
            XCTAssertEqual(owner.count, 2)
            let plan = PrepareActionPlan.make(presentation: PrepareWorkflowPresentation(workflow: record), onward: owner, existing: nil, isSubmitting: false)
            XCTAssertEqual(plan.items.first, .init(action: .onward(.runModel(record)), isProminent: true, isEnabled: true), "\(state)")
            XCTAssertEqual(plan.items.last, .init(action: .onward(.openInLibrary("/models/mlx/thing-MLX-4bit")), isProminent: false, isEnabled: true), "\(state)")
            XCTAssertEqual(plan.prominentCount, 1)
        }
    }

    func testUnsupportedOutputOffersOpenInLibraryAsTheOnlyProminent() {
        let output = model(bytes: 390, parameters: nil, type: .other, path: "/models/mlx/pic-MLX-4bit")
        let snapshot = LibrarySnapshot(models: [output], groups: [], hardware: hardware, generatedAt: stamp)
        var record = workflow(outputPath: "/models/mlx/pic-MLX-4bit", state: .verified)
        record.completedModelPathOverride("/models/mlx/pic-MLX-4bit")
        let owner = ActivityWorkflowCardPresentation(workflow: record, job: nil, snapshot: snapshot).actions
        let plan = PrepareActionPlan.make(presentation: PrepareWorkflowPresentation(workflow: record), onward: owner, existing: nil, isSubmitting: false)
        XCTAssertEqual(plan.items, [.init(action: .onward(.openInLibrary("/models/mlx/pic-MLX-4bit")), isProminent: true, isEnabled: true)])
    }

    func testFinishedConversionNotYetInTheLibraryOffersRescan() {
        let plan = PrepareActionPlan.make(presentation: PrepareWorkflowPresentation(workflow: workflow(state: .verified)), onward: [], existing: nil, isSubmitting: false)
        XCTAssertEqual(plan.items, [.init(action: .rescan, isProminent: true, isEnabled: true)])
    }

    // MARK: - Naming and chrome

    func testHeaderNameIsTheRepoThenTheRestoredRepoThenTheFileName() {
        var repo = workflow(sourcePath: "hf://openai/whisper-tiny", state: .inspectingSource)
        repo.sourceRepo = "openai/whisper-tiny"
        XCTAssertEqual(PrepareWorkflowPresentation(workflow: repo).displayName, "openai/whisper-tiny")

        let restored = PrepareWorkflowPresentation(workflow: workflow(sourcePath: "hf://openai/whisper-tiny", state: .completed))
        XCTAssertEqual(restored.displayName, "openai/whisper-tiny")
        XCTAssertEqual(restored.sourceLabel, "Source repo", "an hf:// path is never labeled GGUF")
        XCTAssertFalse(restored.destinationNote.contains("same-directory"))

        let gguf = PrepareWorkflowPresentation(workflow: workflow(state: .inspectingSource))
        XCTAssertEqual(gguf.displayName, "atlas.gguf")
        XCTAssertEqual(PrepareWorkflowPresentation(workflow: workflow(sourcePath: "", state: .idle)).displayName, "")
    }

    func testPrepareSubtitleNamesTheWorkflowSource() {
        var repo = workflow(sourcePath: "hf://org/thing", state: .inspectingSource)
        repo.sourceRepo = "org/thing"
        let endpoint = "Other endpoint"
        XCTAssertEqual(ContentView.subtitle(route: .prepare, workflow: repo, servingName: endpoint), "org/thing")
        XCTAssertEqual(ContentView.subtitle(route: .prepare, workflow: workflow(sourcePath: "hf://org/thing", state: .completed), servingName: endpoint), "org/thing")
        XCTAssertEqual(ContentView.subtitle(route: .prepare, workflow: workflow(state: .inspectingSource), servingName: endpoint), "atlas.gguf")
        XCTAssertEqual(ContentView.subtitle(route: .prepare, workflow: workflow(sourcePath: "", state: .idle), servingName: endpoint), "")
    }

    func testOtherRoutesKeepTheirSubtitles() {
        let record = workflow(state: .inspectingSource)
        XCTAssertEqual(ContentView.subtitle(route: .compare, workflow: record, servingName: "Other endpoint"), "")
        XCTAssertEqual(ContentView.subtitle(route: .run, workflow: record, servingName: nil), "")
        XCTAssertEqual(ContentView.subtitle(route: .overview, workflow: record, servingName: "Other endpoint"), "")
    }

    func testToolbarBadgeNeverRepeatsPrepareAndHidesSuccesses() {
        XCTAssertFalse(ContentView.showsWorkflowBadge(route: .prepare, state: .verified, acknowledged: false))
        XCTAssertFalse(ContentView.showsWorkflowBadge(route: .overview, state: .verified, acknowledged: false))
        XCTAssertTrue(ContentView.showsWorkflowBadge(route: .library, state: .running, acknowledged: true))
        XCTAssertFalse(ContentView.showsWorkflowBadge(route: .overview, state: .idle, acknowledged: false))
    }

    // MARK: - Idle

    func testIdleHasNoActionsNoActiveStageAndNoTileVerdict() {
        let idle = PrepareWorkflowPresentation(workflow: workflow(sourcePath: "", outputPath: "", state: .idle))
        XCTAssertTrue(PrepareActionPlan.make(presentation: idle, onward: [], existing: nil, isSubmitting: false).items.isEmpty)
        XCTAssertEqual(idle.stageStates(hasVerificationEvidence: false), Array(repeating: .pending, count: 5))
        let memory = MemorySnapshot(totalBytes: 32_000_000_000, availableBytes: 20_000_000_000)
        for tile in idle.tiles(actualBytes: nil) {
            XCTAssertEqual(tileFit(tile.size, parameters: nil, task: nil, taskIsLabelled: false, memory: memory).state, .notEstimated)
        }
    }

    // MARK: - Precision hardening

    func testSourcePrecisionParsesGGUFAndCheckpointFormatsAndEnforcesUpperBounds() {
        let q4 = SourcePrecision.parse(quantization: "Q4_K_M")
        XCTAssertEqual(q4?.effectiveBits, 4)
        XCTAssertTrue(q4?.isQuantized == true)
        XCTAssertEqual([2, 3, 4, 5, 6, 8, 16, 32].filter { q4?.isAllowed(targetBits: $0) == true }, [2, 3, 4])
        XCTAssertEqual(q4?.bestAllowedBits(preferred: 8, among: [2, 3, 4, 5, 6, 8, 16, 32]), 4)
        XCTAssertEqual(q4?.shortUnavailableTag(for: 8), "Needs ≥8-bit")
        XCTAssertEqual(q4?.shortUnavailableTag(for: 16), "Needs FP16")

        let q8 = SourcePrecision.parse(quantization: "Q8_0")
        XCTAssertEqual([2, 3, 4, 5, 6, 8, 16, 32].filter { q8?.isAllowed(targetBits: $0) == true }, [2, 3, 4, 5, 6, 8])

        let bf16 = SourcePrecision.parse(quantization: "BF16")
        XCTAssertEqual(bf16?.isFullPrecision, true)
        XCTAssertEqual(bf16?.isQuantized, false)
        XCTAssertEqual([2, 3, 4, 5, 6, 8, 16, 32].filter { bf16?.isAllowed(targetBits: $0) == true }, [2, 3, 4, 5, 6, 8, 16])

        let f32 = SourcePrecision.parse(quantization: "F32")
        XCTAssertEqual([2, 3, 4, 5, 6, 8, 16, 32].filter { f32?.isAllowed(targetBits: $0) == true }, [2, 3, 4, 5, 6, 8, 16, 32])

        XCTAssertNil(SourcePrecision.parse(quantization: "unknown", filename: "/models/plain.gguf"))
        XCTAssertEqual(SourcePrecision.parse(quantization: nil, filename: "/models/Qwen3-8B-IQ4_XS.gguf")?.effectiveBits, 4)
        XCTAssertEqual(SourcePrecision.parse(quantization: nil, filename: "/models/Qwen3-8B-FP8.gguf")?.effectiveBits, 8)
    }

    func testConversionQuantizationAdvisorWarnsOnlyForQuantizedSources() {
        let bf16 = SourcePrecision.parse(quantization: "BF16")
        XCTAssertNil(ConversionQuantizationAdvisor.evaluate(source: bf16, targetBits: 4))

        let q4 = SourcePrecision.parse(quantization: "Q4_K_M")
        let advisory = ConversionQuantizationAdvisor.evaluate(source: q4, targetBits: 4)
        XCTAssertEqual(advisory?.requiresAcknowledgement, true)
        XCTAssertTrue(advisory?.title.contains("Double-quantization") == true)
        XCTAssertTrue(advisory?.recommendation.contains("FP16/BF16") == true)

        let mlx = SourcePrecision(label: "4-bit MLX", effectiveBits: 4, isQuantized: true, isAlreadyMLX: true)
        let mlxAdvisory = ConversionQuantizationAdvisor.evaluate(source: mlx, targetBits: 4)
        XCTAssertEqual(mlxAdvisory?.title, "Source is already quantized for MLX")
        XCTAssertEqual(mlxAdvisory?.requiresAcknowledgement, true)
    }

    func testHigherPrecisionRecoveryFindsFullPrecisionAndHighestQuantSiblingsFirst() {
        func gguf(_ path: String, quant: String, modelKey: String = "qwen3-8b", repo: String? = nil, baseRepo: String? = nil) -> LibraryModel {
            var item = ModelItem(
                path: path,
                name: URL(fileURLWithPath: path).lastPathComponent,
                bytes: 4_000_000_000,
                modifiedAt: nil,
                shard: nil,
                modelKey: modelKey,
                architecture: "qwen3",
                quantization: quant,
                parameters: "8B",
                structure: nil,
                signature: nil,
                companion: false,
                readable: true,
                status: "needs_conversion",
                outputs: [],
                tensorCount: nil,
                error: nil
            )
            item.repo = repo
            if let baseRepo {
                item.identity = ModelIdentity(dictionary: ["base_model_repo": baseRepo])
            }
            return LibraryModel(item: item, readiness: .needsConversion)
        }

        let q4 = gguf("/models/Qwen3-8B-Q4_K_M.gguf", quant: "Q4_K_M", repo: "bartowski/Qwen3-8B-GGUF", baseRepo: "https://huggingface.co/Qwen/Qwen3-8B")
        let q8 = gguf("/models/Qwen3-8B-Q8_0.gguf", quant: "Q8_0")
        let bf16 = gguf("/models/Qwen3-8B-BF16.gguf", quant: "BF16")
        let unrelated = gguf("/models/Llama-3-8B-BF16.gguf", quant: "BF16", modelKey: "llama-3-8b")
        let record = workflow(sourcePath: q4.item.path, outputPath: "/models/Qwen3-8B-Q4_K_M-MLX-4bit", state: .inspectingSource)

        let recovery = HigherPrecisionRecovery.resolve(source: q4, workflow: record, allModels: [q4, q8, bf16, unrelated])
        XCTAssertEqual(recovery.localSources.map(\.item.path), [bf16.item.path, q8.item.path])
        XCTAssertEqual(recovery.upstreamBaseRepo, "Qwen/Qwen3-8B")
        XCTAssertEqual(recovery.sourceGGUFRepo, "bartowski/Qwen3-8B-GGUF")
        XCTAssertEqual(recovery.discoverQuery, "Qwen3-8B")
    }

    // MARK: - Helpers

    private func tileFit(
        _ size: PrepareTile.Size, parameters: String?, task: ModelTaskType?, taskIsLabelled: Bool = true,
        memory: MemorySnapshot?, hasProbed: Bool = true
    ) -> PrepareTileFit {
        PrepareTileFit.make(
            size: size, parameters: parameters, task: task, taskIsLabelled: taskIsLabelled, memory: memory,
            hasProbed: hasProbed, contextTokens: 8192, reserveGB: 4, hardware: hardware
        )
    }

    private func report(passed: Bool) -> VerificationReport {
        VerificationReport(
            id: UUID(), modelPath: "/models/atlas-mlx", modelSignature: nil, workflowRecordID: nil,
            suiteVersion: CanarySuite.version, canaries: [], tokensPerSecond: nil, timeToFirstTokenSeconds: nil,
            metricsEstimated: false, startedAt: stamp, finishedAt: stamp, outcome: passed ? .passed : .failed(canaryIDs: ["echo"])
        )
    }

    private func model(bytes: Int64, parameters: String?, type: ModelTaskType?, path: String = "/models/atlas-mlx") -> LibraryModel {
        let item = ModelItem(
            path: path, name: URL(fileURLWithPath: path).lastPathComponent, bytes: bytes,
            modifiedAt: nil, shard: nil,
            modelKey: "model", architecture: nil, quantization: "Q4_K_M", parameters: parameters,
            structure: nil, signature: nil, companion: nil, readable: true,
            status: "ready", outputs: [], tensorCount: nil, error: nil,
            task: type.map { ModelTask(type: $0, useCases: [], source: "registry", confidence: "confirmed") }
        )
        return LibraryModel(item: item, readiness: .ready)
    }

    private func workflow(
        sourcePath: String = "/models/atlas.gguf",
        outputPath: String = "/models/atlas-mlx",
        previewHash: String? = nil,
        jobReceipt: String? = nil,
        state: ConversionWorkflowState = .idle,
        errorMessage: String? = nil,
        sourceRepo: String? = nil,
        estimates: [String: Int64]? = nil
    ) -> ConversionWorkflow {
        let timestamp = Date(timeIntervalSince1970: 1_726_500_000)
        var record = ConversionWorkflow(
            id: UUID(), sourcePath: sourcePath, sourceModelKey: "atlas", sourceSignature: "signature",
            outputPath: outputPath, previewHash: previewHash, jobReceipt: jobReceipt, completedModelPath: nil,
            state: state, serveState: .idle, message: nil, errorMessage: errorMessage,
            createdAt: timestamp, updatedAt: timestamp, lastKnownAgentState: nil
        )
        record.sourceRepo = sourceRepo
        record.estimatedOutputBytes = estimates
        record.allowedBits = [4, 8]
        return record
    }
}

private extension ConversionWorkflow {
    /// `completedModelPath` is a `let`; rebuild the record with it set.
    mutating func completedModelPathOverride(_ path: String) {
        var rebuilt = ConversionWorkflow(
            id: id, sourcePath: sourcePath, sourceModelKey: sourceModelKey, sourceSignature: sourceSignature,
            outputPath: outputPath, previewHash: previewHash, jobReceipt: jobReceipt, completedModelPath: path,
            state: state, serveState: serveState, message: message, errorMessage: errorMessage,
            createdAt: createdAt, updatedAt: updatedAt, lastKnownAgentState: lastKnownAgentState
        )
        rebuilt.sourceRepo = sourceRepo
        rebuilt.backend = backend
        rebuilt.estimatedOutputBytes = estimatedOutputBytes
        rebuilt.modelType = modelType
        rebuilt.subfolder = subfolder
        rebuilt.localSourcePath = localSourcePath
        rebuilt.reclaimSourceAfterVerification = reclaimSourceAfterVerification
        rebuilt.allowedBits = allowedBits
        self = rebuilt
    }
}
