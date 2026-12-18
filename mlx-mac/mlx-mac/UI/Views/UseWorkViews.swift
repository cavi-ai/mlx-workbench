import AppKit
import SwiftUI

struct UseTurnView: View {
    @State private var checkingJSON = false
    let turn: UseTurn
    let modelName: String
    let isLast: Bool
    let canRetry: Bool
    let onRetry: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack(alignment: .top, spacing: 0) {
                Spacer(minLength: WorkbenchSpacing.xl)
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text("You").font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
                    Text(turn.prompt).font(WorkbenchTypography.body).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let source = turn.source { SourceReferenceView(source: source, server: turn.endpoint) }
                    ForEach(turn.images) { image in
                        Label(image.name, systemImage: "photo").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    }
                }
                .padding(WorkbenchSpacing.sm)
                .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.surface))
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                HStack {
                    Text(modelName).font(WorkbenchTypography.emphasis)
                    Spacer()
                    if let schema = turn.settings.schema {
                        Text(turn.state == .complete ? "JSON validated" : "JSON requested")
                            .font(WorkbenchTypography.secondary).help(schema.definition)
                    }
                    if turn.state == .sending { ProgressView().controlSize(.small) }
                }
                if !turn.reasoning.isEmpty {
                    DisclosureGroup("Reasoning") {
                        Text(turn.reasoning).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted).textSelection(.enabled)
                    }
                }
                Group {
                    if turn.state == .sending { Text(turn.answer.isEmpty ? "Waiting for the model…" : turn.answer) }
                    else { Text(.init(turn.answer)) }
                }
                .font(WorkbenchTypography.reading).lineSpacing(WorkbenchSpacing.xxs).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("use-answer-\(turn.id)")
                HStack(spacing: WorkbenchSpacing.sm) {
                    Text(turn.state.title).foregroundStyle(turn.state.suppliesContext ? WorkbenchColor.muted : WorkbenchColor.warning)
                        .accessibilityIdentifier("use-turn-status-\(turn.id)")
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(turn.answer, forType: .string)
                    }.disabled(turn.answer.isEmpty)
                    if turn.state != .sending && (turn.settings.schema != nil || turn.answer.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{")) {
                        Button("Check JSON") { checkingJSON = true }
                            .sheet(isPresented: $checkingJSON) { ReplyContractSheet(turn: turn) }
                            .accessibilityIdentifier("use-check-json")
                    }
                    if isLast && turn.state.canRetry {
                        Button("Try again") { onRetry() }.disabled(!canRetry).accessibilityIdentifier("use-retry")
                    }
                }.font(WorkbenchTypography.secondary)
                if let notice = turn.notice {
                    Text(notice).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning).textSelection(.enabled)
                }
            }
        }
    }
}

struct UseInlineRequestSettings: View {
    let session: UseSession
    @ObservedObject var coordinator: UseWorkspaceCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            LabeledContent {
                Picker("Response limit", selection: Binding(
                    get: { session.settings.maximumTokens },
                    set: { value in apply { $0.maximumTokens = value } }
                )) {
                    let presets = [512, 1024, 2048, 4096, 8192, 16384, 32768, 65_536, 131_072, 262_144, 524_288, 1_048_576, session.settings.maximumTokens]
                    let choices = Array(Set(presets)).sorted()
                    ForEach(choices, id: \.self) { count in
                        Text("\(count.formatted()) tokens").tag(count)
                    }
                }
                .labelsHidden()
                .fixedSize()
            } label: {
                HStack(spacing: WorkbenchSpacing.xxs) {
                    Text("Response limit")
                    SettingInfoButton(title: "Response limit", detail: ServingInspectorPresentation.caption(.maximumTokens))
                }
            }
            LabeledContent {
                Picker("Temperature", selection: Binding(
                    get: { (session.settings.temperature * 10).rounded() / 10 },
                    set: { value in apply { $0.temperature = value } }
                )) {
                    let choices = Array(Set([0.0, 0.2, 0.5, 0.7, 0.8, 1.0, 1.2, 1.5, (session.settings.temperature * 10).rounded() / 10])).sorted()
                    ForEach(choices, id: \.self) { temp in
                        Text(String(format: "%.1f", temp)).tag(temp)
                    }
                }
                .labelsHidden()
                .fixedSize()
            } label: {
                HStack(spacing: WorkbenchSpacing.xxs) {
                    Text("Temperature")
                    SettingInfoButton(title: "Temperature", detail: ServingInspectorPresentation.caption(.temperature))
                }
            }
            if !session.settings.systemPrompt.isEmpty {
                Text("System instructions: \(session.settings.systemPrompt)")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    .lineLimit(2)
            }
            if let schema = session.settings.schema {
                Text("JSON schema: \(schema.fields.count) required fields")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
            }
        }
        .font(WorkbenchTypography.secondary)
    }

    private func apply(_ mutate: (inout UseRequestDefaults) -> Void) {
        var next = session.settings
        mutate(&next)
        Task {
            do { try await coordinator.setSettings(next, saveDefaults: false) }
            catch { coordinator.showError(error) }
        }
    }
}

struct UseSettingsSheet: View {
    @ObservedObject var coordinator: UseWorkspaceCoordinator
    var onOpenServing: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var limit: String
    @State private var temperature: String
    @State private var topPText: String
    @State private var topKText: String
    @State private var minPText: String
    @State private var repetitionPenaltyText: String
    @State private var presencePenaltyText: String
    @State private var frequencyPenaltyText: String
    @State private var seedText: String
    @State private var instructions: String
    @State private var structured: Bool
    @State private var definition: String
    @State private var makeDefault = false
    @State private var saving = false
    @State private var error: String?
    init(settings: UseRequestDefaults, coordinator: UseWorkspaceCoordinator, onOpenServing: (() -> Void)? = nil) {
        self.coordinator = coordinator
        self.onOpenServing = onOpenServing
        _limit = State(initialValue: String(settings.maximumTokens))
        _temperature = State(initialValue: String(settings.temperature))
        _topPText = State(initialValue: settings.topP.map { String($0) } ?? "")
        _topKText = State(initialValue: settings.topK.map(String.init) ?? "")
        _minPText = State(initialValue: settings.minP.map { String($0) } ?? "")
        _repetitionPenaltyText = State(initialValue: settings.repetitionPenalty.map { String($0) } ?? "")
        _presencePenaltyText = State(initialValue: settings.presencePenalty.map { String($0) } ?? "")
        _frequencyPenaltyText = State(initialValue: settings.frequencyPenalty.map { String($0) } ?? "")
        _seedText = State(initialValue: settings.seed.map(String.init) ?? "")
        _instructions = State(initialValue: settings.systemPrompt)
        _structured = State(initialValue: settings.schema != nil)
        _definition = State(initialValue: settings.schema?.definition ?? "")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Request settings").font(WorkbenchTypography.title)
            Form {
                TextField("Response limit (1–1,048,576)", text: $limit).accessibilityIdentifier("use-token-limit")
                TextField("Temperature (0–2)", text: $temperature).accessibilityIdentifier("use-temperature")
                DisclosureGroup("Advanced sampling") {
                    TextField("Top-p (0–1, blank = default)", text: $topPText)
                    TextField("Top-k (0–200, blank = default)", text: $topKText)
                    TextField("Min-p (0–1, blank = default)", text: $minPText)
                    TextField("Repetition penalty (1–2, blank = default)", text: $repetitionPenaltyText)
                    TextField("Presence penalty (-2–2, blank = default)", text: $presencePenaltyText)
                    TextField("Frequency penalty (-2–2, blank = default)", text: $frequencyPenaltyText)
                    TextField("Seed (integer, blank = random)", text: $seedText)
                }
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text("System instructions").font(WorkbenchTypography.label)
                    TextEditor(text: $instructions).font(WorkbenchTypography.body)
                        .frame(minHeight: WorkbenchSize.Use.composerMinimum)
                        .accessibilityIdentifier("use-system-prompt")
                }
                ReplySchemaEditor(enabled: $structured, definition: $definition)
                Toggle("Use these defaults for new conversations", isOn: $makeDefault)
            }
            HStack(spacing: WorkbenchSpacing.sm) {
                Text("Server inference settings and memory policy belong to Serving.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                if let onOpenServing {
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Button("Open Serving…", action: onOpenServing)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
            if let error { Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Apply") {
                    guard let tokens = Int(limit.replacingOccurrences(of: ",", with: "")),
                          let value = Double(temperature) else { error = UseSessionError.settings.localizedDescription; return }
                    func optionalDouble(_ text: String) -> (ok: Bool, value: Double?) {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return (true, nil) }
                        guard let parsed = Double(trimmed) else { return (false, nil) }
                        return (true, parsed)
                    }
                    func optionalInt(_ text: String) -> (ok: Bool, value: Int?) {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return (true, nil) }
                        guard let parsed = Int(trimmed) else { return (false, nil) }
                        return (true, parsed)
                    }
                    let topP = optionalDouble(topPText), topK = optionalInt(topKText), minP = optionalDouble(minPText)
                    let rep = optionalDouble(repetitionPenaltyText), pres = optionalDouble(presencePenaltyText), freq = optionalDouble(frequencyPenaltyText)
                    let seed = optionalInt(seedText)
                    guard topP.ok && topK.ok && minP.ok && rep.ok && pres.ok && freq.ok && seed.ok else {
                        error = UseSessionError.settings.localizedDescription
                        return
                    }
                    let schema: ReplySchema?
                    do { schema = structured ? try ReplySchema(definition) : nil }
                    catch { self.error = error.localizedDescription; return }
                    let settings = UseRequestDefaults(
                        maximumTokens: tokens, temperature: value,
                        topP: topP.value, topK: topK.value, minP: minP.value,
                        repetitionPenalty: rep.value, presencePenalty: pres.value,
                        frequencyPenalty: freq.value, seed: seed.value,
                        systemPrompt: instructions, schema: schema
                    )
                    saving = true
                    Task {
                        defer { saving = false }
                        do { try await coordinator.setSettings(settings, saveDefaults: makeDefault); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }.buttonStyle(.workbenchPrimary).keyboardShortcut(.defaultAction).disabled(saving)
                    .accessibilityIdentifier("use-apply-settings")
            }
        }.padding(WorkbenchSpacing.lg)
            .frame(width: WorkbenchSize.Use.settingsWidth).frame(minHeight: WorkbenchSize.Use.settingsHeight)
    }
}

struct UseTaskHistory: View {
    @ObservedObject var coordinator: InferenceTaskCoordinator
    let modelPath: String
    @Environment(\.isRouteActive) private var isRouteActive
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            RecentTaskList(coordinator: coordinator, filterModelPath: modelPath)
            if let task = coordinator.selectedTask, task.state.isActive,
               Quarantine.resolve(task.modelPath) == Quarantine.resolve(modelPath) {
                Button("Cancel job") { Task { await coordinator.cancel(id: task.id) } }
                    .disabled(task.cancelRequested)
            }
        }
        .task { if isRouteActive { await coordinator.refreshRecent() } }
        .task(id: "\(isRouteActive):\(coordinator.selectedTask?.id ?? ""):\(coordinator.selectedTask?.state.wireValue ?? "")") {
            guard !coordinator.tracksLocalActivity else { return }
            guard isRouteActive, let task = coordinator.selectedTask, task.state.isActive else {
                coordinator.stopPolling(owner: "use-task-history"); return
            }
            coordinator.startPolling(id: task.id, owner: "use-task-history")
        }
        .onDisappear { coordinator.stopPolling(owner: "use-task-history"); coordinator.stopPlayback() }
        .onChange(of: isRouteActive) { _, active in
            if !active { coordinator.stopPolling(owner: "use-task-history"); coordinator.stopPlayback() }
        }
    }
}

struct ReplyContractSheet: View {
    let turn: UseTurn
    @Environment(\.dismiss) private var dismiss
    @State private var fields: [ReplyContract.Field]
    @State private var result: ReplyContract.Result?
    @State private var running = false

    init(turn: UseTurn) {
        self.turn = turn
        if let schema = turn.settings.schema, !schema.fields.isEmpty {
            _fields = State(initialValue: schema.fields.keys.sorted().compactMap { key in
                schema.fields[key].map { ReplyContract.Field(key: key, type: $0.rawValue) }
            })
        } else {
            _fields = State(initialValue: [ReplyContract.Field(key: "", type: "string")])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text("Check JSON").font(WorkbenchTypography.section)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Check the saved reply locally. Each name is a required top-level key. Extra keys are allowed. These checks do not constrain generation.")
                .font(WorkbenchTypography.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                    ForEach($fields) { $field in
                        HStack {
                            TextField("Required key", text: $field.key)
                            Picker("Type", selection: $field.type) {
                                ForEach(ReplyContract.Kind.allCases, id: \.rawValue) { type in
                                    Text(type.rawValue).tag(type.rawValue)
                                }
                            }.frame(width: 170)
                            Button("Remove key", systemImage: "minus.circle") {
                                fields.removeAll { $0.id == field.id }
                            }.labelStyle(.iconOnly).disabled(fields.count == 1)
                        }
                    }
                    Button("Add key", systemImage: "plus") { fields.append(.init(key: "", type: "string")) }
                        .disabled(fields.count >= 32)
                    if let result {
                        Text(result.title).font(WorkbenchTypography.emphasis)
                        switch result {
                        case .invalid(let issues):
                            ForEach(issues, id: \.self) { Text($0).foregroundStyle(WorkbenchColor.warning) }
                        case .unsupported(let reason): Text(reason)
                        case .incomplete: Text(turn.state.title)
                        case .valid: EmptyView()
                        }
                    }
                    Divider()
                    Text("Recorded reply").font(WorkbenchTypography.emphasis)
                    Text(verbatim: turn.answer).font(WorkbenchTypography.value).textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("Validate reply") {
                let contract = fields
                running = true
                Task {
                    let outcome = await WorkbenchIO.perform { ReplyContract.check(turn, fields: contract) }
                    if fields == contract { result = outcome }
                    running = false
                }
            }.buttonStyle(.workbenchPrimary).disabled(running)
        }
        .onChange(of: fields) { _, _ in result = nil }
        .padding(WorkbenchSpacing.pageInset)
        .frame(minWidth: 520, idealWidth: 580, minHeight: 420, idealHeight: 500)
    }
}
