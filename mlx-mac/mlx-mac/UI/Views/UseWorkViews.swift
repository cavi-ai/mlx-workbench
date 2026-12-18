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

struct UseRequestSettingsDraft: Equatable, Sendable {
    var limit: String
    var temperature: String
    var topP: String
    var topK: String
    var minP: String
    var repetitionPenalty: String
    var presencePenalty: String
    var frequencyPenalty: String
    var seed: String
    var instructions: String
    var structured: Bool
    var definition: String

    init(_ settings: UseRequestDefaults = UseRequestDefaults()) {
        limit = String(settings.maximumTokens)
        temperature = String(settings.temperature)
        topP = settings.topP.map { String($0) } ?? ""
        topK = settings.topK.map(String.init) ?? ""
        minP = settings.minP.map { String($0) } ?? ""
        repetitionPenalty = settings.repetitionPenalty.map { String($0) } ?? ""
        presencePenalty = settings.presencePenalty.map { String($0) } ?? ""
        frequencyPenalty = settings.frequencyPenalty.map { String($0) } ?? ""
        seed = settings.seed.map(String.init) ?? ""
        instructions = settings.systemPrompt
        structured = settings.schema != nil
        definition = settings.schema?.definition ?? ""
    }

    var hasAdvancedSampling: Bool {
        ![topP, topK, minP, repetitionPenalty, presencePenalty, frequencyPenalty, seed]
            .allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    mutating func clearAdvancedSampling() {
        topP = ""
        topK = ""
        minP = ""
        repetitionPenalty = ""
        presencePenalty = ""
        frequencyPenalty = ""
        seed = ""
    }

    func matches(_ saved: UseRequestDefaults) -> Bool {
        guard let parsed = try? build() else { return false }
        return parsed == saved
    }

    func build() throws -> UseRequestDefaults {
        let trimmedLimit = limit.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTemp = temperature.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tokens = Int(trimmedLimit), let tempValue = Double(trimmedTemp) else {
            throw UseSessionError.settings
        }
        let parsedTopP = try Self.optionalDouble(topP)
        let parsedTopK = try Self.optionalInt(topK)
        let parsedMinP = try Self.optionalDouble(minP)
        let parsedRep = try Self.optionalDouble(repetitionPenalty)
        let parsedPres = try Self.optionalDouble(presencePenalty)
        let parsedFreq = try Self.optionalDouble(frequencyPenalty)
        let parsedSeed = try Self.optionalInt(seed)
        let schema = structured ? try ReplySchema(definition) : nil
        let settings = UseRequestDefaults(
            maximumTokens: tokens,
            temperature: tempValue,
            topP: parsedTopP,
            topK: parsedTopK,
            minP: parsedMinP,
            repetitionPenalty: parsedRep,
            presencePenalty: parsedPres,
            frequencyPenalty: parsedFreq,
            seed: parsedSeed,
            systemPrompt: instructions,
            schema: schema
        )
        try settings.validate()
        return settings
    }

    private static func optionalDouble(_ text: String) throws -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Double(trimmed) else { throw UseSessionError.settings }
        return value
    }

    private static func optionalInt(_ text: String) throws -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Int(trimmed) else { throw UseSessionError.settings }
        return value
    }
}

struct UseRequestSettingsEditor: View {
    let sessionID: UUID
    let savedSettings: UseRequestDefaults
    @ObservedObject var coordinator: UseWorkspaceCoordinator
    var onOpenServing: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil
    var onApplied: (() -> Void)? = nil

    @State private var draft: UseRequestSettingsDraft
    @State private var showAdvancedSampling: Bool
    @State private var makeDefault = false
    @State private var saving = false
    @State private var error: String?

    private static let tokenPresets = [512, 1024, 2048, 4096, 8192, 16384, 32768, 65_536, 131_072, 262_144, 524_288, 1_048_576]

    init(
        sessionID: UUID,
        savedSettings: UseRequestDefaults,
        coordinator: UseWorkspaceCoordinator,
        onOpenServing: (() -> Void)? = nil,
        onCancel: (() -> Void)? = nil,
        onApplied: (() -> Void)? = nil
    ) {
        self.sessionID = sessionID
        self.savedSettings = savedSettings
        self.coordinator = coordinator
        self.onOpenServing = onOpenServing
        self.onCancel = onCancel
        self.onApplied = onApplied
        let initialDraft = UseRequestSettingsDraft(savedSettings)
        _draft = State(initialValue: initialDraft)
        _showAdvancedSampling = State(initialValue: initialDraft.hasAdvancedSampling)
    }

    private var isDirty: Bool {
        !draft.matches(savedSettings)
    }

    private var parsedLimit: Int? {
        Int(draft.limit.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var limitPresetBinding: Binding<Int> {
        Binding(
            get: {
                if let value = parsedLimit, Self.tokenPresets.contains(value) { return value }
                return -1
            },
            set: { value in
                guard value > 0 else { return }
                draft.limit = String(value)
                error = nil
            }
        )
    }

    private var temperatureSliderBinding: Binding<Double> {
        Binding(
            get: {
                let raw = Double(draft.temperature.trimmingCharacters(in: .whitespacesAndNewlines)) ?? savedSettings.temperature
                return min(max(raw, 0), 2)
            },
            set: { value in
                let rounded = (value * 100).rounded() / 100
                draft.temperature = String(format: "%.2f", rounded)
                error = nil
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.xxs) {
                    Text("Response limit").font(WorkbenchTypography.label)
                    SettingInfoButton(title: "Response limit", detail: ServingInspectorPresentation.caption(.maximumTokens))
                    Spacer()
                    Picker("Response limit preset", selection: limitPresetBinding) {
                        ForEach(Self.tokenPresets, id: \.self) { count in
                            Text(count.formatted()).tag(count)
                        }
                        if parsedLimit == nil || !Self.tokenPresets.contains(parsedLimit ?? 0) {
                            Text("Custom").tag(-1)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                TextField("1–1,048,576 tokens", text: $draft.limit)
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("use-token-limit")
            }

            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.xxs) {
                    Text("Temperature").font(WorkbenchTypography.label)
                    SettingInfoButton(title: "Temperature", detail: ServingInspectorPresentation.caption(.temperature))
                    Spacer()
                    TextField("0–2", text: $draft.temperature)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 72)
                        .accessibilityIdentifier("use-temperature")
                }
                Slider(value: temperatureSliderBinding, in: 0...2, step: 0.05)
            }

            DisclosureGroup("Advanced sampling", isExpanded: $showAdvancedSampling) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                    Text("Leave blank to use the model default.")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                        GridRow {
                            samplingField("Top-p", prompt: "0–1", text: $draft.topP)
                            samplingField("Top-k", prompt: "0–200", text: $draft.topK)
                        }
                        GridRow {
                            samplingField("Min-p", prompt: "0–1", text: $draft.minP)
                            samplingField("Repetition", prompt: "1–2", text: $draft.repetitionPenalty)
                        }
                        GridRow {
                            samplingField("Presence", prompt: "-2–2", text: $draft.presencePenalty)
                            samplingField("Frequency", prompt: "-2–2", text: $draft.frequencyPenalty)
                        }
                        GridRow {
                            samplingField("Seed", prompt: "Random", text: $draft.seed)
                            Color.clear.frame(height: 1)
                        }
                    }
                    if draft.hasAdvancedSampling {
                        Button("Clear sampling") {
                            draft.clearAdvancedSampling()
                            error = nil
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                }
                .padding(.top, WorkbenchSpacing.xs)
            }
            .font(WorkbenchTypography.label)

            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack {
                    Text("System instructions").font(WorkbenchTypography.label)
                    Spacer()
                    Text("\(draft.instructions.utf8.count) / 8,192 B")
                        .font(WorkbenchTypography.metadata)
                        .monospacedDigit()
                        .foregroundStyle(draft.instructions.utf8.count > 8192 ? WorkbenchColor.failure : WorkbenchColor.muted)
                }
                ZStack(alignment: .topLeading) {
                    if draft.instructions.isEmpty {
                        Text("Optional instructions for this conversation…")
                            .font(WorkbenchTypography.body)
                            .foregroundStyle(WorkbenchColor.muted)
                            .padding(.horizontal, WorkbenchSpacing.sm)
                            .padding(.vertical, WorkbenchSpacing.sm)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $draft.instructions)
                        .font(WorkbenchTypography.body)
                        .scrollContentBackground(.hidden)
                        .padding(WorkbenchSpacing.xs)
                        .frame(minHeight: 76, maxHeight: 140)
                        .accessibilityIdentifier("use-system-prompt")
                }
                .background(WorkbenchColor.canvas, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                .overlay {
                    RoundedRectangle(cornerRadius: WorkbenchRadius.control)
                        .strokeBorder(
                            draft.instructions.utf8.count > 8192 ? WorkbenchColor.failure : WorkbenchColor.muted.opacity(WorkbenchTint.stroke),
                            lineWidth: 1
                        )
                }
            }

            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                ReplySchemaEditor(enabled: $draft.structured, definition: $draft.definition)
            }

            Toggle("Use as defaults for new conversations", isOn: $makeDefault)
                .font(WorkbenchTypography.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error {
                Text(error)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.failure)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: WorkbenchSpacing.sm) {
                if let onCancel {
                    Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                }
                if isDirty {
                    Button("Reset") {
                        draft = UseRequestSettingsDraft(savedSettings)
                        error = nil
                    }
                    .controlSize(.small)
                }
                Spacer(minLength: WorkbenchSpacing.xs)
                Button("Apply") { apply() }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(saving || (!isDirty && !makeDefault))
                    .accessibilityIdentifier("use-apply-settings")
            }

            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                Text("Server inference settings and memory policy belong to Serving.")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if let onOpenServing {
                    Button("Open Serving…", action: onOpenServing)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: sessionID) { _, _ in
            let nextDraft = UseRequestSettingsDraft(savedSettings)
            draft = nextDraft
            if nextDraft.hasAdvancedSampling { showAdvancedSampling = true }
            makeDefault = false
            error = nil
        }
        .onChange(of: savedSettings) { _, updated in
            draft = UseRequestSettingsDraft(updated)
            error = nil
        }
    }

    private func samplingField(_ title: String, prompt: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
            Text(title)
                .font(WorkbenchTypography.metadata)
                .foregroundStyle(WorkbenchColor.muted)
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .frame(maxWidth: .infinity)
        }
    }

    private func apply() {
        let settings: UseRequestDefaults
        do {
            settings = try draft.build()
        } catch let buildError {
            self.error = buildError.localizedDescription
            return
        }
        error = nil
        saving = true
        Task {
            defer { saving = false }
            do {
                try await coordinator.setSettings(settings, saveDefaults: makeDefault)
                makeDefault = false
                onApplied?()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct UseSettingsSheet: View {
    let settings: UseRequestDefaults
    @ObservedObject var coordinator: UseWorkspaceCoordinator
    var onOpenServing: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    init(settings: UseRequestDefaults, coordinator: UseWorkspaceCoordinator, onOpenServing: (() -> Void)? = nil) {
        self.settings = settings
        self.coordinator = coordinator
        self.onOpenServing = onOpenServing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text("Request settings").font(WorkbenchTypography.title)
                Spacer()
            }
            ScrollView {
                UseRequestSettingsEditor(
                    sessionID: coordinator.selected?.id ?? UUID(),
                    savedSettings: settings,
                    coordinator: coordinator,
                    onOpenServing: onOpenServing,
                    onCancel: { dismiss() },
                    onApplied: { dismiss() }
                )
                .padding(.trailing, WorkbenchSpacing.xs)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 460, idealWidth: WorkbenchSize.Use.settingsWidth, minHeight: 500, idealHeight: 620)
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
