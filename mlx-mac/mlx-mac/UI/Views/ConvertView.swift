import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum PreparePrimaryAction: Equatable {
    case preview
    case confirm
    case runExisting
    case none
}

struct PrepareWorkflowPresentation: Equatable {
    let sourcePath: String
    let destinationPath: String
    let state: ConversionWorkflowState
    let message: String?
    let errorMessage: String?
    let hasPreviewHash: Bool
    let sourceRepo: String?
    let localSourcePath: String?
    let subfolder: String?
    /// The bit widths the source converts to; a port can allow fewer than 4 and 8.
    let bitWidths: [Int]
    let capabilitiesKnown: Bool
    let sourceBackend: String?
    /// The width the destination names (`-MLX-<bits>bit`); nil when it names none.
    let destinationBits: Int?
    let estimatedOutputBytes: [String: Int64]?
    let completedModelPath: String?
    let hasJobReceipt: Bool
    /// Confirm conversion ran: the workflow captured the source-cleanup choice.
    let hasConfirmEvidence: Bool
    /// The output's model type when the Library lists it; decides whether Verify applies.
    let taskType: ModelTaskType?

    init(workflow: ConversionWorkflow, taskType: ModelTaskType? = nil) {
        sourcePath = workflow.sourcePath
        destinationPath = workflow.outputPath
        state = workflow.state
        message = workflow.message
        errorMessage = workflow.errorMessage
        hasPreviewHash = !(workflow.previewHash?.isEmpty ?? true)
        sourceRepo = workflow.sourceRepo
        localSourcePath = workflow.localSourcePath
        subfolder = workflow.subfolder
        bitWidths = (workflow.allowedBits ?? [4, 8]).sorted()
        capabilitiesKnown = workflow.allowedBits != nil
        sourceBackend = workflow.backend
        destinationBits = workflow.destinationBits
        estimatedOutputBytes = workflow.estimatedOutputBytes
        completedModelPath = workflow.completedModelPath
        hasJobReceipt = workflow.jobReceipt != nil
        hasConfirmEvidence = workflow.reclaimSourceAfterVerification != nil
        self.taskType = taskType
    }

    static let repoScheme = "hf://"

    /// A Hugging Face source: converted from a repo, or restored as `hf://<repo>`.
    var isRepoSource: Bool { sourceRepo != nil || sourcePath.hasPrefix(Self.repoScheme) }

    /// The conversion finished; the status line alone states the outcome.
    var isFinished: Bool { state == .verified || state == .completed }

    var repoID: String? {
        sourceRepo ?? (sourcePath.hasPrefix(Self.repoScheme) ? String(sourcePath.dropFirst(Self.repoScheme.count)) : nil)
    }

    /// The cleanup choice also stays while the preview is prepared, so the actions and track below do not jump.
    var showsSourceCleanupChoice: Bool { canPreview || canConfirm || state == .previewingConversion }

    /// False when the source's location is known and lies under none of `roots`; an unknown location stays eligible.
    static func sourceCleanupIsPossible(sourceLocation: String?, roots: [String],
                                        fileIdentity: (String) -> NSObject? = AppHost.fileIdentity) -> Bool {
        guard let sourceLocation, !sourceLocation.isEmpty else { return true }
        return roots.contains { AppHost.isPath(sourceLocation, within: $0, fileIdentity: fileIdentity) }
    }

    /// The task intake labelled for this workflow's repository, when the resolution is for it.
    static func intakeTask(_ resolution: IntakeResolution?, repoID: String?) -> ModelTaskType? {
        guard let resolution, let repoID, resolution.source.repo == repoID else { return nil }
        return resolution.task?.type
    }

    /// The source's name: its repo id, else the GGUF file name; empty without a source.
    var displayName: String {
        guard !sourcePath.isEmpty else { return "" }
        return repoID ?? URL(fileURLWithPath: sourcePath).lastPathComponent
    }

    var sourceLabel: String { isRepoSource ? "Source repo" : "Source GGUF" }

    var sourceDisplay: String { repoID.map { repo in subfolder.map { "\(repo)/\($0)" } ?? repo } ?? sourcePath }

    var destinationNote: String {
        isRepoSource
            ? "The destination is the configured output directory, which the Library scans."
            : "The destination is the coordinator-approved same-directory path. It cannot be overridden in Convert."
    }

    var primaryAction: PreparePrimaryAction {
        switch state {
        case .existingModelFound:
            return .runExisting
        case .readyToConfirm:
            return .confirm
        case .idle, .inspectingSource, .previewingConversion, .queued, .running, .completed, .verifying, .verified, .verificationFailed:
            return sourcePath.isEmpty ? .none : .preview
        case .failed:
            return isBlockedDestination || sourcePath.isEmpty ? .none : (canConfirm ? .confirm : .preview)
        }
    }

    var canPreview: Bool {
        !sourcePath.isEmpty && !isBlockedDestination && ![.existingModelFound, .previewingConversion, .queued, .running, .completed, .verifying, .verified].contains(state)
    }

    var canConfirm: Bool {
        state == .readyToConfirm && hasPreviewHash
    }

    var isQuantizationLocked: Bool {
        hasPreviewHash || state == .previewingConversion || state.isInFlight
    }

    var isBlockedDestination: Bool {
        errorMessage?.localizedCaseInsensitiveContains("destination") == true
            && errorMessage?.localizedCaseInsensitiveContains("already exists") == true
    }

    var stateTitle: String {
        switch state {
        case .idle: return "Choose a model in Library"
        case .inspectingSource: return "Inspecting source"
        case .existingModelFound: return "Equivalent MLX model found"
        case .previewingConversion: return "Preparing conversion preview"
        case .readyToConfirm: return "Preview ready"
        case .queued: return "Conversion queued"
        case .running: return "Conversion running"
        case .completed: return "Conversion completed"
        case .verifying: return "Verifying conversion output"
        case .verified: return "Conversion verified"
        case .verificationFailed: return "Verification failed"
        case .failed: return "Preparation needs attention"
        }
    }
}

// MARK: - Library lookups

extension PrepareWorkflowPresentation {
    /// The Library model for a GGUF source; repo sources have none before conversion.
    func sourceModel(in snapshot: LibrarySnapshot?) -> LibraryModel? {
        guard !sourcePath.isEmpty else { return nil }
        return snapshot?.models.first { $0.item.path == sourcePath || (localSourcePath != nil && $0.item.path == localSourcePath) }
    }

    /// The Library model for the converted output, once the Library lists it.
    func outputModel(in snapshot: LibrarySnapshot?) -> LibraryModel? {
        let path = completedModelPath ?? destinationPath
        guard !path.isEmpty else { return nil }
        return snapshot?.models.first { $0.item.path == path || $0.outputPaths.contains(path) }
    }

    var hasConvertedOutput: Bool { state == .completed || state == .verified }

    /// Actual bytes of the converted output; nil until the Library lists it.
    func actualBytes(outputModel: LibraryModel?) -> Int64? {
        guard hasConvertedOutput, let bytes = outputModel?.item.bytes, bytes > 0 else { return nil }
        return bytes
    }
}

struct PrepareAlternative: Identifiable {
    let model: LibraryModel
    let linked: Bool
    var id: String { model.item.path }
}

enum PrepareAlternatives {
    static func find(source: LibraryModel?, repoID: String? = nil, models: [LibraryModel]) -> [PrepareAlternative] {
        guard source != nil || repoID != nil else { return [] }
        let linkedPaths = Set((source?.outputPaths ?? []) + (source?.item.outputs ?? []))
        let cohort = source.flatMap { ModelFamilyReview.namedCohort($0) } ?? repoID.flatMap { ModelFamilyReview.namedCohort(name: $0) }
        let sourceKey = source?.item.modelKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = sourceKey.flatMap { $0.isEmpty || $0 == source?.item.architecture?.lowercased() ? nil : $0 }
        let candidates = models.compactMap { model -> PrepareAlternative? in
            guard model.item.path != source?.item.path, model.readiness == .ready, model.item.readable != false,
                  !model.item.isCompanion, model.item.draft == nil else { return nil }
            let linked = linkedPaths.contains(model.item.path)
            let candidateKey = model.item.modelKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let related = (cohort != nil && cohort == ModelFamilyReview.namedCohort(model)) || (key != nil && key == candidateKey && candidateKey != model.item.architecture?.lowercased())
            guard linked || related else { return nil }
            return PrepareAlternative(model: model, linked: linked)
        }.sorted {
            if $0.linked != $1.linked { return $0.linked }
            let order = $0.model.displayName.localizedStandardCompare($1.model.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        var seen = Set<String>()
        return Array(candidates.filter { seen.insert($0.id).inserted }.prefix(4))
    }
}

// MARK: - Quantization tiles

struct PrepareTile: Equatable, Identifiable {
    enum Size: Equatable {
        case estimated(Int64)
        case actual(Int64)
        case unknown

        var bytes: Int64? {
            switch self {
            case .estimated(let bytes), .actual(let bytes): return bytes
            case .unknown: return nil
            }
        }

        var text: String {
            switch self {
            case .estimated(let bytes): return LibraryTablePresentation.byteCount(bytes) + " est."
            case .actual(let bytes): return LibraryTablePresentation.byteCount(bytes) + " actual"
            case .unknown: return "Size unknown"
            }
        }

        var spokenText: String {
            switch self {
            case .estimated(let bytes): return "about " + LibraryTablePresentation.byteCount(bytes) + " estimated"
            case .actual(let bytes): return LibraryTablePresentation.byteCount(bytes) + " actual"
            case .unknown: return "size unknown"
            }
        }
    }

    let bits: Int
    let size: Size
    var id: Int { bits }
    var widthLabel: String { bits >= 16 ? "FP\(bits)" : "\(bits)-bit" }
}

extension PrepareWorkflowPresentation {
    /// Per-state honest size: the converted output's actual bytes on the width
    /// it was converted at, else the intake estimate for that width, else unknown.
    func size(forBits bits: Int, actualBytes: Int64?) -> PrepareTile.Size {
        if hasConvertedOutput, let actualBytes, actualBytes > 0, bits == destinationBits {
            return .actual(actualBytes)
        }
        if let estimate = estimatedOutputBytes?[String(bits)], estimate > 0 {
            return .estimated(estimate)
        }
        return .unknown
    }

    func tiles(actualBytes: Int64?) -> [PrepareTile] {
        bitWidths.map { PrepareTile(bits: $0, size: size(forBits: $0, actualBytes: actualBytes)) }
    }

    /// The tile drawn as chosen. Once a preview exists the width is the one
    /// previewed or converted, which is known only when the destination names
    /// it; never the configured default.
    func highlightedBits(selected: Int) -> Int? {
        guard isQuantizationLocked else { return bitWidths.contains(selected) ? selected : nil }
        guard let destinationBits, bitWidths.contains(destinationBits) else { return nil }
        return destinationBits
    }
}

/// A tile's fit verdict, from the one fit owner (`ModelBudgetPresentation`).
struct PrepareTileFit: Equatable {
    enum State: Equatable {
        case redacted, unavailable, notEstimated, estimated
    }

    let state: State
    let tone: ModelBudgetPresentation.Tone
    let word: String
    let help: String
    let symbol: String

    var spokenVerdict: String {
        switch state {
        case .redacted: return "reading memory"
        case .unavailable: return "memory reading unavailable"
        case .notEstimated: return "fit not estimated"
        case .estimated: return word.lowercased()
        }
    }

    static func make(
        size: PrepareTile.Size,
        parameters: String?,
        task: ModelTaskType?,
        taskIsLabelled: Bool,
        memory: MemorySnapshot?,
        hasProbed: Bool,
        contextTokens: Int,
        reserveGB: Double,
        hardware: HardwareProfile
    ) -> PrepareTileFit {
        let subject = ModelBudgetPresentation.Subject(bytes: size.bytes ?? 0, parameters: parameters, task: task, requiresKnownTask: !taskIsLabelled)
        let budget = ModelBudgetPresentation(
            memory: memory, reserveGB: reserveGB, contextTokens: contextTokens,
            subject: subject, hardware: hardware, hasProbed: hasProbed
        )
        func plain(_ state: State, word: String, help: String) -> PrepareTileFit {
            PrepareTileFit(state: state, tone: .neutral, word: word, help: help, symbol: budget.verdictSymbol)
        }
        guard subject.supportsEstimate, subject.bytes > 0 else {
            return plain(.notEstimated, word: budget.verdictText, help: budget.verdictText)
        }
        switch budget.reading {
        case .loading:
            return plain(.redacted, word: "Won't fit", help: "Reading memory")
        case .unavailable:
            return plain(.unavailable, word: budget.unavailableText, help: budget.unavailableText)
        case .live:
            guard let word = budget.verdictWord else {
                return plain(.notEstimated, word: budget.verdictText, help: budget.verdictText)
            }
            var help = budget.verdictText
            if FitAdvisor.parameterBillions(parameters) == nil {
                help += ". The KV cache uses the default 8B-class assumption because the parameter count is unknown."
            }
            return PrepareTileFit(state: .estimated, tone: budget.tone, word: word, help: help, symbol: budget.verdictSymbol)
        }
    }
}

// MARK: - Pipeline track

extension PrepareWorkflowPresentation {
    static let stageTitles = ["Source", "Preview", "Convert", "Verify", "Ready"]
    static let stageSymbols = ["tray.and.arrow.down", "doc.text.magnifyingglass", "gearshape.2", "checkmark.shield", "checkmark.circle"]

    /// Verify and Ready complete only on evidence: the workflow reached
    /// `.verified`, or the verification store holds a passing report for the output.
    static func hasVerificationEvidence(state: ConversionWorkflowState, status: VerificationStatus?) -> Bool {
        if state == .verified { return true }
        if case .verified = status ?? .unverified { return true }
        return false
    }

    /// The completion message for a type without a canary (`ModelWorkflowCoordinator`
    /// resolveCompletionAfterFreshScan); the fallback when the output's type is unknown.
    static let noCanaryMessageMarker = "have no canary"

    /// The failures `ModelWorkflowCoordinator` records when confirmed conversion cannot be queued.
    static let queueFailurePrefix = "Conversion could not be queued"
    static let missingReceiptMessage = "Conversion start did not include a job receipt."

    /// A failure recorded at conversion submission: the run stopped at Convert.
    var failedWhileQueueing: Bool {
        [errorMessage, message].contains { text in
            guard let text else { return false }
            return text.hasPrefix(Self.queueFailurePrefix) || text == Self.missingReceiptMessage
        }
    }

    /// A completed conversion whose model type has no canary is never verified;
    /// its Verify stage does not apply.
    var verificationNotApplicable: Bool {
        guard state == .completed else { return false }
        if let taskType { return !taskType.hasCanary }
        return message?.contains(Self.noCanaryMessageMarker) == true
    }

    /// Source, Preview, Convert, Verify, Ready. A failed run is placed at the
    /// stage its persisted fields prove it reached: a job receipt means Convert,
    /// a preview hash means Preview, confirm evidence means Convert, otherwise Source.
    /// Verify not applicable leaves its node pending and Ready complete.
    func stageStates(hasVerificationEvidence evidence: Bool) -> [ModelFlightStageState] {
        let pending = ModelFlightStageState.pending, complete = ModelFlightStageState.complete
        let active = ModelFlightStageState.active, failed = ModelFlightStageState.failed
        switch state {
        case .idle:
            return [pending, pending, pending, pending, pending]
        case .inspectingSource:
            return [active, pending, pending, pending, pending]
        case .existingModelFound:
            return [complete, pending, pending, pending, pending]
        case .previewingConversion:
            return [complete, active, pending, pending, pending]
        case .readyToConfirm:
            return [complete, complete, pending, pending, pending]
        case .queued, .running:
            return [complete, complete, active, pending, pending]
        case .verifying:
            return [complete, complete, complete, active, pending]
        case .completed:
            if evidence { return [complete, complete, complete, complete, complete] }
            return verificationNotApplicable ? [complete, complete, complete, pending, complete] : [complete, complete, complete, pending, pending]
        case .verified:
            return [complete, complete, complete, complete, complete]
        case .verificationFailed:
            return [complete, complete, complete, failed, pending]
        case .failed:
            if failedWhileQueueing { return [complete, complete, failed, pending, pending] }
            if hasJobReceipt { return [complete, complete, failed, pending, pending] }
            if hasPreviewHash { return [complete, failed, pending, pending, pending] }
            if hasConfirmEvidence { return [complete, complete, failed, pending, pending] }
            return [failed, pending, pending, pending, pending]
        }
    }

    /// The active node pulses only while work is in flight.
    var pulsesActiveStage: Bool {
        [.previewingConversion, .queued, .running, .verifying].contains(state)
    }

    func stageNodes(hasVerificationEvidence evidence: Bool) -> [FlightTrackNode] {
        let states = stageStates(hasVerificationEvidence: evidence)
        let skipsVerify = verificationNotApplicable && !evidence
        return states.indices.map { index in
            FlightTrackNode(
                id: Self.stageTitles[index],
                title: Self.stageTitles[index],
                symbol: Self.stageSymbols[index],
                state: states[index],
                detail: "",
                pulses: states[index] == .active && pulsesActiveStage,
                isNotApplicable: skipsVerify && index == 3
            )
        }
    }
}

// MARK: - Actions

extension ActivityWorkflowAction {
    var isRunModel: Bool { if case .runModel = self { return true } else { return false } }
    var isOpenInLibrary: Bool { if case .openInLibrary = self { return true } else { return false } }

    private var priority: Int {
        switch self {
        case .runModel: return 0
        case .openInLibrary: return 1
        case .retryPreview: return 2
        case .keepAnyway: return 3
        }
    }

    /// The one next step among the offered actions: Run model, else Open in
    /// Library, else the state's own action. Prepare's onward button and every
    /// Activity row's button come from this rule.
    static func primary(among actions: [ActivityWorkflowAction]) -> ActivityWorkflowAction? {
        actions.min { $0.priority < $1.priority }
    }
}

struct PrepareExistingModel: Equatable {
    let path: String
    let isServable: Bool
}

/// The buttons Prepare shows for a state: exactly one prominent at most, never
/// a disabled prominent one. Onward actions after a conversion come from
/// `ActivityWorkflowCardPresentation.actions`.
struct PrepareActionPlan: Equatable {
    enum Action: Equatable {
        case preview
        case confirm
        case runExisting
        case openExistingInLibrary(String)
        case openActivity
        case rescan
        case onward(ActivityWorkflowAction)
    }

    struct Item: Equatable {
        let action: Action
        let isProminent: Bool
        let isEnabled: Bool
    }

    let items: [Item]

    var prominentCount: Int { items.filter(\.isProminent).count }

    static func make(
        presentation: PrepareWorkflowPresentation,
        onward: [ActivityWorkflowAction],
        existing: PrepareExistingModel?,
        isSubmitting: Bool
    ) -> PrepareActionPlan {
        guard !presentation.sourcePath.isEmpty else { return PrepareActionPlan(items: []) }
        switch presentation.state {
        case .queued, .running, .verifying:
            return PrepareActionPlan(items: [Item(action: .openActivity, isProminent: false, isEnabled: true)])
        case .completed, .verified:
            guard let primary = ActivityWorkflowAction.primary(among: onward) else {
                return PrepareActionPlan(items: [Item(action: .rescan, isProminent: true, isEnabled: true)])
            }
            var items = [Item(action: .onward(primary), isProminent: true, isEnabled: true)]
            if primary.isRunModel, let library = onward.first(where: \.isOpenInLibrary) {
                items.append(Item(action: .onward(library), isProminent: false, isEnabled: true))
            }
            return PrepareActionPlan(items: items)
        case .existingModelFound:
            guard let existing else {
                return PrepareActionPlan(items: [Item(action: .rescan, isProminent: true, isEnabled: true)])
            }
            let action: Action = existing.isServable ? .runExisting : .openExistingInLibrary(existing.path)
            return PrepareActionPlan(items: [Item(action: action, isProminent: true, isEnabled: true)])
        case .idle, .inspectingSource, .previewingConversion, .readyToConfirm, .verificationFailed, .failed:
            let previewEnabled = presentation.canPreview && !isSubmitting
            let confirmEnabled = presentation.canConfirm && !isSubmitting
            let primary = presentation.primaryAction
            let preview = Item(action: .preview, isProminent: primary == .preview && previewEnabled, isEnabled: previewEnabled)
            let confirm = Item(action: .confirm, isProminent: primary == .confirm && confirmEnabled, isEnabled: confirmEnabled)
            return PrepareActionPlan(items: primary == .confirm ? [confirm, preview] : [preview, confirm])
        }
    }
}

// MARK: - ConvertView

struct ConvertView: View {
    let appHost: AppHost
    @Environment(\.openWindow) private var openWindow
    @Environment(\.isRouteActive) private var isRouteActive
    @ObservedObject private var modelWorkflow: ModelWorkflowCoordinator
    @ObservedObject private var reclaim: ReclaimCoordinator
    @ObservedObject private var verification: VerificationCoordinator
    @ObservedObject private var intake: IntakeCoordinator
    private let onRouteSelection: (AppRoute) -> Void

    @State private var qBits: Int
    @State private var progress: ConversionProgressSnapshot?
    @State private var isLogExpanded = false
    @State private var reclaimSource = true
    @State private var acknowledgedRequantization = false

    init(appHost: AppHost, onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost
        _modelWorkflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _reclaim = ObservedObject(wrappedValue: appHost.reclaim)
        _verification = ObservedObject(wrappedValue: appHost.verification)
        _intake = ObservedObject(wrappedValue: appHost.intake)
        self.onRouteSelection = onRouteSelection
        _qBits = State(initialValue: appHost.config.qBits)
    }

    private var presentation: PrepareWorkflowPresentation {
        let workflow = modelWorkflow.workflow
        let taskType = PrepareWorkflowPresentation(workflow: workflow).outputModel(in: appHost.librarySnapshot)?.item.task?.type
        return PrepareWorkflowPresentation(workflow: workflow, taskType: taskType)
    }

    private var sourceModel: LibraryModel? { presentation.sourceModel(in: appHost.librarySnapshot) }

    private var sourcePrecision: SourcePrecision? {
        SourcePrecision.parse(
            quantization: sourceModel?.item.quantization ?? modelWorkflow.workflow.sourceQuantization,
            filename: presentation.sourcePath
        )
    }

    private var activeAdvisory: ConversionQuantizationAdvisory? {
        let target = presentation.highlightedBits(selected: qBits) ?? qBits
        return ConversionQuantizationAdvisor.evaluate(
            source: sourcePrecision,
            targetBits: target,
            engineAdvisory: modelWorkflow.workflow.quantizationAdvisory
        )
    }

    private var isSelectedPrecisionAllowed: Bool {
        let target = presentation.highlightedBits(selected: qBits) ?? qBits
        return sourcePrecision?.isAllowed(targetBits: target) ?? true
    }

    /// Cleanup only reaches sources inside the configured model folders.
    private var sourceCleanupIsPossible: Bool {
        let workflow = modelWorkflow.workflow
        return PrepareWorkflowPresentation.sourceCleanupIsPossible(
            sourceLocation: workflow.localSourcePath ?? (presentation.isRepoSource ? nil : workflow.sourcePath),
            roots: appHost.modelStorageRoots
        )
    }

    private var outputModel: LibraryModel? { presentation.outputModel(in: appHost.librarySnapshot) }

    private var existingModel: LibraryModel? {
        guard presentation.state == .existingModelFound else { return nil }
        return appHost.librarySnapshot?.models.first { $0.item.path == presentation.destinationPath }
    }

    private var agentReadiness: AgentReadiness? {
        guard let path = presentation.completedModelPath,
              case .verified(let report) = verification.status(for: path, signature: outputModel?.item.signature) else { return nil }
        return report.agentReadiness
    }

    private var hasVerificationEvidence: Bool {
        let status = presentation.completedModelPath.map { verification.status(for: $0, signature: outputModel?.item.signature) }
        return PrepareWorkflowPresentation.hasVerificationEvidence(state: presentation.state, status: status)
    }

    private var actionPlan: PrepareActionPlan {
        let onward = ActivityWorkflowCardPresentation(workflow: modelWorkflow.workflow, job: currentJob, snapshot: appHost.librarySnapshot).actions
        let existing = existingModel.map { PrepareExistingModel(path: $0.item.path, isServable: ModelTaskPresentation.supportsEndpoint($0)) }
        return PrepareActionPlan.make(presentation: presentation, onward: onward, existing: existing, isSubmitting: modelWorkflow.isConversionSubmissionInFlight)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                IntakeField(intake: appHost.intake)
                if presentation.sourcePath.isEmpty {
                    idleState
                    notices
                } else {
                    transformSurface
                    if presentation.state.isInFlight || presentation.hasConvertedOutput || presentation.state == .verificationFailed { pipeline }
                    else { notices }
                    if let agentReadiness {
                        DetailGrid(rows: [DetailRow("Agent tools", agentReadiness.summary, prose: true)])
                    }
                    if modelWorkflow.workflow.state == .verified {
                        sourceCleanupActions
                    }
                    if currentJob?.logPath != nil {
                        ConversionLogAccordion(lines: progress?.logLines ?? [], isExpanded: $isLogExpanded, logPath: currentJob?.logPath)
                    }
                }
            }
            .frame(maxWidth: WorkbenchSize.contentMaxWidth)
            .padding(WorkbenchSpacing.pageInset)
            .frame(maxWidth: .infinity)
            .onPasteCommand(of: [.plainText, .url]) { _ in pasteIntake() }
        }
        .onChange(of: qBits) { _, bits in
            acknowledgedRequantization = false
            modelWorkflow.selectPrecision(bits)
        }
        // A new workflow (intake, Library) names its destination's width; the tiles follow it, clamped to source precision.
        .onChange(of: modelWorkflow.workflow.id, initial: true) { _, _ in
            acknowledgedRequantization = false
            clampPrecisionToSource(preferred: modelWorkflow.workflow.destinationBits ?? qBits)
        }
        .onChange(of: sourceModel?.item.quantization) { _, _ in
            clampPrecisionToSource(preferred: modelWorkflow.workflow.destinationBits ?? qBits)
        }
        .onChange(of: modelWorkflow.workflow.state, initial: true) { _, newState in
            if newState == .failed || newState == .verificationFailed {
                isLogExpanded = true
            }
        }
        .task(id: "\(isRouteActive):\(modelWorkflow.workflow.id):\(modelWorkflow.workflow.state.rawValue):\(currentJob?.logPath ?? "")") {
            guard isRouteActive else { return }
            let state = modelWorkflow.workflow.state
            if state == .queued || state == .running {
                while !Task.isCancelled {
                    await sampleProgress()
                    do { try await Task.sleep(for: ActivityPoll.interval) } catch { return }
                }
            } else if currentJob?.logPath != nil && [.failed, .completed, .verifying, .verified].contains(state) {
                await sampleProgress()
            }
        }

    }

    private var currentJob: Job? {
        Job.owners(of: modelWorkflow.jobs, among: modelWorkflow.history + [modelWorkflow.workflow])[modelWorkflow.workflow.id]
    }

    /// Reads the destination size and log tail off the main thread.
    private func sampleProgress() async {
        guard modelWorkflow.workflow.jobReceipt != nil else {
            progress = nil
            return
        }
        let workflowID = modelWorkflow.workflow.id
        let output = modelWorkflow.workflow.outputPath
        let logPath = currentJob?.logPath
        let estimate = ConversionProgressSnapshot.estimate(for: modelWorkflow.workflow)
        let isQueuedState = modelWorkflow.workflow.state == .queued
        let reading = await Task.detached(priority: .utility) {
            ConversionProgressSnapshot(
                writtenBytes: ConversionProgressReader.writtenBytes(at: output),
                estimatedBytes: estimate,
                logLines: ConversionProgressReader.logTail(at: logPath),
                isQueued: isQueuedState
            )
        }.value
        guard !Task.isCancelled, modelWorkflow.workflow.id == workflowID else { return }
        progress = reading
    }

    private func clampPrecisionToSource(preferred: Int) {
        let candidate = presentation.bitWidths.contains(preferred) ? preferred : (presentation.bitWidths.first ?? qBits)
        if let allowed = sourcePrecision?.bestAllowedBits(preferred: candidate, among: presentation.bitWidths) {
            qBits = allowed
        } else if presentation.bitWidths.contains(candidate) {
            qBits = candidate
        }
    }

    private func pasteIntake() {
        let text = NSPasteboard.general.string(forType: .string)
        guard IntakeCoordinator.looksLikeHFLink(text) else { return }
        appHost.intake.open(with: text)
        openWindow(id: IntakeWindow.id)
    }

    // MARK: Idle

    private var idleState: some View {
        WorkbenchSurface {
            HStack(spacing: WorkbenchSpacing.md) {
                Image(systemName: "books.vertical")
                    .font(WorkbenchTypography.display)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(WorkbenchColor.muted)
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                    Text("Choose a model to prepare")
                        .font(WorkbenchTypography.section)
                        .foregroundStyle(WorkbenchColor.ink)
                    Text("Pick a GGUF or Hugging Face model in Library, or paste a link above.")
                        .font(WorkbenchTypography.body)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                Spacer(minLength: WorkbenchSpacing.md)
                Button("Choose in Library") { onRouteSelection(.library) }
                    .buttonStyle(.bordered)
            }
        }
    }

    // MARK: Transform header and tiles

    private var transformSurface: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
            sourceEndpoint
            alternatives
            Divider()
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Output precision").font(WorkbenchTypography.section)
                if !presentation.capabilitiesKnown {
                    Text("The engine did not report supported formats. Showing legacy 4 and 8-bit choices.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                }
                if presentation.bitWidths.isEmpty {
                    Text("This source has no available conversion format.").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                } else { tiles }
                if presentation.state == .readyToConfirm || presentation.isBlockedDestination {
                    Button("Change precision") { modelWorkflow.changePrecision() }
                }
            }
            if let advisory = activeAdvisory {
                quantizationAdvisoryCard(advisory)
            }
            Divider()
            destinationEndpoint
            if presentation.showsSourceCleanupChoice {
                let note = sourceCleanupIsPossible
                    ? "Keeps failed or unverified sources, active models, other cache revisions and shared weights."
                    : "The original stays: it is outside the model folders in Settings."
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    Toggle("Move original source to Trash after verification", isOn: sourceCleanupIsPossible ? $reclaimSource : .constant(false))
                        .disabled(!sourceCleanupIsPossible || presentation.state == .previewingConversion)
                    Text(note).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted).help(note)
                }
            }
            actionRow
            if [.failed, .verificationFailed, .completed, .verified, .existingModelFound].contains(presentation.state) {
                Button("Clear workflow") {
                    Task { await modelWorkflow.dismiss(recordID: modelWorkflow.workflow.id) }
                }
                .buttonStyle(.borderless)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
            }
        }
    }

    @ViewBuilder private var alternatives: some View {
        let matches = PrepareAlternatives.find(source: sourceModel, repoID: presentation.repoID, models: appHost.librarySnapshot?.models ?? [])
        if !matches.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Already in your library").font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
                ForEach(matches) { match in
                    HStack(alignment: .center, spacing: WorkbenchSpacing.md) {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                            Text(match.model.displayName).lineLimit(2).truncationMode(.middle)
                            let detail = [match.linked ? "Linked output" : "Related model", match.model.item.quantization,
                                          match.model.item.bytes > 0 ? LibraryTablePresentation.byteCount(match.model.item.bytes) : nil].compactMap { $0 }.joined(separator: " · ")
                            Text(detail).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                        }
                        Spacer(minLength: WorkbenchSpacing.sm)
                        Button("Open in Library") {
                            appHost.handoffs.send(LibraryRevealRequest(modelPath: match.model.item.path), as: .revealModel)
                            onRouteSelection(.library)
                        }.accessibilityIdentifier("prepare-alternative-\(match.model.item.path)")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func quantizationAdvisoryCard(_ advisory: ConversionQuantizationAdvisory) -> some View {
        let recovery = HigherPrecisionRecovery.resolve(
            source: sourceModel,
            workflow: modelWorkflow.workflow,
            allModels: appHost.librarySnapshot?.models ?? []
        )
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                InlineMessage(notice: UserNotice(
                    kind: .warning,
                    title: advisory.title,
                    detail: "\(advisory.detail) \(advisory.recommendation)"
                ))
                if recovery.hasAnyAction {
                    ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xs) {
                        ForEach(recovery.localSources, id: \.item.path) { candidate in
                            let label = SourcePrecision.parse(
                                quantization: candidate.item.quantization,
                                filename: candidate.item.path
                            )?.badgeText ?? "higher precision"
                            Button("Switch to \(candidate.displayName) (\(label))") {
                                appHost.modelWorkflow.inspect(
                                    source: candidate.item,
                                    snapshot: appHost.librarySnapshot,
                                    qBits: appHost.config.qBits
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if let repo = recovery.upstreamBaseRepo {
                            Button("Get full-precision weights (\(repo))") {
                                appHost.intake.open(with: repo)
                                openWindow(id: IntakeWindow.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if let ggufRepo = recovery.sourceGGUFRepo {
                            Button("Browse higher quants (\(ggufRepo))") {
                                appHost.intake.open(with: ggufRepo)
                                openWindow(id: IntakeWindow.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if let query = recovery.discoverQuery {
                            Button("Find full-precision or MLX models") {
                                appHost.handoffs.send(DiscoverSearchRequest(query: query), as: .discoverSearch)
                                onRouteSelection(.discover)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                if advisory.requiresAcknowledgement && (presentation.canPreview || presentation.canConfirm) {
                    Toggle("I understand this re-quantizes an already-quantized model", isOn: $acknowledgedRequantization)
                        .accessibilityIdentifier("prepare-acknowledge-requantize")
                }
            }
        }
    }

    private var sourceEndpoint: some View {
        let symbol = (outputModel ?? sourceModel)?.item.task?.type.symbolName ?? ModelTaskType.other.symbolName
        let size = sourceModel.map(\.item.bytes).flatMap { $0 > 0 ? LibraryTablePresentation.byteCount($0) : nil }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            Text("Source").font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
            Label {
                Text(presentation.displayName).font(WorkbenchTypography.section)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } icon: { Image(systemName: symbol).foregroundStyle(WorkbenchColor.muted) }
            if size != nil || sourcePrecision != nil {
                HStack(spacing: WorkbenchSpacing.xs) {
                    if let size {
                        Text(size)
                            .font(WorkbenchTypography.secondaryTabular)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                    if let sourcePrecision {
                        Text(sourcePrecision.badgeText)
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(sourcePrecision.isQuantized ? WorkbenchColor.warning : (sourcePrecision.isFullPrecision ? WorkbenchColor.success : WorkbenchColor.muted))
                    }
                }
            }
            pathLine(presentation.sourceDisplay)
        }
    }

    private var destinationEndpoint: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            Text("Destination").font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
            if presentation.destinationPath.isEmpty {
                Text("Calculated from the selected source").foregroundStyle(WorkbenchColor.muted)
            } else {
                Text(URL(fileURLWithPath: presentation.destinationPath).lastPathComponent)
                    .font(WorkbenchTypography.emphasis).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                pathLine(presentation.destinationPath)
                    .accessibilityIdentifier("prepare-destination-path")
            }
        }
    }

    /// One selectable path line, middle-truncated; the full path is its accessibility label and help.
    private func pathLine(_ path: String) -> some View {
        Text(path)
            .font(WorkbenchTypography.compactValue)
            .foregroundStyle(WorkbenchColor.muted)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .help(path)
            .accessibilityLabel(path)
    }

    private var tiles: some View {
        let highlighted = presentation.highlightedBits(selected: qBits)
        let taskModel = outputModel ?? sourceModel
        let intakeTask = PrepareWorkflowPresentation.intakeTask(appHost.intake.resolution, repoID: presentation.repoID)
        let canSwitchDuringPreview = presentation.state == .readyToConfirm && !modelWorkflow.isConversionSubmissionInFlight
        let tilesEnabled = !presentation.isQuantizationLocked || canSwitchDuringPreview
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            if !presentation.bitWidths.contains(qBits) {
                Text("Selected format is unavailable. Choose a supported output format.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: WorkbenchSpacing.sm)], alignment: .leading, spacing: WorkbenchSpacing.sm) {
                ForEach(presentation.bitWidths, id: \.self) { bits in
                    let label = bits == 32 && presentation.isRepoSource && presentation.sourceBackend != "mlx-lm" ? "Unquantized" : PrepareTile(bits: bits, size: .unknown).widthLabel
                    let tileSize = presentation.size(forBits: bits, actualBytes: presentation.actualBytes(outputModel: outputModel))
                    let isAllowed = sourcePrecision?.isAllowed(targetBits: bits) ?? true
                    let unavailableTag = sourcePrecision?.shortUnavailableTag(for: bits)
                    let unavailableReason = sourcePrecision?.disabledReason(for: bits)
                    let showsRequantizeTag = (sourcePrecision?.isQuantized == true) && isAllowed
                    let isSelected = highlighted == bits && isAllowed
                    Button {
                        if presentation.state == .readyToConfirm && bits != highlighted {
                            qBits = bits
                            modelWorkflow.changePrecision()
                            Task { await modelWorkflow.preview(qBits: bits, out: nil) }
                        } else {
                            qBits = bits
                        }
                    } label: {
                        PreparePrecisionTileLabel(
                            label: label,
                            size: tileSize,
                            isSelected: isSelected,
                            isPrecisionAllowed: isAllowed,
                            unavailableTag: unavailableTag,
                            unavailableReason: unavailableReason,
                            showsRequantizeTag: showsRequantizeTag,
                            resources: appHost.resources,
                            parameters: taskModel?.item.parameters,
                            task: taskModel?.item.task?.type ?? intakeTask,
                            taskIsLabelled: taskModel != nil || intakeTask != nil,
                            reserveGB: appHost.config.fitReserveGB,
                            hardware: appHost.hardwareProfile
                        )
                    }.buttonStyle(.plain).disabled(!tilesEnabled || !isAllowed)
                        .accessibilityIdentifier("prepare-precision-\(bits)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityHint(unavailableReason ?? "")
                }
            }
            let selectedSize = presentation.size(forBits: highlighted ?? qBits, actualBytes: presentation.actualBytes(outputModel: outputModel))
            PrepareSelectedSummary(resources: appHost.resources, size: selectedSize,
                parameters: taskModel?.item.parameters, task: taskModel?.item.task?.type ?? intakeTask,
                taskIsLabelled: taskModel != nil || intakeTask != nil, reserveGB: appHost.config.fitReserveGB, hardware: appHost.hardwareProfile)
        }
    }

    // MARK: Actions

    private var actionRow: some View {
        let items = actionPlan.items.filter { item in
            if item.action == .preview || item.action == .confirm {
                return presentation.state != .previewingConversion && item.action == (presentation.primaryAction == .confirm ? .confirm : .preview)
            }
            return true
        }
        return Group {
            if !items.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: WorkbenchSpacing.sm) {
                        actionButtons(items)
                    }
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                        actionButtons(items)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func actionButtons(_ items: [PrepareActionPlan.Item]) -> some View {
        let needsAck = activeAdvisory?.requiresAcknowledgement == true && !acknowledgedRequantization
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
            let isConversionStep = item.action == .preview || item.action == .confirm
            let blockedByPrecision = isConversionStep && (!presentation.bitWidths.contains(qBits) || !isSelectedPrecisionAllowed || needsAck)
            Button(title(for: item.action)) { perform(item.action) }
                .prepareButtonStyle(prominent: item.isProminent)
                .disabled(!item.isEnabled || blockedByPrecision)
        }
    }

    private func title(for action: PrepareActionPlan.Action) -> String {
        switch action {
        case .preview: return "Preview conversion"
        case .confirm: return "Confirm conversion"
        case .runExisting: return "Run existing"
        case .openExistingInLibrary: return "Open in Library"
        case .openActivity: return "Open Activity"
        case .rescan: return "Rescan Library"
        case .onward(let onward):
            switch onward {
            case .openInLibrary: return "Open in Library"
            case .runModel: return "Run model"
            case .retryPreview: return "Retry preview"
            case .keepAnyway: return "Keep anyway (unverified)"
            }
        }
    }

    private func perform(_ action: PrepareActionPlan.Action) {
        switch action {
        case .preview:
            Task { await modelWorkflow.preview(qBits: qBits, out: nil) }
        case .confirm:
            Task { await modelWorkflow.confirm(qBits: qBits, reclaimSourceAfterVerification: reclaimSource && sourceCleanupIsPossible) }
        case .runExisting:
            guard let existingModel else { return }
            Task {
                await modelWorkflow.useExisting(existingModel)
                modelWorkflow.prepareServe(model: existingModel)
                onRouteSelection(.run)
            }
        case .openExistingInLibrary(let path):
            appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
            onRouteSelection(.library)
        case .openActivity:
            onRouteSelection(.activity)
        case .rescan:
            Task { await appHost.rescan() }
        case .onward(let onward):
            performOnward(onward)
        }
    }

    /// Repeats the Activity card's behavior for the same onward actions.
    private func performOnward(_ action: ActivityWorkflowAction) {
        switch action {
        case .openInLibrary(let path):
            appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
            onRouteSelection(.library)
        case .runModel(let record):
            guard let path = record.completedModelPath else { return }
            guard let model = appHost.librarySnapshot?.models.first(where: { $0.item.path == path || $0.outputPaths.contains(path) }) else { return }
            guard record.state == .completed || record.state == .verified, model.readiness == .ready else { return }
            appHost.modelWorkflow.restore(record)
            appHost.modelWorkflow.prepareServe(model: model, exactPath: path)
            appHost.selectedModelPath = path
            onRouteSelection(.run)
        case .keepAnyway(let record):
            Task { await verification.keepAnyway(recordID: record.id) }
        case .retryPreview:
            return
        }
    }

    // MARK: Pipeline

    private var pipeline: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            FlightTrackView(
                nodes: presentation.stageNodes(hasVerificationEvidence: hasVerificationEvidence),
                showsStateText: false,
                accessibilityTitle: "Conversion pipeline",
                columnMinimum: WorkbenchSize.Prepare.trackColumnMinimum
            )
            Text(presentation.stateTitle)
                .font(WorkbenchTypography.emphasis)
                .foregroundStyle(WorkbenchColor.ink)
                .fixedSize(horizontal: false, vertical: true)
                .help(presentation.message ?? "")
                .accessibilityValue(presentation.message ?? "")
            if let error = presentation.errorMessage {
                ErrorBanner(text: error)
                blockedDestinationActions
            }
            // A finished conversion's message restates the status line and the
            // all-complete track; it stays in the help tag. In-flight and failed
            // messages carry new information and stay visible.
            if let message = presentation.message, !message.isEmpty, !presentation.isFinished {
                Text(message)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .textSelection(.enabled)
            }
            if let progress, modelWorkflow.workflow.state.isInFlight {
                let card = ConversionProgressCard(snapshot: progress, startedAt: ConversionProgressReader.date(fromAgentTimestamp: currentJob?.startedAt))
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Spacer(minLength: 0)
                        card.fixedSize()
                        Spacer(minLength: 0)
                    }
                    .frame(minWidth: WorkbenchSize.Prepare.ringCenteredMinimum)
                    card
                }
            }
        }
    }

    /// The workflow's message and error, once each, under the track.
    @ViewBuilder
    private var notices: some View {
        if let error = presentation.errorMessage {
            ErrorBanner(text: error)
            blockedDestinationActions
        }
        if let message = presentation.message, !message.isEmpty {
            Text(message)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var blockedDestinationActions: some View {
        if presentation.isBlockedDestination, !presentation.destinationPath.isEmpty {
            HStack(spacing: WorkbenchSpacing.xs) {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: presentation.destinationPath)])
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if let existing = presentation.outputModel(in: appHost.librarySnapshot) {
                    Button("Show in Library") {
                        appHost.handoffs.send(LibraryRevealRequest(modelPath: existing.item.path), as: .revealModel)
                        onRouteSelection(.library)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: Source cleanup

    private var sourceCleanupActions: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            Text("Original source")
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.muted)
            if let plan = reclaim.sourcePlan, plan.workflow.id == modelWorkflow.workflow.id {
                Text("\(plan.paths.count) source items · \(LibraryTablePresentation.byteCount(plan.bytes)) to Trash")
                DisclosureGroup("Review source paths") {
                    ForEach(plan.paths, id: \.self) { Text($0).font(WorkbenchTypography.secondary).textSelection(.enabled) }
                }
                HStack {
                    Button("Move originals to Trash") {
                        Task { await reclaim.confirmSource(modelWorkflow.workflow); await appHost.rescan() }
                    }
                    Button("Cancel") { reclaim.cancelSource() }
                }
                .buttonStyle(.bordered)
                .disabled(reclaim.isApplying)
            } else if !sourceCleanupIsPossible {
                Text("The original stays: it is outside the model folders in Settings.")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
            } else {
                Button("Preview source cleanup") { Task { await reclaim.previewSource(modelWorkflow.workflow) } }
                    .buttonStyle(.bordered)
                    .disabled(reclaim.isApplying)
            }
            if let note = reclaim.sourceCleanupNote { Text(note).font(WorkbenchTypography.secondary) }
            if let error = reclaim.lastError { ErrorBanner(text: error) }
        }
    }
}

private extension View {
    /// Prominent only for the one primary action of the state.
    @ViewBuilder
    func prepareButtonStyle(prominent: Bool) -> some View {
        if prominent {
            buttonStyle(.workbenchPrimary)
        } else {
            buttonStyle(.bordered)
        }
    }
}

private struct PrepareSelectedSummary: View {
    @ObservedObject var resources: SystemResourceMonitor
    let size: PrepareTile.Size
    let parameters: String?
    let task: ModelTaskType?
    let taskIsLabelled: Bool
    let reserveGB: Double
    let hardware: HardwareProfile
    var body: some View {
        let fit = PrepareTileFit.make(size: size, parameters: parameters, task: task, taskIsLabelled: taskIsLabelled,
                                      memory: resources.memory, hasProbed: resources.hasProbed,
                                      contextTokens: resources.contextTokens, reserveGB: reserveGB, hardware: hardware)
        Text(size.text + (fit.state == .estimated ? " · " + fit.word : ""))
            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted).help(fit.help)
    }
}

private struct PreparePrecisionTileLabel: View {
    let label: String
    let size: PrepareTile.Size
    let isSelected: Bool
    let isPrecisionAllowed: Bool
    let unavailableTag: String?
    let unavailableReason: String?
    let showsRequantizeTag: Bool
    @ObservedObject var resources: SystemResourceMonitor
    let parameters: String?
    let task: ModelTaskType?
    let taskIsLabelled: Bool
    let reserveGB: Double
    let hardware: HardwareProfile

    var body: some View {
        let fit = PrepareTileFit.make(
            size: size, parameters: parameters, task: task, taskIsLabelled: taskIsLabelled,
            memory: resources.memory, hasProbed: resources.hasProbed,
            contextTokens: resources.contextTokens, reserveGB: reserveGB, hardware: hardware
        )
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
            Text(label)
                .font(WorkbenchTypography.emphasis)
                .foregroundStyle(isSelected ? WorkbenchColor.onAccentFill : (isPrecisionAllowed ? WorkbenchColor.ink : WorkbenchColor.muted))
            if let unavailableTag {
                Text(unavailableTag)
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    .lineLimit(1)
            } else {
                if size != .unknown {
                    Text(size.text)
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(isSelected ? WorkbenchColor.onAccentFill : WorkbenchColor.muted)
                        .lineLimit(1)
                }
                if fit.state == .estimated {
                    Text(fit.word)
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(isSelected ? WorkbenchColor.onAccentFill : fit.tone.color)
                        .lineLimit(1)
                }
                if showsRequantizeTag {
                    Text("Re-quantize")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(isSelected ? WorkbenchColor.onAccentFill : WorkbenchColor.warning)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, WorkbenchSpacing.md)
        .padding(.vertical, WorkbenchSpacing.sm)
        .frame(minWidth: 112, alignment: .leading)
        .background(
            isSelected ? WorkbenchColor.accent : (isPrecisionAllowed ? WorkbenchColor.surface : WorkbenchColor.well),
            in: RoundedRectangle(cornerRadius: WorkbenchRadius.control)
        )
        .overlay(
            RoundedRectangle(cornerRadius: WorkbenchRadius.control)
                .stroke(isSelected ? WorkbenchColor.accent : WorkbenchColor.hairline)
        )
        .help(unavailableReason ?? fit.help)
    }
}
