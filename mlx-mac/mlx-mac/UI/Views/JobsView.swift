import AppKit
import SwiftUI

enum ActivityWorkflowAction: Equatable {
    case openInLibrary(String)
    case runModel(ConversionWorkflow)
    case retryPreview(ConversionWorkflow)
    case keepAnyway(ConversionWorkflow)
}

struct ActivityWorkflowCardPresentation: Identifiable, Equatable {
    let workflow: ConversionWorkflow
    let logPath: String?
    let actions: [ActivityWorkflowAction]

    var id: UUID { workflow.id }
    var stateTitle: String {
        switch workflow.state {
        case .idle: return "Idle"
        case .inspectingSource: return "Source inspected"
        case .existingModelFound: return "Existing model found"
        case .previewingConversion: return "Preparing preview"
        case .readyToConfirm: return "Ready to confirm"
        case .queued: return "Queued"
        case .running: return "Running"
        case .completed: return "Completed"
        case .verifying: return "Verifying"
        case .verified: return "Verified"
        case .verificationFailed: return "Verification failed"
        case .failed: return "Failed"
        }
    }
    var isActive: Bool { workflow.state.isInFlight }

    init(
        workflow: ConversionWorkflow,
        job: Job?,
        snapshot: LibrarySnapshot?,
        sourceEvidence: ModelItem? = nil,
        agentReady: Bool = false,
        convertRuntimeReady: Bool = false
    ) {
        self.workflow = workflow
        self.logPath = job?.logPath
        var available: [ActivityWorkflowAction] = []
        if let path = workflow.completedModelPath,
           workflow.state == .completed || workflow.state == .verified,
           let model = snapshot?.models.first(where: { $0.item.path == path || $0.outputPaths.contains(path) }) {
            available.append(.openInLibrary(path))
            if model.readiness == .ready, ModelTaskPresentation.supportsEndpoint(model) { available.append(.runModel(workflow)) }
        }
        if workflow.state == .verificationFailed {
            available.append(.keepAnyway(workflow))
        }
        let hasUsableSourceEvidence = sourceEvidence?.path == workflow.sourcePath
            && sourceEvidence?.readable != false
            && sourceEvidence?.status.lowercased() != "quarantined"
        if workflow.state == .failed,
           !workflow.sourcePath.isEmpty,
           hasUsableSourceEvidence,
           agentReady,
           convertRuntimeReady {
            available.append(.retryPreview(workflow))
        }
        self.actions = available
    }
}

enum ActivityPresentation {
    static func cards(
        workflow: ConversionWorkflow,
        history: [ConversionWorkflow],
        jobs: [Job],
        snapshot: LibrarySnapshot?,
        scanModels: [ModelItem],
        agentReady: Bool,
        convertRuntimeReady: Bool
    ) -> [ActivityWorkflowCardPresentation] {
        var records = history
        if workflow.state != .idle {
            if let index = records.firstIndex(where: { $0.id == workflow.id }) {
                records[index] = workflow
            } else {
                records.append(workflow)
            }
        }
        let owners = Job.owners(of: jobs, among: records)
        return records.sorted { $0.updatedAt > $1.updatedAt }.map { record in
            let source = scanModels.first(where: { $0.path == record.sourcePath })
            return ActivityWorkflowCardPresentation(
                workflow: record,
                job: owners[record.id],
                snapshot: snapshot,
                sourceEvidence: source,
                agentReady: agentReady,
                convertRuntimeReady: convertRuntimeReady
            )
        }
    }
}

struct ActivityComparisonSection: View {
    @ObservedObject var comparison: ComparisonCoordinator
    let onOpen: () -> Void

    var body: some View {
        if comparison.activeRunID != nil || comparison.runStateUnavailableReason != nil {
            WorkbenchSurface {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                    HStack {
                        Text("Comparison").font(WorkbenchTypography.cardTitle)
                        Spacer()
                        Button("Open Compare", action: onOpen)
                            .help("Open the comparison setup and recorded results.")
                            .accessibilityIdentifier("activity-open-comparison")
                    }
                    if let run = comparison.runs.first(where: { $0.id == comparison.activeRunID }) {
                        Text(run.promptSetName).font(WorkbenchTypography.emphasis)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(run.variants.isEmpty ? run.effectiveMode.title :
                            "\(run.effectiveMode.title) · \(run.variants.count) \(run.variants.count == 1 ? "lane" : "lanes")")
                            .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    }
                    if comparison.activeRunID != nil {
                        ComparisonProgressControls(message: comparison.progressMessage ?? "Measuring…",
                            isCancelling: comparison.isCancelling, cleanupPending: comparison.cleanupPending,
                            onCancel: comparison.cancel, onRetry: comparison.retryCleanup)
                    }
                    if let reason = comparison.runStateUnavailableReason {
                        Text(reason).font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    ErrorBanner(text: comparison.lastError)
                    ErrorBanner(text: comparison.persistenceError)
                }
            }
            .accessibilityIdentifier("activity-comparison")
        }
    }
}

struct JobsView: View {
    let appHost: AppHost
    @ObservedObject private var modelWorkflow: ModelWorkflowCoordinator
    @ObservedObject private var verification: VerificationCoordinator
    @ObservedObject private var lab: LabCoordinator
    private let onRouteSelection: (AppRoute) -> Void

    private enum CategoryFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case conversions = "Conversions"
        case inference = "Inference"
        case studies = "Experiments"
        case training = "Training"
        case servers = "Servers"
        case failures = "Needs attention"
        var id: Self { self }
    }

    @State private var isRefreshing = false
    @State private var statusError: String?
    @State private var queueError: String?
    @State private var trainingRefreshing = false
    @State private var queueRefreshing = false
    @State private var serverRefreshing = false
    @State private var selectedLog: LogSelection?
    @State private var webQueue = WebConvertQueue.Snapshot(items: [], path: "", problem: nil)
    @State private var isCompact = false
    @State private var trainingState = ActivityTrainingState()
    @State private var showsEmptyQueue = false
    @State private var showsConversionHistory = true
    @State private var activityFilter: CategoryFilter = .all
    @State private var activityQuery = ""
    @State private var queueBusy = false
    @State private var queueImport: QueueImport?
    @State private var verificationStatuses: [UUID: VerificationStatus] = [:]
    @State private var expandedRows: Set<UUID> = []
    @State private var expandedServers: Set<String> = []
    @State private var showsEarlierServers = false
    @Environment(\.isRouteActive) private var isRouteActive

    struct LogSelection: Identifiable {
        let id: String
        let path: String
    }

    init(appHost: AppHost, onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost
        _modelWorkflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _verification = ObservedObject(wrappedValue: appHost.verification)
        _lab = ObservedObject(wrappedValue: appHost.lab)
        self.onRouteSelection = onRouteSelection
    }

    private var cards: [ActivityWorkflowCardPresentation] {
        ActivityPresentation.cards(
            workflow: modelWorkflow.workflow,
            history: modelWorkflow.history,
            jobs: modelWorkflow.jobs,
            snapshot: appHost.library.snapshot,
            scanModels: appHost.library.scanResult?.models ?? [],
            agentReady: agentReady,
            convertRuntimeReady: appHost.runtimeReport.convert.ok
        )
    }

    private var agentReady: Bool {
        if case .ready = appHost.agentHealth { return true }
        return false
    }

    private var trimmedActivityQuery: String {
        activityQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matchingCards: [ActivityWorkflowCardPresentation] {
        let query = trimmedActivityQuery
        guard !query.isEmpty else { return cards }
        return cards.filter {
            $0.workflow.outputPath.localizedCaseInsensitiveContains(query)
                || $0.workflow.sourcePath.localizedCaseInsensitiveContains(query)
                || ($0.workflow.sourceModelKey ?? "").localizedCaseInsensitiveContains(query)
                || $0.stateTitle.localizedCaseInsensitiveContains(query)
        }
    }

    private var filteredStudyJobs: [LabJob] {
        let studyJobs = lab.snapshot.queue ?? []
        let query = trimmedActivityQuery
        guard !query.isEmpty else { return studyJobs }
        return studyJobs.filter {
            $0.id.localizedCaseInsensitiveContains(query)
                || $0.experimentID.localizedCaseInsensitiveContains(query)
                || $0.state.localizedCaseInsensitiveContains(query)
        }
    }

    private var filteredTrainingJobs: [TrainingJob] {
        let query = trimmedActivityQuery
        guard !query.isEmpty else { return trainingState.jobs }
        return trainingState.jobs.filter {
            $0.id.localizedCaseInsensitiveContains(query)
                || $0.repo.localizedCaseInsensitiveContains(query)
                || $0.out.localizedCaseInsensitiveContains(query)
                || $0.state.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let page = ActivityTimeline.page(
            cards: matchingCards, snapshot: appHost.library.snapshot, verification: verificationStatuses, now: Date()
        )
        let studyJobs = lab.snapshot.queue ?? []
        let studiesPool = filteredStudyJobs
        let currentStudies = activityFilter == .failures
            ? studiesPool.filter { $0.state.lowercased() == "failed" }
            : studiesPool.filter { ActivityJobPriority.study($0, runningJobID: lab.runningJobID) }
        let earlierStudies = studiesPool.filter { !ActivityJobPriority.study($0, runningJobID: lab.runningJobID) }
        let studyError = ActivityJobPriority.statusError(lab.error, hasKnownWork: lab.runningJobID != nil || !studyJobs.isEmpty)
        let trainingPool = filteredTrainingJobs
        let currentTraining = activityFilter == .failures
            ? trainingPool.filter { $0.state.lowercased() == "failed" }
            : trainingPool.filter(ActivityJobPriority.training)
        let earlierTraining = trainingPool.filter { !ActivityJobPriority.training($0) }
        let trainingError = ActivityJobPriority.statusError(trainingState.error, hasKnownWork: !trainingState.jobs.isEmpty)
        GeometryReader { viewport in
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                        filterHeader
                        if activityFilter == .all || activityFilter == .inference || activityFilter == .failures {
                            ActivityInferenceSection(appHost: appHost, scroll: scroll, onRouteSelection: onRouteSelection)
                        }
                        if let error = statusError ?? appHost.conversionStatusError { statusRecovery(error, context: "activity") }
                        ErrorBanner(text: modelWorkflow.persistenceError)
                        if activityFilter == .all {
                            ActivityComparisonSection(comparison: appHost.comparison) { onRouteSelection(.compare) }
                        }
                        if let verifyError = verification.lastError {
                            HStack(spacing: WorkbenchSpacing.xs) {
                                InlineMessage(kind: .warning, text: verifyError)
                                Button("Dismiss") { verification.dismissError() }
                                    .controlSize(.small)
                            }
                        }
                        if !page.inFlight.isEmpty && (activityFilter == .all || activityFilter == .conversions) {
                            rowSection("In flight", rows: page.inFlight)
                        }
                        if activityFilter == .all || activityFilter == .studies || activityFilter == .failures {
                            ActivityStudySection(lab: lab, jobs: currentStudies, error: studyError,
                                isWorking: lab.runningJobID != nil, isRefreshing: lab.isRefreshing,
                                onRetry: retryStudies, onHealth: openHealth, onOpen: { onRouteSelection(.studies) })
                        }
                        if activityFilter == .all || activityFilter == .training || activityFilter == .failures {
                            ActivityTrainingSection(jobs: currentTraining, error: trainingError,
                                isRefreshing: trainingRefreshing, onRetry: retryTraining, onHealth: openHealth,
                                onOpen: { onRouteSelection(.training) },
                                onViewLog: { selectedLog = LogSelection(id: $0, path: $0) }, onCancel: cancelTraining)
                        }
                        if activityFilter == .all || activityFilter == .servers {
                            serversSection
                        }
                        if activityFilter == .all || activityFilter == .conversions {
                            queueSection
                        }
                        if activityFilter == .all || activityFilter == .conversions || activityFilter == .failures {
                            conversions(page, failuresOnly: activityFilter == .failures)
                        }
                        if activityFilter == .all || activityFilter == .studies {
                            ActivityStudySection(lab: lab, jobs: earlierStudies, error: nil, historical: true,
                                isRefreshing: isRefreshing, onRetry: retryStudies, onHealth: openHealth,
                                onOpen: { onRouteSelection(.studies) })
                        }
                        if activityFilter == .all || activityFilter == .training {
                            ActivityTrainingSection(jobs: earlierTraining, error: nil, historical: true,
                                isRefreshing: isRefreshing, onRetry: retryTraining, onHealth: openHealth,
                                onOpen: { onRouteSelection(.training) },
                                onViewLog: { selectedLog = LogSelection(id: $0, path: $0) }, onCancel: cancelTraining)
                        }
                    }
                    .frame(maxWidth: WorkbenchSize.Run.contentMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(WorkbenchSpacing.pageInset)
                }
                .defaultScrollAnchor(.top)
            }
            .onChange(of: viewport.size.width, initial: true) { _, width in
                isCompact = ActivityLayout.isCompact(rowWidth: ActivityLayout(viewportWidth: width).rowWidth, wasCompact: isCompact)
            }
        }
        .sheet(item: $selectedLog) { LogSheet(path: $0.path) }
        .sheet(item: $queueImport) { plan in
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                Text("Import queued conversions").font(WorkbenchTypography.title)
                Text("Stop the previous queue worker before importing. Import this queue into the engine conversion queue. The source remains untouched and an exact backup is retained.")
                Text(plan.source).textSelection(.enabled)
                Text("\(plan.count) queued records · SHA-256 \(plan.digest)").textSelection(.enabled)
                HStack {
                    Button("Cancel") { queueImport = nil }
                    Button("Import") {
                        queueImport = nil
                        queueAction(["operation": .string("adopt"), "source": .string(plan.source),
                                     "preview_hash": .string(plan.hash)])
                    }
                }
            }.padding(WorkbenchSpacing.pageInset).frame(width: 560)
        }
        .toolbar {
            if isRouteActive {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await refresh() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(isRefreshing)
                    .help("Refresh Activity status")
                }
            }
        }
        .task(id: isRouteActive) {
            guard isRouteActive else { return }
            await refresh()
        }
        .onChange(of: verification.reports, initial: true) { refreshVerification() }
        .onChange(of: modelWorkflow.history) { refreshVerification() }
        .onChange(of: modelWorkflow.workflow) { refreshVerification() }
        .onChange(of: appHost.library.snapshot?.generatedAt) { refreshVerification() }
    }

    // MARK: Conversions

    private var filterHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: WorkbenchSpacing.sm) {
                filterChips
                Spacer(minLength: WorkbenchSpacing.sm)
                filterSearchField
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                filterChips
                filterSearchField
            }
        }
    }

    private var filterChips: some View {
        ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xs) {
            ForEach(CategoryFilter.allCases) { option in
                let selected = activityFilter == option
                Button {
                    activityFilter = option
                } label: {
                    Text(option.rawValue)
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(selected ? WorkbenchColor.onAccentFill : WorkbenchColor.ink)
                        .padding(.horizontal, WorkbenchSpacing.sm)
                        .padding(.vertical, WorkbenchSpacing.xxs)
                        .background(
                            selected ? WorkbenchColor.accent : WorkbenchColor.surface,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private var filterSearchField: some View {
        HStack(spacing: WorkbenchSpacing.xs) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(WorkbenchColor.muted)
            TextField("Filter activity", text: $activityQuery)
                .textFieldStyle(.plain)
                .frame(minWidth: 160, maxWidth: 240)
            if !activityQuery.isEmpty {
                Button { activityQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(WorkbenchColor.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, WorkbenchSpacing.sm)
        .padding(.vertical, WorkbenchSpacing.xxs)
        .background(WorkbenchColor.surface, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
        .overlay(RoundedRectangle(cornerRadius: WorkbenchRadius.control).stroke(WorkbenchColor.hairline))
    }

    @ViewBuilder
    private func conversions(_ page: ActivityPage, failuresOnly: Bool) -> some View {
        if page.isEmpty {
            HStack {
                designedState(symbol: "clock.arrow.circlepath", text: "No conversions yet; the ones you start in Convert appear here.")
                Spacer()
                Button("Open Convert") { onRouteSelection(.prepare) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else {
            let attention = page.needsAttention
            let groups = failuresOnly ? [] : page.groups
            if !attention.isEmpty { rowSection("Needs attention", rows: attention) }
            if !groups.isEmpty {
                DisclosureGroup("Conversion history", isExpanded: $showsConversionHistory) {
                    ForEach(groups) { rowSection($0.title, rows: $0.rows) }
                }
            }
        }
    }

    private func rowSection(_ title: String, rows: [ActivityRowPresentation]) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            SectionTitle(text: title)
            WorkbenchSurface {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Divider().padding(.vertical, WorkbenchSpacing.sm) }
                        ActivityRowView(
                            row: row,
                            isCompact: isCompact,
                            pulses: isRouteActive,
                            isExpanded: expansion(of: row.id),
                            perform: perform,
                            viewLog: { selectedLog = LogSelection(id: $0, path: $0) },
                            copySource: copyToPasteboard,
                            dismiss: { Task { await appHost.modelWorkflow.dismiss(recordID: row.id) } }
                        )
                    }
                }
            }
        }
    }

    private func expansion(of id: UUID) -> Binding<Bool> {
        Binding(
            get: { expandedRows.contains(id) },
            set: { if $0 { expandedRows.insert(id) } else { expandedRows.remove(id) } }
        )
    }

    // MARK: Servers

    private var serversSection: some View {
        let split = ActivityServerRow.split(modelWorkflow.servers, models: appHost.library.snapshot?.models ?? [], now: Date())
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            SectionTitle(text: "Server history")
            if let error = modelWorkflow.serversError {
                statusRecovery(error, context: "server")
                if !modelWorkflow.servers.isEmpty {
                    Text("Showing last known server records.").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                }
            }
            if split.running.isEmpty && split.earlier.isEmpty {
                if modelWorkflow.serversError == nil {
                    HStack {
                        designedState(symbol: "server.rack", text: "No server records yet. Start a model from Serving.")
                        Spacer()
                        Button("Open Serving") { onRouteSelection(.run) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            } else {
                if split.running.isEmpty {
                    if modelWorkflow.serversError == nil { designedState(symbol: "server.rack", text: "No server is running.") }
                } else {
                    Button("\(split.running.count) serving · Open Serving") {
                        appHost.handoffs.send(ServingFocusRequest(), as: .openServing)
                        onRouteSelection(.run)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("activity-open-serving")
                }
                if !split.earlier.isEmpty {
                    DisclosureGroup(isExpanded: $showsEarlierServers) {
                        serverSurface(split.earlier, style: isCompact ? .oneLine : .wide)
                            .padding(.top, WorkbenchSpacing.xs)
                    } label: {
                        Text("Earlier servers (\(split.earlier.count))")
                            .font(WorkbenchTypography.label)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                }
            }
        }
    }

    private func serverSurface(_ rows: [ActivityServerRow], style: ActivityServerRowView.Style) -> some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Divider().padding(.vertical, WorkbenchSpacing.sm) }
                    ActivityServerRowView(
                        row: row,
                        style: style,
                        isExpanded: Binding(
                            get: { expandedServers.contains(row.id) },
                            set: { if $0 { expandedServers.insert(row.id) } else { expandedServers.remove(row.id) } }
                        ),
                        viewLog: { selectedLog = LogSelection(id: $0, path: $0) }
                    )
                }
            }
        }
    }

    private func designedState(symbol: String, text: String) -> some View {
        Label {
            Text(text)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
        } icon: {
            Image(systemName: symbol).foregroundStyle(WorkbenchColor.muted)
        }
    }

    // MARK: Status

    private func refreshVerification() {
        let snapshot = appHost.library.snapshot
        var next: [UUID: VerificationStatus] = [:]
        for card in cards where card.workflow.state == .completed {
            guard let path = card.workflow.completedModelPath else { continue }
            let signature = PrepareWorkflowPresentation(workflow: card.workflow).outputModel(in: snapshot)?.item.signature
            next[card.id] = verification.status(for: path, signature: signature)
        }
        verificationStatuses = next
    }

    private struct QueueImport: Identifiable {
        let id = UUID()
        let source: String
        let hash: String
        let digest: String
        let count: Int
    }

    private var queueSection: some View {
        WorkbenchSurface {
            if webQueue.items.isEmpty && webQueue.problem == nil {
                DisclosureGroup("Conversion queue", isExpanded: $showsEmptyQueue) {
                    queueContents(showTitle: false).padding(.top, WorkbenchSpacing.sm)
                }
            } else { queueContents(showTitle: true) }
        }
    }

    private func queueContents(showTitle: Bool) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack {
                if showTitle { Text("Conversion queue").font(WorkbenchTypography.cardTitle) }
                Spacer()
                Button("Import existing queue") { importQueue() }.disabled(queueBusy)
                Button("Run next") { queueAction(["operation": .string("run")]) }
                    .disabled(queueBusy || !webQueue.items.contains { $0.state == .queued || $0.state == .starting })
            }
            Text("Reviewed conversion plans are retained by mlx-agent. Run next starts one plan; refresh reconciles its receipt.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            if let problem = queueError ?? webQueue.problem { statusRecovery(problem, context: "queue") }
            ForEach(webQueue.items) { item in
                Divider()
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.label).font(WorkbenchTypography.cardTitle)
                        let rawLocation = item.path ?? item.repo ?? ""
                        let displayLocation = rawLocation.hasPrefix("/") ? (rawLocation as NSString).abbreviatingWithTildeInPath : rawLocation
                        Text("\(item.state.rawValue.capitalized) · \(item.qBits)-bit · \(displayLocation)")
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.muted)
                        if let failure = item.failure { Text(failure.message + " " + failure.remediation).foregroundStyle(WorkbenchColor.failure) }
                    }
                    Spacer()
                    if item.state == .queued {
                        Button {
                            queueAction(["operation": .string("move"), "id": .string(item.id), "direction": .string("up")])
                        } label: {
                            Image(systemName: "arrow.up")
                        }
                        .accessibilityLabel("Move \(item.label) up")
                        .help("Move up")
                        Button {
                            queueAction(["operation": .string("move"), "id": .string(item.id), "direction": .string("down")])
                        } label: {
                            Image(systemName: "arrow.down")
                        }
                        .accessibilityLabel("Move \(item.label) down")
                        .help("Move down")
                    }
                    if item.state == .failed {
                        Button("Retry") { queueAction(["operation": .string("retry"), "id": .string(item.id)]) }
                    }
                    if item.state != .starting {
                        Button("Remove") { queueAction(["operation": .string("cancel"), "id": .string(item.id)]) }
                    }
                }.disabled(queueBusy)
            }
        }
    }

    private func queueAction(_ fields: [String: LabValue]) {
        guard !queueBusy else { return }
        queueBusy = true
        Task {
            defer { queueBusy = false }
            do {
                webQueue = try await appHost.api.conversionQueue(.object(fields)).snapshot()
                statusError = nil
                queueError = nil
            } catch {
                let message = AppHost.render(error)
                statusError = message
                queueError = message
            }
        }
    }

    private func importQueue() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let source = panel.url else { return }
        queueBusy = true
        Task {
            defer { queueBusy = false }
            do {
                let result = try await appHost.api.conversionQueue(.object([
                    "operation": .string("adopt-preview"), "source": .string(source.path)]))
                guard let hash = result.previewHash, let digest = result.sourceDigest, let count = result.itemCount else {
                    throw WebConvertQueue.LoadError.invalidSchema("Queue import preview is incomplete.")
                }
                queueImport = QueueImport(source: source.path, hash: hash, digest: digest, count: count)
                queueError = nil
            } catch {
                let message = AppHost.render(error)
                statusError = message
                queueError = message
            }
        }
    }

    private func retryStudies() { Task { await appHost.lab.refresh() } }
    private func retryTraining() { Task { await refreshTraining() } }
    private func retryStatus(_ context: String) {
        Task {
            switch context {
            case "queue": await refreshQueue()
            case "server": await refreshServers()
            default: await refreshConversion()
            }
        }
    }
    private func openHealth() { onRouteSelection(.health) }

    private func statusRecovery(_ error: String, context: String) -> some View {
        ActivityStatusRecovery(error: error, context: context, isRefreshing: isRefreshing,
                               onRetry: { retryStatus(context) }, onHealth: openHealth)
    }

    private func refreshServers() async {
        guard !serverRefreshing else { return }
        serverRefreshing = true
        defer { serverRefreshing = false }
        await modelWorkflow.refreshServers()
    }

    private func refreshKnownStudies() async {
        let database = lab.store.appendingPathComponent("experiments.sqlite3")
        guard lab.runningJobID != nil || lab.snapshot.queue?.isEmpty == false
            || FileManager.default.fileExists(atPath: database.path) else { return }
        await lab.refresh()
    }

    private func refreshTraining() async {
        guard !trainingRefreshing else { return }
        trainingRefreshing = true
        defer { trainingRefreshing = false }
        do {
            let jobs = try await appHost.api.trainingStatus().jobs
            guard !Task.isCancelled else { return }
            trainingState.received(jobs)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            trainingState.failed("Training status unavailable: \(AppHost.render(error))")
        }
    }

    private func refreshQueue() async {
        guard !queueRefreshing else { return }
        queueRefreshing = true
        defer { queueRefreshing = false }
        do {
            let snapshot = try await appHost.api.conversionQueue(.object(["operation": .string("snapshot")]), timeout: 30).snapshot()
            guard !Task.isCancelled else { return }
            webQueue = snapshot
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            webQueue = .init(items: webQueue.items, path: webQueue.path, problem: AppHost.render(error))
        }
    }

    private func refreshConversion() async {
        do {
            let read = try await appHost.refreshConversionStatus()
            guard read, !Task.isCancelled else { return }
            statusError = nil
        } catch { /* AppHost retains the error and the last successful status. */ }
    }

    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        async let inference: Void = appHost.inferenceTasks.refreshRecent()
        async let studies: Void = refreshKnownStudies()
        async let training: Void = refreshTraining()
        async let queue: Void = refreshQueue()
        async let conversion: Void = refreshConversion()
        async let servers: Void = refreshServers()
        _ = await (inference, studies, training, queue, conversion, servers)
    }

    private func cancelTraining(_ job: TrainingJob) {
        Task {
            do { _ = try await appHost.api.trainingStop(pid: job.pid); await refreshTraining() }
            catch { trainingState.failed("Training cancellation failed: \(AppHost.render(error))") }
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func perform(_ action: ActivityWorkflowAction) {
        switch action {
        case .openInLibrary(let path):
            appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
            onRouteSelection(.library)
        case .runModel(let record):
            guard let path = record.completedModelPath else { return }
            guard let model = appHost.library.snapshot?.models.first(where: { $0.item.path == path || $0.outputPaths.contains(path) }) else { return }
            guard record.state == .completed || record.state == .verified, model.readiness == .ready else { return }
            appHost.modelWorkflow.restore(record)
            appHost.modelWorkflow.prepareServe(model: model, exactPath: path)
            appHost.selectedModelPath = path
            onRouteSelection(.run)
        case .keepAnyway(let record):
            Task { await appHost.verification.keepAnyway(recordID: record.id) }
        case .retryPreview(let record):
            appHost.modelWorkflow.restore(record)
            appHost.selectedModelPath = record.sourcePath
            onRouteSelection(.prepare)
        }
    }
}

struct LogSheet: View {
    let path: String
    @Environment(\.dismiss) private var dismiss
    @State private var text = "Loading..."
    @State private var truncated = false

    private var resolvedPath: String {
        URL(string: path).flatMap { $0.isFileURL ? $0.path : nil } ?? path
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                    Text(URL(fileURLWithPath: resolvedPath).lastPathComponent)
                        .font(WorkbenchTypography.cardTitle)
                    Text((resolvedPath as NSString).abbreviatingWithTildeInPath)
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("Refresh") { Task { await load() } }
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .disabled(text.isEmpty)
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: resolvedPath)])
                }
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            if truncated { Text("(truncated to the tail)").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted) }
            ScrollView {
                Text(text).font(WorkbenchTypography.value)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .defaultScrollAnchor(.bottom)
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 560, idealWidth: 720, minHeight: 380, idealHeight: 500)
        .task(id: path) { await load() }
    }

    @MainActor
    private func load() async {
        text = "Loading…"; truncated = false
        let source = resolvedPath
        let result = await Task.detached(priority: .utility) { BackendInstallLog.read(path: source) }.value
        guard !Task.isCancelled else { return }
        switch result {
        case .content(let content, let clipped): text = content; truncated = clipped
        case .empty: text = "The log is empty."
        case .unavailable:
            text = "The log is unavailable. It may have moved or is not a readable regular file."
        }
    }
}
