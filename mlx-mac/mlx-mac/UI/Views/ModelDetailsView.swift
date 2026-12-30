import AppKit
import SwiftUI

// MARK: - ModelActions

/// The actions a Library model offers, shared by the inspector's action row
/// and the table's context menu so both route through the same coordinator
/// calls.
@MainActor
struct ModelActions {
    let appHost: AppHost
    let model: LibraryModel
    let onRouteSelection: (AppRoute) -> Void

    /// Ready models have nothing to prepare; offering it only renders a
    /// "destination already exists" blocker. Projector companions and drafters
    /// no port converts only run beside their model, so they offer nothing.
    var canPrepare: Bool {
        (model.readiness != .ready || model.item.path.lowercased().hasSuffix(".gguf")) && !model.item.isCompanion
            && !model.item.isUnsupportedDraft
    }

    /// The prepare action's label: unconverted weights convert, everything else is prepared.
    var prepareTitle: String { model.item.path.lowercased().hasSuffix(".gguf") || model.readiness == .needsConversion ? "Convert to MLX…" : "Convert to MLX" }

    /// What makes a companion usable: converting its base model when that GGUF is on disk, else getting the base.
    var companionBase: CompanionBase? {
        CompanionBase.resolve(for: model, in: appHost.library.snapshot?.models ?? [])
    }

    /// The converted model a projector was attached to.
    var attachedOutput: String? { model.readiness == .ready ? model.projectorOutputPaths?.first : nil }

    /// Run serves chat models. Compare also supports ready media models.
    var canServe: Bool { ModelTaskPresentation.supportsEndpoint(model) }
    var canUse: Bool { !UseMode.modes(for: model).isEmpty }
    var canCompare: Bool { ComparisonModelRequest(model: model) != nil }

    var linkedServices: [ServingServiceObservation] {
        ServingInventoryPresentation.linkedServices(for: model, in: appHost.servingInventory.snapshot)
            .filter { !$0.stale }
    }

    func manageServing(service: ServingServiceObservation? = nil) {
        let rows = ServingRows.build(slots: appHost.endpoint.fleet.slots, snapshot: appHost.servingInventory.snapshot)
        let matches = rows.filter { row in
            guard let candidate = ServingWorkspacePresentation.service(row) else { return false }
            return service.map { candidate.id == $0.id } ?? linkedServices.contains { $0.id == candidate.id }
        }
        appHost.handoffs.send(ServingFocusRequest(rowID: matches.count == 1 ? matches[0].id : nil), as: .openServing)
        onRouteSelection(.run)
    }

    func repairRuntime() {
        guard let request = ModelRuntimeRecoveryRequest(model: model),
              appHost.library.snapshot?.models.contains(where: request.matches) == true else { return }
        appHost.selectedModelPath = request.modelPath
        appHost.handoffs.send(request, as: .recoverModelRuntime)
        onRouteSelection(.health)
    }

    func copyPath() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(model.item.path, forType: .string)
    }

    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: model.item.path)])
    }

    func prepare() {
        convert(model)
    }

    /// Opens Convert for a model's GGUF, requiring the selected projector when launched from its inspector.
    func convert(_ source: LibraryModel, expectedProjectorPath: String? = nil) {
        appHost.selectedModelPath = source.item.path
        appHost.modelWorkflow.inspect(source: source.item, snapshot: appHost.library.snapshot,
                                      qBits: appHost.config.qBits, expectedProjectorPath: expectedProjectorPath)
        onRouteSelection(.prepare)
    }

    func openInLibrary(_ path: String) {
        appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
        onRouteSelection(.library)
    }

    func compare(promptSetID: String? = nil) {
        guard let request = ComparisonModelRequest(model: model, promptSetID: promptSetID) else { return }
        appHost.handoffs.send(request, as: .compareModel)
        appHost.selectedModelPath = model.item.path
        onRouteSelection(.compare)
    }

    func use() {
        appHost.handoffs.send(UseModelRequest(modelPath: model.item.path), as: .useModel)
        onRouteSelection(.use)
    }

    /// A runtime opens Run's Start now setup with that runtime selected.
    func run(runtime: String? = nil) {
        appHost.selectedModelPath = model.item.path
        if model.readiness == .ready {
            appHost.modelWorkflow.prepareServe(model: model)
        }
        if let runtime {
            appHost.handoffs.send(ServeRuntimeRequest(modelPath: model.item.path, runtime: runtime), as: .serveWithRuntime)
        }
        onRouteSelection(.run)
    }

    /// Opens a recorded local comparison without replaying it.
    func review(runID: UUID) {
        appHost.handoffs.send(ComparisonResultsRequest(runID: runID), as: .reviewComparisonResults)
        onRouteSelection(.compare)
    }
}

// MARK: - CompanionBase

/// The base model step a companion offers, resolved from the latest Library snapshot.
enum CompanionBase: Equatable {
    /// A uniquely identified base GGUF beside the companion still needs conversion.
    case convert(LibraryModel)
    /// Open the base or projector bundle repository in Intake for review.
    case download(repo: String)

    static func resolve(for model: LibraryModel, in models: [LibraryModel]) -> CompanionBase? {
        guard model.readiness == .companion else { return nil }
        let item = model.item
        let folder = (item.path as NSString).deletingLastPathComponent
        let declaredName = item.identity?.baseModelName ?? item.draft?.target
        let name = declaredName.map { value in
            value.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(String.init).joined()
        }.flatMap { $0.isEmpty ? nil : $0 }
        let repo = repositoryID(item.identity?.baseModelRepo)
        let candidates = models.filter { candidate in
            let source = candidate.item
            guard candidate.readiness == .needsConversion, source.draft == nil, !source.isCompanion,
                  source.path.lowercased().hasSuffix(".gguf"), (source.path as NSString).deletingLastPathComponent == folder,
                  name.map({ $0 == candidate.normalizedFamilyKey }) ?? true else { return false }
            let sourceRepos = [repositoryID(source.repo), repositoryID(source.identity?.baseModelRepo)].compactMap { $0 }
            if let repo, !sourceRepos.isEmpty {
                return sourceRepos.contains { $0.caseInsensitiveCompare(repo) == .orderedSame }
            }
            return name != nil
        }
        if candidates.count == 1, let base = candidates.first { return .convert(base) }
        guard candidates.isEmpty else { return nil }
        return (repo ?? (item.isCompanion ? repositoryID(item.repo) : nil)).map { .download(repo: $0) }
    }

    private static func repositoryID(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let repo: String
        if let url = URL(string: raw), url.scheme != nil {
            guard url.scheme == "https", url.host?.lowercased() == "huggingface.co" else { return nil }
            repo = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        } else {
            repo = raw
        }
        return repo.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil ? repo : nil
    }
}

// MARK: - ModelDetailsPresentation

/// Pure rows for the identity card: the path once, source paths only when
/// they differ from it, and conditional rows only when they carry a fact.
enum ModelDetailsPresentation {
    /// Labeled rows for `key=value` evidence entries; entries without a key keep their text as the value.
    static func evidenceRows(_ entries: [String]) -> [DetailRow] {
        entries.map { entry in
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return DetailRow("", entry, prose: true) }
            return keyedRow(parts[0], parts[1])
        }
    }

    /// Labeled rows for a lineage event's detail map, in key order.
    static func lineageRows(_ detail: [String: String]) -> [DetailRow] {
        detail.sorted { $0.key < $1.key }.map { keyedRow($0.key, $0.value) }
    }

    private static func keyedRow(_ key: String, _ value: String) -> DetailRow {
        let key = key.trimmingCharacters(in: .whitespaces)
        let value = value.trimmingCharacters(in: .whitespaces)
        let words = key.replacingOccurrences(of: "_", with: " ").lowercased()
        let label = words.prefix(1).uppercased() + words.dropFirst()
        let shown = value.hasPrefix("/") ? (value as NSString).abbreviatingWithTildeInPath : value
        let identifier = ["signature", "digest", "sha", "hash"].contains { words.contains($0) }
        return DetailRow(label, shown, prose: !identifier)
    }

    static func identityRows(for model: LibraryModel, prepareDestination: String?) -> [DetailRow] {
        var rows: [DetailRow] = [DetailRow("Path", model.item.path)]
        let extraSources = model.sourcePaths.filter { $0 != model.item.path }
        if !extraSources.isEmpty {
            rows.append(DetailRow("Source", extraSources.joined(separator: "\n")))
        }
        let outputs = model.projectorOutputPaths ?? model.outputPaths
        if !outputs.isEmpty {
            rows.append(DetailRow("Outputs", outputs.joined(separator: "\n")))
        }
        rows.append(DetailRow("Architecture", known(model.item.architecture)))
        if let task = model.item.task {
            rows.append(DetailRow("Type", task.type.title))
            if !task.useCases.isEmpty {
                rows.append(DetailRow("Use cases", task.useCases.map(ModelTaskPresentation.useCaseTitle).joined(separator: ", ")))
            }
            rows.append(DetailRow("Classified by", humanClassificationSource(task.source, confidence: task.confidence)))
        }
        if let draft = model.item.draft {
            rows.append(DetailRow(
                "Drafter for",
                "\(draft.target ?? "an unnamed target") — speculative decoding only; it borrows that model's embeddings and output head, so it runs beside it, never alone.",
                prose: true
            ))
        }
        if let identity = model.item.identity {
            if let name = identity.baseModelName { rows.append(DetailRow("Base model", name)) }
            if let repo = identity.baseModelRepo { rows.append(DetailRow("Base model repository", repo)) }
            if let size = identity.declaredSize { rows.append(DetailRow(model.item.isCompanion ? "Declared base size" : "Declared size", size)) }
            if let type = identity.projectorType { rows.append(DetailRow("Projector", type)) }
            if let width = identity.projectorWidth { rows.append(DetailRow("Projector width", "\(width)")) }
        }
        rows.append(DetailRow("Parameters", known(model.item.parameters)))
        rows.append(DetailRow("Quantization", known(model.item.quantization)))
        rows.append(DetailRow("Size", LibraryTablePresentation.byteCount(model.item.bytes)))
        if let tensors = model.item.tensorCount {
            rows.append(DetailRow("Tensors", "\(tensors)"))
        }
        if let shard = model.item.shard?.trimmingCharacters(in: .whitespacesAndNewlines), !shard.isEmpty {
            rows.append(DetailRow("Shard", shard))
        }
        let modified = model.item.modifiedAt.map {
            Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .shortened)
        }
        rows.append(DetailRow("Modified", modified ?? "Unknown"))
        if model.item.servingRuntime == "strata" {
            rows.append(DetailRow("Runtime", "Strata (text only)"))
        }
        rows.append(DetailRow("Readiness", "\(model.readiness.title) — \(readinessExplanation(for: model))", prose: true))
        if model.readiness == .duplicate {
            rows.append(DetailRow("Duplicate status", "Duplicate variant reported by the latest library scan. Review the raw model evidence before preparing it.", prose: true))
        }
        if model.readiness == .needsConversion, let prepareDestination {
            rows.append(DetailRow("Convert destination", prepareDestination))
        }
        return rows
    }

    static func readinessExplanation(for model: LibraryModel) -> String {
        switch model.readiness {
        case .ready:
            if model.item.servingRuntime == "strata" {
                return "A local GGUF profile is prepared for the Strata runtime."
            }
            if model.projectorOutputPaths?.isEmpty == false {
                return "This projector was attached to its base model's MLX conversion."
            }
            if !model.outputPaths.isEmpty {
                return "An MLX output path was detected for this local model."
            }
            return "The scan marked this local model ready."
        case .needsConversion:
            return "No local MLX conversion was found for this source."
        case .companion:
            if model.item.draft != nil {
                return "No MLX port converts this drafter; it runs beside its target model."
            }
            return "A projector can be attached when you convert a compatible base model."
        case .needsRuntime:
            if let backend = model.item.backend, !backend.installed {
                return "The \(backend.id) backend that runs this model is not installed. Repair runtime opens its installation review in Health."
            }
            return "The scan marked the runtime as missing for this model."
        case .incompleteCache:
            if let reason = model.item.error?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                return reason
            }
            return "The scan reported incomplete local metadata for this model."
        case .unsupported:
            if model.item.readable == false {
                return "The local file was not readable during the scan."
            }
            return "The scan marked this local model unsupported."
        case .duplicate:
            return "This local variant is redundant with another copy in the same family group."
        case .quarantined:
            return "This model is quarantined and should not be used for Convert or Serving."
        }
    }

    static func humanClassificationSource(_ source: String, confidence: String) -> String {
        let origin: String = switch source {
        case "registry": "Catalog match"
        case "pipeline_tag": "Hugging Face pipeline tag"
        case "gguf_metadata": "GGUF metadata"
        case "gguf_architecture": "GGUF architecture"
        case "config": "Model config"
        case "name": "Repository name"
        case "default": "Default fallback"
        default: source.replacingOccurrences(of: "_", with: " ").capitalized
        }
        let certainty: String = switch confidence {
        case "confirmed": "verified"
        case "likely": "estimated"
        default: confidence
        }
        return "\(origin) · \(certainty)"
    }

    static func known(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Unknown" : trimmed
    }

    /// The identity line under the name: repo id for cache entries, otherwise
    /// the scan's model key, followed by quantization and size.
    static func identityLine(for model: LibraryModel) -> String {
        let identity = HFRepoID.forPath(model.item.path) ?? known(model.item.modelKey)
        return [identity, known(model.item.quantization), LibraryTablePresentation.byteCount(model.item.bytes)]
            .joined(separator: " · ")
    }

    /// Header subline candidates, longest first: "{type} · {quant} · {size}",
    /// then without the size, then without the quantization. Parts the scan
    /// does not know are left out. The header shows the first that fits.
    static func headerLines(for model: LibraryModel) -> [String] {
        let type = model.item.task?.type.title
        let quantization = known(model.item.quantization) == "Unknown" ? nil : known(model.item.quantization)
        let size = LibraryTablePresentation.byteCount(model.item.bytes)
        let candidates = [
            [type, quantization, size],
            [type, quantization],
            [type],
        ].map { $0.compactMap { $0 }.joined(separator: " · ") }
        var lines: [String] = []
        for line in candidates where !line.isEmpty && !lines.contains(line) {
            lines.append(line)
        }
        return lines.isEmpty ? [size] : lines
    }

    static func headerLine(for model: LibraryModel) -> String {
        headerLines(for: model)[0]
    }

    /// Labels whose values are identifiers and stay monospaced.
    private static let identifierLabels: Set<String> = ["Path", "Source", "Outputs", "Convert destination"]

    private static let headerFactLabels: Set<String> = ["Type", "Quantization", "Size"]

    /// The Details rows: every `identityRows` row, leaving out unknown values,
    /// an Outputs row identical to Path, and the type, quantization and size
    /// the header already states. Facts are prose; identifiers stay monospaced.
    static func displayRows(for model: LibraryModel, prepareDestination: String?) -> [DetailRow] {
        let rows = identityRows(for: model, prepareDestination: prepareDestination)
        let path = rows.first { $0.label == "Path" }?.value
        let headerFacts = Set((headerLines(for: model).first ?? "").components(separatedBy: " · "))
        return rows.compactMap { row in
            guard row.value != "Unknown" else { return nil }
            if row.label == "Outputs", row.value == path { return nil }
            if headerFactLabels.contains(row.label), headerFacts.contains(row.value) { return nil }
            if row.prose || identifierLabels.contains(row.label) { return row }
            return DetailRow(row.label, row.value, prose: true)
        }
    }
}

// MARK: - Fit region

/// The inspector's fit region. The only inspector view that observes the
/// memory monitor, so a probe re-renders this region and not the details.
struct LibraryInspectorFit: View {
    @ObservedObject var resources: SystemResourceMonitor
    let reserveGB: Double
    let hardware: HardwareProfile
    let model: LibraryModel

    var body: some View {
        let budget = ModelBudgetPresentation(
            memory: resources.memory,
            reserveGB: reserveGB,
            contextTokens: resources.contextTokens,
            model: model,
            hardware: hardware,
            hasProbed: resources.hasProbed
        )
        let fit = LibraryFitPresentation.make(
            model: model,
            memory: resources.memory,
            hasProbed: resources.hasProbed,
            contextTokens: resources.contextTokens,
            reserveGB: reserveGB,
            hardware: hardware
        )
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            InspectorCaption("Memory")
            switch fit.state {
            case .estimated:
                CapacityBar(presentation: budget, isCompact: true)
                Text(budget.verdictText)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(budget.tone == .fits ? WorkbenchColor.muted : budget.tone.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("Estimated at \(budget.contextText)")
            case .redacted:
                CapacityBar(presentation: budget, isCompact: true)
                Text("Reading memory")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .redacted(reason: .placeholder)
            case .unavailable, .notEstimated:
                Text(fit.help)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(fit.accessibilityLabel)
    }
}

/// A small muted heading over one inspector section.
struct InspectorCaption: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(WorkbenchColor.muted)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - ModelDetailsView

struct ModelDetailsView: View {
    let appHost: AppHost
    @Environment(\.openWindow) private var openWindow
    @Environment(\.isRouteActive) private var isRouteActive
    @ObservedObject private var verification: VerificationCoordinator
    @ObservedObject private var comparison: ComparisonCoordinator
    @ObservedObject private var intake: IntakeCoordinator
    @ObservedObject private var watch: WatchCoordinator
    @ObservedObject private var endpoint: EndpointSupervisor

    let model: LibraryModel
    let prominentTitle: Bool
    let snapshotModels: [LibraryModel]
    var onTrash: (() -> Void)? = nil
    var onAssignRole: ((ServingRole) -> Void)? = nil
    var onRemoveRole: ((EndpointSlot) -> Void)? = nil
    let onRouteSelection: (AppRoute) -> Void

    @State private var showTaskPanel = false
    @State private var showServingDefaults = false
    @State private var showModelDetails = false
    @State private var showVerification = false
    @State private var showMeasuredPerformance = false
    @State private var showLineage = false
    @State private var showRawEvidence = false
    @State private var loadedLineage: ModelLineage?
    @State private var loadedLineagePath: String?
    @State private var loadedSplashPresets: [SplashPreset] = []

    private struct LineageTaskID: Equatable {
        let path: String
        let expanded: Bool
        let workflowCount: Int
        let reportCount: Int
        let runCount: Int
        let transactionCount: Int
        let quarantineDir: String
    }

    private var lineageTaskID: LineageTaskID {
        LineageTaskID(
            path: model.item.path,
            expanded: showLineage,
            workflowCount: appHost.modelWorkflow.history.count,
            reportCount: verification.reports.count,
            runCount: comparison.runs.count,
            transactionCount: appHost.wiring.transactions.count,
            quarantineDir: appHost.config.quarantineDir
        )
    }

    init(
        appHost: AppHost,
        model: LibraryModel,
        prominentTitle: Bool = false,
        snapshotModels: [LibraryModel] = [],
        onTrash: (() -> Void)? = nil,
        onAssignRole: ((ServingRole) -> Void)? = nil,
        onRemoveRole: ((EndpointSlot) -> Void)? = nil,
        onRouteSelection: @escaping (AppRoute) -> Void
    ) {
        self.appHost = appHost
        _verification = ObservedObject(wrappedValue: appHost.verification)
        _comparison = ObservedObject(wrappedValue: appHost.comparison)
        _intake = ObservedObject(wrappedValue: appHost.intake)
        _watch = ObservedObject(wrappedValue: appHost.watch)
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        self.model = model
        self.prominentTitle = prominentTitle
        self.snapshotModels = snapshotModels
        self.onTrash = onTrash
        self.onAssignRole = onAssignRole
        self.onRemoveRole = onRemoveRole
        self.onRouteSelection = onRouteSelection
    }

    private var actions: ModelActions {
        ModelActions(appHost: appHost, model: model, onRouteSelection: onRouteSelection)
    }

    var body: some View {
        let profile = performanceProfile
        ScrollView {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                modelSummary
                if showsTaskPanel, UseMode.modes(for: model).first != .chat { taskPanel }
                LibraryInspectorFit(
                    resources: appHost.resources,
                    reserveGB: appHost.config.fitReserveGB,
                    hardware: appHost.hardwareProfile,
                    model: model
                )
                measuredSection(profile: profile)

                let inference = ModelInferencePresentation.options(for: model, chip: appHost.hardwareProfile.chip)
                if !inference.isEmpty {
                    inferenceSection(inference)
                }

                // A chat model's tasks are secondary to Chat; a task model's panel sits right under its main action.
                if showsTaskPanel, UseMode.modes(for: model).first == .chat {
                    DisclosureGroup("Run a task", isExpanded: $showTaskPanel) {
                        if showTaskPanel {
                            taskPanel.padding(.top, WorkbenchSpacing.sm)
                        }
                    }
                }

                if model.readiness == .ready {
                    DisclosureGroup(isExpanded: $showServingDefaults) {
                        if showServingDefaults {
                            ServingDefaultsEditor(endpoint: appHost.endpoint, model: model,
                                                  context: .resolve(model: model, chip: appHost.hardwareProfile.chip),
                                                  profiles: appHost.servingProfiles.profiles.filter { $0.modelPath == model.item.path && $0.hasPassedVerification },
                                                  splashPresets: loadedSplashPresets)
                                .padding(.top, WorkbenchSpacing.sm)
                        }
                    } label: {
                        HStack(spacing: WorkbenchSpacing.xs) {
                            Text("Serving defaults")
                            if appHost.endpoint.displayedModelDefaults(for: model.item.path) != nil {
                                Text("Customized")
                                    .font(WorkbenchTypography.metadata)
                                    .foregroundStyle(WorkbenchColor.accent)
                                    .padding(.horizontal, WorkbenchSpacing.xs)
                                    .padding(.vertical, WorkbenchSpacing.xxxs)
                                    .background(WorkbenchColor.accent.opacity(.fill), in: Capsule())
                            }
                        }
                    }
                }

                Divider()
                DisclosureGroup("Model details", isExpanded: $showModelDetails) {
                    if showModelDetails {
                        modelDetailsSection
                            .padding(.top, WorkbenchSpacing.sm)
                    }
                }
                DisclosureGroup("Verification", isExpanded: $showVerification) {
                    if showVerification {
                        verificationSection.padding(.top, WorkbenchSpacing.sm)
                    }
                }
                DisclosureGroup("Measured performance", isExpanded: $showMeasuredPerformance) {
                    if showMeasuredPerformance {
                        performanceSection(profile: profile).padding(.top, WorkbenchSpacing.sm)
                    }
                }
                DisclosureGroup("Model lineage", isExpanded: $showLineage) {
                    if showLineage {
                        lineageSection.padding(.top, WorkbenchSpacing.sm)
                    }
                }

                Group {
                    DisclosureGroup("Raw model evidence", isExpanded: $showRawEvidence) {
                        if showRawEvidence {
                            let evidence = LibraryPresentation.userFacingEvidence(model.evidence)
                                + ["signature=\(ModelDetailsPresentation.known(model.item.signature))"]
                            DetailGrid(rows: ModelDetailsPresentation.evidenceRows(evidence))
                                .padding(.top, WorkbenchSpacing.sm)
                        }
                    }
                }
            }
            .padding(WorkbenchSpacing.lg)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: isRouteActive ? lineageTaskID : nil) {
            guard isRouteActive, showLineage else { return }
            let targetPath = model.item.path
            let lineage = await appHost.lineageAsync(for: targetPath)
            guard !Task.isCancelled, model.item.path == targetPath else { return }
            loadedLineage = lineage
            loadedLineagePath = targetPath
        }
        .task(id: showServingDefaults) {
            guard showServingDefaults, appHost.liveServicesStarted, loadedSplashPresets.isEmpty else { return }
            if let presets = try? await appHost.api.splashPresets(), !Task.isCancelled {
                loadedSplashPresets = presets
            }
        }
    }

    private var showsTaskPanel: Bool {
        guard model.readiness == .ready, let taskType = model.item.task?.type else { return false }
        return [.classification, .embedding, .meshGeneration, .musicGeneration, .speechToText, .textToSpeech, .imageGeneration, .visionLanguage, .videoGeneration].contains(taskType)
    }

    private var taskPanel: some View {
        TaskDestinationPanel(appHost: appHost, model: model,
                             onEngineSetup: { onRouteSelection(.health) },
                             promptSets: comparison.promptSets, onScoreSet: { actions.compare(promptSetID: $0) })
    }

    private var modelSummary: some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                header
                HStack(spacing: WorkbenchSpacing.sm) {
                    let status = LibraryRowStatus.resolve(readiness: model.readiness, verification: verificationStatus)
                    Label(status.summary, systemImage: status.symbol)
                        .foregroundStyle(status.color).font(WorkbenchTypography.emphasis)
                        .fixedSize(horizontal: false, vertical: true)
                    if let runtimeName {
                        Text(runtimeName)
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                }
                if model.readiness != .ready || model.projectorOutputPaths?.isEmpty == false {
                    Text(ModelDetailsPresentation.readinessExplanation(for: model))
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.readiness != .incompleteCache,
                   let error = model.item.error?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
                    InlineMessage(kind: .warning, text: error)
                }
                actionStack
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library-model-summary")
    }

    private var runtimeName: String? {
        if let runtime = ServingWorkspacePresentation.runtimeTitle(model.item.servingRuntime) {
            return "Runtime · \(runtime)"
        }
        if let backend = model.item.backend {
            return "Backend · \(backend.id)"
        }
        guard model.readiness == .ready, ModelTaskPresentation.supportsEndpoint(model),
              !model.item.isCompanion else { return nil }
        let context = ServingInferenceContext.resolve(model: model)
        return ServingWorkspacePresentation.runtimeTitle(context.runtime).map { "Serving · \($0)" }
    }

    private var header: some View {
        let lines = ModelDetailsPresentation.headerLines(for: model)
        let name = model.displayName.split(separator: "/").last.map(String.init) ?? model.displayName
        return HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                ViewThatFits(in: .horizontal) {
                    Text(name)
                        .font(prominentTitle ? WorkbenchTypography.pageTitle : WorkbenchTypography.inspectorTitle)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(name).font(WorkbenchTypography.inspectorTitle).lineLimit(2)
                }
                .help(model.displayName)
                .accessibilityAddTraits(.isHeader)
                ViewThatFits(in: .horizontal) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: index < lines.count - 1, vertical: false)
                    }
                }
            }
            Spacer(minLength: 0)
            overflowMenu
        }
    }

    private enum Primary: Equatable { case repair, prepare, openOutput(String), base(CompanionBase), use, serve, none }

    private var primary: Primary {
        if ModelRuntimeRecoveryRequest(model: model) != nil { return .repair }
        if actions.canPrepare { return .prepare }
        if let output = actions.attachedOutput { return .openOutput(output) }
        if let base = actions.companionBase { return .base(base) }
        if actions.canUse { return .use }
        if actions.canServe { return .serve }
        return .none
    }

    private var showsServe: Bool { model.readiness == .ready && actions.canServe && primary != .serve }

    /// One full-width primary action, then Serve and Compare side by side.
    /// Copy Path and Reveal in Finder live in the overflow menu.
    private var actionStack: some View {
        VStack(spacing: WorkbenchSpacing.xs) {
            primaryAction
            if showsServe || actions.canCompare {
                HStack(spacing: WorkbenchSpacing.xs) {
                    if showsServe {
                        Button { actions.run() } label: { Text("Serve").frame(maxWidth: .infinity) }
                            .controlSize(.large)
                            .help("Open the server preview for this model")
                    }
                    if actions.canCompare {
                        Button { actions.compare() } label: { Text("Compare").frame(maxWidth: .infinity) }
                            .controlSize(.large)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var primaryAction: some View {
        switch primary {
        case .repair:
            Button { actions.repairRuntime() } label: { Text("Repair runtime…").frame(maxWidth: .infinity) }
                .buttonStyle(.workbenchPrimary).controlSize(.large)
                .help("Review this model's missing backend in Health")
        case .prepare:
            Button { actions.prepare() } label: { Text(actions.prepareTitle).frame(maxWidth: .infinity) }
                .buttonStyle(.workbenchPrimary).controlSize(.large)
        case .openOutput(let path):
            Button { actions.openInLibrary(path) } label: { Text("Open converted model").frame(maxWidth: .infinity) }
                .buttonStyle(.workbenchPrimary).controlSize(.large)
                .help("Show the MLX model this projector was converted into")
        case .base(.convert(let base)):
            Button {
                actions.convert(base, expectedProjectorPath: model.item.isCompanion ? model.item.path : nil)
            } label: { Text("Convert base model…").frame(maxWidth: .infinity) }
                .buttonStyle(.workbenchPrimary).controlSize(.large)
                .help("Open Convert for \(base.displayName)")
        case .base(.download(let repo)):
            Button {
                DiscoverIntakeAction.perform(repo: repo, intake: intake) { openWindow(id: IntakeWindow.id) }
            } label: { Text("Get base model…").frame(maxWidth: .infinity) }
                .buttonStyle(.workbenchPrimary).controlSize(.large)
                .disabled(!DiscoverIntakeAction.isEnabled(intakeIsBusy: intake.isBusy))
                .help(DiscoverIntakeAction.help(intakeIsBusy: intake.isBusy))
        case .use:
            let title = UseMode.modes(for: model).first == .chat ? "Chat" : "Use"
            Button { actions.use() } label: {
                Label(title, systemImage: title == "Chat" ? "bubble.left.and.bubble.right" : "wand.and.stars")
                    .frame(maxWidth: .infinity)
            }
                .buttonStyle(.workbenchPrimary).controlSize(.large)
                .accessibilityIdentifier("library-use-model")
        case .serve:
            Button { actions.run() } label: { Label("Serve", systemImage: "play.fill").frame(maxWidth: .infinity) }
                .buttonStyle(.workbenchPrimary).controlSize(.large)
                .help("Open the server preview for this model")
        case .none:
            EmptyView()
        }
    }

    // MARK: - Measured

    private var performanceProfile: ModelPerformanceProfile? {
        ([model.item.path] + model.outputPaths)
            .lazy
            .compactMap {
                ModelPerformanceProfile.derive(modelPath: $0, signature: model.item.signature, runs: appHost.comparison.runs)
            }
            .first
    }

    private var verificationStatus: VerificationStatus {
        appHost.verification.status(for: model.item.path, signature: model.item.signature)
    }

    private func speedText(profile: ModelPerformanceProfile?) -> String {
        if let average = profile?.averageTokensPerSecond { return String(format: "%.0f tok/s", average) }
        switch verificationStatus {
        case .verified(let report), .failed(let report), .keptAnyway(let report):
            if let tps = report.tokensPerSecond { return String(format: "%.0f tok/s", tps) }
            if let latency = report.latencySeconds { return String(format: "%.1f s", latency) }
        default: break
        }
        return "Not measured"
    }

    private var verifiedReport: VerificationReport? {
        switch verificationStatus {
        case .verified(let report), .failed(let report), .keptAnyway(let report), .stale(let report):
            return report
        case .unverified, .inProgress:
            return nil
        }
    }

    private var verifiedText: String {
        switch verificationStatus {
        case .verified: return "Yes"
        case .failed: return "Failed"
        case .keptAnyway: return "Kept anyway"
        case .stale: return "Out of date"
        case .inProgress: return "Verifying…"
        case .unverified: return "Not yet"
        }
    }

    private var servingText: String? {
        let services = ServingInventoryPresentation.linkedServices(for: model, in: appHost.servingInventory.snapshot)
        guard !services.isEmpty else { return nil }
        return services.compactMap { $0.baseURL.flatMap(URL.init(string:))?.port.map { ":\($0)" } }.first
            ?? (services.count == 1 ? "1 server" : "\(services.count) servers")
    }

    /// Runtimes and options beyond the default, experimental ones marked, each with where to choose it.
    private func inferenceSection(_ options: [ModelInferenceOption]) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            Text("Inference").font(WorkbenchTypography.cardTitle)
            ForEach(options) { option in
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    Text(option.title).font(WorkbenchTypography.emphasis)
                        .fixedSize(horizontal: false, vertical: true)
                    if option.experimental {
                        Label("Experimental", systemImage: "flask")
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                    Text(option.detail)
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        switch option.place {
                        case .run(let runtime) where actions.canServe:
                            Button(runtime == "splash" ? "Serve with Splash" : "Serve in Serving") { actions.run(runtime: runtime) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(model.readiness != .ready)
                                .accessibilityIdentifier("inspector-serve-\(option.id)")
                        case .settings:
                            Button("Open Settings") { onRouteSelection(.settings) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        default:
                            EmptyView()
                        }
                    }
                    .padding(.top, WorkbenchSpacing.xxs)
                }
            }
        }
        .padding(.top, WorkbenchSpacing.xs)
    }

    private func measuredSection(profile: ModelPerformanceProfile?) -> some View {
        let isQueued = verification.isQueued(model.item.path)
        let ownedRepo = HFCacheFindingInspector.ownedRepo(for: model, managedInstalls: appHost.managedModelRecords)
        let updateAlert = ownedRepo.flatMap { repo in
            watch.activeAlerts.first { $0.kind == .upstreamChange && $0.modelKey.caseInsensitiveCompare(repo) == .orderedSame }
        }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            InspectorCaption("Measured")
            measuredRow("Speed", speedText(profile: profile))
            if let report = verifiedReport {
                if let ttft = report.timeToFirstTokenSeconds {
                    measuredRow("First token", String(format: "%.2fs", ttft))
                } else if report.tokensPerSecond != nil, let latency = report.latencySeconds {
                    measuredRow("Latency", String(format: "%.1fs", latency))
                }
                if let load = report.loadSeconds {
                    measuredRow("Cold load", String(format: "%.1fs", load))
                }
                if let runtime = report.runtime, !runtime.isEmpty {
                    measuredRow("Verified runtime", runtime)
                }
                measuredRow("Last verified", format(report.finishedAt))
            }
            HStack(spacing: WorkbenchSpacing.xs) {
                Text("Verified")
                    .foregroundStyle(WorkbenchColor.muted)
                Spacer(minLength: WorkbenchSpacing.xs)
                if model.readiness == .ready {
                    if !VerificationCoordinator.supportsVerification(for: model.item.task?.type) {
                        Text("No automated check")
                            .foregroundStyle(WorkbenchColor.muted)
                            .help(VerificationCoordinator.unsupportedReason(for: model.item.task?.type) ?? "")
                    } else {
                        if case .inProgress = verificationStatus {
                            Button("Cancel") { verification.cancelVerification() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        } else if isQueued {
                            Button("Remove from queue") { verification.removeFromQueue(modelPath: model.item.path) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        } else if case .verified = verificationStatus {
                            EmptyView()
                        } else {
                            let title = verification.activeModelPath == nil ? "Verify now" : "Queue"
                            Button {
                                verification.enqueue(modelPath: model.item.path, signature: model.item.signature)
                            } label: {
                                Label(title, systemImage: "checkmark.shield")
                            }
                            .buttonStyle(.bordered)
                            .tint(WorkbenchColor.accent)
                            .controlSize(.small)
                            if case .failed = verificationStatus {
                                Button("Keep anyway") {
                                    Task { await verification.keepAnyway(modelPath: model.item.path, signature: model.item.signature) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        if case .verified = verificationStatus {
                            Label("Verified", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(WorkbenchColor.success)
                                .padding(.horizontal, WorkbenchSpacing.xs)
                                .padding(.vertical, WorkbenchSpacing.xxxs)
                                .background(WorkbenchColor.success.opacity(.fill), in: Capsule())
                        } else {
                            Text(isQueued ? "Queued" : verifiedText)
                                .foregroundStyle(isQueued ? WorkbenchStatus.ready.color : verifiedTone)
                        }
                    }
                } else {
                    Text(verifiedText).foregroundStyle(verifiedTone)
                }
            }
            .font(WorkbenchTypography.secondary)
            if case .inProgress = verificationStatus {
                HStack(spacing: WorkbenchSpacing.xs) {
                    ProgressView().controlSize(.mini)
                    Text(verification.progressMessage ?? "Verifying…")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
            } else if let error = verification.runError(for: model.item.path) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    InlineMessage(
                        kind: .error,
                        text: "Verification could not finish: \(error)",
                        onDismiss: { verification.dismissError(for: model.item.path) }
                    )
                    if supportsSplashRetry(for: error) {
                        Button("Verify with Splash") {
                            verification.enqueue(modelPath: model.item.path, signature: model.item.signature, runtime: "splash")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
            let compatibleRoles = LibraryView.compatibleRoles(for: model)
            if !compatibleRoles.isEmpty, onAssignRole != nil {
                let currentSlot = endpoint.fleet.slots.first { ServedModelsSelection.matches($0, model: model) }
                HStack(spacing: WorkbenchSpacing.xs) {
                    Text("Role")
                        .foregroundStyle(WorkbenchColor.muted)
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Menu(currentSlot?.role?.title ?? "Assign…") {
                        ForEach(compatibleRoles) { role in
                            roleMenuItem(for: role, currentSlot: currentSlot)
                        }
                        if let currentSlot, let activeRole = currentSlot.role {
                            Divider()
                            Button("Remove role (\(activeRole.title))") {
                                onRemoveRole?(currentSlot)
                            }
                        }
                    }
                    .controlSize(.small)
                    .disabled(endpoint.isChanging)
                }
                .font(WorkbenchTypography.secondary)
            }
            if let ownedRepo {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Text("Upstream")
                        .foregroundStyle(WorkbenchColor.muted)
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Button(updateAlert != nil ? "Review update…" : "Check updates…") {
                        Task { await appHost.modelUpdates.begin(repo: ownedRepo, alertID: updateAlert?.id, preferredPath: model.item.path) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    if updateAlert != nil {
                        Text("Update available").foregroundStyle(WorkbenchColor.warning)
                    } else {
                        Text(ownedRepo)
                            .foregroundStyle(WorkbenchColor.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .font(WorkbenchTypography.secondary)
            }
            if let servingText {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Text("Serving")
                        .foregroundStyle(WorkbenchColor.muted)
                    Spacer(minLength: WorkbenchSpacing.xs)
                    HStack(spacing: WorkbenchSpacing.xxs) {
                        Circle()
                            .fill(WorkbenchColor.success)
                            .frame(width: WorkbenchSize.Library.servingDot, height: WorkbenchSize.Library.servingDot)
                            .accessibilityHidden(true)
                        Text(servingText)
                            .foregroundStyle(WorkbenchColor.success)
                    }
                    .font(WorkbenchTypography.secondaryTabular)
                    .lineLimit(1)
                }
                .font(WorkbenchTypography.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var isVerified: Bool {
        if case .verified = verificationStatus { return true }
        if case .inProgress = verificationStatus { return true }
        return false
    }

    private var verifiedTone: Color {
        switch verificationStatus {
        case .verified: return WorkbenchStatus.verified.color
        case .failed: return WorkbenchStatus.failure.color
        case .keptAnyway, .stale: return WorkbenchStatus.warning.color
        default: return WorkbenchColor.muted
        }
    }

    private func measuredRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer(minLength: WorkbenchSpacing.xs)
            Text(value).monospacedDigit()
        }
        .font(WorkbenchTypography.secondary)
        .foregroundStyle(WorkbenchColor.muted)
    }

    @ViewBuilder
    private func roleMenuItem(for role: ServingRole, currentSlot: EndpointSlot?) -> some View {
        let existingSlot = endpoint.fleet.slots.first {
            $0.role == role && !ServedModelsSelection.matches($0, model: model)
        }
        let existingName = existingSlot.map { slot in
            snapshotModels.first { ServedModelsSelection.matches(slot, model: $0) }?.displayName
                ?? URL(fileURLWithPath: slot.modelPath).lastPathComponent
        }
        Button {
            onAssignRole?(role)
        } label: {
            if currentSlot?.role == role {
                Label(role.title, systemImage: "checkmark")
            } else if let existingName {
                Text("\(role.title) (Replaces \(existingName))")
            } else {
                Text(role.title)
            }
        }
    }

    private var overflowMenu: some View {
        Menu {
            Button("Copy Path") { actions.copyPath() }
            Button("Reveal in Finder") { actions.revealInFinder() }
            if let onTrash {
                Divider()
                Button("Move to Trash…", role: .destructive) { onTrash() }
            }
        } label: {
            Label("More actions", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More actions for \(model.displayName)")
    }

    private var prepareDestination: String? {
        guard model.readiness == .needsConversion else { return nil }
        switch ModelWorkflowResolver.destination(for: model.item, library: appHost.library.snapshot) {
        case .reuseExisting(let existing):
            return "Existing equivalent MLX model: \(existing.item.path)"
        case .available(let destination):
            return destination.path
        case .blocked(let destination, let reason):
            return "\(destination.path)\nBlocked: \(reason)"
        }
    }

    // MARK: - Details

    private var modelDetailsSection: some View {
        let rows = ModelDetailsPresentation.displayRows(for: model, prepareDestination: prepareDestination)
            .filter { !["Path", "Readiness", "Use cases", "Architecture"].contains($0.label) }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            // Colored readiness, architecture, and capability chips
            ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xs) {
                let rowStatus = LibraryRowStatus.resolve(readiness: model.readiness, verification: verificationStatus)
                Label(model.readiness.title, systemImage: rowStatus.symbol)
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(rowStatus.color)
                    .padding(.horizontal, WorkbenchSpacing.xs)
                    .padding(.vertical, WorkbenchSpacing.xxxs)
                    .background(rowStatus.color.opacity(.fill), in: Capsule())

                if let arch = model.item.architecture?.trimmingCharacters(in: .whitespacesAndNewlines), !arch.isEmpty {
                    Label(arch, systemImage: "cpu")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.ink)
                        .padding(.horizontal, WorkbenchSpacing.xs)
                        .padding(.vertical, WorkbenchSpacing.xxxs)
                        .background(WorkbenchColor.well, in: Capsule())
                }

                ForEach(model.item.task?.useCases ?? [], id: \.self) { useCase in
                    Label(ModelTaskPresentation.useCaseTitle(useCase), systemImage: "sparkles")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.accent)
                        .padding(.horizontal, WorkbenchSpacing.xs)
                        .padding(.vertical, WorkbenchSpacing.xxxs)
                        .background(WorkbenchColor.accent.opacity(.fill), in: Capsule())
                }
            }

            // Styled storage location card with Copy & Reveal affordances
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(WorkbenchColor.accent)
                    Text("Storage location")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                    Spacer(minLength: 0)
                    Button { actions.copyPath() } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Copy full model path")
                    Button { actions.revealInFinder() } label: {
                        Label("Finder", systemImage: "arrow.up.forward.square")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Reveal in Finder")
                }
                Text((model.item.path as NSString).abbreviatingWithTildeInPath)
                    .font(WorkbenchTypography.compactValue)
                    .foregroundStyle(WorkbenchColor.ink)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .padding(WorkbenchSpacing.sm)
            .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))

            // Icon-labeled attributes
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                ForEach(rows, id: \.label) { row in
                    HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
                        Image(systemName: detailSymbol(for: row.label))
                            .foregroundStyle(WorkbenchColor.accent)
                            .frame(width: 14)
                        Text(row.label)
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                        Spacer(minLength: WorkbenchSpacing.xs)
                        Text(row.value)
                            .font(row.prose ? WorkbenchTypography.secondary : WorkbenchTypography.compactValue)
                            .foregroundStyle(WorkbenchColor.ink)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func detailSymbol(for label: String) -> String {
        switch label {
        case "Classified by": return "tag"
        case "Parameters": return "slider.horizontal.3"
        case "Tensors": return "square.grid.3x3"
        case "Modified": return "clock"
        case "Runtime": return "bolt"
        case "Base model", "Base model repository": return "cube"
        case "Declared size", "Declared base size": return "internaldrive"
        case "Projector", "Projector width": return "viewfinder"
        case "Source", "Outputs", "Convert destination": return "folder"
        default: return "info.circle"
        }
    }

    // MARK: - Verification

    private var verificationSection: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            DetailGrid(rows: verificationRows)
            if model.readiness == .ready {
                if !VerificationCoordinator.supportsVerification(for: model.item.task?.type) {
                    Text(VerificationCoordinator.unsupportedReason(for: model.item.task?.type) ?? "Automated verification is not available for this model type.")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                } else {
                    HStack(spacing: WorkbenchSpacing.sm) {
                        if case .inProgress = verificationStatus {
                            Button("Cancel verification") { verification.cancelVerification() }
                                .controlSize(.small)
                        } else if verification.isQueued(model.item.path) {
                            Button("Remove from queue") { verification.removeFromQueue(modelPath: model.item.path) }
                                .controlSize(.small)
                        } else {
                            let buttonTitle: String = {
                                if case .verified = verificationStatus { return "Re-verify" }
                                return verification.activeModelPath == nil ? "Verify now" : "Queue verification"
                            }()
                            Button(buttonTitle) {
                                verification.enqueue(modelPath: model.item.path, signature: model.item.signature)
                            }
                            .controlSize(.small)
                            if allowsExplicitSplashVerification {
                                Button("Verify with Splash") {
                                    verification.enqueue(modelPath: model.item.path, signature: model.item.signature, runtime: "splash")
                                }
                                .controlSize(.small)
                            }
                        }
                        if case .failed = verificationStatus {
                            Button("Keep anyway") {
                                Task { await verification.keepAnyway(modelPath: model.item.path, signature: model.item.signature) }
                            }
                            .controlSize(.small)
                            .disabled(verification.activeModelPath != nil)
                        }
                    }
                }
            }
            if let error = verification.runError(for: model.item.path) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    InlineMessage(
                        kind: .error,
                        text: "Verification could not finish: \(error)",
                        onDismiss: { verification.dismissError(for: model.item.path) }
                    )
                    if supportsSplashRetry(for: error) {
                        Button("Verify with Splash") {
                            verification.enqueue(modelPath: model.item.path, signature: model.item.signature, runtime: "splash")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var allowsExplicitSplashVerification: Bool {
        guard model.readiness == .ready else { return false }
        switch model.item.task?.type {
        case nil, .textLLM, .visionLanguage: return true
        default: return false
        }
    }

    private func supportsSplashRetry(for error: String) -> Bool {
        guard allowsExplicitSplashVerification else { return false }
        let lower = error.lowercased()
        return lower.contains("no declared serving backend") || lower.contains("unsupported_runtime")
    }

    private func verifyNow() {
        verification.enqueue(modelPath: model.item.path, signature: model.item.signature)
    }

    private var verificationRows: [DetailRow] {
        switch appHost.verification.status(for: model.item.path, signature: model.item.signature) {
        case .verified(let report):
            return [DetailRow("Status", "Verified (canary suite v\(report.suiteVersion))", prose: true)] + metricRows(report)
        case .failed(let report):
            return [DetailRow("Status", "Failed — \(report.outcome.summary)", prose: true)] + metricRows(report)
        case .keptAnyway(let report):
            return [DetailRow("Status", "Kept despite a failed verification", prose: true)] + metricRows(report)
        case .stale(let report):
            return [DetailRow("Status", "Stale — the file changed since verification on \(format(report.finishedAt))", prose: true)]
        case .inProgress:
            return [DetailRow("Status", appHost.verification.progressMessage ?? "Verification in progress…", prose: true)]
        case .unverified:
            return [DetailRow("Status", "Not verified by the canary suite.", prose: true)]
        }
    }

    private func metricRows(_ report: VerificationReport) -> [DetailRow] {
        var rows: [DetailRow] = []
        if let tps = report.tokensPerSecond {
            rows.append(DetailRow("Decode speed", String(format: "%.1f tok/s%@", tps, report.metricsEstimated ? " (estimated)" : "")))
        }
        if let ttft = report.timeToFirstTokenSeconds {
            rows.append(DetailRow("First token", String(format: "%.2fs", ttft)))
        }
        if let latency = report.latencySeconds {
            rows.append(DetailRow("Latency", String(format: "%.1fs", latency)))
        }
        if let load = report.loadSeconds {
            rows.append(DetailRow("Cold load", String(format: "%.1fs", load)))
        }
        if let runtime = report.runtime, !runtime.isEmpty {
            rows.append(DetailRow("Runtime", runtime, prose: true))
        }
        for canary in report.canaries {
            rows.append(DetailRow(canary.title, canary.passed ? "Passed" : "Failed: \(canary.failureReason ?? "unknown")", prose: true))
        }
        if let agent = report.agentReadiness {
            rows.append(DetailRow("Agent tools", agent.summary, prose: true))
            rows += agent.rows.map { DetailRow($0.title, $0.value, prose: true) }
        }
        return rows
    }

    // MARK: - Performance

    /// Aggregated measured evidence across all completed comparison runs for
    /// this exact model (path + signature). Numbers only — the charts and
    /// per-prompt detail live in Compare.
    private func performanceSection(profile: ModelPerformanceProfile?) -> some View {
        let classification = ClassificationResultRecord.records(
            modelPaths: [model.item.path] + model.outputPaths, signature: model.item.signature,
            localRuns: appHost.comparison.runs, hostedRecords: appHost.hostedComparison.records,
            library: appHost.library.snapshot?.models ?? [])
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            if let profile {
                DetailGrid(rows: performanceRows(profile))
            }
            if !classification.isEmpty {
                ClassificationResultsList(records: classification, onReview: actions.review(runID:))
            }
            if profile == nil && classification.isEmpty {
                Text("No measured runs for this model yet.")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                if actions.canServe || model.item.task?.type == .classification {
                    Button("Measure in Compare") { actions.compare() }
                        .controlSize(.small)
                        .disabled(!actions.canCompare)
                }
            }
        }
    }

    private func performanceRows(_ profile: ModelPerformanceProfile) -> [DetailRow] {
        var rows: [DetailRow] = []
        if let measuredAt = profile.lastMeasuredAt {
            rows.append(DetailRow("Last measured", format(measuredAt)))
        }
        rows.append(DetailRow("Measured runs", "\(profile.runCount)"))
        if let average = profile.averageTokensPerSecond {
            rows.append(DetailRow("Decode speed", String(format: "avg %.1f tok/s", average)))
        }
        if let best = profile.bestTokensPerSecond, let worst = profile.worstTokensPerSecond {
            rows.append(DetailRow("Range", String(format: "%.1f – %.1f tok/s", worst, best)))
        }
        if let prefill = profile.averagePrefillTokensPerSecond {
            rows.append(DetailRow("Prefill speed", String(format: "avg %.0f tok/s (est.)", prefill)))
        }
        if let ttft = profile.bestTTFTSeconds {
            rows.append(DetailRow("Best first token", String(format: "%.2fs", ttft)))
        }
        return rows
    }

    // MARK: - Lineage

    @ViewBuilder
    private var lineageSection: some View {
        if let lineage = loadedLineage, loadedLineagePath == model.item.path {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                HStack {
                    Button("Copy Markdown") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(lineage.markdown, forType: .string)
                    }
                    .controlSize(.small)
                    Button("Export JSON…") { exportLineage(lineage) }
                        .controlSize(.small)
                }
                if lineage.events.isEmpty {
                    Text("No recorded history for this model yet.")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                } else {
                    ForEach(lineage.events) { event in
                        HStack(alignment: .top, spacing: WorkbenchSpacing.xs) {
                            Image(systemName: event.kind.systemImage)
                                .foregroundStyle(event.kind == .verificationFailed ? WorkbenchColor.failure : WorkbenchColor.accent)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                HStack {
                                    Text(event.kind.title).font(WorkbenchTypography.emphasis)
                                    if event.stale {
                                        Text("predates current bytes")
                                            .font(WorkbenchTypography.secondary)
                                            .foregroundStyle(WorkbenchColor.warning)
                                    }
                                    Spacer()
                                    Text(event.at, format: .dateTime.month(.abbreviated).day().hour().minute())
                                        .font(WorkbenchTypography.secondary)
                                        .foregroundStyle(WorkbenchColor.muted)
                                }
                                Text(event.summary)
                                    .font(WorkbenchTypography.secondary)
                                    .foregroundStyle(WorkbenchColor.muted)
                                if !event.detail.isEmpty {
                                    let rows = ModelDetailsPresentation.lineageRows(event.detail)
                                        .filter { $0.label.lowercased() != "path" || $0.value != (model.item.path as NSString).abbreviatingWithTildeInPath }
                                    if !rows.isEmpty {
                                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                                            ForEach(rows, id: \.label) { row in
                                                HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
                                                    Text(row.label)
                                                        .font(WorkbenchTypography.metadata)
                                                        .foregroundStyle(WorkbenchColor.muted)
                                                    Spacer(minLength: WorkbenchSpacing.xs)
                                                    Text(row.value)
                                                        .font(row.prose ? WorkbenchTypography.metadata : WorkbenchTypography.compactValue)
                                                        .foregroundStyle(WorkbenchColor.ink)
                                                        .lineLimit(1)
                                                        .truncationMode(.middle)
                                                        .textSelection(.enabled)
                                                }
                                            }
                                        }
                                        .padding(WorkbenchSpacing.xs)
                                        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                                        .padding(.top, WorkbenchSpacing.xxs)
                                    }
                                }
                            }
                        }
                        .opacity(event.stale ? 0.6 : 1)
                    }
                }
            }
        } else {
            HStack(spacing: WorkbenchSpacing.xs) {
                ProgressView().controlSize(.small)
                Text("Loading model lineage…")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
            }
        }
    }

    private func exportLineage(_ lineage: ModelLineage) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(model.item.name)-lineage.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(lineage) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func format(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .standard)
    }
}
