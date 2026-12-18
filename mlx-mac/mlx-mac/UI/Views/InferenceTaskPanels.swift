import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct InferenceTaskPanel: View {
    @ObservedObject var coordinator: InferenceTaskCoordinator
    let model: LibraryModel
    var onEngineSetup: (() -> Void)? = nil
    /// Compare's prompt sets; the classifier lists built-in classification sets, then saved ones.
    var promptSets: [PromptSet] = []
    /// Opens Compare for this model with the given prompt set selected.
    var onScoreSet: ((String) -> Void)? = nil
    var wideLayout = false
    @ObservedObject private var mediaCapabilities: MediaReuseCapabilities
    @Environment(\.isRouteActive) private var isRouteActive
    @State private var understandingMode: UnderstandingMode = .image
    @State private var videoPreviewLoadRevision = UUID()
    @State private var submissionReviewID: UUID?
    @State private var showVideoConditioning = false

    init(coordinator: InferenceTaskCoordinator, model: LibraryModel, onEngineSetup: (() -> Void)? = nil,
         promptSets: [PromptSet] = [], onScoreSet: ((String) -> Void)? = nil, wideLayout: Bool = false) {
        _coordinator = ObservedObject(wrappedValue: coordinator)
        self.model = model; self.onEngineSetup = onEngineSetup
        self.promptSets = promptSets; self.onScoreSet = onScoreSet
        self.wideLayout = wideLayout
        _mediaCapabilities = ObservedObject(wrappedValue: coordinator.mediaCapabilities)
    }

    private enum UnderstandingMode: String, CaseIterable, Identifiable {
        case image = "Image"
        case video = "Video"
        var id: String { rawValue }
    }

    @ViewBuilder
    private var composerContent: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            if model.item.task?.type == .classification {
                classifier
                ImportRecipeButton(coordinator: coordinator, kind: .classification, path: model.item.path)
                    .id(model.item.path)
            } else if model.item.task?.type == .embedding {
                embedding
            } else if model.item.task?.type == .meshGeneration {
                meshGeneration
            } else if model.item.task?.type == .musicGeneration {
                music
                if coordinator.musicDraft.purpose == .music && coordinator.musicDraft.task == .text2music {
                    ImportRecipeButton(coordinator: coordinator, kind: .musicGeneration, path: model.item.path)
                        .id(model.item.path)
                }
            } else if model.item.task?.type == .sourceSeparation {
                sourceSeparation
            } else if model.item.task?.type == .speechToText {
                transcribe
            } else if model.item.task?.type == .textToSpeech {
                speak
            } else if model.item.task?.type == .imageGeneration {
                imageGeneration
            } else if model.item.task?.type == .imageSegmentation {
                imageSegmentation
            } else if model.item.task?.type == .visionLanguage {
                understanding
            } else if model.item.task?.type == .videoGeneration {
                videoGeneration
            }
        }
    }

    @ViewBuilder
    private var recentTasksContent: some View {
        RecentTaskList(coordinator: coordinator, filterModel: model, reuseModel: model,
                       videoPreviewReloadRevision: videoPreviewLoadRevision,
                       videoPreviewEnabled: understandingMode == .video)
    }

    var body: some View {
        Group {
            if wideLayout {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: WorkbenchSpacing.md) {
                        WorkbenchSurface { composerContent }
                            .frame(minWidth: WorkbenchSize.Use.taskComposerMinWidth, maxWidth: .infinity, alignment: .topLeading)
                        WorkbenchSurface { recentTasksContent }
                            .frame(minWidth: WorkbenchSize.Use.taskRecentMinWidth, maxWidth: .infinity, alignment: .topLeading)
                    }
                    WorkbenchSurface {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                            composerContent
                            Divider()
                            recentTasksContent
                        }
                    }
                }
            } else {
                WorkbenchSurface {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                        composerContent
                        recentTasksContent
                    }
                }
            }
        }
        .task { if isRouteActive { await coordinator.refreshRecent() } }
        .onAppear { synchronizeUnderstandingMode(coordinator.selectedTask?.kind) }
        .onChange(of: coordinator.selectedTask?.kind) { _, kind in synchronizeUnderstandingMode(kind) }
        .onChange(of: coordinator.reuseRevision) { _, _ in synchronizeUnderstandingMode(coordinator.lastReusedTaskKind) }
        .task(id: "\(isRouteActive):\(coordinator.selectedTask?.id ?? ""):\(coordinator.selectedTask?.state.wireValue ?? "")") {
            guard !coordinator.tracksLocalActivity else { return }
            guard isRouteActive, let task = coordinator.selectedTask, task.state.isActive else {
                coordinator.stopPolling(owner: "model-inspector")
                return
            }
            coordinator.startPolling(id: task.id, owner: "model-inspector")
        }
        .onChange(of: isRouteActive) { _, active in
            if !active { coordinator.stopPolling(owner: "model-inspector"); coordinator.stopPlayback(); coordinator.mediaReview = nil }
        }
        .onChange(of: model.item.path) { _, _ in coordinator.stopPlayback(); coordinator.mediaReview = nil }
        .onDisappear { coordinator.stopPolling(owner: "model-inspector"); coordinator.stopPlayback() }
        .alert("Allow another submission?", isPresented: Binding(get: { submissionReviewID != nil },
            set: { if !$0 { submissionReviewID = nil } }), presenting: submissionReviewID) { id in
            Button("Keep blocked", role: .cancel) {}
            Button("Allow another submission") { coordinator.allowAnotherSubmission(afterReview: id) }
        } message: { _ in
            Text("The engine may have accepted the previous request. Allowing another submission clears this hold. Start still requires a separate action.")
        }
        .sheet(item: Binding(get: { isRouteActive ? coordinator.mediaReview : nil }, set: { coordinator.mediaReview = $0 })) { review in
            MediaReuseReviewSheet(review: review, modelName: model.item.name, busy: coordinator.busy,
                onCancel: { coordinator.requestCancelDuringStart(); coordinator.mediaReview = nil }) {
                Task { await coordinator.start(kind: review.request.kind, model: model, review: review) }
            }
        }
    }

    private func synchronizeUnderstandingMode(_ kind: TaskKind?) {
        switch kind {
        case .imageUnderstanding: understandingMode = .image
        case .videoUnderstanding: understandingMode = .video
        default: break
        }
    }

    private var classifier: some View {
        let draft = coordinator.classificationDraft
        let sets = ClassificationSets.sets(promptSets)
        let selectedSet = draft.source.flatMap { source in sets.first { $0.id == source.setID } }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Classify")
            Picker("Test set", selection: Binding(get: { selectedSet?.id ?? "" }, set: { id in
                if let set = sets.first(where: { $0.id == id }) { coordinator.classificationDraft.load(set) }
                else { coordinator.classificationDraft.source = nil }
            })) {
                ForEach(sets) { set in Text(set.origin == .builtin ? "\(set.name) · Built-in" : set.name).tag(set.id) }
                Text("Custom").tag("")
            }
            .accessibilityIdentifier("task-classification-set")
            if let selectedSet, let source = draft.source {
                Picker("Entry", selection: Binding(get: { source.entryID }, set: { id in
                    coordinator.classificationDraft.load(selectedSet, entryID: id)
                })) {
                    ForEach(selectedSet.prompts, id: \.id) { entry in Text(ClassificationSets.title(entry)).tag(entry.id) }
                }
                .accessibilityIdentifier("task-classification-entry")
            }
            if let onScoreSet {
                Button("Score on this set") { if let selectedSet { onScoreSet(selectedSet.id) } }
                    .disabled(selectedSet == nil)
                    .help("Opens Compare with this model and set selected. Nothing runs until you start the comparison.")
                    .accessibilityIdentifier("task-classification-score-set")
            }
            Text("State to classify").font(WorkbenchTypography.metadata)
            TextEditor(text: $coordinator.classificationDraft.state)
                .frame(minHeight: 72, maxHeight: 120)
                .accessibilityLabel("State to classify")
                .accessibilityIdentifier("task-classification-state")
            if draft.showsValidation, let formError = draft.formError {
                Text(formError).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            ForEach($coordinator.classificationDraft.questions) { $question in
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    TextField("Question name", text: $question.name).accessibilityIdentifier("task-question-\(coordinator.classificationDraft.questions.firstIndex(where: { $0.id == question.id }) ?? 0)-name")
                    Picker("Question type", selection: $question.type) {
                        ForEach(ClassificationQuestionType.allCases) { type in Text(type.title).tag(type) }
                    }
                    TextField("What should the model decide?", text: $question.instructions, axis: .vertical)
                        .lineLimit(2...4)
                        .accessibilityIdentifier("task-question-\(coordinator.classificationDraft.questions.firstIndex(where: { $0.id == question.id }) ?? 0)-instructions")
                    switch question.type {
                    case .choice, .score:
                        ForEach(question.options.indices, id: \.self) { index in
                            HStack {
                                TextField(question.type == .choice ? "Option label" : "Level description", text: $question.options[index].label)
                                    .accessibilityIdentifier("task-question-\(coordinator.classificationDraft.questions.firstIndex(where: { $0.id == question.id }) ?? 0)-option-\(index)")
                                if question.type == .choice {
                                    TextField("Description (optional)", text: Binding(
                                        get: { $question.wrappedValue.options.indices.contains(index) ? $question.wrappedValue.options[index].detail ?? "" : "" },
                                        set: { value in
                                            guard $question.wrappedValue.options.indices.contains(index) else { return }
                                            $question.wrappedValue.options[index].detail = value.isEmpty ? nil : value
                                        }))
                                }
                                if question.options.count > 2 {
                                    Button("Remove") { question.options.remove(at: index) }.buttonStyle(.borderless)
                                }
                            }
                        }
                        Button("Add option") { question.options.append("") }.buttonStyle(.borderless)
                    case .noul:
                        TextField("False means… (optional)", text: $question.falseDescription)
                        TextField("True means… (optional)", text: $question.trueDescription)
                    }
                    if draft.showsValidation, let error = question.error { Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure) }
                    if coordinator.classificationDraft.questions.count > 1 {
                        Button("Remove question") { coordinator.classificationDraft.questions.removeAll { $0.id == question.id } }.buttonStyle(.borderless)
                    }
                }
                .padding(WorkbenchSpacing.sm)
                .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
            }
            Button("Add question") { coordinator.classificationDraft.questions.append(ClassificationQuestionDraft()) }.buttonStyle(.bordered)
            taskActions(kind: .classification)
        }
    }

    private var isAceStepModel: Bool {
        let fingerprint = ((model.item.architecture ?? "") + " " + model.displayName).lowercased()
        return fingerprint.contains("acestep") || fingerprint.contains("ace-step")
    }

    private var isSamAudioModel: Bool {
        let fingerprint = ((model.item.architecture ?? "") + " " + model.displayName).lowercased()
        return fingerprint.contains("sam")
    }

    private func capabilityBadge(icon: String, text: String, tint: Color = WorkbenchColor.accent) -> some View {
        HStack(spacing: WorkbenchSpacing.xxxs) {
            Image(systemName: icon).font(WorkbenchTypography.metadata).foregroundStyle(tint)
            Text(text).font(WorkbenchTypography.metadata.weight(.medium)).foregroundStyle(tint)
        }
        .padding(.horizontal, WorkbenchSpacing.xs)
        .padding(.vertical, WorkbenchSpacing.xxxs)
        .background(tint.opacity(WorkbenchTint.fill), in: Capsule())
        .overlay { Capsule().strokeBorder(tint.opacity(WorkbenchTint.stroke), lineWidth: 1) }
    }

    private func pickLocalFile(allowedExtensions: [String], onSelect: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = allowedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { response in
            if response == .OK, let url = panel.url { onSelect(url.path) }
        }
    }

    private func audioFileRow(label: String, path: Binding<String>, identifier: String) -> some View {
        HStack(spacing: WorkbenchSpacing.xs) {
            TextField(label, text: path)
                .textFieldStyle(.roundedBorder)
                .textSelection(.enabled)
                .accessibilityIdentifier(identifier)
            Button("Choose…") {
                pickLocalFile(allowedExtensions: ["wav", "flac", "mp3", "m4a", "aif", "aiff", "ogg"]) { path.wrappedValue = $0 }
            }
            if !path.wrappedValue.isEmpty {
                Button("Clear") { path.wrappedValue = "" }.buttonStyle(.borderless).controlSize(.small)
            }
        }
    }

    private var music: some View {
        let aceStep = isAceStepModel
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack(spacing: WorkbenchSpacing.xs) {
                SectionTitle(text: "Generate audio")
                Spacer(minLength: WorkbenchSpacing.xs)
                capabilityBadge(
                    icon: aceStep ? "pianokeys" : "music.note",
                    text: aceStep ? "ACE-Step" : "Music & SFX"
                )
            }
            if aceStep {
                Picker("Mode", selection: $coordinator.musicDraft.task) {
                    ForEach(MusicTaskMode.allCases) { mode in Text(mode.label).tag(mode) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("task-music-mode")
                if coordinator.musicDraft.task != .text2music {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                        Text("Source audio").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        audioFileRow(label: "Choose source audio (WAV, FLAC, MP3…)", path: $coordinator.musicDraft.sourcePath, identifier: "task-music-source")
                    }
                }
                if coordinator.musicDraft.task == .cover {
                    LabeledContent("Cover strength (0–1)") {
                        TextField("Model default", text: $coordinator.musicDraft.coverStrength)
                            .textFieldStyle(.roundedBorder).monospacedDigit().frame(width: 120)
                    }.font(WorkbenchTypography.secondary)
                }
                if coordinator.musicDraft.task == .repaint {
                    Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xxs) {
                        GridRow {
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                Text("Repaint start · s").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                TextField("0", text: $coordinator.musicDraft.repaintStart).textFieldStyle(.roundedBorder).monospacedDigit()
                            }
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                Text("Repaint end · s").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                TextField("15", text: $coordinator.musicDraft.repaintEnd).textFieldStyle(.roundedBorder).monospacedDigit()
                            }
                        }
                    }
                }
                if coordinator.musicDraft.task == .complete {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                        Text("Tracks to add").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xxs) {
                            ForEach(MusicCompletionTrack.allCases) { track in
                                let selected = coordinator.musicDraft.selectedTracks.contains(track.rawValue)
                                Button {
                                    if selected { coordinator.musicDraft.selectedTracks.remove(track.rawValue) }
                                    else { coordinator.musicDraft.selectedTracks.insert(track.rawValue) }
                                } label: {
                                    Text(track.label)
                                        .font(WorkbenchTypography.metadata.weight(selected ? .semibold : .regular))
                                        .foregroundStyle(selected ? WorkbenchColor.accent : WorkbenchColor.ink)
                                        .padding(.horizontal, WorkbenchSpacing.xs)
                                        .padding(.vertical, WorkbenchSpacing.xxxs)
                                        .background(selected ? WorkbenchColor.accent.opacity(WorkbenchTint.fill) : WorkbenchColor.well, in: Capsule())
                                        .overlay {
                                            Capsule().strokeBorder(selected ? WorkbenchColor.accent.opacity(WorkbenchTint.stroke) : WorkbenchColor.hairline, lineWidth: 1)
                                        }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            } else {
                Picker("Purpose", selection: $coordinator.musicDraft.purpose) {
                    ForEach(AudioGenerationPurpose.allCases) { purpose in Text(purpose.label).tag(purpose) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("task-audio-purpose")
                if coordinator.musicDraft.purpose != .music {
                    HStack(alignment: .top, spacing: WorkbenchSpacing.xs) {
                        Image(systemName: "flask").foregroundStyle(WorkbenchColor.warning)
                        Text("Experimental: prompts this music model for instrumental \(coordinator.musicDraft.purpose.label.lowercased()). Results may still contain music. For stem isolation, use a dedicated Audio separation model (e.g. SAM-Audio).")
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(WorkbenchSpacing.xs)
                    .background(WorkbenchColor.warning.opacity(WorkbenchTint.fill), in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                }
            }
            TextField(coordinator.musicDraft.purpose == .music ? "Describe style, instruments, mood, and tempo" : "Describe the sound effect or ambience", text: $coordinator.musicDraft.caption, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
                .accessibilityIdentifier("task-music-caption")
            if coordinator.musicDraft.purpose == .music {
                Toggle("Instrumental (no vocals)", isOn: $coordinator.musicDraft.instrumental)
                    .font(WorkbenchTypography.secondary)
                if !coordinator.musicDraft.instrumental {
                    TextField("Lyrics ([verse], [chorus], …)", text: $coordinator.musicDraft.lyrics, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...5)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                GridRow {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text("Duration · s").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        TextField("15", value: $coordinator.musicDraft.duration, format: .number).textFieldStyle(.roundedBorder).monospacedDigit()
                    }
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text("Steps (1–\(aceStep ? "64" : "30"))").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        TextField("30", value: $coordinator.musicDraft.steps, format: .number).textFieldStyle(.roundedBorder).monospacedDigit()
                    }
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text("Seed").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        TextField("42", value: $coordinator.musicDraft.seed, format: .number).textFieldStyle(.roundedBorder).monospacedDigit()
                    }
                }
            }
            DisclosureGroup("Musical structure & reference") {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                        GridRow {
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                Text("BPM (30–300)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                TextField("Auto", text: $coordinator.musicDraft.bpm).textFieldStyle(.roundedBorder).monospacedDigit()
                            }
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                Text("Time signature").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                Picker("Time signature", selection: Binding(get: { coordinator.musicDraft.timeSignature ?? 0 }, set: { coordinator.musicDraft.timeSignature = $0 == 0 ? nil : $0 })) {
                                    Text("Auto").tag(0)
                                    ForEach(MusicTaskDraft.timeSignatures, id: \.self) { ts in Text("\(ts)/4").tag(ts) }
                                }.labelsHidden()
                            }
                        }
                        GridRow {
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                Text("Key").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                TextField("e.g. F# minor", text: $coordinator.musicDraft.key).textFieldStyle(.roundedBorder)
                            }
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                Text("Language").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                TextField("Auto", text: $coordinator.musicDraft.language).textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text("Reference audio (optional)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        audioFileRow(label: "Reference style clip", path: $coordinator.musicDraft.referencePath, identifier: "task-music-reference")
                    }
                }
                .padding(.top, WorkbenchSpacing.xs)
            }
            .font(WorkbenchTypography.label)
            if aceStep {
                DisclosureGroup("ACE-Step tuning") {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                            GridRow {
                                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                    Text("Guidance (0–20)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                    TextField("Default", text: $coordinator.musicDraft.guidance).textFieldStyle(.roundedBorder).monospacedDigit()
                                }
                                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                    Text("Shift (0.1–10)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                    TextField("Default", text: $coordinator.musicDraft.shift).textFieldStyle(.roundedBorder).monospacedDigit()
                                }
                            }
                            GridRow {
                                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                    Text("Planner").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                    Picker("Planner", selection: Binding(get: { coordinator.musicDraft.plannerMode?.rawValue ?? "" }, set: { coordinator.musicDraft.plannerMode = MusicPlannerMode(rawValue: $0) })) {
                                        Text("Default").tag("")
                                        ForEach(MusicPlannerMode.allCases) { mode in Text(mode.label).tag(mode.rawValue) }
                                    }.labelsHidden()
                                }
                                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                    Text("Planner temp (0–2)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                    TextField("Default", text: $coordinator.musicDraft.plannerTemp).textFieldStyle(.roundedBorder).monospacedDigit()
                                }
                            }
                        }
                        Toggle("Keep caption verbatim", isOn: $coordinator.musicDraft.keepCaption).font(WorkbenchTypography.secondary)
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                            Text("LoRA path (optional)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                            TextField("/path/to/adapter", text: $coordinator.musicDraft.loraPath).textFieldStyle(.roundedBorder)
                        }
                    }
                    .padding(.top, WorkbenchSpacing.xs)
                }
                .font(WorkbenchTypography.label)
            }
            if let validationError = coordinator.musicDraft.validationError {
                let untouched = coordinator.musicDraft.caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Text(validationError).font(WorkbenchTypography.secondary)
                    .foregroundStyle(untouched ? WorkbenchColor.muted : WorkbenchColor.failure)
            }
            taskActions(kind: .musicGeneration)
        }
    }

    private var sourceSeparation: some View {
        let sam = isSamAudioModel
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack(spacing: WorkbenchSpacing.xs) {
                SectionTitle(text: "Separate audio")
                Spacer(minLength: WorkbenchSpacing.xs)
                capabilityBadge(
                    icon: "waveform.badge.magnifyingglass",
                    text: sam ? "SAM-Audio · Text & Time Anchors" : "Vocal / Stem Separation"
                )
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                Text("Source audio mix").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                audioFileRow(label: "Choose a WAV, FLAC, or MP3 file", path: $coordinator.sourceSeparationDraft.audioPath, identifier: "task-separate-audio-path")
            }
            Picker("Output", selection: $coordinator.sourceSeparationDraft.part) {
                ForEach(SeparationPart.allCases) { part in Text(part.label).tag(part) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("task-separate-part")
            if sam {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    Text("Sound to isolate").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    TextField("e.g. drums, vocals, barking dog", text: $coordinator.sourceSeparationDraft.prompt)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("task-separate-prompt")
                }
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    HStack {
                        Text("Time anchors (optional, 0–10 s)").font(WorkbenchTypography.label)
                        Spacer()
                        Button("Add anchor", systemImage: "plus") {
                            coordinator.sourceSeparationDraft.anchors.append(SeparationAnchorDraft())
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(coordinator.sourceSeparationDraft.anchors.count >= 64)
                    }
                    if coordinator.sourceSeparationDraft.anchors.isEmpty {
                        Text("Mark positive (+) spans where the target sound is present or negative (−) spans to exclude.")
                            .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    } else {
                        ForEach($coordinator.sourceSeparationDraft.anchors) { $anchor in
                            HStack(spacing: WorkbenchSpacing.xs) {
                                Picker("Sign", selection: $anchor.include) {
                                    Text("+ Include").tag(true)
                                    Text("− Exclude").tag(false)
                                }
                                .labelsHidden()
                                .frame(width: 104)
                                TextField("Start", text: $anchor.start).textFieldStyle(.roundedBorder).monospacedDigit().frame(width: 64)
                                Text("to").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                TextField("End", text: $anchor.end).textFieldStyle(.roundedBorder).monospacedDigit().frame(width: 64)
                                Text("s").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                Spacer()
                                Button {
                                    coordinator.sourceSeparationDraft.anchors.removeAll { $0.id == anchor.id }
                                } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove anchor")
                            }
                        }
                    }
                }
                .padding(WorkbenchSpacing.sm)
                .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
            } else {
                Text("Extracts the primary vocal stem or returns the instrumental remainder without a text prompt.")
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            }
            if !coordinator.sourceSeparationDraft.audioPath.isEmpty,
               let error = coordinator.sourceSeparationDraft.validationError(requiresPrompt: sam) {
                Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            taskActions(kind: .sourceSeparation)
        }
    }

    private var imageSegmentation: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack(spacing: WorkbenchSpacing.xs) {
                SectionTitle(text: "Segment image")
                Spacer(minLength: WorkbenchSpacing.xs)
                capabilityBadge(icon: "square.dashed", text: "SAM Mask")
            }
            HStack(spacing: WorkbenchSpacing.xs) {
                TextField("Choose a PNG, JPEG, or WebP image", text: $coordinator.imageSegmentationDraft.imagePath)
                    .textFieldStyle(.roundedBorder)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("task-segment-image-path")
                Button("Choose…") {
                    pickLocalFile(allowedExtensions: ["png", "jpg", "jpeg", "webp"]) { coordinator.imageSegmentationDraft.imagePath = $0 }
                }
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text("Bounding box (pixels)").font(WorkbenchTypography.label)
                Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                    GridRow {
                        labeledNumber("x1 (left)", text: $coordinator.imageSegmentationDraft.x1)
                        labeledNumber("y1 (top)", text: $coordinator.imageSegmentationDraft.y1)
                    }
                    GridRow {
                        labeledNumber("x2 (right)", text: $coordinator.imageSegmentationDraft.x2)
                        labeledNumber("y2 (bottom)", text: $coordinator.imageSegmentationDraft.y2)
                    }
                }
            }
            .padding(WorkbenchSpacing.sm)
            .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack {
                    Text("Point prompts (optional)").font(WorkbenchTypography.label)
                    Spacer()
                    Button("Add point", systemImage: "plus") {
                        coordinator.imageSegmentationDraft.points.append(SegmentationPointDraft())
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                ForEach($coordinator.imageSegmentationDraft.points) { $pt in
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Picker("Label", selection: $pt.include) {
                            Text("+ Foreground").tag(true)
                            Text("− Background").tag(false)
                        }
                        .labelsHidden()
                        .frame(width: 124)
                        TextField("x", text: $pt.x).textFieldStyle(.roundedBorder).monospacedDigit().frame(width: 72)
                        TextField("y", text: $pt.y).textFieldStyle(.roundedBorder).monospacedDigit().frame(width: 72)
                        Spacer()
                        Button {
                            coordinator.imageSegmentationDraft.points.removeAll { $0.id == pt.id }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove point")
                    }
                }
            }
            labeledNumber("Mask threshold", text: $coordinator.imageSegmentationDraft.maskThreshold)
                .frame(maxWidth: 180)
            if !coordinator.imageSegmentationDraft.imagePath.isEmpty,
               let error = coordinator.imageSegmentationDraft.validationError {
                Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            taskActions(kind: .imageSegmentation)
        }
    }

    private func labeledNumber(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
            Text(title).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            TextField(title, text: text).textFieldStyle(.roundedBorder).monospacedDigit()
        }
    }

    private var embedding: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Embed text")
            Text("Add one text per entry. Results keep this order.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            ForEach($coordinator.embeddingDraft.inputs) { $input in
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    TextField("Text to embed", text: $input.text, axis: .vertical)
                        .lineLimit(2...5)
                        .accessibilityLabel("Text to embed")
                        .accessibilityIdentifier("task-embedding-text-\(coordinator.embeddingDraft.inputs.firstIndex(where: { $0.id == input.id }) ?? 0)")
                    if coordinator.embeddingDraft.inputs.count > 1 {
                        Button("Remove text") { coordinator.embeddingDraft.inputs.removeAll { $0.id == input.id } }
                            .buttonStyle(.borderless)
                    }
                }
            }
            Button("Add text") { coordinator.embeddingDraft.inputs.append(EmbeddingTextDraft()) }
                .disabled(coordinator.embeddingDraft.inputs.count >= 128)
                .accessibilityIdentifier("task-embedding-add-text")
            DisclosureGroup("Advanced options") {
                LabeledContent("Maximum tokens") {
                    TextField("512 · engine default", text: $coordinator.embeddingDraft.maxLength)
                        .accessibilityIdentifier("task-embedding-max-length")
                }
            }
            if coordinator.embeddingDraft.inputs.contains(where: { !$0.text.isEmpty }), let error = coordinator.embeddingDraft.validationError {
                Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            taskActions(kind: .embedding)
        }
    }

    private var meshGeneration: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Generate 3D mesh")
            HStack {
                TextField("Choose an image file", text: $coordinator.meshGenerationDraft.imagePath)
                    .textSelection(.enabled).accessibilityIdentifier("task-mesh-image-path")
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.png, .jpeg] + [UTType(filenameExtension: "webp")].compactMap { $0 }
                    panel.allowsMultipleSelection = false
                    panel.canChooseDirectories = false
                    panel.begin { response in
                        if response == .OK, let url = panel.url { coordinator.meshGenerationDraft.imagePath = url.path }
                    }
                }.accessibilityIdentifier("task-mesh-choose-image")
            }
            Text("The engine retains the input image. Blank settings use the model’s defaults.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            DisclosureGroup("Advanced options") {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                        GridRow { Text("Steps"); TextField("Model default", text: $coordinator.meshGenerationDraft.steps).accessibilityIdentifier("task-mesh-steps") }
                        GridRow { Text("Seed"); TextField("42 · engine default", text: $coordinator.meshGenerationDraft.seed).accessibilityIdentifier("task-mesh-seed") }
                        GridRow { Text("Resolution"); TextField("Model default", text: $coordinator.meshGenerationDraft.resolution).accessibilityIdentifier("task-mesh-resolution") }
                        GridRow { Text("Guidance"); TextField("Model default", text: $coordinator.meshGenerationDraft.guidance).accessibilityIdentifier("task-mesh-guidance") }
                        GridRow { Text("Maximum faces"); TextField("500000 · engine default", text: $coordinator.meshGenerationDraft.maxFaces).accessibilityIdentifier("task-mesh-max-faces") }
                        GridRow { Text("Decimate (1–10)"); TextField("Model default", text: $coordinator.meshGenerationDraft.decimateAggression) }
                    }.font(WorkbenchTypography.secondary)
                    Toggle("Geometry only (skip texture generation)", isOn: $coordinator.meshGenerationDraft.noTexture)
                        .font(WorkbenchTypography.secondary)
                    Divider()
                    Text("Stage overrides (blank = model default)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                        GridRow { Text("Stage"); Text("Steps"); Text("Guidance") }.font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        GridRow { Text("Shape (SS)"); TextField("Default", text: $coordinator.meshGenerationDraft.ssSteps); TextField("Default", text: $coordinator.meshGenerationDraft.ssGuidance) }
                        GridRow { Text("Structure (SLAT)"); TextField("Default", text: $coordinator.meshGenerationDraft.slatSteps); TextField("Default", text: $coordinator.meshGenerationDraft.slatGuidance) }
                        GridRow { Text("Texture"); TextField("Default", text: $coordinator.meshGenerationDraft.texSteps); TextField("Default", text: $coordinator.meshGenerationDraft.texGuidance) }
                    }.font(WorkbenchTypography.secondary)
                }.padding(.top, WorkbenchSpacing.xs)
            }
            MediaReuseControls(settings: $coordinator.meshGenerationDraft.reuse, capabilities: mediaCapabilities,
                               kind: .meshGeneration, modelPaths: [model.item.path])
            if !coordinator.meshGenerationDraft.imagePath.isEmpty, let error = coordinator.meshGenerationDraft.validationError {
                Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            taskActions(kind: .meshGeneration)
        }
    }

    private var transcribe: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Transcribe audio")
            HStack {
                TextField("Choose an audio file", text: $coordinator.transcribeDraft.audioPath)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("task-transcribe-audio-path")
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.wav, .mp3] + [UTType(filenameExtension: "flac")].compactMap { $0 }
                    panel.allowsMultipleSelection = false
                    panel.canChooseDirectories = false
                    panel.begin { response in
                        if response == .OK, let url = panel.url { coordinator.transcribeDraft.audioPath = url.path }
                    }
                }
                .accessibilityIdentifier("task-transcribe-choose-audio")
            }
            Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                GridRow {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text("Language code").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        TextField("Auto", text: $coordinator.transcribeDraft.language)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("task-transcribe-language")
                    }
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text("Context prompt").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        TextField("Vocabulary / names (optional)", text: $coordinator.transcribeDraft.prompt)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
            Toggle("Word-level timestamps", isOn: $coordinator.transcribeDraft.words)
                .font(WorkbenchTypography.secondary)
            DisclosureGroup("Decoding options") {
                Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                    GridRow {
                        labeledNumber("Temperature (0–2)", text: $coordinator.transcribeDraft.temperature)
                        labeledNumber("Delay (ms)", text: $coordinator.transcribeDraft.delayMs)
                        labeledNumber("Frame len (s)", text: $coordinator.transcribeDraft.frameLen)
                    }
                }.padding(.top, WorkbenchSpacing.xs)
            }
            .font(WorkbenchTypography.label)
            Text("The engine keeps a verified copy of the selected audio with the task.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            // An untouched form only disables Start; the message appears once a path is entered.
            if !coordinator.transcribeDraft.audioPath.isEmpty, let error = coordinator.transcribeDraft.validationError {
                Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            taskActions(kind: .transcribe)
        }
    }

    private var speak: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Speak text")
            Picker("Voice mode", selection: $coordinator.speakDraft.mode) {
                ForEach(SpeakVoiceMode.allCases) { mode in Text(mode.label).tag(mode) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("task-speak-mode")
            TextEditor(text: $coordinator.speakDraft.text)
                .scrollContentBackground(.hidden)
                .padding(WorkbenchSpacing.xs)
                .frame(minHeight: 72, maxHeight: 160)
                .background(WorkbenchColor.canvas, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                .overlay {
                    RoundedRectangle(cornerRadius: WorkbenchRadius.control)
                        .strokeBorder(WorkbenchColor.muted.opacity(WorkbenchTint.stroke), lineWidth: 1)
                }
                .accessibilityIdentifier("task-speak-text")
            if coordinator.speakDraft.mode == .standard {
                HStack(spacing: WorkbenchSpacing.xs) {
                    TextField("Voice (optional)", text: $coordinator.speakDraft.voice).textFieldStyle(.roundedBorder)
                    TextField("Speed (0.5–2)", text: $coordinator.speakDraft.speed).textFieldStyle(.roundedBorder).monospacedDigit()
                    TextField("Language code", text: $coordinator.speakDraft.languageCode).textFieldStyle(.roundedBorder)
                }
            } else if coordinator.speakDraft.mode == .clone {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text("Reference voice audio").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    audioFileRow(label: "Choose a clean 5–15 s reference clip", path: $coordinator.speakDraft.refAudioPath, identifier: "task-speak-ref-audio")
                    TextField("Reference transcript (optional, improves fidelity)", text: $coordinator.speakDraft.refText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...3)
                    HStack(spacing: WorkbenchSpacing.xs) {
                        TextField("Speed (0.5–2)", text: $coordinator.speakDraft.speed).textFieldStyle(.roundedBorder).monospacedDigit()
                        TextField("Language code", text: $coordinator.speakDraft.languageCode).textFieldStyle(.roundedBorder)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text("Voice & delivery instructions").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    TextField("e.g. calm, warm narrator speaking slightly slowly", text: $coordinator.speakDraft.instruct, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...4)
                    HStack(spacing: WorkbenchSpacing.xs) {
                        TextField("Speed (0.5–2)", text: $coordinator.speakDraft.speed).textFieldStyle(.roundedBorder).monospacedDigit()
                        TextField("Language code", text: $coordinator.speakDraft.languageCode).textFieldStyle(.roundedBorder)
                    }
                }
            }
            DisclosureGroup("Sampling") {
                Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                    GridRow {
                        labeledNumber("Temperature (0–2)", text: $coordinator.speakDraft.temperature)
                        labeledNumber("Top-p (0–1)", text: $coordinator.speakDraft.topP)
                        labeledNumber("Seed", text: $coordinator.speakDraft.seed)
                    }
                }.padding(.top, WorkbenchSpacing.xs)
            }
            .font(WorkbenchTypography.label)
            if coordinator.speakDraft.hasInput, let error = coordinator.speakDraft.validationError {
                Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            taskActions(kind: .speak)
        }
    }

    private var imageGeneration: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Generate image")
            TextField("Describe the image", text: $coordinator.imageGenerationDraft.prompt, axis: .vertical)
                .lineLimit(3...8)
                .textFieldStyle(.plain)
                .padding(WorkbenchSpacing.sm)
                .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous)
                        .strokeBorder(WorkbenchColor.hairline, lineWidth: WorkbenchSpacing.hairline)
                }
                .accessibilityIdentifier("task-image-generation-prompt")
            Text(coordinator.imageGenerationDraft.settingsSummary)
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                .accessibilityIdentifier("task-image-generation-settings")
            DisclosureGroup("Advanced options") {
                Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                    GridRow {
                        Text("Width")
                        TextField("1024", text: $coordinator.imageGenerationDraft.width)
                            .accessibilityIdentifier("task-image-generation-width")
                    }
                    GridRow {
                        Text("Height")
                        TextField("1024", text: $coordinator.imageGenerationDraft.height)
                            .accessibilityIdentifier("task-image-generation-height")
                    }
                    GridRow {
                        Text("Steps")
                        TextField("40", text: $coordinator.imageGenerationDraft.steps)
                            .accessibilityIdentifier("task-image-generation-steps")
                    }
                    GridRow {
                        Text("Seed")
                        TextField("42", text: $coordinator.imageGenerationDraft.seed)
                            .accessibilityIdentifier("task-image-generation-seed")
                    }
                }.font(WorkbenchTypography.secondary).padding(.top, WorkbenchSpacing.xs)
            }
            if !coordinator.imageGenerationDraft.prompt.isEmpty, let validationError = coordinator.imageGenerationDraft.validationError {
                Text(validationError).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            taskActions(kind: .imageGeneration)
        }
    }

    private var imageUnderstanding: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Understand image")
            HStack {
                TextField("Choose an image file", text: $coordinator.imageUnderstandingDraft.imagePath)
                    .textSelection(.enabled).accessibilityIdentifier("task-image-understanding-path")
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.png, .jpeg] + [UTType(filenameExtension: "webp")].compactMap { $0 }
                    panel.allowsMultipleSelection = false
                    panel.canChooseDirectories = false
                    panel.begin { response in
                        if response == .OK, let url = panel.url { coordinator.imageUnderstandingDraft.imagePath = url.path }
                    }
                }
                .accessibilityIdentifier("task-image-understanding-choose")
            }
            TextField("Ask a question about the image", text: $coordinator.imageUnderstandingDraft.prompt, axis: .vertical)
                .lineLimit(2...4).accessibilityIdentifier("task-image-understanding-prompt")
            DisclosureGroup("Advanced options") {
                HStack {
                    TextField("Max tokens · planner default", text: $coordinator.imageUnderstandingDraft.maxTokens)
                    TextField("Temperature · planner default", text: $coordinator.imageUnderstandingDraft.temperature)
                    TextField("Max pixels · planner default", text: $coordinator.imageUnderstandingDraft.maxPixels)
                }
            }
            if let validationError = coordinator.imageUnderstandingDraft.validationError {
                Text(validationError).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            Text("The engine keeps a verified copy of the selected image with the task.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            taskActions(kind: .imageUnderstanding)
        }
    }

    private var understanding: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            Picker("Understand", selection: $understandingMode) {
                ForEach(UnderstandingMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("task-understanding-mode")
            .onChange(of: understandingMode) { _, mode in
                coordinator.stopPlayback()
                if mode == .video { videoPreviewLoadRevision = UUID() }
            }
            if understandingMode == .image { imageUnderstanding }
            else { videoUnderstanding }
        }
    }

    private var videoUnderstanding: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Understand video")
            HStack {
                TextField("Choose a video file", text: $coordinator.videoUnderstandingDraft.videoPath)
                    .textSelection(.enabled).accessibilityIdentifier("task-video-understanding-path")
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.mpeg4Movie, .movie]
                    panel.allowsMultipleSelection = false
                    panel.canChooseDirectories = false
                    panel.begin { response in
                        if response == .OK, let url = panel.url { coordinator.videoUnderstandingDraft.videoPath = url.path }
                    }
                }
                .accessibilityIdentifier("task-video-understanding-choose")
            }
            TextField("Ask a question about the video", text: $coordinator.videoUnderstandingDraft.prompt, axis: .vertical)
                .lineLimit(2...4).accessibilityIdentifier("task-video-understanding-prompt")
            DisclosureGroup("Advanced options") {
                HStack {
                    TextField("FPS · planner default", text: $coordinator.videoUnderstandingDraft.fps)
                        .accessibilityIdentifier("task-video-understanding-fps")
                    TextField("Temperature · planner default", text: $coordinator.videoUnderstandingDraft.temperature)
                        .accessibilityIdentifier("task-video-understanding-temperature")
                    TextField("Max tokens · planner default", text: $coordinator.videoUnderstandingDraft.maxTokens)
                        .accessibilityIdentifier("task-video-understanding-max-tokens")
                    TextField("Max pixels · planner default", text: $coordinator.videoUnderstandingDraft.maxPixels)
                        .accessibilityIdentifier("task-video-understanding-max-pixels")
                }
            }
            if let error = coordinator.videoUnderstandingDraft.validationError {
                Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            Text("The engine keeps a verified copy of the selected video with the task.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            taskActions(kind: .videoUnderstanding)
        }
    }

    private var videoGeneration: some View {
        let hasImage = !coordinator.videoGenerationDraft.imagePath.isEmpty
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Generate video")
            TextField("Describe the video", text: $coordinator.videoGenerationDraft.prompt, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5).accessibilityIdentifier("task-video-generation-prompt")
            DisclosureGroup("Conditioning inputs (image & audio)", isExpanded: $showVideoConditioning) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text("First-frame image (optional)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        HStack(spacing: WorkbenchSpacing.xs) {
                            TextField("Image-to-video conditioning image", text: $coordinator.videoGenerationDraft.imagePath)
                                .textFieldStyle(.roundedBorder)
                            Button("Choose…") {
                                pickLocalFile(allowedExtensions: ["png", "jpg", "jpeg", "webp"]) { coordinator.videoGenerationDraft.imagePath = $0 }
                            }
                            if hasImage {
                                Button("Clear") { coordinator.videoGenerationDraft.imagePath = "" }.buttonStyle(.borderless).controlSize(.small)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text("Audio track (optional)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        audioFileRow(label: "Conditioning audio clip", path: $coordinator.videoGenerationDraft.audioPath, identifier: "task-video-audio-path")
                    }
                    if !coordinator.videoGenerationDraft.audioPath.isEmpty {
                        labeledNumber("Audio start · s", text: $coordinator.videoGenerationDraft.audioStart)
                            .frame(maxWidth: 160)
                    }
                }.padding(.top, WorkbenchSpacing.xs)
            }
            .font(WorkbenchTypography.label)
            DisclosureGroup("Video settings") {
                HStack(spacing: WorkbenchSpacing.sm) {
                    TextField("Width · planner default", text: $coordinator.videoGenerationDraft.width)
                        .accessibilityIdentifier("task-video-generation-width")
                    TextField("Height · planner default", text: $coordinator.videoGenerationDraft.height)
                        .accessibilityIdentifier("task-video-generation-height")
                    TextField("Frames · planner default", text: $coordinator.videoGenerationDraft.frames)
                        .accessibilityIdentifier("task-video-generation-frames")
                }
                HStack(spacing: WorkbenchSpacing.sm) {
                    TextField("FPS · planner default", text: $coordinator.videoGenerationDraft.fps)
                        .accessibilityIdentifier("task-video-generation-fps")
                    TextField("Steps · planner default", text: $coordinator.videoGenerationDraft.steps)
                        .accessibilityIdentifier("task-video-generation-steps")
                    TextField("Seed · planner default", text: $coordinator.videoGenerationDraft.seed)
                        .accessibilityIdentifier("task-video-generation-seed")
                }
            }
            MediaReuseControls(settings: $coordinator.videoGenerationDraft.reuse, capabilities: mediaCapabilities,
                               kind: .videoGeneration, modelPaths: [model.item.path])
            if let error = coordinator.videoGenerationDraft.validationError {
                Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            taskActions(kind: .videoGeneration)
        }
        .onAppear {
            if hasImage || !coordinator.videoGenerationDraft.audioPath.isEmpty { showVideoConditioning = true }
        }
        .onChange(of: coordinator.videoGenerationDraft.imagePath) { _, path in
            if !path.isEmpty { showVideoConditioning = true }
        }
        .onChange(of: coordinator.videoGenerationDraft.audioPath) { _, path in
            if !path.isEmpty { showVideoConditioning = true }
        }
    }

    private func taskActions(kind: TaskKind) -> some View {
        let adaptive = kind == .meshGeneration ? coordinator.meshGenerationDraft.reuse.adaptive : kind == .videoGeneration && coordinator.videoGenerationDraft.reuse.adaptive
        let modelPath = Quarantine.resolve(model.item.path)
        let submission = coordinator.activity.submission
        let isSubmissionSource = submission?.kind == kind && submission.map { Quarantine.resolve($0.modelPath) } == modelPath
        let submittingHere = coordinator.busy && (!coordinator.tracksLocalActivity || isSubmissionSource)
        let records = coordinator.tracksLocalActivity ? coordinator.activity.records : [coordinator.selectedTask].compactMap { $0 }
        let active = records.first { $0.state.isActive && $0.kind == kind && Quarantine.resolve($0.modelPath) == modelPath }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            if let error = coordinator.error { InlineMessage(kind: .warning, text: error) }
            if coordinator.recoveringActiveTasks {
                Text("Checking for active one-off jobs…").font(WorkbenchTypography.secondary)
            } else if let active {
                Text(active.cancelRequested ? "Cancelling…" : active.state == .starting ? "Starting…" : "Running…")
                    .font(WorkbenchTypography.secondary)
            } else if coordinator.hasActiveLocalTask {
                Text("A one-off job is running. View it in Activity.").font(WorkbenchTypography.secondary)
            }
            if coordinator.needsEngineSetup, let onEngineSetup {
                Button("Open Health…", action: onEngineSetup)
                    .accessibilityIdentifier("task-engine-setup")
            }
            HStack {
                Button(submittingHere ? "Preparing…" : adaptive ? "Review job" : "Start") { Task { await coordinator.start(kind: kind, model: model) } }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(
                        !coordinator.canStart
                            || (kind == .sourceSeparation
                                ? coordinator.sourceSeparationDraft.validationError(requiresPrompt: isSamAudioModel) != nil
                                : !coordinator.isDraftValid(for: kind))
                            || (adaptive && !mediaCapabilities.allowsAdaptive(kind: kind, paths: [model.item.path]))
                    )
                    .accessibilityIdentifier("task-start")
                if let task = active {
                    Button("Cancel") { Task { await coordinator.cancel(id: task.id) } }.accessibilityIdentifier("task-cancel")
                        .disabled(task.cancelRequested)
                    Button("Refresh") { Task { await coordinator.refresh(id: task.id) } }.accessibilityIdentifier("task-refresh")
                } else if submittingHere {
                    Button("Cancel") { coordinator.requestCancelDuringStart() }.accessibilityIdentifier("task-cancel")
                        .disabled(coordinator.cancellationPending)
                }
                if coordinator.startOutcomeUnknown {
                    Button("Refresh Recent tasks") { Task { await coordinator.refreshRecent() } }.accessibilityIdentifier("task-status")
                }
            }
            if isSubmissionSource, let id = coordinator.reviewableUncertainSubmissionID {
                Button("Allow another submission…") { submissionReviewID = id }
                    .accessibilityIdentifier("task-resolve-local-submission")
            }
        }
    }
}

struct RecentTaskList: View {
    @ObservedObject var coordinator: InferenceTaskCoordinator
    var filterModel: LibraryModel?
    var filterModelPath: String? = nil
    var reuseModel: LibraryModel?
    var videoPreviewReloadRevision: UUID?
    var videoPreviewEnabled: Bool
    private let resultTaskID: String?
    @ObservedObject private var audio: AudioClipPlayer
    @State private var exportError: String?
    @State private var resultJSONExpanded = false
    @State private var finishedReadingResult = false

    private var visibleTasks: [TaskRecord] {
        if let filterModelPath { return coordinator.recent.filter { Quarantine.resolve($0.modelPath) == Quarantine.resolve(filterModelPath) } }
        return Self.visibleTasks(in: coordinator.recent, for: filterModel)
    }

    private var visibleSelectedTask: TaskRecord? {
        if let resultTaskID {
            return coordinator.selectedTask.flatMap { $0.id == resultTaskID ? $0 : nil }
        }
        return Self.visibleSelectedTask(coordinator.selectedTask, in: visibleTasks)
    }

    init(coordinator: InferenceTaskCoordinator, filterModel: LibraryModel? = nil, reuseModel: LibraryModel? = nil, filterModelPath: String? = nil,
         videoPreviewReloadRevision: UUID? = nil, videoPreviewEnabled: Bool = true, resultTaskID: String? = nil) {
        self.coordinator = coordinator
        self.filterModel = filterModel
        self.filterModelPath = filterModelPath
        self.reuseModel = reuseModel
        self.videoPreviewReloadRevision = videoPreviewReloadRevision
        self.videoPreviewEnabled = videoPreviewEnabled
        self.resultTaskID = resultTaskID
        _audio = ObservedObject(wrappedValue: coordinator.audio)
    }

    static func visibleTasks(in tasks: [TaskRecord], for model: LibraryModel?) -> [TaskRecord] {
        guard let model else { return tasks }
        return tasks.filter { Quarantine.resolve($0.modelPath) == Quarantine.resolve(model.item.path) }
    }

    static func visibleSelectedTask(_ task: TaskRecord?, in visibleTasks: [TaskRecord]) -> TaskRecord? {
        guard let task, visibleTasks.contains(where: { $0.id == task.id }) else { return nil }
        return task
    }

    @ViewBuilder
    private var history: some View {
        HStack {
            SectionTitle(text: "Recent tasks")
            Spacer(minLength: WorkbenchSpacing.xs)
            Button("Refresh") { Task { await coordinator.refreshRecent() } }
        }
        if let error = coordinator.historyError {
            retryMessage("Could not refresh task history. \(error)", id: "task-read-error") {
                Task { await coordinator.refreshRecent() }
            }
        }
        if visibleTasks.isEmpty {
            Text("No recent inference tasks.").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
        }
        if coordinator.hasMoreRecent {
            Text("History is limited to the most recent tasks.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
        }
        ForEach(visibleTasks, id: \.id) { task in
            let isSelected = coordinator.selectedTask?.id == task.id
            HStack {
                Button {
                    Task { await coordinator.selectTask(id: task.id) }
                } label: {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        HStack(spacing: WorkbenchSpacing.xs) {
                            Text("\(task.kind.title) · \(taskStatusTitle(task))")
                            if let dateText = formattedTimestamp(task.createdAt) {
                                Text(dateText)
                                    .font(WorkbenchTypography.metadata)
                                    .foregroundStyle(WorkbenchColor.muted)
                            }
                        }
                        Text(URL(fileURLWithPath: task.modelPath).lastPathComponent).font(WorkbenchTypography.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, WorkbenchSpacing.xxs)
                    .padding(.horizontal, WorkbenchSpacing.xs)
                    .background(isSelected ? WorkbenchColor.accent.opacity(.fill) : Color.clear,
                                in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("task-history-row-\(task.id)")
                if task.kind.modelTaskType != nil {
                    let reason = reuseUnavailableReason(task)
                    Button("Reuse") { if let reuseModel, reason == nil { Task { await coordinator.reuse(id: task.id, for: reuseModel) } } }
                        .disabled(reason != nil)
                        .help(reason ?? "Fill the task form from this recorded request")
                        .accessibilityHint(reason ?? "Fills the task form without starting a new task")
                        .accessibilityIdentifier("task-reuse")
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            if resultTaskID == nil { history }
            if let error = exportError { Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure) }
            if let resultTaskID, coordinator.selectedResult?.task.id != resultTaskID, !finishedReadingResult {
                ProgressView("Opening result…")
            } else if let resultTaskID, visibleSelectedTask == nil {
                retryMessage("Could not open this inference result.", id: "task-result-error") {
                    Task { await readResult(id: resultTaskID) }
                }
            }
            if let task = visibleSelectedTask {
                if resultTaskID == nil { Divider() }
                Text("\(task.kind.title) · \(taskStatusTitle(task))").font(WorkbenchTypography.value)
                    .accessibilityIdentifier("task-status")
                if let error = coordinator.selectedStatusError {
                    retryMessage("Could not read the latest status. Showing the last recorded state. \(error)", id: "task-status-error") {
                        Task { await coordinator.refresh(id: task.id) }
                    }
                }
                if let error = coordinator.resultReadError {
                    retryMessage("Could not read the result. \(error)", id: "task-result-error") {
                        Task { await coordinator.inspect(id: task.id) }
                    }
                }
                if let taskError = task.error { InlineMessage(kind: .warning, text: "\(taskError.message) · \(taskError.remediation)") }
                if task.executionUnresolved { InlineMessage(kind: .warning, text: "The engine could not verify whether the task process exited.") }
                if task.kind == .classification,
                   let raw = coordinator.verifiedResult?.json {
                    ClassificationTaskAnswerSummary(projection: TaskResultProjection(raw: raw))
                }
                if (task.kind == .classification || task.kind == .musicGeneration),
                   task.state == .succeeded, !task.cancelRequested, !task.executionUnresolved,
                   coordinator.selectedStatusError == nil, coordinator.resultReadError == nil,
                   coordinator.selectedResult?.task.id == task.id {
                    TaskRecipePanel(task: task, coordinator: coordinator).id(task.id)
                }
                if task.kind == .embedding, let result = coordinator.embeddingResult {
                    SectionTitle(text: "Text embeddings")
                    Text("\(result.count) vectors · \(result.dimensions) dimensions")
                        .font(WorkbenchTypography.tabular).accessibilityIdentifier("task-embedding-result")
                    Text("Vector order matches the submitted texts. Pooling and normalization come from the model.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    Button("Export vectors…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "task-\(task.id)-embeddings.json"
                        panel.allowedContentTypes = [.json]
                        panel.begin { response in
                            guard response == .OK, let url = panel.url else { return }
                            Task {
                                do { try await coordinator.export(id: task.id, to: url); exportError = nil }
                                catch { exportError = AppHost.render(error) }
                            }
                        }
                    }.accessibilityIdentifier("task-export-embeddings")
                }
                if task.kind == .meshGeneration, let output = coordinator.verifiedOutput {
                    MediaReuseResultView(requested: coordinator.selectedRequest.map { $0.parameters["denoiser_cache"]?.stringValue ?? "off" },
                                         allowance: coordinator.selectedRequest?.parameters["cache_memory_mib"]?.integerValue,
                                         raw: coordinator.verifiedResult?.json?.objectValue?["denoiser_cache"],
                                         seconds: coordinator.verifiedResult?.json?.objectValue?["seconds"]?.numberValue)
                    SectionTitle(text: "Generated 3D mesh")
                    if let input = coordinator.verifiedInput {
                        DisclosureGroup("Input image") {
                            TaskImagePreview(artifact: input, label: "Verified mesh input image")
                                .accessibilityIdentifier("task-mesh-input")
                        }
                    }
                    if let mesh = output.mesh {
                        ComparisonMeshPreview(url: output.url, verifiedMesh: mesh, scrollsPage: true)
                            .frame(minHeight: 220, idealHeight: 320, maxHeight: 420)
                            .accessibilityIdentifier("task-mesh-output")
                        Text("Drag to rotate and pinch to zoom.")
                            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    } else {
                        Text("This mesh exceeds the 100 MB preview limit. Export the verified GLB to inspect it in a 3D app.")
                            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    }
                    Text("Verified GLB · \(Self.formattedBytes(output.reference.bytes)) · \(output.reference.sha256.prefix(12))")
                        .font(WorkbenchTypography.secondary).textSelection(.enabled)
                        .help(output.reference.sha256)
                    Button("Export GLB…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "task-\(task.id)-output.glb"
                        panel.allowedContentTypes = [UTType(filenameExtension: "glb") ?? .data]
                        panel.begin { response in
                            guard response == .OK, let url = panel.url else { return }
                            Task {
                                do { try await coordinator.exportMesh(id: task.id, to: url); exportError = nil }
                                catch { exportError = AppHost.render(error) }
                            }
                        }
                    }.accessibilityIdentifier("task-export-mesh")
                }
                if task.kind == .transcribe {
                    if let transcript = coordinator.verifiedResult?.json?.objectValue?["text"]?.stringValue {
                        SectionTitle(text: "Transcript")
                        Text(transcript).font(WorkbenchTypography.value).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("task-transcript")
                    }
                    if let input = coordinator.verifiedInput {
                        Text("Verified input audio · \(Self.formattedBytes(input.reference.bytes)) · \(input.reference.sha256.prefix(12))")
                            .font(WorkbenchTypography.secondary).textSelection(.enabled)
                            .help(input.reference.sha256)
                    }
                }
                if task.kind == .imageUnderstanding {
                    if let input = coordinator.verifiedInput {
                        Text("Verified input image · \(Self.formattedBytes(input.reference.bytes)) · \(input.reference.sha256.prefix(12))")
                            .font(WorkbenchTypography.secondary).textSelection(.enabled)
                            .help(input.reference.sha256)
                        TaskImagePreview(artifact: input, label: "Verified input image")
                            .accessibilityIdentifier("task-image-input")
                    }
                    if let answer = coordinator.verifiedResult?.json?.objectValue?["text"]?.stringValue {
                        SectionTitle(text: "Image response")
                        Text(answer).font(WorkbenchTypography.value).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("task-image-understanding-result")
                    }
                }
                if task.kind == .imageGeneration || task.kind == .imageSegmentation, let output = coordinator.verifiedOutput {
                    if task.kind == .imageSegmentation, let input = coordinator.verifiedInput {
                        DisclosureGroup("Input image") {
                            TaskImagePreview(artifact: input, label: "Input image")
                        }
                    }
                    SectionTitle(text: task.kind == .imageSegmentation ? "Segmentation mask" : "Generated image")
                    TaskImagePreview(artifact: output, label: "Generated image")
                        .accessibilityIdentifier("task-image-output")
                    Text("Verified PNG · \(Self.formattedBytes(output.reference.bytes)) · \(output.reference.sha256.prefix(12))")
                        .font(WorkbenchTypography.secondary).textSelection(.enabled)
                        .help(output.reference.sha256)
                    Button("Export PNG…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "task-\(task.id)-output.png"
                        panel.allowedContentTypes = [.png]
                        panel.begin { response in
                            guard response == .OK, let url = panel.url else { return }
                            Task {
                                do { try await coordinator.exportImage(id: task.id, to: url); exportError = nil }
                                catch { exportError = AppHost.render(error) }
                            }
                        }
                    }
                    .accessibilityIdentifier("task-export-image")
                }
                if task.kind == .videoUnderstanding {
                    if let input = coordinator.verifiedInput {
                        TaskVideoPreview(artifact: input, player: coordinator.video,
                                         reloadRevision: videoPreviewReloadRevision, isEnabled: videoPreviewEnabled)
                            .accessibilityIdentifier("task-video-input")
                    }
                    if let answer = coordinator.verifiedResult?.json?.objectValue?["text"]?.stringValue {
                        SectionTitle(text: "Video response")
                        Text(answer).font(WorkbenchTypography.value).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("task-video-understanding-result")
                    }
                }
                if task.kind == .videoGeneration, let output = coordinator.verifiedOutput {
                    MediaReuseResultView(requested: coordinator.selectedRequest.map { $0.parameters["denoiser_cache"]?.stringValue ?? "off" },
                                         allowance: coordinator.selectedRequest?.parameters["cache_memory_mib"]?.integerValue,
                                         raw: coordinator.verifiedResult?.json?.objectValue?["denoiser_cache"],
                                         seconds: coordinator.verifiedResult?.json?.objectValue?["seconds"]?.numberValue)
                    SectionTitle(text: "Generated video")
                    TaskVideoPreview(artifact: output, player: coordinator.video)
                        .accessibilityIdentifier("task-video-output")
                    Button("Export MP4…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "task-\(task.id)-output.mp4"
                        panel.allowedContentTypes = [.mpeg4Movie]
                        panel.begin { response in
                            guard response == .OK, let url = panel.url else { return }
                            Task {
                                do { try await coordinator.exportVideo(id: task.id, to: url); exportError = nil }
                                catch { exportError = AppHost.render(error) }
                            }
                        }
                    }
                    .accessibilityIdentifier("task-export-video")
                }
                if let output = coordinator.verifiedOutput, task.kind == .speak || task.kind == .musicGeneration || task.kind == .sourceSeparation {
                    HStack {
                        Button(audio.activeURL == output.url && audio.isPlaying ? "Pause" : "Play WAV") { audio.toggle(output.url) }
                            .accessibilityIdentifier(audio.isPlaying ? "task-audio-pause" : "task-audio-play")
                        Button("Export WAV…") {
                            let panel = NSSavePanel()
                            panel.nameFieldStringValue = "task-\(task.id)-output.wav"
                            panel.begin { response in
                                guard response == .OK, let url = panel.url else { return }
                                Task {
                                    do { try await coordinator.exportAudio(id: task.id, to: url); exportError = nil }
                                    catch { exportError = AppHost.render(error) }
                                }
                            }
                        }
                        .accessibilityIdentifier("task-export-audio")
                        if audio.activeURL == output.url {
                            Slider(value: Binding(get: { audio.position }, set: { audio.seek(to: $0) }), in: 0...max(audio.duration, 0.01))
                        }
                    }
                    Text("Verified WAV · \(Self.formattedBytes(output.reference.bytes)) · \(output.reference.sha256.prefix(12))")
                        .font(WorkbenchTypography.secondary).textSelection(.enabled)
                        .help(output.reference.sha256)
                }
                DisclosureGroup("Details & verification") { taskDetails(task) }
                if resultTaskID == nil || coordinator.selectedResult != nil {
                    resultJSON(task)
                }
            }
        }
        .task(id: resultTaskID) {
            guard let resultTaskID else { return }
            await readResult(id: resultTaskID)
        }
        .onChange(of: coordinator.selectedTask?.id) { _, _ in
            audio.stop()
            coordinator.video.stop()
            resultJSONExpanded = false
        }
        .onDisappear { audio.stop(); coordinator.video.stop() }
    }

    @ViewBuilder
    private func taskDetails(_ task: TaskRecord) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            Text("Task ID: \(task.id)").font(WorkbenchTypography.secondary).textSelection(.enabled)
            Text("Recorded model: \((task.modelPath as NSString).abbreviatingWithTildeInPath)").font(WorkbenchTypography.secondary).textSelection(.enabled)
            Text("Engine \(task.identity.engineVersion ?? "unknown") · \(task.identity.backend ?? "backend unknown") \(task.identity.backendVersion ?? "") · Python \(task.identity.pythonVersion ?? "unknown")")
                .font(WorkbenchTypography.secondary).textSelection(.enabled)
            if let inputs = task.inputArtifacts {
                Text("Conditioning inputs: \(inputs.summary)").font(WorkbenchTypography.secondary).textSelection(.enabled)
                    .accessibilityIdentifier("task-conditioning-inputs")
            }
        }
    }

    private static func formattedBytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    private func formattedTimestamp(_ iso: String) -> String? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = parser.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
        return date?.formatted(date: .omitted, time: .shortened)
    }

    private func resultJSON(_ task: TaskRecord) -> some View {
        DisclosureGroup("Result JSON", isExpanded: $resultJSONExpanded) {
            if task.kind == .meshGeneration || task.kind == .videoGeneration {
                Button("Export request…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "task-\(task.id)-request.json"
                    panel.allowedContentTypes = [.json]
                    panel.begin { response in
                        guard response == .OK, let url = panel.url else { return }
                        Task {
                            do { try await coordinator.exportRequest(id: task.id, to: url); exportError = nil }
                            catch { exportError = AppHost.render(error) }
                        }
                    }
                }.accessibilityIdentifier("task-export-request")
            }
            if let raw = coordinator.verifiedResult?.json {
                Text(raw.prettyJSON).font(WorkbenchTypography.value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            } else if coordinator.selectedResult != nil {
                Text("The verified result is too large for inline preview to render.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            Button("Export result…") {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "task-\(task.id)-result.json"
                panel.begin { response in
                    guard response == .OK, let url = panel.url else { return }
                    Task {
                        do { try await coordinator.export(id: task.id, to: url); exportError = nil }
                        catch { exportError = AppHost.render(error) }
                    }
                }
            }
        }
        .font(WorkbenchTypography.value)
    }

    private func readResult(id: String) async {
        finishedReadingResult = false
        if coordinator.selectedResult?.task.id != id { await coordinator.inspect(id: id) }
        finishedReadingResult = true
    }

    private func taskStatusTitle(_ task: TaskRecord) -> String {
        task.state.isActive && task.cancelRequested ? "Cancelling" : task.state.wireValue.capitalized
    }

    private func retryMessage(_ message: String, id: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            Text(message).fixedSize(horizontal: false, vertical: true)
            Button("Retry", action: action)
        }
        .font(WorkbenchTypography.secondary)
        .foregroundStyle(WorkbenchColor.failure)
        .accessibilityIdentifier(id)
    }

    private func reuseUnavailableReason(_ task: TaskRecord) -> String? {
        guard let model = reuseModel else { return "Select the matching Ready model in Library to reuse this request." }
        guard model.readiness == .ready else { return "Reuse requires a Ready model." }
        guard Quarantine.resolve(model.item.path) == Quarantine.resolve(task.modelPath) else { return "Select the model recorded for this task." }
        guard model.item.task?.type == task.kind.modelTaskType else { return "The selected model does not support this task type." }
        guard task.inputArtifacts == nil else { return "Reuse is unavailable for tasks with conditioning inputs." }
        return nil
    }
}

private struct TaskVideoPreview: View {
    let artifact: VerifiedTaskArtifact
    @ObservedObject var player: VideoComparisonPlayer
    var reloadRevision: UUID? = nil
    var isEnabled = true
    @Environment(\.isRouteActive) private var isRouteActive

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            if let avPlayer = player.players.first {
                SharedVideoPane(player: avPlayer)
                    .frame(minHeight: 180, idealHeight: 280, maxHeight: 360)
                    .clipShape(RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous))
                    .accessibilityLabel("Verified task video")
            } else if player.isLoading {
                ProgressView("Loading video…").frame(maxWidth: .infinity, minHeight: 160)
            } else if let failure = player.failure {
                InlineMessage(kind: .warning, text: failure)
            }
            HStack(spacing: WorkbenchSpacing.sm) {
                Button(player.isPlaying ? "Pause" : "Play") { Task { await player.toggle() } }
                    .disabled(player.players.isEmpty || player.isLoading || player.failure != nil)
                    .accessibilityIdentifier(player.isPlaying ? "task-video-pause" : "task-video-play")
                Slider(value: Binding(get: { player.position }, set: { value in Task { await player.seek(to: value) } }),
                       in: 0...max(player.duration, 0.001))
                    .disabled(player.players.isEmpty || player.isLoading)
                    .accessibilityLabel("Task video position")
                Text(String(format: "%.1f / %.1f s", player.position, player.duration))
                    .font(WorkbenchTypography.secondaryTabular)
            }
            Text("Verified MP4 · \(artifact.reference.bytes) bytes · \(artifact.reference.sha256)")
                .font(WorkbenchTypography.secondary).textSelection(.enabled)
        }
        .task(id: "\(artifact.url.absoluteString):\(reloadRevision?.uuidString ?? ""):\(isEnabled)") {
            guard isEnabled else { return }
            await player.load([artifact.url], preservingPosition: false)
        }
        .onChange(of: isRouteActive) { _, active in if !active { player.stop() } }
        .onDisappear { player.stop() }
    }
}

private struct ClassificationTaskAnswerSummary: View {
    let projection: TaskResultProjection

    var body: some View {
        if !projection.answers.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                SectionTitle(text: "Classification answers")
                ForEach(projection.answers.keys.sorted(), id: \.self) { name in
                    if let answer = projection.answers[name] {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                            HStack(spacing: WorkbenchSpacing.xs) {
                                Text(name)
                                    .font(WorkbenchTypography.value)
                                    .foregroundStyle(WorkbenchColor.ink)
                                if let type = answer.type {
                                    Text(typeLabel(type))
                                        .font(WorkbenchTypography.metadata.weight(.medium))
                                        .foregroundStyle(WorkbenchColor.muted)
                                        .padding(.horizontal, WorkbenchSpacing.xs)
                                        .padding(.vertical, WorkbenchSpacing.xxxs)
                                        .background(WorkbenchColor.surface, in: Capsule())
                                }
                                Spacer(minLength: WorkbenchSpacing.xs)
                                if let badge = primaryAnswer(answer) {
                                    Text(badge)
                                        .font(WorkbenchTypography.metadata.weight(.semibold))
                                        .foregroundStyle(WorkbenchColor.accent)
                                        .padding(.horizontal, WorkbenchSpacing.xs)
                                        .padding(.vertical, WorkbenchSpacing.xxxs)
                                        .background(WorkbenchColor.accent.opacity(WorkbenchTint.fill), in: Capsule())
                                        .overlay { Capsule().strokeBorder(WorkbenchColor.accent.opacity(WorkbenchTint.stroke), lineWidth: 1) }
                                }
                            }
                            if let confidence = answer.confidence {
                                probabilityRow(label: "Confidence", value: confidence, tint: WorkbenchColor.accent)
                            }
                            if let activityProbability = answer.activityProbability {
                                probabilityRow(label: "Activity probability", value: activityProbability, tint: WorkbenchColor.success)
                            }
                            if let probabilities = answer.probabilities, !probabilities.isEmpty {
                                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                                    Text("Probabilities")
                                        .font(WorkbenchTypography.metadata)
                                        .foregroundStyle(WorkbenchColor.muted)
                                    ForEach(sortedProbabilities(probabilities), id: \.label) { entry in
                                        probabilityRow(
                                            label: entry.label,
                                            value: entry.value,
                                            tint: entry.label == answer.choice ? WorkbenchColor.accent : WorkbenchColor.muted
                                        )
                                    }
                                }
                                .padding(.top, WorkbenchSpacing.xxxs)
                            }
                            if let legend = answer.legend, !legend.isEmpty {
                                ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xxs) {
                                    ForEach(legend.keys.sorted(), id: \.self) { key in
                                        let desc = legend[key].map(formatLegendValue) ?? ""
                                        Text(desc.isEmpty ? key : "\(key): \(desc)")
                                            .font(WorkbenchTypography.metadata)
                                            .foregroundStyle(WorkbenchColor.muted)
                                            .padding(.horizontal, WorkbenchSpacing.xs)
                                            .padding(.vertical, WorkbenchSpacing.xxxs)
                                            .background(WorkbenchColor.surface, in: Capsule())
                                            .overlay { Capsule().strokeBorder(WorkbenchColor.hairline, lineWidth: 1) }
                                    }
                                }
                            }
                        }
                        .textSelection(.enabled)
                        .padding(WorkbenchSpacing.sm)
                        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                        .overlay {
                            RoundedRectangle(cornerRadius: WorkbenchRadius.control)
                                .strokeBorder(WorkbenchColor.hairline, lineWidth: 1)
                        }
                    }
                }
            }
        }
    }

    private func typeLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "noul": return "True / False"
        default: return raw.capitalized
        }
    }

    private func primaryAnswer(_ answer: TaskAnswerProjection) -> String? {
        if let choice = answer.choice { return choice }
        if let score = answer.score { return "Score \(score.formatted())" }
        if let noul = answer.noul { return noul >= 0.5 ? "True (\(percentText(noul)))" : "False (\(percentText(1 - noul)))" }
        return nil
    }

    private func sortedProbabilities(_ map: [String: JSONValue]) -> [(label: String, value: Double)] {
        map.compactMap { key, val in
            guard let num = val.numberValue, num.isFinite else { return nil }
            return (label: key, value: min(max(num, 0), 1))
        }.sorted { ($0.value, $1.label) > ($1.value, $0.label) }
    }

    private func percentText(_ value: Double) -> String {
        let scaled = value <= 1.0 && value >= 0.0 ? value * 100 : value
        return String(format: "%.1f%%", scaled)
    }

    private func formatLegendValue(_ value: JSONValue) -> String {
        switch value {
        case .string(let text): return text
        case .number(let num): return num.formatted()
        case .bool(let flag): return flag ? "true" : "false"
        case .null: return ""
        case .array(let items): return "\(items.count) items"
        case .object(let fields): return "\(fields.count) fields"
        }
    }

    private func probabilityRow(label: String, value: Double, tint: Color) -> some View {
        let clamped = min(max(value, 0), 1)
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
            HStack {
                Text(label)
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: WorkbenchSpacing.xs)
                Text(percentText(clamped))
                    .font(WorkbenchTypography.secondaryTabular)
                    .foregroundStyle(tint == WorkbenchColor.muted ? WorkbenchColor.muted : WorkbenchColor.ink)
            }
            GeometryReader { bar in
                ZStack(alignment: .leading) {
                    Capsule().fill(WorkbenchColor.surface)
                    Capsule().fill(tint).frame(width: max(2, bar.size.width * clamped))
                }
            }
            .frame(height: 5)
        }
    }
}

private struct TaskImagePreview: View {
    let artifact: VerifiedTaskArtifact
    let label: String
    @State private var image: NSImage?
    @State private var loaded = false
    @State private var viewport = ImageInspectionViewport()
    @State private var dragOrigin: ImageInspectionViewport?

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(spacing: WorkbenchSpacing.xs) {
                Button { viewport.setZoom(viewport.zoom - 0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(viewport.zoom == 1).accessibilityLabel("Zoom out")
                Slider(value: Binding(get: { viewport.zoom }, set: { viewport.setZoom($0) }), in: 1...8)
                    .frame(maxWidth: 200).accessibilityLabel("Image zoom")
                Button { viewport.setZoom(viewport.zoom + 0.5) } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(viewport.zoom == 8).accessibilityLabel("Zoom in")
                Text(String(format: "%.0f%%", viewport.zoom * 100)).font(WorkbenchTypography.secondaryTabular)
                Button("Reset") { viewport.reset() }
                Spacer()
                Text("Drag or use arrow keys to pan").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            .controlSize(.small)
            GeometryReader { geometry in
                ZStack {
                    WorkbenchColor.surface
                    if let image {
                        let fit = viewport.fittedSize(image: image.size, canvas: geometry.size)
                        let offset = viewport.offset(image: image.size, canvas: geometry.size)
                        Image(nsImage: image).resizable()
                            .frame(width: fit.width * viewport.zoom, height: fit.height * viewport.zoom)
                            .offset(offset)
                    } else if loaded {
                        Text("Image unavailable").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    } else { ProgressView() }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped().contentShape(Rectangle())
                .gesture(DragGesture().onChanged { value in
                    guard let image else { return }
                    if dragOrigin == nil { dragOrigin = viewport }
                    var next = dragOrigin ?? viewport
                    next.pan(by: value.translation, image: image.size, canvas: geometry.size)
                    viewport = next
                }.onEnded { _ in dragOrigin = nil })
                .focusable()
                .onMoveCommand { direction in
                    guard let image else { return }
                    let step: CGFloat = 40
                    let translation: CGSize
                    switch direction {
                    case .left: translation = CGSize(width: step, height: 0)
                    case .right: translation = CGSize(width: -step, height: 0)
                    case .up: translation = CGSize(width: 0, height: step)
                    case .down: translation = CGSize(width: 0, height: -step)
                    @unknown default: return
                    }
                    viewport.pan(by: translation, image: image.size, canvas: geometry.size)
                }
                .accessibilityLabel(label)
                .accessibilityValue(String(format: "%.0f percent zoom", viewport.zoom * 100))
            }
            .frame(minHeight: 180, idealHeight: 320, maxHeight: 420)
            .clipShape(RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous))
        }
        .task(id: artifact.url) {
            image = nil
            loaded = false
            viewport.reset()
            image = await MediaImageLoader.load(artifact.url)
            loaded = true
        }
    }
}

private extension JSONValue {
    var prettyJSON: String {
        guard let data = try? JSONEncoder().encode(self),
              let object = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: pretty, encoding: .utf8) else { return "Result payload could not be rendered." }
        return text
    }
}

private extension TaskKind {
    var title: String {
        switch self {
        case .classification: "Classification"
        case .embedding: "Embedding"
        case .meshGeneration: "3D generation"
        case .musicGeneration: "Music generation"
        case .sourceSeparation: "Audio separation"
        case .transcribe: "Transcription"
        case .speak: "Speech"
        case .imageGeneration: "Image generation"
        case .imageSegmentation: "Image segmentation"
        case .imageUnderstanding: "Image understanding"
        case .videoUnderstanding: "Video understanding"
        case .videoGeneration: "Video generation"
        case .unsupported(let name): name
        }
    }
}
