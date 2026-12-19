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
                if coordinator.musicDraft.purpose == .music {
                    ImportRecipeButton(coordinator: coordinator, kind: .musicGeneration, path: model.item.path)
                        .id(model.item.path)
                }
            } else if model.item.task?.type == .speechToText {
                transcribe
            } else if model.item.task?.type == .textToSpeech {
                speak
            } else if model.item.task?.type == .imageGeneration {
                imageGeneration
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

    private var music: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Generate audio")
            Picker("Purpose", selection: $coordinator.musicDraft.purpose) {
                ForEach(AudioGenerationPurpose.allCases) { purpose in Text(purpose.label).tag(purpose) }
            }.accessibilityIdentifier("task-audio-purpose")
            if coordinator.musicDraft.purpose != .music {
                Text("Experimental: uses this music model with an instrumental prompt. It may still produce music.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            TextField("Describe the audio", text: $coordinator.musicDraft.caption, axis: .vertical)
                .lineLimit(2...5).accessibilityIdentifier("task-music-caption")
            if coordinator.musicDraft.purpose == .music {
                TextField("Lyrics (leave blank for instrumental)", text: $coordinator.musicDraft.lyrics, axis: .vertical).lineLimit(2...5)
            }
            let durationField = VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text("Duration · s").font(WorkbenchTypography.metadata)
                TextField("Duration (seconds)", value: $coordinator.musicDraft.duration, format: .number)
            }
            let stepsField = VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text("Steps").font(WorkbenchTypography.metadata)
                TextField("Steps", value: $coordinator.musicDraft.steps, format: .number)
            }
            let seedField = VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text("Seed").font(WorkbenchTypography.metadata)
                TextField("Seed", value: $coordinator.musicDraft.seed, format: .number)
            }
            Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.sm) {
                GridRow { durationField; stepsField }
                GridRow { seedField.gridCellColumns(2) }
            }
            if let validationError = coordinator.musicDraft.validationError {
                // Neutral until the user has typed something; Start stays blocked either way.
                let untouched = coordinator.musicDraft.caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Text(validationError).font(WorkbenchTypography.secondary)
                    .foregroundStyle(untouched ? WorkbenchColor.muted : WorkbenchColor.failure)
            }
            taskActions(kind: .musicGeneration)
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
                Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
                    GridRow { Text("Steps"); TextField("Model default", text: $coordinator.meshGenerationDraft.steps).accessibilityIdentifier("task-mesh-steps") }
                    GridRow { Text("Seed"); TextField("42 · engine default", text: $coordinator.meshGenerationDraft.seed).accessibilityIdentifier("task-mesh-seed") }
                    GridRow { Text("Resolution"); TextField("Model default", text: $coordinator.meshGenerationDraft.resolution).accessibilityIdentifier("task-mesh-resolution") }
                    GridRow { Text("Guidance"); TextField("Model default", text: $coordinator.meshGenerationDraft.guidance).accessibilityIdentifier("task-mesh-guidance") }
                    GridRow { Text("Maximum faces"); TextField("500000 · engine default", text: $coordinator.meshGenerationDraft.maxFaces).accessibilityIdentifier("task-mesh-max-faces") }
                }.font(WorkbenchTypography.secondary).padding(.top, WorkbenchSpacing.xs)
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
            TextField("Language code (optional)", text: $coordinator.transcribeDraft.language)
                .accessibilityIdentifier("task-transcribe-language")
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
            TextEditor(text: $coordinator.speakDraft.text)
                .frame(minHeight: 72, maxHeight: 160)
                .accessibilityIdentifier("task-speak-text")
            HStack {
                TextField("Voice (optional)", text: $coordinator.speakDraft.voice)
                TextField("Speed (optional)", text: $coordinator.speakDraft.speed)
                TextField("Language code (optional)", text: $coordinator.speakDraft.languageCode)
            }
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
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            SectionTitle(text: "Generate video")
            TextField("Describe the video", text: $coordinator.videoGenerationDraft.prompt, axis: .vertical)
                .lineLimit(2...5).accessibilityIdentifier("task-video-generation-prompt")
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
                    .disabled(!coordinator.canStart || !coordinator.isDraftValid(for: kind) || (adaptive && !mediaCapabilities.allowsAdaptive(kind: kind, paths: [model.item.path])))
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
                if task.kind == .imageGeneration, let output = coordinator.verifiedOutput {
                    SectionTitle(text: "Generated image")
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
                if let output = coordinator.verifiedOutput, task.kind == .speak || task.kind == .musicGeneration {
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
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                SectionTitle(text: "Classification answers")
                ForEach(projection.answers.keys.sorted(), id: \.self) { name in
                    if let answer = projection.answers[name] {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                            Text(name).font(WorkbenchTypography.value)
                            if let type = answer.type { Text("Type: \(type)") }
                            if let choice = answer.choice { Text("Choice: \(choice)") }
                            if let score = answer.score { Text("Score: \(score.formatted())") }
                            if let noul = answer.noul { Text("True/false value: \(noul.formatted())") }
                            if let legend = answer.legend { Text("Legend: \(JSONValue.object(legend).prettyJSON)") }
                            if let probabilities = answer.probabilities { Text("Probabilities: \(JSONValue.object(probabilities).prettyJSON)") }
                            if let confidence = answer.confidence { Text("Confidence: \(confidence.formatted())") }
                            if let activityProbability = answer.activityProbability { Text("Activity probability: \(activityProbability.formatted())") }
                        }
                        .font(WorkbenchTypography.secondary)
                        .textSelection(.enabled)
                        .padding(WorkbenchSpacing.sm)
                        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                    }
                }
            }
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
        case .transcribe: "Transcription"
        case .speak: "Speech"
        case .imageGeneration: "Image generation"
        case .imageUnderstanding: "Image understanding"
        case .videoUnderstanding: "Video understanding"
        case .videoGeneration: "Video generation"
        case .unsupported(let name): name
        }
    }
}
