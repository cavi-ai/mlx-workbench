import SwiftUI

// MARK: - Inference

struct ActivityInferenceSection: View {
    private struct ResultSelection: Identifiable {
        let id: String
    }

    private struct Reveal: Equatable {
        enum Location: Equatable { case active, recent, missing }
        let request: ActivityInferenceRequest
        let target: ActivityInferenceID
        let location: Location

        init(request: ActivityInferenceRequest, acceptedTaskIDs: [UUID: String], rows: ActivityInferenceRows) {
            self.request = request
            let resolved = request.target.resolved(using: acceptedTaskIDs)
            target = resolved
            if rows.active.contains(where: { $0.id == resolved }) { location = .active }
            else if rows.recent.contains(where: { $0.id == resolved }) { location = .recent }
            else { location = .missing }
        }
    }

    let appHost: AppHost
    let scroll: ScrollViewProxy
    let onRouteSelection: (AppRoute) -> Void
    @ObservedObject private var inference: InferenceTaskCoordinator
    @ObservedObject private var endpointTest: EndpointTestCoordinator
    @Environment(\.isRouteActive) private var isRouteActive
    @State private var focusedRequest: ActivityInferenceRequest?
    @State private var showsRecent = false
    @State private var resultSelection: ResultSelection?
    @AccessibilityFocusState private var accessibleRow: ActivityInferenceID?

    init(appHost: AppHost, scroll: ScrollViewProxy, onRouteSelection: @escaping (AppRoute) -> Void) {
        self.appHost = appHost
        self.scroll = scroll
        self.onRouteSelection = onRouteSelection
        _inference = ObservedObject(wrappedValue: appHost.inferenceTasks)
        _endpointTest = ObservedObject(wrappedValue: appHost.endpointTest)
    }

    var body: some View {
        let tasks = inference.activity
        let rows = ActivityInferenceRows(tasks: tasks, activePrompt: endpointTest.activeActivity, recentPrompts: endpointTest.recentActivity)
        let request = isRouteActive ? appHost.handoffs[.revealInference] ?? focusedRequest : nil
        let reveal = request.map { Reveal(request: $0, acceptedTaskIDs: tasks.acceptedTaskIDs, rows: rows) }
        let recent = rows.presentedRecent(focused: reveal?.target, resumable: endpointTest.detachedActivityID.map(ActivityInferenceID.prompt))

        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            if !rows.active.isEmpty || recent.featured != nil || reveal != nil || tasks.statusError != nil || tasks.recoveryCoverageNote != nil {
                SectionTitle(text: "Inference")
                ForEach(rows.active) { row in
                    card(row, reveal: reveal?.target == row.id ? reveal : nil)
                }
                if let row = recent.featured {
                    card(row, reveal: reveal?.target == row.id ? reveal : nil)
                }
                if reveal?.location == .missing {
                    InlineMessage(kind: .warning, text: "This inference is no longer available in Activity.")
                }
                if let note = tasks.recoveryCoverageNote {
                    Text(note).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                }
                if let error = tasks.statusError {
                    if tasks.unavailableTaskIDs.isEmpty { InlineMessage(kind: .warning, text: error) }
                    Button("Retry inference status") {
                        Task {
                            await inference.retryFailedActiveTaskDiscovery()
                            for id in inference.activity.unavailableTaskIDs { await inference.refresh(id: id) }
                        }
                    }
                    .disabled(inference.recoveringActiveTasks)
                }
                if !recent.history.isEmpty {
                    DisclosureGroup("Recent inference", isExpanded: $showsRecent) {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                            ForEach(recent.history) { row in
                                card(row, reveal: reveal?.target == row.id ? reveal : nil)
                            }
                        }
                        .padding(.top, WorkbenchSpacing.xs)
                    }
                }
            }
        }
        .id("activity-inference")
        .sheet(item: $resultSelection) { selection in
            ActivityInferenceResultSheet(inference: inference, taskID: selection.id)
        }
        .onChange(of: isRouteActive) { _, active in
            if !active {
                focusedRequest = nil
                resultSelection = nil
            }
        }
        .task(id: reveal) {
            guard let reveal else { return }
            focusedRequest = reveal.request
            guard reveal.location == .missing else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            scroll.scrollTo("activity-inference", anchor: .top)
            appHost.handoffs.finish(reveal.request, as: .revealInference)
        }
    }

    private func card(_ row: ActivityInferenceRow, reveal: Reveal?) -> some View {
        ActivityInferenceCard(row: row, focused: reveal != nil, isRouteActive: isRouteActive,
                             resumable: endpointTest.detachedActivityID.map(ActivityInferenceID.prompt) == row.id,
                             onCancel: endpointTest.cancelActivity,
                             onResume: { id in
                                 appHost.handoffs.send(EndpointTestResumeRequest(activityID: id), as: .reopenPromptTest)
                                 onRouteSelection(.run)
                             },
                             onOpenResult: { resultSelection = ResultSelection(id: $0) })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(row.id.accessibilityID)
        .accessibilityFocused($accessibleRow, equals: row.id)
        .id(row.id)
        .task(id: reveal) {
            guard let reveal else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            scroll.scrollTo(row.id, anchor: .top)
            accessibleRow = row.id
            appHost.handoffs.finish(reveal.request, as: .revealInference)
        }
    }
}

private struct ActivityInferenceResultSheet: View {
    let inference: InferenceTaskCoordinator
    let taskID: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text("Inference result").font(WorkbenchTypography.pageTitle)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                RecentTaskList(coordinator: inference, resultTaskID: taskID)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 300, idealHeight: 480)
        .accessibilityIdentifier("activity-inference-result")
    }
}

private struct ActivityInferenceCard: View {
    let row: ActivityInferenceRow
    let focused: Bool
    let isRouteActive: Bool
    let resumable: Bool
    let onCancel: (UUID) -> Void
    let onResume: (UUID) -> Void
    let onOpenResult: (String) -> Void
    @Environment(\.scenePhase) private var scenePhase

    private var statusColor: Color {
        switch row.tone {
        case .working: WorkbenchColor.accent
        case .attention: WorkbenchColor.warning
        case .failed: WorkbenchColor.failure
        case .settled: WorkbenchColor.muted
        }
    }

    var body: some View {
        WorkbenchSurface(focused ? .tinted : .plain) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                HStack(alignment: .top, spacing: WorkbenchSpacing.md) {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                        Text(row.title).font(WorkbenchTypography.emphasis)
                        Text(row.model).font(WorkbenchTypography.secondary).lineLimit(2).truncationMode(.middle)
                            .help(row.modelIdentity)
                        if let port = row.port {
                            Text(RunFormat.endpoint(port: port)).font(WorkbenchTypography.compactValue)
                                .foregroundStyle(WorkbenchColor.muted)
                        }
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: WorkbenchSpacing.xxs) {
                        Text(row.status).font(WorkbenchTypography.emphasis).foregroundStyle(statusColor)
                            .multilineTextAlignment(.trailing)
                        if row.isActive && row.startedAt != nil && isRouteActive && scenePhase == .active {
                            TimelineView(.periodic(from: .now, by: 1)) { context in elapsed(at: context.date) }
                        } else {
                            elapsed(at: .now)
                        }
                    }
                }
                if let progress = row.progress { mediaMetrics(progress) }
                if let metrics = row.promptMetrics { promptMetrics(metrics) }
                if let message = row.message {
                    Text(message).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let id = row.resultTaskID {
                    Button("Open result") { onOpenResult(id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("activity-open-result-\(id)")
                }
                if case .prompt(let id) = row.id, resumable || row.canCancelPrompt {
                    HStack(spacing: WorkbenchSpacing.sm) {
                        if resumable { Button("Open prompt test") { onResume(id) } }
                        if row.canCancelPrompt { Button("Cancel request") { onCancel(id) } }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private func elapsed(at now: Date) -> some View {
        if let duration = row.elapsed(at: now), let text = ActivityFormat.duration(duration) {
            Text(row.statusUnavailable && row.isActive ? "\(text) since start" : "\(text) elapsed")
                .font(WorkbenchTypography.secondaryTabular).foregroundStyle(WorkbenchColor.muted)
        }
    }

    private func mediaMetrics(_ progress: TaskProgress) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            if let percent = row.remainingPercent {
                ProgressView(value: Double(progress.completedSteps), total: Double(progress.totalSteps))
                    .accessibilityLabel("Generation steps")
                    .accessibilityValue("\(percent) percent of steps left")
            }
            let steps = "\(progress.completedSteps) of \(progress.totalSteps) steps"
            let percent = row.remainingPercent.map { "\($0)% of steps left" }
            let rate = row.stepsPerSecond.map { "\(number($0)) steps/s" }
            let estimate = row.estimatedRemaining.flatMap { ActivityFormat.duration($0, roundUp: true) }
                .map { "About \($0) of generation left" }
            let lastReported = row.statusUnavailable || (!row.isActive && progress.phase != .finalizing)
            let parts = [lastReported ? "Last reported" : nil, steps, percent, rate, estimate].compactMap { $0 }
            Text(parts.joined(separator: " · "))
                .font(WorkbenchTypography.secondaryTabular).foregroundStyle(WorkbenchColor.muted)
        }
    }

    private func promptMetrics(_ metrics: EndpointTestMetrics) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            ActivityFactLine(label: "Response time", value: metrics.durationSeconds.map { "\(number($0)) s" } ?? "Unavailable")
            ActivityFactLine(label: "Input tokens", value: metrics.inputTokens?.formatted() ?? "Unavailable")
            ActivityFactLine(label: "Output tokens", value: metrics.outputTokens.map {
                $0.formatted() + (metrics.outputTokensEstimated ? " (estimated)" : "")
            } ?? "Unavailable")
            ActivityFactLine(label: "First token", value: metrics.firstTokenSeconds.map { "\(number($0)) s" } ?? "Unavailable")
            ActivityFactLine(label: "Prefill speed", value: rate(metrics.prefillRate, estimated: metrics.prefillRateEstimated))
            ActivityFactLine(label: "Decode speed", value: rate(metrics.decodeRate, estimated: true))
        }
    }

    private func rate(_ value: Double?, estimated: Bool) -> String {
        value.map { "\(number($0)) tok/s" + (estimated ? " (estimated)" : "") } ?? "Unavailable"
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }
}

// MARK: - Lines

/// An identifier (path, receipt, PID): muted label, one monospaced middle-truncated line, full value selectable and in help.
struct ActivityPathLine: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
            Text(label)
                .font(WorkbenchTypography.metadata)
                .foregroundStyle(WorkbenchColor.muted)
                .frame(width: WorkbenchSize.Activity.detailLabel, alignment: .leading)
            ActivityPathValue(value: value)
            Spacer(minLength: 0)
        }
    }
}

/// A path or id value: muted, monospaced, one middle-truncated line, full value selectable and in help.
struct ActivityPathValue: View {
    let value: String

    var body: some View {
        Text(verbatim: value)
            .font(WorkbenchTypography.compactValue)
            .foregroundStyle(WorkbenchColor.muted)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .help(value)
    }
}

/// A fact in words (a time, a state): muted label, plain value.
struct ActivityFactLine: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
            Text(label)
                .font(WorkbenchTypography.metadata)
                .foregroundStyle(WorkbenchColor.muted)
                .frame(width: WorkbenchSize.Activity.detailLabel, alignment: .leading)
            Text(verbatim: value)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.ink)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Conversion row

struct ActivityRowView: View {
    let row: ActivityRowPresentation
    let isCompact: Bool
    let pulses: Bool
    @Binding var isExpanded: Bool
    let perform: (ActivityWorkflowAction) -> Void
    let viewLog: (String) -> Void
    let copySource: (String) -> Void
    let dismiss: () -> Void

    private var detailIndent: CGFloat { 0 }

    private var stateColor: Color {
        switch row.workflow.state {
        case .failed, .verificationFailed: return WorkbenchColor.failure
        case .queued, .running, .verifying: return WorkbenchColor.accent
        default: return WorkbenchColor.ink
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            if isCompact { compactHeader } else { wideHeader }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                if row.isActive { message }
                disclosure
            }
            .padding(.leading, detailIndent)
            if isCompact {
                actions
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity-conversion-\(row.workflow.sourcePath)#\(row.id)")
    }

    /// Source and destination: one muted line when wide, two when compact; no labels.
    @ViewBuilder
    private var paths: some View {
        if isCompact {
            if let source = row.source { ActivityPathValue(value: source) }
            if let destination = row.destination { ActivityPathValue(value: destination) }
        } else if let source = row.source, let destination = row.destination {
            HStack(spacing: WorkbenchSpacing.xs) {
                ActivityPathValue(value: source)
                Image(systemName: "arrow.right")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    .accessibilityHidden(true)
                ActivityPathValue(value: destination)
            }
        } else if let only = row.source ?? row.destination {
            ActivityPathValue(value: only)
        }
    }

    // MARK: Header

    private var titleAndStatus: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            nameText
            HStack(spacing: WorkbenchSpacing.xs) {
                stateWord
                if row.showsTrackCaption { trackCaption }
                if row.isActive { track }
            }
        }
    }

    private var wideHeader: some View {
        HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
            titleAndStatus.frame(maxWidth: .infinity, alignment: .leading)
            time.frame(width: WorkbenchSize.Activity.timeColumn, alignment: .trailing)
            actions.frame(width: WorkbenchSize.Activity.actionColumn, alignment: .trailing)
        }
    }

    private var compactHeader: some View {
        HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
            titleAndStatus.frame(maxWidth: .infinity, alignment: .leading)
            time
        }
    }

    private var stateWord: some View {
        Text(row.stateWord)
            .font(WorkbenchTypography.emphasis)
            .foregroundStyle(stateColor)
            .lineLimit(1)
            .accessibilityIdentifier("activity-conversion-state")
    }

    private var track: some View {
        FlightTrackView(
            nodes: row.nodes.map { node in
                FlightTrackNode(
                    id: node.id, title: node.title, symbol: node.symbol, state: node.state, detail: node.detail,
                    pulses: node.pulses && pulses, isNotApplicable: node.isNotApplicable
                )
            },
            showsStateText: false,
            accessibilityTitle: row.trackLabel,
            compact: true
        )
        .help(row.trackLabel)
        .accessibilityHidden(row.showsTrackCaption)
    }

    /// Where a failed run stopped, as text.
    @ViewBuilder
    private var trackCaption: some View {
        if row.showsTrackCaption {
            Text(verbatim: row.trackLabel)
                .font(WorkbenchTypography.metadata)
                .foregroundStyle(WorkbenchColor.muted)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var inlineLog: some View {
        if row.showsInlineLog, let logPath = row.logPath {
            Button("View log") { viewLog(logPath) }
                .buttonStyle(.borderless)
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private var nameText: some View {
        let name = Text(verbatim: row.name).foregroundStyle(WorkbenchColor.ink)
        Group {
            if let quantization = row.quantization {
                Text("\(name)\(Text(verbatim: " · " + quantization).foregroundStyle(WorkbenchColor.muted))")
            } else {
                name
            }
        }
        .font(WorkbenchTypography.emphasis)
        .lineLimit(2)
        .truncationMode(.middle)
        .fixedSize(horizontal: false, vertical: true)
        .help(row.name)
    }

    private var time: some View {
        Text(verbatim: row.relativeTime)
            .font(WorkbenchTypography.secondaryTabular)
            .foregroundStyle(WorkbenchColor.muted)
            .lineLimit(1)
            .help("Started " + row.createdText)
    }

    // MARK: Message and details

    @ViewBuilder
    private var message: some View {
        switch row.line {
        case .failure(let text)?:
            FailureNotice(error: text, details: .whenDifferent)
        case .note(let text)?:
            Text(verbatim: text)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
                .lineLimit(2)
                .help(text)
        case nil:
            EmptyView()
        }
    }

    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { isExpanded.toggle() } label: {
                Label("Details", systemImage: isExpanded ? "chevron.down" : "chevron.right")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("activity-conversion-details")
            if isExpanded {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    paths
                    if let receipt = row.receipt {
                        ActivityPathLine(label: "Receipt", value: receipt)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("activity-conversion-receipt")
                    }
                    if !row.isActive { track; trackCaption; message }
                    if row.primary != nil { inlineLog }
                    ActivityFactLine(label: "Started", value: row.createdText)
                    ActivityFactLine(label: "Updated", value: row.updatedText)
                    if let agentState = row.agentState { ActivityFactLine(label: "Agent state", value: agentState) }
                    if let logPath = row.logPath { ActivityPathLine(label: "Log path", value: logPath) }
                    ForEach(row.recordedMessages, id: \.self) { ActivityFactLine(label: "Message", value: $0) }
                }
                .padding(.top, WorkbenchSpacing.xxs)
            }
        }
    }

    // MARK: Actions

    private var hasMenuItems: Bool {
        !row.overflow.isEmpty || (row.logPath != nil && !row.showsInlineLog) || row.source != nil || !row.isActive
    }

    private var actions: some View {
        HStack(spacing: WorkbenchSpacing.xs) {
            if let primary = row.primary {
                Button(primary.title) { perform(primary) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
            }
            if row.primary == nil, row.showsInlineLog, let logPath = row.logPath {
                Button("View log") { viewLog(logPath) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if hasMenuItems { overflowMenu }
        }
    }

    private var overflowMenu: some View {
        Menu {
            ForEach(Array(row.overflow.enumerated()), id: \.offset) { _, action in
                Button(action.title) { perform(action) }
            }
            if let logPath = row.logPath, !row.showsInlineLog { Button("View log") { viewLog(logPath) } }
            if let source = row.source { Button("Copy source path") { copySource(source) } }
            if !row.isActive {
                Divider()
                Button("Dismiss", action: dismiss)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: WorkbenchSize.Activity.overflow)
        .help("More actions")
        .accessibilityLabel("More actions for \(row.name)")
    }
}

// MARK: - Server row

struct ActivityServerRowView: View {
    enum Style {
        /// State, name, port, started and menu on one line.
        case wide
        /// State and name, then port and started.
        case twoLine
        /// State, name and port on one line; the rest is in the details.
        case oneLine
    }

    let row: ActivityServerRow
    let style: Style
    @Binding var isExpanded: Bool
    let viewLog: (String) -> Void

    private var stateColor: Color {
        row.isRunning ? WorkbenchColor.accent : WorkbenchColor.muted
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                if let pid = row.pid { ActivityPathLine(label: "PID", value: pid) }
                if let receipt = row.receipt { ActivityPathLine(label: "Receipt", value: receipt) }
                if let started = row.startedAbsolute ?? row.startedText { ActivityFactLine(label: "Started", value: started) }
                if let logPath = row.logPath { ActivityPathLine(label: "Log path", value: logPath) }
            }
            .padding(.top, WorkbenchSpacing.xxs)
        } label: {
            switch style {
            case .wide: wideLabel
            case .twoLine: twoLineLabel
            case .oneLine: oneLineLabel
            }
        }
    }

    private var oneLineLabel: some View {
        HStack(alignment: .center, spacing: WorkbenchSpacing.sm) {
            stateWord.frame(width: WorkbenchSize.Activity.stateWord, alignment: .leading)
            name.frame(minWidth: WorkbenchSize.Activity.serverNameMinimum, maxWidth: .infinity, alignment: .leading)
            endpoint
            menu
        }
    }

    private var wideLabel: some View {
        HStack(alignment: .center, spacing: WorkbenchSpacing.sm) {
            stateWord.frame(width: WorkbenchSize.Activity.stateWord, alignment: .leading)
            name.frame(minWidth: WorkbenchSize.Activity.serverNameMinimum, maxWidth: .infinity, alignment: .leading)
            endpoint.frame(width: WorkbenchSize.Activity.portColumn, alignment: .leading)
            Text(verbatim: row.startedText ?? "")
                .font(WorkbenchTypography.secondaryTabular)
                .foregroundStyle(WorkbenchColor.muted)
                .lineLimit(1)
                .frame(width: WorkbenchSize.Activity.timeColumn, alignment: .trailing)
            menu
        }
    }

    private var twoLineLabel: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack(spacing: WorkbenchSpacing.sm) {
                stateWord
                name
                Spacer(minLength: WorkbenchSpacing.xs)
                menu
            }
            HStack(spacing: WorkbenchSpacing.sm) {
                endpoint
                if let started = row.startedText {
                    Text(verbatim: "Started " + started)
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                        .lineLimit(1)
                }
            }
        }
    }

    private var stateWord: some View {
        Text(row.stateWord)
            .font(WorkbenchTypography.emphasis)
            .foregroundStyle(stateColor)
            .lineLimit(1)
    }

    private var name: some View {
        Text(verbatim: row.name)
            .font(WorkbenchTypography.emphasis)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(row.identity)
    }

    private var endpoint: some View {
        Text(verbatim: row.endpoint)
            .font(WorkbenchTypography.compactValue)
            .textSelection(.enabled)
            .lineLimit(1)
    }

    @ViewBuilder
    private var menu: some View {
        if let logPath = row.logPath {
            Menu {
                Button("View log") { viewLog(logPath) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: WorkbenchSize.Activity.overflow)
            .help("More actions")
            .accessibilityLabel("More actions for \(row.name)")
        }
    }
}

// MARK: - Web queue

struct ActivityWebQueueView: View {
    let snapshot: WebConvertQueue.Snapshot
    let isCompact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            SectionTitle(text: "Web Queue")
            WorkbenchSurface {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                    if let problem = snapshot.problem {
                        Text(problem + " The web UI preserves it as a numbered .corrupt file.")
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                    } else {
                        Text("Queued by the web UI. Read-only here; it drains while the web server runs.")
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                    ActivityPathLine(label: "Queue file", value: snapshot.path)
                    ForEach(snapshot.items) { item in
                        Divider()
                        itemRow(item)
                    }
                }
            }
        }
    }

    private func itemRow(_ item: WebQueueItem) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                Text(WorkbenchStatus(rawValue: item.state.rawValue).label)
                    .font(WorkbenchTypography.emphasis)
                    .foregroundStyle(item.state == .failed ? WorkbenchColor.failure : WorkbenchColor.ink)
                    .frame(width: isCompact ? nil : WorkbenchSize.Activity.stateWord, alignment: .leading)
                Text(verbatim: item.label)
                    .font(WorkbenchTypography.emphasis)
                    .lineLimit(isCompact ? 2 : 1)
                    .truncationMode(.middle)
                    .help(item.label)
                Spacer(minLength: WorkbenchSpacing.xs)
                if !isCompact { kindText(item) }
            }
            if isCompact { kindText(item) }
            ActivityPathLine(label: "Source", value: item.path ?? item.repo ?? "—")
            if let out = item.out { ActivityPathLine(label: "Output", value: out) }
            if let failure = item.failure {
                FailureNotice(error: failure.message, details: .whenDifferent)
                Text(failure.remediation)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .lineLimit(2)
                    .help(failure.remediation)
            }
        }
    }

    private func kindText(_ item: WebQueueItem) -> some View {
        Text(verbatim: (item.kind == .gguf ? "GGUF" : "HF cache") + " · q" + String(item.qBits))
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(WorkbenchColor.muted)
            .lineLimit(1)
    }
}
