import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct StudiesView: View {
    let lab: LabCoordinator
    let installer: RuntimeInstaller
    let agentPath: String

    var body: some View {
        ScrollView {
            LabPanel(lab: lab, installer: installer, agentPath: agentPath)
                .frame(maxWidth: 1100, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(WorkbenchSpacing.pageInset)
        }
    }
}

struct StudiesNavigationButton: View {
    let onRouteSelection: (AppRoute) -> Void

    var body: some View {
        Button("Open Experiments", systemImage: "square.split.2x1") { onRouteSelection(.studies) }
            .help("Change one variable at a time and review generated clips blind.")
            .accessibilityIdentifier("open-studies")
    }
}

struct LabPanel: View {
    @ObservedObject var lab: LabCoordinator
    @ObservedObject var installer: RuntimeInstaller
    let agentPath: String
    @State private var authoring = false
    @State private var adopting = false
    @State private var review: LabReviewContext?
    @State private var isOpeningReview = false
    @Environment(\.isRouteActive) private var isRouteActive

    var body: some View {
        WorkbenchCard("Controlled studies", systemImage: "square.split.2x1") {
            Text("Start with New experiment… to compare two video settings. Run the queued jobs, then use Blind review… to judge the clips before learning which setting produced each one.")
                .foregroundStyle(WorkbenchColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            LabHeaderView(
                storePath: LabPresentation.storePath(lab.store.path),
                isRefreshing: lab.isRefreshing,
                canChangeWorkspace: lab.runningJobID == nil,
                actions: LabHeaderActions(
                    create: { authoring = true },
                    importWorkspace: { adopting = true },
                    recover: { Task { await lab.recover() } },
                    refresh: { Task { await lab.refresh() } },
                    chooseWorkspace: { Task { await lab.chooseStore() } },
                    reveal: { NSWorkspace.shared.activateFileViewerSelecting([lab.store]) },
                    copyPath: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(lab.store.path, forType: .string)
                    }
                )
            )
            DisclosureGroup("Runtime setup") {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text("Study tools are lightweight. Video generation adds the optional Torch runtime.")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                    HStack {
                        Button("Install study tools") { Task { await installer.install(labAgentPath: agentPath); await lab.refresh() } }
                        Button("Install video runtime") { Task { await installer.install(labAgentPath: agentPath, inference: true); await lab.refresh() } }
                    }.disabled(!installer.canInstall)
                    RuntimeInstallStatusView(installer: installer)
                }
            }
            ErrorBanner(text: lab.error)
            if let notice = lab.notice { Text(notice).font(WorkbenchTypography.secondary) }
            if let history = lab.snapshot.history {
                LabExperimentList(rows: history.items.map(LabExperimentRow.init), jobs: lab.snapshot.queue ?? [], isOpeningReview: isOpeningReview) { row in
                    Task { await openReview(row.id, reviewed: row.reviewed) }
                }
            }
            AdaptiveStudiesPanel(lab: lab)
            let queuedJobs = lab.snapshot.queue ?? []
            if !queuedJobs.isEmpty {
                WorkbenchSurface {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        SectionTitle(text: "Queued jobs")
                        LabJobRows(lab: lab, jobs: queuedJobs)
                    }
                }
            }
        }
        .task(id: isRouteActive) { if isRouteActive { await lab.refresh() } }
        .sheet(isPresented: $adopting) { LabAdoptSheet(lab: lab) }
        .sheet(isPresented: $authoring) { LabAuthorSheet(lab: lab) }
        .sheet(item: $review) { context in LabReviewSheet(lab: lab, context: context) }
    }
    private func openReview(_ id: String, reviewed: Bool) async {
        let workspace = lab.workspaceContext
        isOpeningReview = true
        defer { isOpeningReview = false }
        do {
            let session = try await lab.request(LabRequest(operation: "review-start", experimentID: id), in: workspace)
            guard let sessionID = session.sessionID else { throw BridgeError.skillOutputUnreadable }
            let media = try await lab.request(LabRequest(operation: "review-media", sessionID: sessionID), in: workspace)
            guard let left = media.left, let right = media.right else { throw BridgeError.skillOutputUnreadable }
            review = LabReviewContext(id: sessionID, prompt: session.prompt ?? "", left: URL(fileURLWithPath: left), right: URL(fileURLWithPath: right), reviewed: reviewed, workspace: workspace)
        } catch {
            guard lab.isCurrent(workspace) else { return }
            lab.error = AppHost.render(error)
        }
    }
}

// MARK: - Header

struct LabHeaderActions {
    let create: () -> Void
    let importWorkspace: () -> Void
    let recover: () -> Void
    let refresh: () -> Void
    let chooseWorkspace: () -> Void
    let reveal: () -> Void
    let copyPath: () -> Void
}

/// One primary action, the rest in a menu, and the workspace as a short path.
struct LabHeaderView: View {
    let storePath: String
    let isRefreshing: Bool
    let canChangeWorkspace: Bool
    let actions: LabHeaderActions

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(spacing: WorkbenchSpacing.xs) {
                Button("New experiment…", action: actions.create).buttonStyle(.workbenchPrimary)
                Menu {
                    Button("Import workspace…", action: actions.importWorkspace)
                    Button("Recover interrupted jobs", action: actions.recover).disabled(!canChangeWorkspace)
                    Button("Refresh", action: actions.refresh).disabled(isRefreshing)
                    Divider()
                    Button("Workspace…", action: actions.chooseWorkspace).disabled(!canChangeWorkspace)
                } label: {
                    Label("More actions", systemImage: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                if isRefreshing { ProgressView().controlSize(.small) }
            }
            HStack(spacing: WorkbenchSpacing.xxs) {
                Image(systemName: "folder").foregroundStyle(WorkbenchColor.muted)
                Text(storePath)
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(storePath)
                    .contextMenu {
                        Button("Reveal in Finder", action: actions.reveal)
                        Button("Copy Path", action: actions.copyPath)
                    }
            }
            .frame(maxWidth: WorkbenchSize.Lab.storePathMaxWidth, alignment: .leading)
        }
    }
}

// MARK: - Experiments

struct LabExperimentList: View {
    let rows: [LabExperimentRow]
    var jobs: [LabJob] = []
    let isOpeningReview: Bool
    let review: (LabExperimentRow) -> Void
    @Environment(\.isRouteActive) private var isRouteActive

    var body: some View {
        if rows.isEmpty {
            Text(LabPresentation.emptySentence)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
        }
        ForEach(rows) { row in
            Divider()
            let matchingJobs = jobs.filter { $0.experimentID == row.id }
            let metaText = matchingJobs.isEmpty
                ? row.evidenceTag
                : "\(row.evidenceTag) · \(matchingJobs.count) job\(matchingJobs.count == 1 ? "" : "s")"
            HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                    Text(row.title).font(WorkbenchTypography.emphasis)
                    Text(metaText)
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                .help(row.id)
                .contextMenu { Button("Copy Experiment ID") { copy(row.id) } }
                if let status = row.status { StatusBadge(status: status, pulses: isRouteActive) }
                Spacer(minLength: WorkbenchSpacing.xs)
                Button("Blind review…") { review(row) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("Blind review…")
                    .disabled(isOpeningReview || !row.canReview)
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Jobs

struct LabJobRowView: View {
    let row: LabJobRow
    let runDisabled: Bool
    let run: () -> Void
    let cancel: () -> Void
    @Environment(\.isRouteActive) private var isRouteActive

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack(spacing: WorkbenchSpacing.sm) {
                Text("Job " + row.shortID)
                    .font(WorkbenchTypography.emphasis)
                    .help(row.id)
                StatusBadge(status: row.status, pulses: isRouteActive)
                Spacer(minLength: WorkbenchSpacing.xs)
                if row.canRun {
                    Button("Run", action: run).buttonStyle(.bordered).controlSize(.small).disabled(runDisabled)
                }
                if row.canCancel {
                    Button("Cancel", action: cancel).buttonStyle(.bordered).controlSize(.small)
                }
            }
            if let failure = row.failure {
                Label(failure, systemImage: "xmark.octagon.fill")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.failure)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct LabJobRows: View {
    @ObservedObject var lab: LabCoordinator
    var jobs: [LabJob]? = nil
    var body: some View {
        ForEach((jobs ?? lab.snapshot.queue ?? []).map(LabJobRow.init)) { row in
            LabJobRowView(row: row, runDisabled: lab.runningJobID != nil,
                          run: { run(row.id) }, cancel: { cancel(row.id) })
        }
    }
    private func run(_ id: String) {
        guard let job = lab.snapshot.queue?.first(where: { $0.id == id }) else { return }
        Task { await lab.run(job) }
    }
    private func cancel(_ id: String) {
        guard let job = lab.snapshot.queue?.first(where: { $0.id == id }) else { return }
        Task { await lab.cancel(job) }
    }
}

// MARK: - Author sheet

struct LabWorkspaceLabel: View {
    @ObservedObject var lab: LabCoordinator
    let workspace: LabWorkspaceContext

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            Text("Workspace: " + LabPresentation.storePath(workspace.store.path))
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                .lineLimit(1).truncationMode(.middle).help(workspace.store.path)
            if !lab.isCurrent(workspace) {
                Text("Workspace changed while this dialog was open. Reopen it before continuing.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(LabWorkspaceChangedError().localizedDescription)
                    .accessibilityHint(LabWorkspaceChangedError().localizedDescription)
                    .accessibilityIdentifier("study-workspace-changed")
            }
        }
    }
}

struct LabAuthorSheet: View {
    @ObservedObject var lab: LabCoordinator
    @StateObject private var recipe: StudyRecipeSession
    @State private var workspace: LabWorkspaceContext
    @Environment(\.dismiss) private var dismiss
    @State private var baseline: LabValue?
    @State private var recipeName = ""
    @State private var prompt = ""
    @State private var variable = "inference_steps"
    @State private var alternate = "8"
    @State private var previewed: Data?
    @State private var busy = false
    @State private var error: String?
    @State private var recipeSource = "cache"
    @State private var confirmingDiscard = false

    init(lab: LabCoordinator) {
        self.lab = lab
        let workspace = lab.workspaceContext
        _workspace = State(initialValue: workspace)
        _recipe = StateObject(wrappedValue: StudyRecipeSession(request: { try await lab.request($0, in: workspace) }))
    }

    private var hasDraftChanges: Bool {
        recipe.hasDraftChanges || baseline != nil || !prompt.isEmpty
            || variable != "inference_steps" || alternate != "8"
    }

    private var selectedBaseline: LabValue? { recipeSource == "cache" ? recipe.manifest : baseline }

    private var draft: LabDraft? {
        let sharedPrompt = recipeSource == "cache" ? recipe.draft.prompt : prompt
        guard var fields = selectedBaseline?.object, !sharedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let value = Double(alternate), value.isFinite else { return nil }
        fields["prompt"] = .string(sharedPrompt)
        let alternateValue: LabValue
        if variable == "guidance_scale" { alternateValue = .number(value) }
        else {
            guard let integer = Int(alternate) else { return nil }
            alternateValue = .integer(integer)
        }
        return LabDraft(baseline: .object(fields), variablePath: variable, alternateValue: alternateValue)
    }
    private var draftValidationMessage: String? {
        guard selectedBaseline != nil, draft == nil else { return nil }
        let sharedPrompt = recipeSource == "cache" ? recipe.draft.prompt : prompt
        if sharedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a shared prompt before validating."
        }
        if variable == "guidance_scale" {
            guard let val = Double(alternate), val.isFinite else { return "Enter a valid number for guidance." }
        } else if Int(alternate) == nil {
            return "Enter a whole number for \(variable == "seed" ? "seed" : "inference steps")."
        }
        return "Complete all baseline fields before validating."
    }
    private var request: LabRequest? { draft.map { LabRequest(operation: "preview", draft: $0) } }
    private var fingerprint: Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return request.flatMap { try? encoder.encode($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("New controlled experiment").font(WorkbenchTypography.section)
            LabWorkspaceLabel(lab: lab, workspace: workspace)
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    Text("A recipe records the baseline prompt, generation settings, model and runtime identities. Capture one from a cached model or import a recipe file, then choose one setting to change.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("Recipe source", selection: $recipeSource) {
                        Text("Cached model").tag("cache")
                        Text("Recipe file").tag("file")
                    }.pickerStyle(.segmented)
                    if recipeSource == "cache" { StudyRecipeFields(session: recipe) }
                    else {
                        Button(recipeName.isEmpty ? "Choose generation recipe…" : recipeName) { chooseRecipe() }
                        Text("Import a frozen recipe. Model and runtime identities stay attached to both candidates.")
                            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                        TextField("Shared prompt", text: $prompt, axis: .vertical).lineLimit(3...6)
                    }
                }.padding(.trailing, WorkbenchSpacing.xs)
            }.disabled(busy || recipe.isBusy || !lab.isCurrent(workspace))
            if selectedBaseline != nil {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Picker("Change", selection: $variable) {
                        Text("Inference steps").tag("inference_steps")
                        Text("Guidance").tag("guidance_scale")
                        Text("Seed").tag("seed")
                    }
                    Text(variable == "guidance_scale"
                         ? "Guidance changes how strongly the prompt conditions generation. The prompt, seed and other settings stay fixed."
                         : variable == "seed"
                         ? "Seed changes the starting randomness. The prompt and other settings stay fixed."
                         : "Inference steps changes the number of refinement passes. The prompt, seed and other settings stay fixed.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if let value = selectedBaseline?.object?[variable]?.decimal {
                        Text("Baseline: " + value.formatted()).font(WorkbenchTypography.secondary)
                    }
                    LabeledContent("Alternate value") { TextField("Alternate value", text: $alternate) }
                }.disabled(busy || recipe.isBusy || !lab.isCurrent(workspace))
            }
            ErrorBanner(text: error)
            if let validationMessage = draftValidationMessage {
                Text(validationMessage)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
            }
            HStack {
                Button("Cancel") {
                    if hasDraftChanges { confirmingDiscard = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction).disabled(busy || recipe.isBusy)
                Spacer()
                Button("Validate pair") { Task { await validate() } }.disabled(request == nil || busy || recipe.isBusy || !lab.isCurrent(workspace))
                Button("Create experiment") { Task { await create() } }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(previewed == nil || previewed != fingerprint || busy || recipe.isBusy || !lab.isCurrent(workspace))
            }
            if busy { ProgressView() }
        }
        .padding(WorkbenchSpacing.pageInset)
        .frame(minWidth: WorkbenchSize.Lab.authorMinWidth, idealWidth: WorkbenchSize.Lab.authorIdealWidth,
               minHeight: 600, idealHeight: 730, maxHeight: 780)
        .interactiveDismissDisabled(busy || recipe.isBusy || hasDraftChanges)
        .confirmationDialog("Discard this experiment draft?", isPresented: $confirmingDiscard) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
        .task { await recipe.load() }
    }
    private func chooseRecipe() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  (values.fileSize ?? Int.max) <= 1_048_576 else { throw BridgeError.skillOutputUnreadable }
            let decoded = try JSONDecoder().decode(LabValue.self, from: Data(contentsOf: url))
            let recipe = decoded.object?["baseline"] ?? decoded
            guard let fields = recipe.object, let text = fields["prompt"]?.text,
                  fields["model_id"]?.text != nil, fields["adapter_id"]?.text != nil else { throw BridgeError.skillOutputUnreadable }
            baseline = recipe; prompt = text; recipeName = url.lastPathComponent; previewed = nil; error = nil
        } catch { self.error = AppHost.render(error) }
    }
    private func validate() async {
        guard lab.isCurrent(workspace), let request, let captured = fingerprint else { return }
        busy = true; defer { busy = false }
        do { _ = try await lab.request(request, in: workspace); previewed = captured; error = nil }
        catch { previewed = nil; self.error = AppHost.render(error) }
    }
    private func create() async {
        guard lab.isCurrent(workspace), let draft, previewed == fingerprint else { return }
        busy = true; defer { busy = false }
        do {
            _ = try await lab.request(LabRequest(operation: "create", draft: draft), in: workspace)
            await lab.refresh()
            guard lab.isCurrent(workspace) else { return }
            dismiss()
        } catch { self.error = AppHost.render(error) }
    }
}

// MARK: - Review sheet

struct LabReviewContext: Identifiable {
    let id: String
    let prompt: String
    let left: URL
    let right: URL
    var reviewed = false
    var studyID: String? = nil
    var workspace: LabWorkspaceContext? = nil
}

struct LabVideoSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}

struct LabReviewSheet: View {
    @ObservedObject var lab: LabCoordinator
    let context: LabReviewContext
    @State private var workspace: LabWorkspaceContext
    @Environment(\.dismiss) private var dismiss
    @StateObject private var transport = VideoComparisonPlayer()
    @State private var playbackAttempt = 0
    @State private var frameRate = 0.0
    @State private var preference = ""
    @State private var scores = Array(repeating: 0, count: 10)
    @State private var notes = ""
    @State private var busy = false
    @State private var receipt: String?
    @State private var reveal: LabResponse?
    @State private var error: String?
    private let dimensions = ["prompt_adherence", "visual_quality", "motion_quality", "temporal_consistency", "character_consistency"]
    private let labels = ["Prompt adherence", "Visual quality", "Motion quality", "Temporal consistency", "Character consistency"]

    init(lab: LabCoordinator, context: LabReviewContext) {
        self.lab = lab
        self.context = context
        _workspace = State(initialValue: context.workspace ?? lab.workspaceContext)
    }

    private var canReview: Bool {
        !transport.isLoading && transport.failure == nil && transport.players.count == 2 &&
        transport.players.allSatisfy { $0.status == .readyToPlay && $0.currentItem?.status == .readyToPlay }
    }
    private var canSubmit: Bool {
        !busy && lab.isCurrent(workspace) && !context.reviewed && receipt == nil && canReview &&
        ["left", "tie", "right"].contains(preference) &&
        (context.studyID != nil || (scores.count == 10 && scores.allSatisfy { (1...5).contains($0) }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            Text("Blind video review").font(WorkbenchTypography.section)
            LabWorkspaceLabel(lab: lab, workspace: workspace)
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                    Text(context.prompt)
                    HStack {
                        ForEach(0..<2) { index in
                            VStack {
                                Text(index == 0 ? "Left" : "Right")
                                if transport.players.indices.contains(index) {
                                    LabVideoSurface(player: transport.players[index])
                                } else {
                                    Rectangle().fill(WorkbenchColor.canvas)
                                        .overlay { Image(systemName: "film").foregroundStyle(WorkbenchColor.muted) }
                                }
                            }.frame(maxWidth: .infinity)
                        }
                    }.frame(height: WorkbenchSize.Lab.videoHeight)
                    if transport.isLoading { ProgressView("Loading videos…").controlSize(.small) }
                    if let failure = transport.failure {
                        ErrorBanner(text: failure)
                        Button("Retry videos") { playbackAttempt += 1 }.disabled(busy || transport.isLoading)
                    }
                    ReclaimFlowLayout(spacing: WorkbenchSpacing.sm, lineSpacing: WorkbenchSpacing.xs) {
                        Button("Play together") { Task { await transport.toggle() } }.disabled(!canReview || transport.isPlaying)
                        Button("Pause") { transport.pause() }.disabled(!transport.isPlaying)
                        Button("Previous frame") { stepFrame(-1) }.disabled(!canReview || frameRate <= 0)
                        Button("Next frame") { stepFrame(1) }.disabled(!canReview || frameRate <= 0)
                        Picker("Audio", selection: Binding(get: { transport.audibleURL }, set: { transport.setAudio($0) })) {
                            Text("Off").tag(URL?.none)
                            Text("Left").tag(Optional(context.left))
                            Text("Right").tag(Optional(context.right))
                        }.pickerStyle(.menu).fixedSize().disabled(!canReview).accessibilityIdentifier("study-review-audio")
                    }
                    HStack {
                        Slider(value: Binding(get: { transport.position }, set: { value in Task { await transport.seek(to: value) } }),
                               in: 0...max(transport.duration, 0.01), onEditingChanged: { if $0 { transport.pause() } })
                            .disabled(!canReview).accessibilityLabel("Review position")
                        Text(String(format: "%.2f / %.2f s", transport.position, transport.duration))
                            .font(WorkbenchTypography.metadata).monospacedDigit().accessibilityIdentifier("study-review-position")
                    }
                    Text("Shared elapsed time; a shorter clip stops at its end.")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    if receipt == nil && !context.reviewed {
                        Group {
                            Picker("Preference", selection: $preference) {
                                Text("Choose…").tag("")
                                Text("Left").tag("left")
                                Text("Tie").tag("tie")
                                Text("Right").tag("right")
                            }.pickerStyle(.segmented)
                            if context.studyID == nil {
                                Grid(alignment: .leading) {
                                    GridRow { Text("Score"); Text("Left"); Text("Right") }
                                    ForEach(0..<5, id: \.self) { row in
                                        GridRow {
                                            Text(labels[row])
                                            scorePicker(row)
                                            scorePicker(row + 5)
                                        }
                                    }
                                }
                                TextField("Review notes (optional)", text: $notes)
                            }
                        }.disabled(busy || !lab.isCurrent(workspace))
                    } else {
                        Text(receipt ?? "").textSelection(.enabled)
                        if let reveal {
                            Text("Left: " + (reveal.canonicalByDisplay?["left"] ?? "") + " · Right: " + (reveal.canonicalByDisplay?["right"] ?? ""))
                            let variable = reveal.variablePath ?? ""
                            let baseline = LabPresentation.revealValue(reveal.baselineValue)
                            let alternate = LabPresentation.revealValue(reveal.alternateValue)
                            Text("\(variable): \(baseline) → \(alternate)")
                            TrainingRawDisclosure(title: "Frozen manifests", text: manifestText(reveal))
                        } else {
                            Button("Reveal candidate identities") { Task { await showReveal() } }.disabled(busy || context.studyID != nil || !lab.isCurrent(workspace))
                        }
                    }
                }
            }
            Divider()
            ErrorBanner(text: error)
            HStack {
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Spacer()
                if receipt == nil && !context.reviewed {
                    let missingScores = context.studyID == nil ? scores.filter { !(1...5).contains($0) }.count : 0
                    if !canReview {
                        Text("Load both videos to enable scoring.")
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                    } else if !["left", "tie", "right"].contains(preference) || missingScores > 0 {
                        let needsPref = !["left", "tie", "right"].contains(preference)
                        Text(needsPref && missingScores > 0
                            ? "Select Left, Tie, or Right and complete \(missingScores) remaining score(s)."
                            : needsPref ? "Select a preference (Left, Tie, or Right)."
                            : "Complete \(missingScores) remaining rubric score(s).")
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                    Button("Submit immutable review") { Task { await submit() } }
                        .buttonStyle(.workbenchPrimary)
                        .disabled(!canSubmit)
                        .help(canSubmit ? "Save the scores and preference as an immutable review." : (!canReview ? "Load both videos before saving a new review." : "Choose a preference and all rubric scores to submit."))
                }
            }
        }
        .padding(WorkbenchSpacing.pageInset)
        .frame(minWidth: WorkbenchSize.Lab.reviewMinWidth, idealWidth: WorkbenchSize.Lab.reviewIdealWidth, minHeight: 540, idealHeight: 680)
        .interactiveDismissDisabled(busy)
        .task(id: playbackAttempt) {
            await loadVideos()
            guard !Task.isCancelled else { return }
            if context.reviewed && receipt == nil { await showReveal() }
        }
        .onDisappear { transport.stop() }
    }
    private func loadVideos() async {
        frameRate = 0
        await transport.load([context.left, context.right], preservingPosition: false)
        guard !Task.isCancelled, canReview, let asset = transport.players.first?.currentItem?.asset else { return }
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            if let track = tracks.first {
                let rate = try await track.load(.nominalFrameRate)
                if !Task.isCancelled, canReview, rate.isFinite && rate > 0 { frameRate = Double(rate) }
            }
        } catch { frameRate = 0 }
    }
    private func manifestText(_ reveal: LabResponse) -> String {
        (reveal.manifests ?? [:]).keys.sorted()
            .map { $0 + "\n" + (reveal.manifests?[$0]?.jsonText ?? "") }
            .joined(separator: "\n\n")
    }
    private func stepFrame(_ direction: Double) {
        guard canReview, frameRate > 0 else { return }
        transport.pause()
        let position = transport.position + direction / frameRate
        Task { await transport.seek(to: position) }
    }
    private func scorePicker(_ index: Int) -> some View {
        Picker(labels[index % 5], selection: $scores[index]) {
            Text("—").tag(0)
            ForEach(1...5, id: \.self) { score in Text(String(score)).tag(score) }
        }.labelsHidden().frame(width: WorkbenchSize.Lab.scoreControlWidth)
    }
    private func showReveal() async {
        guard !busy, lab.isCurrent(workspace) else { return }
        busy = true; defer { busy = false }
        error = nil
        do {
            reveal = try await lab.request(LabRequest(operation: "reveal", sessionID: context.id), in: workspace)
            receipt = "Review saved: " + (reveal?.reviewID ?? "") + " · revision " + String(reveal?.revision ?? 1)
        } catch { self.error = AppHost.render(error) }
    }
    private func submit() async {
        guard canSubmit else { return }
        busy = true; defer { busy = false }
        error = nil
        do {
            if let studyID = context.studyID {
                _ = try await lab.request(LabRequest(operation: "study-submit", sessionID: context.id,
                    preference: preference, studyID: studyID), in: workspace)
                receipt = "Preference retained for this comparison."
                await lab.refresh()
                return
            }
            let rubric = scores.enumerated().map { index, value in
                LabScore(displayPosition: index < 5 ? "left" : "right", dimension: dimensions[index % 5], score: value)
            }
            let result = try await lab.request(LabRequest(operation: "review-submit", sessionID: context.id,
                preference: preference, scores: rubric, notes: notes.isEmpty ? nil : notes), in: workspace)
            receipt = "Review saved: " + (result.reviewID ?? "") + " · revision " + String(result.revision ?? 1)
            await lab.refresh()
        } catch { self.error = AppHost.render(error) }
    }
}

// MARK: - Adopt sheet

struct LabAdoptSheet: View {
    @ObservedObject var lab: LabCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var database = ""
    @State private var artifacts = ""
    @State private var destination = ""
    @State private var preview: LabResponse?
    @State private var previewed: Data?
    @State private var busy = false
    @State private var error: String?
    /// `initialPreview` and `initialDestination` let a render hold the sheet at a validated import.
    init(lab: LabCoordinator, initialPreview: LabResponse? = nil, initialDestination: String = "") {
        _lab = ObservedObject(wrappedValue: lab)
        _preview = State(initialValue: initialPreview)
        _destination = State(initialValue: initialDestination)
    }
    private var request: LabRequest {
        LabRequest(operation: "adopt-preview", sourceDatabase: database, sourceArtifacts: artifacts, destination: destination)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Import a Video Lab workspace").font(WorkbenchTypography.section)
            Text("Stop the source workspace before importing. The import preserves identities, videos and review history and retains an exact database backup.")
            HStack {
                TextField("Source SQLite database", text: $database).textFieldStyle(.roundedBorder)
                Button("Choose…") { chooseDatabase() }
            }
            HStack {
                TextField("Source artifact folder", text: $artifacts).textFieldStyle(.roundedBorder)
                Button("Choose…") { chooseArtifacts() }
            }
            HStack {
                TextField("New workspace folder", text: $destination).textFieldStyle(.roundedBorder)
                Button("Choose…") { chooseDestination() }
            }
            if let preview {
                Text("\(preview.artifactCount ?? 0) artifacts · \(ByteCountFormatter.string(fromByteCount: preview.artifactBytes ?? 0, countStyle: .file))")
                TrainingRawDisclosure(
                    title: "Import evidence",
                    text: "Source database: " + (preview.sourceDatabaseDigest ?? "") + "\nBackup: " + destination + "/before-adoption.sqlite3"
                )
            }
            ErrorBanner(text: error)
            HStack {
                Button("Cancel") { dismiss() }.disabled(busy)
                Spacer()
                Button("Validate import") { Task { await validate() } }
                    .disabled(busy || database.isEmpty || artifacts.isEmpty || destination.isEmpty)
                Button("Import with backup") { Task { await adopt() } }.buttonStyle(.workbenchPrimary)
                    .disabled(busy || previewed == nil || previewed != (try? JSONEncoder().encode(request)))
                if busy { ProgressView().controlSize(.small) }
            }
        }
        .padding(WorkbenchSpacing.pageInset)
        .frame(minWidth: WorkbenchSize.Lab.adoptMinWidth, idealWidth: WorkbenchSize.Lab.adoptIdealWidth)
    }
    private func chooseDatabase() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            database = url.resolvingSymlinksInPath().path
            artifacts = url.deletingLastPathComponent().appendingPathComponent("artifacts").resolvingSymlinksInPath().path
            previewed = nil
        }
    }
    private func chooseArtifacts() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { artifacts = url.resolvingSymlinksInPath().path; previewed = nil }
    }
    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Imported Video Lab"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { destination = url.path; previewed = nil }
    }
    private func validate() async {
        busy = true; defer { busy = false }
        do {
            preview = try await lab.request(request)
            previewed = try JSONEncoder().encode(request)
            error = nil
        } catch { self.error = AppHost.render(error); previewed = nil }
    }
    private func adopt() async {
        guard previewed == (try? JSONEncoder().encode(request)), let hash = preview?.previewHash else { return }
        busy = true; defer { busy = false }
        do {
            var confirmed = request
            confirmed.operation = "adopt"
            confirmed.previewHash = hash
            let result = try await lab.request(confirmed)
            guard let path = result.storePath else { throw BridgeError.skillOutputUnreadable }
            await lab.useStore(URL(fileURLWithPath: path))
            dismiss()
        } catch { self.error = AppHost.render(error) }
    }
}

// MARK: - Adaptive studies

struct LabStudyRowView: View {
    let row: LabStudyRow
    let busy: Bool
    let generationBlocked: Bool
    let perform: (String) -> Void
    let review: (LabStudyRow, String) -> Void
    @Environment(\.isRouteActive) private var isRouteActive

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                Text("Study " + row.shortID)
                    .font(WorkbenchTypography.emphasis)
                    .help(row.id)
                if let status = row.status { StatusBadge(status: status, pulses: isRouteActive) }
                Spacer(minLength: WorkbenchSpacing.xs)
                switch row.action {
                case .resume:
                    Button("Continue") { perform("study-resume") }.buttonStyle(.bordered).controlSize(.small).disabled(busy)
                case .generate:
                    Button("Generate pair") { perform("study-run") }.buttonStyle(.bordered).controlSize(.small)
                        .disabled(busy || generationBlocked)
                case .review(let session):
                    Button("Blind review…") { review(row, session) }.buttonStyle(.bordered).controlSize(.small).disabled(busy)
                        .accessibilityIdentifier("Study blind review…")
                case .none:
                    EmptyView()
                }
            }
            if !row.progress.isEmpty {
                HStack(alignment: .top, spacing: WorkbenchSpacing.lg) {
                    ForEach(row.progress, id: \.label) { item in
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                            Text(item.value).font(WorkbenchTypography.tabular)
                            Text(item.label).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        }
                        .frame(minWidth: WorkbenchSize.Lab.progressFigureMinimum, alignment: .leading)
                    }
                }
            }
            TrainingRawDisclosure(title: row.retainsEvidence ? "Retained study evidence" : "Study record", text: row.rawText)
        }
    }
}

private struct AdaptiveStudiesPanel: View {
    @ObservedObject var lab: LabCoordinator
    @State private var busy = false
    @State private var review: LabReviewContext?
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack {
                Text("Adaptive guidance studies").font(WorkbenchTypography.cardTitle)
                Spacer()
                Button("Import frozen recipe…") { importRecipe() }.buttonStyle(.bordered).controlSize(.small).disabled(busy)
                Button("Refresh studies") { Task { await refresh() } }.buttonStyle(.bordered).controlSize(.small).disabled(busy || lab.isRefreshing)
            }
            Text("Adaptive studies explore guidance strength across successive pairs. Import a frozen recipe—a saved baseline with recorded model and runtime identities—to begin. Each blind review helps choose the next pair while the prompt and seed stay fixed.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(lab.studies) { row in
                Divider()
                LabStudyRowView(
                    row: row, busy: busy, generationBlocked: lab.runningJobID != nil,
                    perform: { perform($0, id: row.id) },
                    review: { openReview($0.id, session: $1, prompt: $0.prompt) }
                )
            }
        }
        .sheet(item: $review, onDismiss: { Task { await refresh() } }) { context in LabReviewSheet(lab: lab, context: context) }
    }
    private func refresh() async {
        await lab.refresh()
    }
    private func perform(_ operation: String, id: String) {
        let workspace = lab.workspaceContext
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await lab.request(LabRequest(operation: operation, studyID: id), in: workspace)
                await refresh()
            } catch {
                guard lab.isCurrent(workspace) else { return }
                lab.error = AppHost.render(error)
            }
        }
    }
    private func importRecipe() {
        let workspace = lab.workspaceContext
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard properties.isRegularFile == true, properties.isSymbolicLink != true,
                      (properties.fileSize ?? Int.max) <= 1_048_576 else { throw BridgeError.skillOutputUnreadable }
                let manifest = try JSONDecoder().decode(LabValue.self, from: Data(contentsOf: url))
                _ = try await lab.request(LabRequest(operation: "study-create", manifest: manifest), in: workspace)
                await refresh()
            } catch {
                guard lab.isCurrent(workspace) else { return }
                lab.error = AppHost.render(error)
            }
        }
    }
    private func openReview(_ id: String, session: String, prompt: String) {
        let workspace = lab.workspaceContext
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await lab.request(LabRequest(operation: "review-media", sessionID: session), in: workspace)
                guard let left = result.left, let right = result.right else { throw BridgeError.skillOutputUnreadable }
                review = LabReviewContext(id: session, prompt: prompt, left: URL(fileURLWithPath: left),
                    right: URL(fileURLWithPath: right), reviewed: false, studyID: id, workspace: workspace)
            } catch {
                guard lab.isCurrent(workspace) else { return }
                lab.error = AppHost.render(error)
            }
        }
    }
}
