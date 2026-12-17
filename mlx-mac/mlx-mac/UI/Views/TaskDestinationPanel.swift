import SwiftUI

struct ServedTaskPresentation: Identifiable {
    let origin: ServedTaskOrigin
    let model: LibraryModel
    var id: String { origin.id }
}

/// The task forms and result viewers are shared by one-off and resident jobs.
struct TaskDestinationPanel: View {
    let appHost: AppHost
    let model: LibraryModel
    var initialOrigin: ServedTaskOrigin? = nil
    var onEngineSetup: (() -> Void)? = nil
    var onDestinationChange: ((ServedTaskOrigin?) async throws -> Void)? = nil
    var promptSets: [PromptSet] = []
    var onScoreSet: ((String) -> Void)? = nil
    var wideLayout = false
    @ObservedObject private var sessions: ServedTaskSessions
    @ObservedObject private var workflow: ModelWorkflowCoordinator
    @ObservedObject private var oneOff: InferenceTaskCoordinator
    @State private var selectedID = "local"
    @State private var switching = false
    @State private var error: String?
    @State private var reviewUncertainty = false

    init(appHost: AppHost, model: LibraryModel, initialOrigin: ServedTaskOrigin? = nil, onEngineSetup: (() -> Void)? = nil,
         onDestinationChange: ((ServedTaskOrigin?) async throws -> Void)? = nil,
         promptSets: [PromptSet] = [], onScoreSet: ((String) -> Void)? = nil, wideLayout: Bool = false) {
        self.appHost = appHost; self.model = model; self.initialOrigin = initialOrigin; self.onEngineSetup = onEngineSetup
        self.onDestinationChange = onDestinationChange; self.promptSets = promptSets; self.onScoreSet = onScoreSet
        self.wideLayout = wideLayout
        _selectedID = State(initialValue: initialOrigin?.id ?? "local")
        _sessions = ObservedObject(wrappedValue: appHost.servedTasks)
        _workflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _oneOff = ObservedObject(wrappedValue: appHost.inferenceTasks)
    }

    private var choices: [ServedTaskOrigin] {
        let running = workflow.servers.compactMap { try? ServedTaskOrigin(server: $0) }
        var unique: [String: ServedTaskOrigin] = [:]
        for origin in sessions.origins + running + (initialOrigin.map { [$0] } ?? [])
            where Quarantine.resolve(origin.server.path!) == Quarantine.resolve(model.item.path) {
            unique[origin.id] = origin
        }
        return unique.values.sorted { ($0.server.port!, $0.server.startedAt!) < ($1.server.port!, $1.server.startedAt!) }
    }
    private var origin: ServedTaskOrigin? { choices.first { $0.id == selectedID } }
    private var coordinator: InferenceTaskCoordinator? {
        selectedID == "local" ? oneOff : origin.flatMap { sessions.coordinator(for: $0) }
    }

    static func originLabel(_ origin: ServedTaskOrigin, isRunning: Bool) -> String {
        let port = origin.server.port.map { ":\($0)" } ?? "Server"
        return "Server \(port) · \(isRunning ? "Running" : "Recorded session")"
    }

    private func label(_ origin: ServedTaskOrigin) -> String {
        let running = workflow.servers.contains { origin.matches($0) }
        return Self.originLabel(origin, isRunning: running)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.sm) {
                    Text("Run on")
                        .font(WorkbenchTypography.label)
                        .foregroundStyle(WorkbenchColor.muted)
                    Picker("Run on", selection: Binding(get: { selectedID }, set: { id in Task { await choose(id) } })) {
                        Text("One-off run").tag("local")
                        ForEach(choices) { origin in Text(label(origin)).tag(origin.id) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: WorkbenchSize.Use.destinationPickerMaxWidth)
                    .accessibilityIdentifier("task-destination")
                    .disabled(switching || coordinator?.busy == true)
                    if let origin {
                        let isLive = workflow.servers.contains { origin.matches($0) }
                        HStack(spacing: WorkbenchSpacing.xxs) {
                            Circle()
                                .fill(isLive ? WorkbenchColor.success : WorkbenchColor.muted)
                                .frame(width: WorkbenchSize.MenuBar.statusDot, height: WorkbenchSize.MenuBar.statusDot)
                                .accessibilityHidden(true)
                            Text("Uses server policy")
                                .font(WorkbenchTypography.metadata)
                                .foregroundStyle(WorkbenchColor.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }
                if let origin {
                    DisclosureGroup("Server details") {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                            Text("PID \(origin.server.pid.map(String.init) ?? "—") · \(origin.server.apiKeySHA256 == nil ? "Loopback" : "API key required")")
                            Text("Task files: \(origin.artifactRoot.path)")
                                .font(WorkbenchTypography.compactValue)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                        .padding(.top, WorkbenchSpacing.xxs)
                    }
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    if coordinator?.startOutcomeUnknown == true {
                        Text("The last submission was not confirmed. Check recent jobs before allowing another submission.")
                            .font(WorkbenchTypography.secondary)
                        Button("Allow another submission…") { reviewUncertainty = true }
                            .accessibilityIdentifier("task-resolve-submission")
                    }
                }
            }
            .padding(WorkbenchSpacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkbenchColor.surface, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous)
                    .strokeBorder(WorkbenchColor.hairline, lineWidth: WorkbenchSpacing.hairline)
            }
            if let message = error ?? sessions.error { ErrorBanner(text: message) }
            if let coordinator {
                InferenceTaskPanel(coordinator: coordinator, model: model, onEngineSetup: onEngineSetup,
                                   promptSets: promptSets, onScoreSet: onScoreSet, wideLayout: wideLayout)
                    .id(selectedID).disabled(switching)
            } else if switching { ProgressView("Opening server jobs…") }
        }
        .task {
            await sessions.load()
            if let initialOrigin { await choose(initialOrigin.id) }
        }
        .onChange(of: model.item.path) { _, _ in
            if let old = sessions.origins.first(where: { $0.id == selectedID }).flatMap({ sessions.coordinator(for: $0) }) {
                old.stopPolling(owner: "model-inspector"); old.stopPlayback()
            }
            selectedID = "local"; error = nil
        }
        .alert("Allow another submission?", isPresented: $reviewUncertainty) {
            Button("Keep blocked", role: .cancel) {}
            Button("Allow another submission") {
                guard let origin else { return }
                Task {
                    do { try await sessions.allowAnotherSubmission(origin) }
                    catch { self.error = error.localizedDescription }
                }
            }
        } message: {
            Text("The server may have accepted the previous job. Review Recent tasks and wait for any active job to finish. This only enables the Start button; it does not submit or cancel a job.")
        }
    }

    private func choose(_ id: String) async {
        guard !switching, coordinator?.busy != true, id != selectedID || coordinator == nil else { return }
        switching = true
        defer { switching = false }
        let previous = coordinator
        do {
            let next: InferenceTaskCoordinator
            if id == "local" { next = oneOff }
            else {
                guard let selected = choices.first(where: { $0.id == id }) else { throw ServedTaskError.changed }
                next = try await sessions.select(selected)
            }
            try await onDestinationChange?(choices.first(where: { $0.id == id }))
            previous?.stopPolling(owner: "model-inspector")
            previous?.stopPlayback()
            if let previous { next.copyDrafts(from: previous) }
            selectedID = id
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

struct ServedTaskSheet: View {
    let appHost: AppHost
    let presentation: ServedTaskPresentation
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text(presentation.model.item.name).font(WorkbenchTypography.pageTitle)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                TaskDestinationPanel(appHost: appHost, model: presentation.model, initialOrigin: presentation.origin)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 560, idealHeight: 760)
    }
}
