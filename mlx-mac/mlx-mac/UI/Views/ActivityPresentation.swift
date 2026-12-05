import CoreGraphics
import Foundation

// MARK: - Action titles

extension ActivityWorkflowAction {
    var title: String {
        switch self {
        case .openInLibrary: return "Open in Library"
        case .runModel: return "Run model"
        case .retryPreview: return "Retry preview"
        case .keepAnyway: return "Keep anyway (unverified)"
        }
    }
}

// MARK: - Formatting

enum ActivityFormat {
    /// An absolute date and time for details, never a relative one.
    static func absolute(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func duration(_ seconds: TimeInterval, roundUp: Bool = false) -> String? {
        guard seconds.isFinite, seconds >= 0,
              let whole = Int(exactly: seconds.rounded(roundUp ? .up : .down)) else { return nil }
        return ConversionProgressReader.elapsedText(seconds: whole)
    }
}

// MARK: - Inference

enum ActivityInferenceID: Hashable {
    case submission(UUID)
    case task(String)
    case prompt(UUID)

    func resolved(using acceptedTaskIDs: [UUID: String]) -> Self {
        guard case let .submission(id) = self, let taskID = acceptedTaskIDs[id] else { return self }
        return .task(taskID)
    }

    var accessibilityID: String {
        switch self {
        case .submission(let id): "activity-inference-submission-\(id)"
        case .task(let id): "activity-inference-task-\(id)"
        case .prompt(let id): "activity-inference-prompt-\(id)"
        }
    }
}

struct ActivityInferenceRow: Identifiable, Equatable {
    enum Tone { case working, attention, failed, settled }

    let id: ActivityInferenceID
    let title: String
    let shortTitle: String
    let model: String
    let modelIdentity: String
    let status: String
    let tone: Tone
    let message: String?
    let startedAt: Date?
    let endedAt: Date?
    let isActive: Bool
    let statusUnavailable: Bool
    let progress: TaskProgress?
    let promptMetrics: EndpointTestMetrics?
    let port: Int?
    let canCancelPrompt: Bool
    let resultTaskID: String?
    private let allowsRemainingEstimate: Bool

    init(submission: InferenceTaskSubmission) {
        id = .submission(submission.id)
        (title, shortTitle) = Self.titles(for: submission.kind)
        modelIdentity = submission.modelPath
        model = RunModels.name(for: submission.modelPath, model: nil)
        status = submission.outcomeUnknown ? "Start unconfirmed" : "Submitting"
        tone = submission.outcomeUnknown ? .attention : .working
        message = submission.outcomeUnknown ? "Workbench is checking whether the engine accepted this task." : nil
        startedAt = submission.startedAt
        endedAt = nil
        isActive = true
        statusUnavailable = submission.outcomeUnknown
        progress = nil
        promptMetrics = nil
        port = nil
        canCancelPrompt = false
        resultTaskID = nil
        allowsRemainingEstimate = false
    }

    init(task: TaskRecord, statusUnavailable: Bool) {
        id = .task(task.id)
        (title, shortTitle) = Self.titles(for: task.kind)
        modelIdentity = task.modelPath
        model = RunModels.name(for: task.modelPath, model: nil)
        startedAt = ConversionProgressReader.date(fromAgentTimestamp: task.createdAt)
            ?? ConversionProgressReader.date(fromAgentTimestamp: task.startedAt)
        endedAt = ConversionProgressReader.date(fromAgentTimestamp: task.completedAt)
        isActive = task.state.isActive
        self.statusUnavailable = (statusUnavailable && isActive) || task.executionUnresolved
        progress = task.progress
        allowsRemainingEstimate = task.state == .running && !task.cancelRequested && !self.statusUnavailable
        promptMetrics = nil
        port = nil
        canCancelPrompt = false
        resultTaskID = task.state == .succeeded && task.result != nil && !task.executionUnresolved ? task.id : nil

        if self.statusUnavailable {
            status = "Status unconfirmed"
            tone = .attention
            message = task.executionUnresolved ? "Engine execution could not be confirmed."
                : "The latest engine status is unavailable. Showing the last reported values."
        } else {
            let phase: (String, Tone) = switch task.state {
            case .starting: (task.cancelRequested ? "Cancel requested" : "Starting", .working)
            case .running: (task.cancelRequested ? "Cancel requested" : Self.runningStatus(task.progress), .working)
            case .succeeded: ("Completed", .settled)
            case .failed: ("Failed", .failed)
            case .cancelled: ("Cancelled", .settled)
            case .unsupported: ("Status unavailable", .attention)
            }
            (status, tone) = phase
            message = task.error?.message
        }
    }

    init(prompt: EndpointTestActivity) {
        id = .prompt(prompt.id)
        title = "Prompt test"
        shortTitle = "Prompt"
        model = prompt.model
        modelIdentity = prompt.model
        startedAt = prompt.startedAt
        endedAt = prompt.endedAt
        isActive = prompt.state.isActive
        statusUnavailable = false
        progress = nil
        promptMetrics = prompt.metrics
        port = prompt.port
        canCancelPrompt = isActive && prompt.state != .cancelling
        resultTaskID = nil
        allowsRemainingEstimate = false

        let phase: (String, Tone, String?) = switch prompt.state {
        case .checkingEndpoint: ("Checking endpoint", .working, nil)
        case .waitingForAnswer: ("Waiting for answer", .working, nil)
        case .checkingResponse: ("Checking response", .working, nil)
        case .cancelling: ("Cancel requested", .working, nil)
        case .completed(let outcome): (outcome, .settled, nil)
        case .endpointChanged: ("Endpoint changed", .attention, "The selected endpoint could not be confirmed.")
        case .failed: ("Prompt test failed", .failed, nil)
        case .stoppedWaiting: ("Stopped waiting", .attention, "The server may still be finishing the request.")
        case .cancelledBeforeSend: ("Cancelled before sending", .settled, nil)
        }
        (status, tone, message) = phase
    }

    func elapsed(at now: Date) -> TimeInterval? {
        guard let startedAt, let end = endedAt ?? (isActive ? now : nil) else { return nil }
        return max(0, end.timeIntervalSince(startedAt))
    }

    var stepsPerSecond: Double? {
        guard let progress, progress.elapsedSeconds > 0, progress.completedSteps > 0 else { return nil }
        let rate = Double(progress.completedSteps) / progress.elapsedSeconds
        return rate.isFinite && rate > 0 ? rate : nil
    }

    var remainingPercent: Int? {
        guard let progress, progress.phase == .generating, allowsRemainingEstimate else { return nil }
        let outstanding = progress.totalSteps - progress.completedSteps
        let fraction = Double(outstanding) / Double(progress.totalSteps)
        return outstanding == 0 ? 0 : max(1, Int((fraction * 100).rounded()))
    }

    var estimatedRemaining: TimeInterval? {
        guard let progress, let rate = stepsPerSecond, allowsRemainingEstimate, progress.phase == .generating,
              progress.totalSteps > progress.completedSteps else { return nil }
        let remaining = Double(progress.totalSteps - progress.completedSteps) / rate
        return remaining.isFinite ? remaining : nil
    }

    private static func runningStatus(_ progress: TaskProgress?) -> String {
        switch progress?.phase {
        case .generating: "Generating"
        case .finalizing: "Finalizing"
        case nil: "Running"
        }
    }

    private static func titles(for kind: TaskKind) -> (String, String) {
        switch kind {
        case .imageUnderstanding: ("Image understanding", "Image")
        case .videoUnderstanding: ("Video understanding", "Video")
        default: (kind.modelTaskType?.title ?? "Inference", kind.modelTaskType?.kindTitle ?? "Inference")
        }
    }
}

struct ActivityInferenceRows {
    let active: [ActivityInferenceRow]
    let recent: [ActivityInferenceRow]

    init(tasks: InferenceTaskActivitySnapshot, activePrompt: EndpointTestActivity?, recentPrompts: [EndpointTestActivity]) {
        active = Self.current(tasks: tasks, activePrompt: activePrompt)
        let settledTasks = tasks.records.filter { !$0.state.isActive }.map { ActivityInferenceRow(task: $0, statusUnavailable: false) }
        recent = (settledTasks + recentPrompts.filter { $0.id != activePrompt?.id }.map(ActivityInferenceRow.init(prompt:)))
            .sorted { ($0.endedAt ?? $0.startedAt ?? .distantPast) > ($1.endedAt ?? $1.startedAt ?? .distantPast) }
    }

    static func current(tasks: InferenceTaskActivitySnapshot, activePrompt: EndpointTestActivity?) -> [ActivityInferenceRow] {
        var current = tasks.records.filter { $0.state.isActive }
            .map { ActivityInferenceRow(task: $0, statusUnavailable: tasks.unavailableTaskIDs.contains($0.id)) }
        if let submission = tasks.submission { current.append(ActivityInferenceRow(submission: submission)) }
        if let activePrompt { current.append(ActivityInferenceRow(prompt: activePrompt)) }
        return current.sorted { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
    }

    func presentedRecent(focused: ActivityInferenceID?, resumable: ActivityInferenceID?) -> (
        featured: ActivityInferenceRow?, history: [ActivityInferenceRow]
    ) {
        let featured = recent.first { $0.id == focused } ?? recent.first
        let included = Set(recent.prefix(8).map(\.id))
        let history = recent.filter { $0.id != featured?.id && (included.contains($0.id) || $0.id == resumable) }
        return (featured, history)
    }
}

// MARK: - Stage track

enum ActivityTrack {
    /// The track spoken as one element: where the run stopped, is working, or finished.
    static func label(for nodes: [FlightTrackNode]) -> String {
        if let failed = nodes.first(where: { $0.state == .failed }) { return "Stopped at \(failed.title)" }
        if let active = nodes.first(where: { $0.state == .active }) { return "In progress at \(active.title)" }
        if nodes.last?.state == .complete {
            return nodes.contains(where: \.isNotApplicable) ? "Ready, verification not applicable" : "Ready"
        }
        if let reached = nodes.last(where: { $0.state == .complete }) { return "Reached \(reached.title)" }
        return "Not started"
    }
}

// MARK: - Messages

enum ActivityMessageLine: Equatable {
    case failure(String)
    case note(String)
}

enum ActivityMessage {
    /// A message that only restates the state word ("Conversion failed." under "Failed").
    static func isGeneric(_ text: String, stateWord: String) -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let restated = "conversion " + stateWord.lowercased()
        return normalized == restated || normalized == restated + "."
    }

    /// What a passing verification message adds beyond "Verified": nil when it is not one, "" when nothing.
    private static func passedVerificationDetail(_ message: String?) -> String? {
        guard var text = message?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.hasPrefix(VerificationOutcome.passedLead) else { return nil }
        text = String(text.dropFirst(VerificationOutcome.passedLead.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(VerificationOutcome.passedSummary) {
            text = String(text.dropFirst(VerificationOutcome.passedSummary.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
        }
        return text
    }

    /// The one line a row shows under its detail lines; nil when the state word already says it.
    static func line(for workflow: ConversionWorkflow, stateWord: String) -> ActivityMessageLine? {
        func specific(_ text: String?) -> String? {
            guard var text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  !isGeneric(text, stateWord: stateWord) else { return nil }
            for restated in [stateWord + ". ", "Conversion " + stateWord.lowercased() + "; "]
            where text.lowercased().hasPrefix(restated.lowercased()) {
                text = String(text.dropFirst(restated.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return text.isEmpty ? nil : text
        }
        if let error = specific(workflow.errorMessage) { return .failure(error) }
        if workflow.state == .verified, let detail = passedVerificationDetail(workflow.message) {
            return detail.isEmpty ? nil : .note(detail)
        }
        guard let message = specific(workflow.message) else { return nil }
        switch workflow.state {
        case .failed, .verificationFailed: return .failure(message)
        default: return .note(message)
        }
    }
}

// MARK: - Row

struct ActivityRowPresentation: Identifiable, Equatable {
    let card: ActivityWorkflowCardPresentation
    let name: String
    let quantization: String?
    let nodes: [FlightTrackNode]
    let trackLabel: String
    let primary: ActivityWorkflowAction?
    let overflow: [ActivityWorkflowAction]
    let line: ActivityMessageLine?
    let relativeTime: String
    let createdText: String
    let updatedText: String

    var id: UUID { card.id }
    var workflow: ConversionWorkflow { card.workflow }
    var stateWord: String { card.stateTitle }
    var isActive: Bool { card.isActive }
    var source: String? { workflow.sourcePath.isEmpty ? nil : workflow.sourcePath }
    var destination: String? { workflow.outputPath.isEmpty ? nil : workflow.outputPath }
    var receipt: String? { workflow.jobReceipt.flatMap { $0.isEmpty ? nil : $0 } }
    var agentState: String? { workflow.lastKnownAgentState.flatMap { $0.isEmpty ? nil : $0 } }
    var logPath: String? { card.logPath.flatMap { $0.isEmpty ? nil : $0 } }

    /// A failed row says in words where it stopped.
    var showsTrackCaption: Bool { workflow.state == .failed || workflow.state == .verificationFailed }
    /// A failed row with no message of its own offers its log inline.
    var showsInlineLog: Bool { showsTrackCaption && line == nil && logPath != nil }

    /// Every distinct stored message, including the ones the row suppresses as restating its state.
    var recordedMessages: [String] {
        var seen: [String] = []
        for text in [workflow.errorMessage, workflow.message] {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, !seen.contains(text) else { continue }
            seen.append(text)
        }
        return seen
    }

    init(card: ActivityWorkflowCardPresentation, snapshot: LibrarySnapshot?, verification: VerificationStatus?, now: Date) {
        self.card = card
        let record = card.workflow
        let taskType = PrepareWorkflowPresentation(workflow: record).outputModel(in: snapshot)?.item.task?.type
        let presentation = PrepareWorkflowPresentation(workflow: record, taskType: taskType)
        let evidence = PrepareWorkflowPresentation.hasVerificationEvidence(state: record.state, status: verification)
        let nodes = presentation.stageNodes(hasVerificationEvidence: evidence)
        self.nodes = nodes
        trackLabel = ActivityTrack.label(for: nodes)
        let destinationName = URL(fileURLWithPath: record.outputPath).lastPathComponent
        name = [presentation.displayName, destinationName].first { !$0.isEmpty } ?? "Conversion"
        quantization = record.destinationBits.map { "\($0)-bit" }
        let primary = ActivityWorkflowAction.primary(among: card.actions)
        self.primary = primary
        overflow = card.actions.filter { $0 != primary }
        line = ActivityMessage.line(for: record, stateWord: card.stateTitle)
        relativeTime = WorkbenchRelativeTime.text(for: record.createdAt, style: .abbreviated, now: now)
        createdText = ActivityFormat.absolute(record.createdAt)
        updatedText = ActivityFormat.absolute(record.updatedAt)
    }
}

// MARK: - Page

struct ActivityGroup: Identifiable, Equatable {
    let day: Date
    let title: String
    let rows: [ActivityRowPresentation]
    var id: Date { day }
}

struct ActivityPage: Equatable {
    let inFlight: [ActivityRowPresentation]
    let needsAttention: [ActivityRowPresentation]
    let groups: [ActivityGroup]

    var isEmpty: Bool { inFlight.isEmpty && needsAttention.isEmpty && groups.isEmpty }
}

enum ActivityTimeline {
    /// In-flight records and failures first, then remaining records grouped by creation day.
    /// Both the grouping and the relative time read `createdAt`; `updatedAt` is rewritten by
    /// status normalisation and never says when a conversion happened.
    static func page(
        cards: [ActivityWorkflowCardPresentation],
        snapshot: LibrarySnapshot?,
        verification: [UUID: VerificationStatus],
        now: Date,
        calendar: Calendar = .current
    ) -> ActivityPage {
        let rows = cards
            .sorted { ($0.workflow.createdAt, $0.workflow.updatedAt) > ($1.workflow.createdAt, $1.workflow.updatedAt) }
            .map { ActivityRowPresentation(card: $0, snapshot: snapshot, verification: verification[$0.id], now: now) }
        let inFlight = rows.filter(\.isActive)
        let needsAttention = rows.filter(\.showsTrackCaption)
        let settled = Dictionary(grouping: rows.filter { !$0.isActive && !$0.showsTrackCaption }) { calendar.startOfDay(for: $0.workflow.createdAt) }
        let groups = settled.keys.sorted(by: >).map { day in
            ActivityGroup(day: day, title: title(forDay: day, now: now, calendar: calendar), rows: settled[day] ?? [])
        }
        return ActivityPage(inFlight: inFlight, needsAttention: needsAttention, groups: groups)
    }

    static func title(forDay day: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = calendar.locale ?? .current
        formatter.setLocalizedDateFormatFromTemplate(calendar.isDate(day, equalTo: now, toGranularity: .year) ? "EEEMMMd" : "yMMMd")
        return formatter.string(from: day)
    }
}

/// Optional task failures do not share the conversion status error's lifetime.
struct ActivityTrainingState {
    private(set) var jobs: [TrainingJob] = []
    private(set) var error: String?

    mutating func received(_ jobs: [TrainingJob]) { self.jobs = jobs; error = nil }
    mutating func failed(_ message: String) { error = message }
}

enum ActivityJobPriority {
    /// Unknown states remain prominent rather than being treated as finished.
    static func study(_ job: LabJob, runningJobID: String? = nil) -> Bool {
        job.id == runningJobID || job.error?.isEmpty == false || !["completed", "cancelled"].contains(job.state)
    }

    static func training(_ job: TrainingJob) -> Bool {
        !["done", "cancelled"].contains(job.state)
    }

    /// Workspace setup and discovery errors belong to their own workflow
    /// until Activity has a job whose status could be affected.
    static func statusError(_ error: String?, hasKnownWork: Bool) -> String? {
        hasKnownWork ? error : nil
    }
}

// MARK: - Poll

enum ActivityPoll {
    static let interval: Duration = .seconds(5)
    static let recoveryInterval: Duration = .seconds(20)

    /// The owned records that require conversion status reads.
    static func inFlightIDs(workflow: ConversionWorkflow, history: [ConversionWorkflow]) -> Set<UUID> {
        var ids = Set(history.filter { $0.state == .queued || $0.state == .running }.map(\.id))
        if workflow.state == .queued || workflow.state == .running { ids.insert(workflow.id) }
        return ids
    }
}

// MARK: - Layout

/// Activity's width thresholds, derived from the width the page is offered, never from its content.
struct ActivityLayout: Equatable {
    /// The width inside a row: the page content width minus the row surface's insets.
    let rowWidth: CGFloat

    init(viewportWidth: CGFloat) {
        rowWidth = RunLayout(viewportWidth: viewportWidth).innerWidth + (WorkbenchSize.Run.surfaceChrome - WorkbenchSize.Activity.rowChrome)
    }

    /// A compact row flips back to wide only once the width clears the threshold by the hysteresis.
    static func isCompact(rowWidth: CGFloat, wasCompact: Bool) -> Bool {
        let threshold = WorkbenchSize.Activity.rowThreshold
        return rowWidth < (wasCompact ? threshold + WorkbenchSize.Library.tierHysteresis : threshold)
    }
}

// MARK: - Servers

struct ActivityServerRow: Identifiable, Equatable {
    let id: String
    let stateWord: String
    let isRunning: Bool
    let name: String
    let identity: String
    let endpoint: String
    /// "3 days ago", or the agent's raw timestamp when it does not parse.
    let startedText: String?
    let startedAbsolute: String?
    let pid: String?
    let receipt: String?
    let logPath: String?

    init(server: ServerInfo, index: Int, models: [LibraryModel], now: Date) {
        let word = RunStateWord.word(for: server)
        let identity = server.modelIdentity
        id = "\(index)-\(server.id)"
        stateWord = WorkbenchStatus(rawValue: word).label
        isRunning = server.state?.lowercased() == "running"
        let baseName = RunModels.name(for: identity, model: RunModels.model(for: identity, in: models))
        name = server.adapterSummary.map { baseName + " · " + $0 } ?? baseName
        self.identity = identity
        endpoint = server.port.map { RunFormat.endpoint(port: $0) } ?? "No port"
        if let raw = server.startedAt, !raw.isEmpty {
            if let date = ConversionProgressReader.date(fromAgentTimestamp: raw) {
                startedText = WorkbenchRelativeTime.text(for: date, style: .abbreviated, now: now)
                startedAbsolute = ActivityFormat.absolute(date)
            } else {
                startedText = raw
                startedAbsolute = nil
            }
        } else {
            startedText = nil
            startedAbsolute = nil
        }
        pid = server.pid.map { String($0) }
        receipt = server.receipt.flatMap { $0.isEmpty ? nil : $0 }
        logPath = server.logPath.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Running servers first, in the agent's order; every other server follows.
    static func split(_ servers: [ServerInfo], models: [LibraryModel], now: Date) -> (running: [ActivityServerRow], earlier: [ActivityServerRow]) {
        let rows = servers.enumerated().map { ActivityServerRow(server: $1, index: $0, models: models, now: now) }
        return (rows.filter(\.isRunning), rows.filter { !$0.isRunning })
    }
}
