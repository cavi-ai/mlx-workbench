import Foundation

/// Result returned by `mlx-agent convert generate` for measured image comparisons.
struct GenerationResult: Codable, Equatable, Sendable {
    let path: String
    let width: Int
    let height: Int
    let steps: Int
    let seed: Int
    let seconds: Double?
    let loadSeconds: Double?
    let pixelStd: Double?

    enum CodingKeys: String, CodingKey {
        case path, width, height, steps, seed, seconds
        case loadSeconds = "load_seconds"
        case pixelStd = "pixel_std"
    }
}

/// Settings for the existing comparison-run image generation entry point.
struct ImageRequest: Equatable, Sendable {
    var prompt: String
    var size: Int = 1024
    var steps: Int = 40
    var seed: Int = 42

    static let sizes = [512, 768, 1024]
}

// MARK: - Comparison models
//
// Measured Comparisons (premium spec 03): replay a prompt set against a set
// of ready MLX variants on an ephemeral server (ServeProbe) and record
// measured tok/s + TTFT per prompt. Results persist, feed the
// RecommendationEngine as real local evidence, and back keep/quarantine
// decisions with numbers instead of vibes.

// MARK: Prompt sets

/// Generation settings preserved with image, video and music prompt snapshots.
struct MediaParameters: Codable, Equatable, Sendable {
    /// Square edge for image generation.
    var size: Int?
    /// Video generation frame size; takes precedence over `size`.
    var width: Int?
    var height: Int?
    var steps: Int?
    var seed: Int?
    var frames: Int?
    var fps: Int?
    var meshResolution: Int?
    /// Maximum requested music duration; the output reports its measured duration.
    var durationSeconds: Double?
    var lyrics: String?
    var denoiserCache: String?
    var cacheMemoryMiB: Int?

    init(size: Int? = nil, width: Int? = nil, height: Int? = nil, steps: Int? = nil, seed: Int? = nil, frames: Int? = nil, fps: Int? = nil, meshResolution: Int? = nil, durationSeconds: Double? = nil, lyrics: String? = nil, denoiserCache: String? = nil, cacheMemoryMiB: Int? = nil) {
        self.size = size
        self.width = width
        self.height = height
        self.steps = steps
        self.seed = seed
        self.frames = frames
        self.fps = fps
        self.meshResolution = meshResolution
        self.durationSeconds = durationSeconds
        self.lyrics = lyrics
        self.denoiserCache = denoiserCache; self.cacheMemoryMiB = cacheMemoryMiB
    }
}

enum ComparisonPromptMoveDirection { case up, down }

struct PromptEntry: Codable, Equatable, Identifiable, Sendable {
    let id: String
    /// Chat: the prompt. Vision and video understanding: the question.
    /// Speech to text: the reference sentence the audio says (scored by word
    /// error rate). Text to speech: the sentence to speak. Image and video
    /// generation: the prompt.
    var text: String
    var maxTokens: Int
    /// When set, the probe offers this tool and records what the model calls.
    var tool: PromptToolSpec?
    /// The kind of input file this prompt carries; nil for text-only prompts.
    var inputKind: ComparisonMediaKind?
    /// Absolute path of a user-picked input file.
    var inputPath: String?
    /// Id of a built-in input generated at run time into the run's folder.
    var builtinInput: String?
    /// Words an answer must all contain (case-insensitive) to count as correct.
    var expectedKeywords: [String]?
    var media: MediaParameters?
    /// Display-only source filename; never used to resolve a file or build argv.
    var inputName: String?
    /// Classification: typed questions about the state in `text`, with expected answers.
    var decisionQuestions: [DecisionQuestion]?

    var inputDisplayName: String? {
        if let name = Self.readableInputName(inputName) { return name }
        guard let inputPath, inputPath.hasPrefix("/") else { return nil }
        return Self.readableInputName(URL(fileURLWithPath: inputPath).lastPathComponent)
    }

    static func readableInputName(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value != ".", value != "..", value.unicodeScalars.count <= 255,
              !value.contains("/"), !value.contains("\\"),
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
        return value
    }

    init(
        id: String,
        text: String,
        maxTokens: Int = 256,
        tool: PromptToolSpec? = nil,
        inputKind: ComparisonMediaKind? = nil,
        inputPath: String? = nil,
        builtinInput: String? = nil,
        expectedKeywords: [String]? = nil,
        media: MediaParameters? = nil,
        inputName: String? = nil,
        decisionQuestions: [DecisionQuestion]? = nil
    ) {
        self.id = id
        self.text = text
        self.maxTokens = maxTokens
        self.tool = tool
        self.inputKind = inputKind
        self.inputPath = inputPath
        self.builtinInput = builtinInput
        self.expectedKeywords = expectedKeywords
        self.media = media
        self.inputName = inputName
        self.decisionQuestions = decisionQuestions
    }

    fileprivate func duplicated() -> Self {
        Self(id: UUID().uuidString, text: text, maxTokens: maxTokens, tool: tool,
            inputKind: inputKind, inputPath: inputPath, builtinInput: builtinInput,
            expectedKeywords: expectedKeywords, media: media, inputName: inputName,
            decisionQuestions: decisionQuestions)
    }
}

enum PromptSetOrigin: String, Codable, Sendable {
    case builtin
    case userCreated
}

struct PromptSet: Codable, Equatable, Identifiable, Sendable {
    /// Stable slug for builtin sets, UUID string for user-created sets.
    let id: String
    var name: String
    var useCase: UseCase?
    var prompts: [PromptEntry]
    var origin: PromptSetOrigin
    /// The comparison mode this set is for; nil decodes as chat.
    var mode: ComparisonMode? = nil
    /// App-owned input copies, separate from the disposable comparison output cache.
    var inputStorageID: UUID? = nil

    var effectiveMode: ComparisonMode { mode ?? .chat }
}

enum PromptSetNameValidation {
    static func error(for name: String) -> String? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || title.unicodeScalars.contains(where: { $0.value < 32 })
            ? "Enter a prompt set name without control characters." : nil
    }
}

/// Tracks raw rename edits separately from normalized persistence eligibility.
struct PromptSetRenameDraft {
    let original: PromptSet
    var name: String
    init(set: PromptSet) { original = set; name = set.name }
    var normalizedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasChanges: Bool { name != original.name }
    var validationError: String? { PromptSetNameValidation.error(for: name) }
    var canRename: Bool { hasChanges && validationError == nil && normalizedName != original.name }
}

/// In-memory cancellation baseline, independent of validation and Save eligibility.
/// Successful reuse copies can retain their current raw values without changing the setup.
struct ComparisonPromptDraftCheckpoint<Prompt: Equatable> {
    private var retainedName: String
    private var retainedPrompts: [Prompt]

    init(name: String = "", prompts: [Prompt]) {
        retainedName = name; retainedPrompts = prompts
    }
    func hasChanges(name: String = "", prompts: [Prompt]) -> Bool {
        name != retainedName || prompts != retainedPrompts
    }
    mutating func retain(name: String = "", prompts: [Prompt]) {
        retainedName = name; retainedPrompts = prompts
    }
}

/// One value-only editor for every comparison mode: a new set, a copy, a saved
/// user set, or a completed run's recorded inputs (`ComparisonRunSetup`). Copies
/// preserve fields the mode does not edit (including tool schemas and
/// metadata the editor does not show). Opening, editing and validating never write state or generate output.
struct PromptSetDraft: Identifiable {
    struct InvalidDraft: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Prompt: Identifiable, Equatable {
        private var original: PromptEntry
        private let initialMedia: MediaParameters?
        private let savedInput: Bool
        var id: String { original.id }
        /// The prompt, question, reference sentence or music caption.
        var text: String
        var inputPath: String
        var keywords: String
        var maxTokens: String
        var size: String
        var width: String
        var height: String
        var frames: String
        var fps: String
        var steps: String
        var seed: String
        var meshResolution: String
        var lyrics: String
        var duration: String
        var reuse: MediaReuseSettings
        /// Classification: the typed questions and expected answers; `text` is the state.
        var questions: [DecisionQuestion]
        var toolName: String? { original.tool?.name }
        var hasInputChanges: Bool { inputPath != (original.inputPath ?? "") }
        mutating func revertInput() { inputPath = original.inputPath ?? "" }
        var builtinInput: String? { inputPath == (original.inputPath ?? "") ? original.builtinInput : nil }
        var usesSavedInput: Bool { savedInput && inputPath == (original.inputPath ?? "") }
        var inputDisplayName: String? {
            if inputPath == (original.inputPath ?? "") { return original.inputDisplayName }
            guard !inputPath.isEmpty else { return nil }
            return PromptEntry.readableInputName(URL(fileURLWithPath: inputPath).lastPathComponent)
        }
        var inputPreviewURL: URL? {
            guard !inputPath.isEmpty, !inputFileUnavailable else { return nil }
            return URL(fileURLWithPath: inputPath)
        }
        var inputFileUnavailable: Bool {
            guard !inputPath.isEmpty else { return usesSavedInput }
            return invalidInputPath || !ComparisonOutputStore.isReadableRegularFile(URL(fileURLWithPath: inputPath))
        }
        private var invalidInputPath: Bool {
            inputPath.isEmpty || !inputPath.hasPrefix("/")
                || inputPath.unicodeScalars.contains(where: { $0.value < 32 })
        }

        init(_ entry: PromptEntry, mode: ComparisonMode, savedInput: Bool = false) {
            original = entry
            self.savedInput = savedInput
            // Recorded music settings stay blank when absent; blank means the engine default.
            initialMedia = entry.media ?? (mode == .musicGeneration ? nil : PromptSetDraft.defaultParameters(for: mode))
            text = entry.text; inputPath = entry.inputPath ?? ""
            keywords = entry.expectedKeywords?.joined(separator: ", ") ?? ""
            maxTokens = String(entry.maxTokens)
            size = initialMedia?.size.map(String.init) ?? ""
            width = (initialMedia?.width ?? initialMedia?.size).map(String.init) ?? ""
            height = (initialMedia?.height ?? initialMedia?.size).map(String.init) ?? ""
            frames = initialMedia?.frames.map(String.init) ?? ""
            fps = initialMedia?.fps.map(String.init) ?? ""
            steps = initialMedia?.steps.map(String.init) ?? ""
            seed = initialMedia?.seed.map(String.init) ?? ""
            meshResolution = initialMedia?.meshResolution.map(String.init) ?? ""
            lyrics = initialMedia?.lyrics ?? ""
            duration = initialMedia?.durationSeconds.map { String($0) } ?? ""
            reuse = MediaReuseSettings(adaptive: initialMedia?.denoiserCache == "adaptive", memoryMiB: initialMedia?.cacheMemoryMiB.map(String.init) ?? "256")
            questions = entry.decisionQuestions ?? []
        }

        fileprivate func duplicated() -> Self {
            var copy = self
            copy.original = original.duplicated()
            return copy
        }

        /// Value-only feedback for view evaluation; availability is authoritative
        /// only when saving/applying, where the same validator checks the file.
        func validationError(for mode: ComparisonMode) -> String? {
            do {
                _ = mode == .musicGeneration ? try musicEntry() : try validatedEntry(for: mode, checkInputAvailability: false)
                return nil
            } catch { return error.localizedDescription }
        }

        func entry(for mode: ComparisonMode) throws -> PromptEntry {
            mode == .musicGeneration ? try musicEntry() : try validatedEntry(for: mode, checkInputAvailability: true)
        }

        private func musicEntry() throws -> PromptEntry {
            typealias Rules = InferenceSettings.Music
            try Rules.caption.check(text)
            let lyricsValue: String? = lyrics.isEmpty ? nil : lyrics
            if lyrics.isEmpty, original.media?.lyrics == "" {
                throw InvalidDraft(message: "Recorded lyrics are empty. Enter lyrics or [instrumental] before using this setup.")
            }
            try Rules.lyrics.check(lyricsValue ?? "[instrumental]")
            let durationValue = try Rules.duration.value(duration)
            let stepsValue = try Rules.steps.value(steps)
            let seedValue = try InferenceSettings.seed.value(seed)
            var copy = original
            copy.text = text
            // Preserve optional fields exactly when untouched, including a nil
            // media object and any fields this editor does not manage.
            if lyrics != (original.media?.lyrics ?? "") || duration != (original.media?.durationSeconds.map { String($0) } ?? "")
                || steps != (original.media?.steps.map { String($0) } ?? "") || seed != (original.media?.seed.map { String($0) } ?? "") {
                var media = original.media ?? MediaParameters()
                media.lyrics = lyricsValue
                media.durationSeconds = durationValue
                media.steps = stepsValue
                media.seed = seedValue
                copy.media = media
            }
            return copy
        }

        private static let chatTokenLimit = IntegerSetting(title: "Token limit", range: 1...Int.max)

        private func validatedEntry(for mode: ComparisonMode, checkInputAvailability: Bool) throws -> PromptEntry {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (mode == .speechToText || mode == .meshGeneration || !trimmed.isEmpty),
                  !text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\t" }) else {
                throw InvalidDraft(message: "Enter plain text for this prompt.")
            }
            let limit: Int? = switch mode {
            case .vision, .videoUnderstanding: InferenceSettings.Understanding.prompt.limit
            case .imageGeneration: InferenceSettings.ImageGeneration.prompt.limit
            case .videoGeneration: InferenceSettings.VideoGeneration.prompt.limit
            case .textToSpeech: InferenceSettings.Speech.text.limit
            default: nil
            }
            if let limit, text.unicodeScalars.count > limit {
                throw InvalidDraft(message: "Text must be at most \(limit) characters for \(mode.title.lowercased()).")
            }
            var copy = original
            copy.text = text
            if let kind = mode.inputKind {
                if inputPath.isEmpty, builtinInput != nil {
                    // Preserve a recorded built-in fixture without materializing it.
                } else {
                    guard !invalidInputPath, !(checkInputAvailability && inputFileUnavailable) else {
                        throw InvalidDraft(message: "Choose a readable \(kind.rawValue) file. The recorded file may have moved.")
                    }
                }
                copy.inputKind = kind
                if inputPath != (original.inputPath ?? "") {
                    copy.inputPath = inputPath.isEmpty ? nil : inputPath
                    copy.builtinInput = nil
                    copy.inputName = nil
                }
            }
            if mode == .chat || mode == .vision || mode == .videoUnderstanding {
                let tokens = mode == .chat ? Self.chatTokenLimit : InferenceSettings.Understanding.maxTokens
                copy.maxTokens = try tokens.value(maxTokens) ?? 256
            }
            if mode == .vision || mode == .videoUnderstanding,
               keywords != (original.expectedKeywords?.joined(separator: ", ") ?? "") {
                guard !keywords.unicodeScalars.contains(where: { $0.value < 32 }) else {
                    throw InvalidDraft(message: "Expected words must not contain control characters.")
                }
                let words = keywords.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                copy.expectedKeywords = words.isEmpty ? nil : words
            }
            if mode == .imageGeneration || mode == .videoGeneration {
                typealias ImageRules = InferenceSettings.ImageGeneration
                typealias VideoRules = InferenceSettings.VideoGeneration
                var parameters = initialMedia ?? MediaParameters()
                let stepValue = try (mode == .imageGeneration ? ImageRules.steps : VideoRules.steps).value(steps)
                let seedValue = try InferenceSettings.seed.value(seed)
                if steps != (initialMedia?.steps.map(String.init) ?? "") { parameters.steps = stepValue }
                if seed != (initialMedia?.seed.map(String.init) ?? "") { parameters.seed = seedValue }
                if mode == .imageGeneration {
                    let side = try ImageRules.size.value(size)
                    if size != (initialMedia?.size.map(String.init) ?? "") { parameters.size = side }
                } else {
                    let w = try VideoRules.width.value(width), h = try VideoRules.height.value(height)
                    let frameValue = try VideoRules.frames.value(frames), fpsValue = try VideoRules.fps.value(fps)
                    let dimensionsChanged = width != ((initialMedia?.width ?? initialMedia?.size).map(String.init) ?? "")
                        || height != ((initialMedia?.height ?? initialMedia?.size).map(String.init) ?? "")
                    if dimensionsChanged {
                        parameters.width = w; parameters.height = h; parameters.size = nil
                    }
                    if frames != (initialMedia?.frames.map(String.init) ?? "") { parameters.frames = frameValue }
                    if fps != (initialMedia?.fps.map(String.init) ?? "") { parameters.fps = fpsValue }
                }
                if parameters != (initialMedia ?? MediaParameters()) { copy.media = parameters }
            }
            if mode == .meshGeneration {
                var parameters = initialMedia ?? MediaParameters()
                let stepValue = try IntegerSetting(title: "Steps", range: 1...100).value(steps)
                let seedValue = try InferenceSettings.seed.value(seed)
                let resolutionValue = try IntegerSetting(title: "Resolution", range: 32...1536).value(meshResolution)
                if let resolutionValue, ![32, 64, 128, 256, 512, 1024, 1536].contains(resolutionValue) {
                    throw InvalidDraft(message: "Mesh resolution must be 32, 64, 128, 256, 512, 1024 or 1536.")
                }
                if steps != (initialMedia?.steps.map(String.init) ?? "") { parameters.steps = stepValue }
                if seed != (initialMedia?.seed.map(String.init) ?? "") { parameters.seed = seedValue }
                if meshResolution != (initialMedia?.meshResolution.map(String.init) ?? "") { parameters.meshResolution = resolutionValue }
                if parameters != (initialMedia ?? MediaParameters()) { copy.media = parameters }
            }
            if mode == .classification {
                if let error = DecisionQuestion.validationError(questions) { throw InvalidDraft(message: error) }
                copy.decisionQuestions = questions
            }
            if mode == .videoGeneration || mode == .meshGeneration {
                let originalReuse = MediaReuseSettings(adaptive: initialMedia?.denoiserCache == "adaptive", memoryMiB: initialMedia?.cacheMemoryMiB.map(String.init) ?? "256")
                if let mode = initialMedia?.denoiserCache, !["off", "adaptive"].contains(mode), reuse == originalReuse {
                    throw InvalidDraft(message: "The recorded reuse mode is unsupported. Replace this prompt before using the setup.")
                }
                if reuse != originalReuse {
                    var parameters = copy.media ?? initialMedia ?? MediaParameters()
                    let values = try reuse.parameters
                    parameters.denoiserCache = values["denoiser_cache"]?.stringValue
                    parameters.cacheMemoryMiB = values["cache_memory_mib"]?.integerValue
                    copy.media = parameters
                } else if reuse.adaptive { _ = try reuse.parameters }
                if let parameters = copy.media { _ = try parameters.reuseParameters }
            }
            return copy
        }
    }

    let original: PromptSet?
    private let newID = UUID().uuidString
    private let copiedUseCase: UseCase?
    var id: String { original?.id ?? newID }
    let mode: ComparisonMode
    var name: String
    var prompts: [Prompt]

    init(mode: ComparisonMode, useCase: UseCase? = nil) {
        original = nil; self.mode = mode; name = ""
        copiedUseCase = useCase
        prompts = [Self.newPrompt(mode: mode)]
    }

    /// A saved, user-created set in any mode; its snapshot detects stale saves.
    init(set: PromptSet) throws {
        guard set.origin == .userCreated, Self.identityError(set.prompts.map(\.id)) == nil else {
            throw InvalidDraft(message: "Select a saved prompt set with valid prompt identities.")
        }
        original = set; mode = set.effectiveMode; name = set.name
        copiedUseCase = set.useCase
        prompts = set.prompts.map { Prompt($0, mode: set.effectiveMode) }
    }

    init(copying set: PromptSet) throws {
        self.init(mode: set.effectiveMode, useCase: set.useCase)
        guard Self.identityError(set.prompts.map(\.id)) == nil else {
            throw InvalidDraft(message: "Select a prompt set with valid prompt identities to copy.")
        }
        name = "\(set.name) copy"
        prompts = set.prompts.map { Prompt($0, mode: set.effectiveMode) }
    }

    private static func defaultParameters(for mode: ComparisonMode) -> MediaParameters? {
        switch mode {
        case .imageGeneration: MediaParameters(size: 512, steps: 20, seed: 42)
        case .videoGeneration: ComparisonMediaFixtures.videoGenerationParameters
        case .meshGeneration: MediaParameters(seed: 42)
        case .musicGeneration: MediaParameters(steps: 30, seed: 42, durationSeconds: 15, lyrics: "[instrumental]")
        default: nil
        }
    }

    /// Prompts need at least one entry and unique, nonempty identities.
    static func identityError(_ ids: [String]) -> String? {
        ids.isEmpty || ids.contains(where: \.isEmpty) || Set(ids).count != ids.count
            ? "At least one prompt with a unique identity is required." : nil
    }

    private static func newPrompt(mode: ComparisonMode) -> Prompt {
        Prompt(PromptEntry(id: UUID().uuidString, text: "", inputKind: mode.inputKind,
            media: defaultParameters(for: mode),
            decisionQuestions: mode == .classification
                ? [DecisionQuestion(name: "label", kind: .choice, instructions: "", options: [.init(label: ""), .init(label: "")])] : nil),
            mode: mode)
    }

    mutating func addPrompt() { prompts.append(Self.newPrompt(mode: mode)) }
    typealias MoveDirection = ComparisonPromptMoveDirection
    mutating func duplicatePrompt(id: String) {
        guard let index = prompts.firstIndex(where: { $0.id == id }) else { return }
        prompts.insert(prompts[index].duplicated(), at: index + 1)
    }
    mutating func movePrompt(id: String, direction: MoveDirection) {
        guard let index = prompts.firstIndex(where: { $0.id == id }) else { return }
        let target = index + (direction == .up ? -1 : 1)
        guard prompts.indices.contains(target) else { return }
        prompts.swapAt(index, target)
    }
    mutating func removePrompt(id: String) {
        guard prompts.count > 1 else { return }
        prompts.removeAll { $0.id == id }
    }

    var hasChanges: Bool {
        guard let original else { return true }
        return name != original.name || prompts != original.prompts.map { Prompt($0, mode: mode) }
    }

    mutating func revertChanges() {
        guard let original else { return }
        name = original.name
        prompts = original.prompts.map { Prompt($0, mode: mode) }
    }

    var nameValidationError: String? { PromptSetNameValidation.error(for: name) }

    var identityValidationError: String? { Self.identityError(prompts.map(\.id)) }

    private var metadataValidationError: String? { nameValidationError ?? identityValidationError }

    var validationError: String? {
        if let error = metadataValidationError { return error }
        for (index, prompt) in prompts.enumerated() {
            if let error = prompt.validationError(for: mode) { return "Prompt \(index + 1): \(error)" }
        }
        return nil
    }

    func promptSet() throws -> PromptSet {
        if let error = metadataValidationError { throw InvalidDraft(message: error) }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = try prompts.enumerated().map { index, prompt in
            do { return try prompt.entry(for: mode) }
            catch { throw InvalidDraft(message: "Prompt \(index + 1): \(error.localizedDescription)") }
        }
        var set = original ?? PromptSet(id: id, name: title, useCase: copiedUseCase, prompts: [], origin: .userCreated, mode: mode)
        set.name = title; set.prompts = entries
        return set
    }
}

/// Recorded inputs prepared for a new run. Model paths are
/// retained for review; signatures, results and reviews are never carried forward.
struct ComparisonRunSetup: Identifiable {
    let id: UUID
    let sourceName: String
    let modelPaths: [String]
    let strataOptions: [String: StrataComparisonOptions]?
    let laneConfigurations: [ComparisonLaneConfiguration]?
    private let useCase: UseCase?
    var draft: PromptSetDraft

    init(run: ComparisonRun, outputStore: ComparisonOutputStore? = nil, recovering: Bool = false) throws {
        let recoverable = recovering && run.state != .running
        guard run.state == .completed || recoverable, let entries = run.promptEntries, !entries.isEmpty else {
            throw PromptSetDraft.InvalidDraft(message: "This run has no recorded setup to reuse.")
        }
        guard !run.variants.isEmpty, run.variants.count <= 4,
              !run.variants.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  || $0.unicodeScalars.contains(where: { $0.value < 32 }) }),
              run.hasValidLaneIdentities,
              run.effectiveMode != .musicGeneration || Set(run.variants).count == run.variants.count,
              PromptSetDraft.identityError(entries.map(\.id)) == nil else {
            throw PromptSetDraft.InvalidDraft(message: "This recorded setup contains invalid model or prompt selections.")
        }
        id = run.id; sourceName = run.promptSetName; modelPaths = run.variants; useCase = run.useCase
        strataOptions = run.strataOptions
        laneConfigurations = run.laneConfigurations
        draft = PromptSetDraft(mode: run.effectiveMode, useCase: run.useCase)
        draft.name = "\(sourceName) · reused"
        draft.prompts = entries.map { entry in
            guard run.effectiveMode.inputKind != nil, let artifacts = run.inputArtifacts else {
                return PromptSetDraft.Prompt(entry, mode: run.effectiveMode)
            }
            var copy = entry
            copy.inputName = entry.inputDisplayName
            copy.inputPath = artifacts[entry.id].flatMap {
                outputStore?.readableInputArtifactURL(runID: run.id, artifact: $0)?.path
            }
            // A missing saved input must require a replacement, never regenerate
            // a fixture or substitute the current original file.
            if copy.inputPath == nil { copy.builtinInput = nil }
            return PromptSetDraft.Prompt(copy, mode: run.effectiveMode, savedInput: true)
        }
    }

    /// Saving creates an independent identity and leaves the temporary draft intact.
    func savedDraft(named name: String) -> PromptSetDraft {
        var copy = PromptSetDraft(mode: draft.mode, useCase: useCase)
        copy.name = name; copy.prompts = draft.prompts
        return copy
    }
}


/// Small built-in starter sets per use case. Versioned content: changing a
/// prompt's text changes its id's meaning, so edits bump the entry id suffix.
enum BuiltinPromptSets {
    static let all: [PromptSet] = [coding, generalChat, reasoning, toolCalling]

    static let coding = PromptSet(
        id: "builtin-coding",
        name: "Coding basics",
        useCase: .coding,
        prompts: [
            PromptEntry(
                id: "coding-func",
                text: "Write a Python function `def fib(n)` that returns the nth Fibonacci number. Respond with code only."
            ),
            PromptEntry(
                id: "coding-explain",
                text: "Explain in two sentences what a Python context manager does and when to use one."
            ),
            PromptEntry(
                id: "coding-fix",
                text: "This Swift code fails to compile: `let x: Int = \"5\"`. Give the corrected line and a one-sentence reason."
            ),
        ],
        origin: .builtin
    )

    static let generalChat = PromptSet(
        id: "builtin-general-chat",
        name: "General chat",
        useCase: .generalChat,
        prompts: [
            PromptEntry(
                id: "chat-summary",
                text: "Summarize in one sentence why local-first inference matters for privacy."
            ),
            PromptEntry(
                id: "chat-plan",
                text: "Suggest a three-step plan to organize a messy downloads folder."
            ),
            PromptEntry(
                id: "chat-tone",
                text: "Rewrite this sentence to sound friendlier: \"Your request was denied.\""
            ),
        ],
        origin: .builtin
    )

    static let reasoning = PromptSet(
        id: "builtin-reasoning",
        name: "Reasoning",
        useCase: .reasoning,
        prompts: [
            PromptEntry(
                id: "reason-arithmetic",
                text: "Compute 17 * 23 step by step, then state the final number."
            ),
            PromptEntry(
                id: "reason-logic",
                text: "All glorks are flims. Some flims are blue. Can we conclude some glorks are blue? Answer yes or no, then one sentence why."
            ),
            PromptEntry(
                id: "reason-units",
                text: "A tank fills at 3 liters per minute and drains at 1 liter per minute. Starting empty at 40 liters capacity, when does it overflow? Show the steps."
            ),
        ],
        origin: .builtin
    )

    /// Tool-calling probes: the model is offered a tool and measured on
    /// whether it calls it. Models without tool templates answer in text —
    /// recorded honestly as zero calls.
    static let toolCalling = PromptSet(
        id: "builtin-tool-calling",
        name: "Tool calling",
        useCase: nil,
        prompts: [
            PromptEntry(
                id: "tool-weather",
                text: "What is the current weather in Paris? Use the get_current_weather tool.",
                maxTokens: 128,
                tool: PromptToolSpec(
                    name: "get_current_weather",
                    description: "Get the current weather for a city.",
                    parametersJSON: #"{"type":"object","properties":{"city":{"type":"string","description":"The city name"}},"required":["city"]}"#
                )
            ),
            PromptEntry(
                id: "tool-stock",
                text: "Look up the latest share price of Apple with the get_stock_price tool.",
                maxTokens: 128,
                tool: PromptToolSpec(
                    name: "get_stock_price",
                    description: "Get the latest share price for a ticker symbol.",
                    parametersJSON: #"{"type":"object","properties":{"ticker":{"type":"string","description":"The ticker symbol, e.g. AAPL"}},"required":["ticker"]}"#
                )
            ),
        ],
        origin: .builtin
    )
}

// MARK: Runs and results

/// Read-only eligibility for a recorded four-lane settings search.
enum StrataSettingsSearchAssessment: Equatable {
    case suggested(String)
    case unavailable(String)

    var candidateID: String? {
        if case .suggested(let id) = self { return id }
        return nil
    }
    var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

enum StrataSettingsSearchObjective: String, Codable, CaseIterable, Identifiable, Sendable {
    case firstAnswer
    case completedResponse

    var id: String { rawValue }
    var title: String { self == .firstAnswer ? "First answer" : "Completed response" }
    var axisLabel: String {
        self == .firstAnswer ? "Median time to first answer (s)" : "Median time to completed response (s)"
    }
    var explanation: String {
        self == .firstAnswer
            ? "Minimize request-to-first-answer time, including reasoning before the answer begins."
            : "Minimize request-to-completion time, including reasoning, answer delivery and stream completion. Server startup and warm-up are excluded."
    }
    func seconds(in result: VariantResult) -> Double? {
        self == .firstAnswer ? result.memoryTradeoffAnswerSeconds : result.completedResponseSeconds
    }
}

struct StrataSettingsSearchGoal: Codable, Equatable, Sendable {
    let contextTokens: Int
    let headroomGB: Double
    var objective: StrataSettingsSearchObjective? = nil
    var warmEachPrompt: Bool? = nil

    var effectiveObjective: StrataSettingsSearchObjective { objective ?? .firstAnswer }

    var isValid: Bool { (512...131072).contains(contextTokens) && headroomGB.isFinite && (0...1024).contains(headroomGB) }
    func matches(_ lanes: [ComparisonLaneConfiguration]) -> Bool {
        guard isValid, lanes.count == 4, lanes.allSatisfy(\.isValid), Set(lanes.map(\.id)).count == 4,
              Set(lanes.map(\.modelPath)).count == 1, Set(lanes.map(\.modelSignature)).count == 1,
              lanes.allSatisfy({ $0.strataOptions?.decoding == nil && $0.strataOptions?.contextTokens == contextTokens && $0.strataOptions?.expertMemoryGB != nil }) else { return false }
        let budgets = Set(lanes.compactMap { $0.strataOptions?.expertMemoryGB })
        return budgets.count == 2 && budgets.allSatisfy { budget in
            Set(lanes.filter { $0.strataOptions?.expertMemoryGB == budget }.compactMap { $0.strataOptions?.speculation }) == [false, true]
        }
    }
}

struct StrataSettingsSearchSetup: Equatable {
    var lowerExpertMemoryGB = 2.0
    var upperExpertMemoryGB = 4.0
    var contextTokens = 8192
    var headroomGB = 8.0
    var objective: StrataSettingsSearchObjective = .firstAnswer
    var warmEachPrompt = false
    var goal: StrataSettingsSearchGoal {
        StrataSettingsSearchGoal(contextTokens: contextTokens, headroomGB: headroomGB,
            objective: objective == .firstAnswer ? nil : objective, warmEachPrompt: warmEachPrompt ? true : nil)
    }
    var validationError: String? {
        guard goal.isValid else { return "Choose a valid fixed context and headroom target from 0 to 1,024 GB." }
        for budget in [lowerExpertMemoryGB, upperExpertMemoryGB] {
            if let error = StrataComparisonOptions(expertMemoryGB: budget, contextTokens: contextTokens).validationError { return error }
        }
        return lowerExpertMemoryGB < upperExpertMemoryGB ? nil : "The second expert budget must exceed the first."
    }
    func lanes(modelPath: String, signature: String?) throws -> [ComparisonLaneConfiguration] {
        if let error = validationError { throw WorkflowEvidenceError.invalid(error) }
        guard modelPath.hasPrefix("/"), !modelPath.unicodeScalars.contains(where: { $0.value < 32 }) else {
            throw WorkflowEvidenceError.invalid("Choose an available local Strata model.")
        }
        return [lowerExpertMemoryGB, upperExpertMemoryGB].flatMap { budget in
            [false, true].map { speculation in
                ComparisonLaneConfiguration(id: UUID().uuidString, modelPath: modelPath, modelSignature: signature,
                    strataOptions: StrataComparisonOptions(speculation: speculation, expertMemoryGB: budget, contextTokens: contextTokens))
            }
        }
    }
}

struct ComparisonLaneConfiguration: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let modelPath: String
    let modelSignature: String?
    var strataOptions: StrataComparisonOptions? = nil
    var servingProfileID: UUID? = nil
    var servingProfileName: String? = nil
    /// An explicitly selected chat runtime; nil serves with the model's own runtime.
    var runtime: String? = nil

    static let selectableRuntimes = ["mlx_lm", "splash"]

    struct RuntimeChoice: Equatable {
        let tag: String?
        let title: String
    }

    /// Runtimes a chat lane can select; a nil tag keeps the model's own runtime. Splash needs the family the scan reports.
    static func runtimeChoices(task: ModelTaskType?, servingRuntime: String?, splashFamily: String?) -> [RuntimeChoice] {
        let splash: [RuntimeChoice] = splashFamily == nil ? [] : [.init(tag: "splash", title: "Splash")]
        if servingRuntime == "strata" { return [.init(tag: nil, title: "Strata"), .init(tag: "splash", title: "Splash")] }
        guard servingRuntime == nil else { return [] }
        switch task {
        case .textLLM: return [.init(tag: nil, title: "Automatic"), .init(tag: "mlx_lm", title: "MLX-LM")] + splash
        case .visionLanguage: return splash.isEmpty ? [] : [.init(tag: nil, title: "Automatic")] + splash
        default: return []
        }
    }

    var isValid: Bool {
        !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !modelPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !id.unicodeScalars.contains { $0.value < 32 }
            && !modelPath.unicodeScalars.contains { $0.value < 32 }
            && strataOptions?.validationError == nil
            && ((servingProfileID == nil && servingProfileName == nil)
                || (servingProfileID != nil && strataOptions != nil && servingProfileName.map { ServingProfile.nameValidationError($0) == nil } == true))
            && runtime.map { Self.selectableRuntimes.contains($0) && strataOptions == nil } ?? true
    }

    var runtimeTitle: String? {
        switch runtime {
        case "splash": "Splash"
        case "mlx_lm": "MLX-LM"
        default: strataOptions == nil ? nil : "Strata"
        }
    }

    /// Lanes that repeat a model each need Strata settings or a runtime no other lane of that model uses.
    static func repeatedLanesAreDistinct(_ lanes: [Self]) -> Bool {
        let repeated = Set(lanes.filter { lane in lanes.filter { $0.modelPath == lane.modelPath }.count > 1 }.map(\.modelPath))
        let runtimes = lanes.filter { repeated.contains($0.modelPath) && $0.strataOptions == nil }.map { [$0.modelPath, $0.runtime ?? "auto"] }
        return Set(runtimes).count == runtimes.count
    }
}

struct ComparisonSample: Codable, Equatable, Sendable {
    let promptID: String
    let outputExcerpt: String
    let tokensPerSecond: Double?
    let timeToFirstTokenSeconds: Double?
    let error: String?
    /// Prompt tokens reported by the server's usage block, when present.
    let promptTokens: Int?
    /// Client-side prefill estimate over TTFT; uses new-token counts when
    /// reported, otherwise the full prompt length with unknown cache use.
    let prefillTokensPerSecond: Double?
    /// Tool calls emitted when the prompt offered a tool; nil otherwise.
    let toolCalls: Int?
    let toolNames: [String]?
    /// Of the emitted calls, how many carried usable arguments (parse as a
    /// JSON object containing the offered tool's required keys).
    let toolCallsValid: Int?
    /// Full recorded text when available; older chat runs retain only an excerpt.
    let fullOutput: String?
    /// Media modes: file name of the saved output inside the run's output folder.
    let artifact: String?
    let seconds: Double?
    let loadSeconds: Double?
    let audioSeconds: Double?
    /// Seconds spent per second of audio (speech modes); below 1 is faster than real time.
    let realTimeFactor: Double?
    let wordErrorRate: Double?
    /// Whether the output contained every expected keyword; nil when none were expected.
    let keywordsMatched: Bool?
    let generationTokens: Int?
    let generationTokensPerSecond: Double?
    let peakMemoryGB: Double?
    let secondsPerStep: Double?
    let secondsPerFrame: Double?
    let pixelStd: Double?
    let reasoningText: String?
    let finishReason: String?
    let completionTokens: Int?
    let metricsEstimated: Bool?
    let timeToFirstAnswerSeconds: Double?
    let durationSeconds: Double?
    let draftTokens: DraftTokenEvidence?
    let promptProcessing: PromptProcessingEvidence?
    var historyCompletedAnswer: Bool? = nil
    var denoiserCache: JSONValue? = nil
    var historyAnswerPresent: Bool? = nil
    var historyOutputIsEmpty: Bool? = nil
    /// Classification: each question's returned answer graded against the expected one.
    var decision: DecisionEvidence? = nil

    var hasCompletedAnswer: Bool {
        historyCompletedAnswer ?? (error == nil && finishReason == "stop" && !(fullOutput ?? outputExcerpt).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var completionDescription: String? {
        guard reasoningText != nil || finishReason != nil else { return nil }
        switch finishReason {
        case "stop": return hasCompletedAnswer ? "Answer finished" : "Generation stopped · no answer text"
        case "length": return "Token limit reached · output incomplete"
        case "tool_calls": return "Tool call emitted"
        case nil: return "Finish reason not reported"
        default: return "Generation ended: \(finishReason!)"
        }
    }

    init(
        promptID: String,
        outputExcerpt: String,
        tokensPerSecond: Double?,
        timeToFirstTokenSeconds: Double?,
        error: String?,
        promptTokens: Int? = nil,
        prefillTokensPerSecond: Double? = nil,
        toolCalls: Int? = nil,
        toolNames: [String]? = nil,
        toolCallsValid: Int? = nil,
        fullOutput: String? = nil,
        artifact: String? = nil,
        seconds: Double? = nil,
        loadSeconds: Double? = nil,
        audioSeconds: Double? = nil,
        realTimeFactor: Double? = nil,
        wordErrorRate: Double? = nil,
        keywordsMatched: Bool? = nil,
        generationTokens: Int? = nil,
        generationTokensPerSecond: Double? = nil,
        peakMemoryGB: Double? = nil,
        secondsPerStep: Double? = nil,
        secondsPerFrame: Double? = nil,
        pixelStd: Double? = nil,
        reasoningText: String? = nil,
        finishReason: String? = nil,
        completionTokens: Int? = nil,
        metricsEstimated: Bool? = nil,
        timeToFirstAnswerSeconds: Double? = nil,
        durationSeconds: Double? = nil,
        draftTokens: DraftTokenEvidence? = nil,
        promptProcessing: PromptProcessingEvidence? = nil
    ) {
        self.promptID = promptID
        self.outputExcerpt = outputExcerpt
        self.tokensPerSecond = tokensPerSecond
        self.timeToFirstTokenSeconds = timeToFirstTokenSeconds
        self.error = error
        self.promptTokens = promptTokens
        self.prefillTokensPerSecond = prefillTokensPerSecond
        self.toolCalls = toolCalls
        self.toolNames = toolNames
        self.toolCallsValid = toolCallsValid
        self.fullOutput = fullOutput
        self.artifact = artifact
        self.seconds = seconds
        self.loadSeconds = loadSeconds
        self.audioSeconds = audioSeconds
        self.realTimeFactor = realTimeFactor
        self.wordErrorRate = wordErrorRate
        self.keywordsMatched = keywordsMatched
        self.generationTokens = generationTokens
        self.generationTokensPerSecond = generationTokensPerSecond
        self.peakMemoryGB = peakMemoryGB
        self.secondsPerStep = secondsPerStep
        self.secondsPerFrame = secondsPerFrame
        self.pixelStd = pixelStd
        self.reasoningText = reasoningText
        self.finishReason = finishReason
        self.completionTokens = completionTokens
        self.metricsEstimated = metricsEstimated
        self.timeToFirstAnswerSeconds = timeToFirstAnswerSeconds
        self.durationSeconds = durationSeconds
        self.draftTokens = draftTokens
        self.promptProcessing = promptProcessing
    }
}

struct VariantResult: Codable, Equatable, Identifiable, Sendable {
    let laneID: String?
    let modelPath: String
    let modelSignature: String?
    let samples: [ComparisonSample]
    let aggregateTokensPerSecond: Double?
    let aggregateTTFTSeconds: Double?
    let error: String?
    /// Environment fingerprint at measurement time; mismatch with the
    /// current environment marks the benchmark stale in the engine.
    let environmentFingerprint: String?
    /// Median of the run mode's primary metric across samples (media modes).
    let aggregateMetric: Double?
    /// Nil for historical runs that did not record the confirmed serving preview.
    let servingEvidence: ProbeServingEvidence?
    let startupSeconds: Double?
    let systemMemory: SystemMemoryEvidence?

    var id: String { laneID ?? modelPath }

    /// No recorded prompt ended at the token limit before any answer text.
    var answeredEveryPrompt: Bool {
        !samples.contains { $0.finishReason == "length" && ($0.historyOutputIsEmpty ?? ($0.fullOutput ?? $0.outputExcerpt).isEmpty) }
    }

    /// Median prompt-processing speed across samples, when any sample
    /// reported prompt tokens.
    var aggregatePrefillTokensPerSecond: Double? {
        ComparisonAggregation.medianPrefillTokensPerSecond(samples)
    }

    /// Total tool calls across samples that offered a tool; nil when no
    /// prompt in the set carried tools.
    var totalToolCalls: Int? {
        let counts = samples.compactMap(\.toolCalls)
        return counts.isEmpty ? nil : counts.reduce(0, +)
    }

    /// Total calls with usable arguments; nil when no prompt offered tools.
    var totalToolCallsValid: Int? {
        let counts = samples.compactMap(\.toolCallsValid)
        return counts.isEmpty ? nil : counts.reduce(0, +)
    }

    init(
        modelPath: String,
        modelSignature: String?,
        samples: [ComparisonSample],
        aggregateTokensPerSecond: Double?,
        aggregateTTFTSeconds: Double?,
        error: String?,
        environmentFingerprint: String? = nil,
        aggregateMetric: Double? = nil,
        servingEvidence: ProbeServingEvidence? = nil,
        startupSeconds: Double? = nil,
        laneID: String? = nil,
        systemMemory: SystemMemoryEvidence? = nil
    ) {
        self.modelPath = modelPath
        self.modelSignature = modelSignature
        self.samples = samples
        self.aggregateTokensPerSecond = aggregateTokensPerSecond
        self.aggregateTTFTSeconds = aggregateTTFTSeconds
        self.error = error
        self.environmentFingerprint = environmentFingerprint
        self.aggregateMetric = aggregateMetric
        self.servingEvidence = servingEvidence
        self.startupSeconds = startupSeconds
        self.laneID = laneID
        self.systemMemory = systemMemory
    }

    /// Require a finished answer and actual answer timing for every prompt.
    var memoryTradeoffAnswerSeconds: Double? {
        guard error == nil, !samples.isEmpty, samples.allSatisfy(\.hasCompletedAnswer) else { return nil }
        let values = samples.compactMap(\.timeToFirstAnswerSeconds).filter { $0.isFinite && $0 > 0 }.sorted()
        guard values.count == samples.count else { return nil }
        let middle = values.count / 2
        return values.count.isMultiple(of: 2) ? (values[middle - 1] + values[middle]) / 2 : values[middle]
    }

    /// Client request-to-stream-completion time, only for complete timed answers.
    var completedResponseSeconds: Double? {
        guard error == nil, !samples.isEmpty, samples.allSatisfy({ sample in
            guard sample.hasCompletedAnswer, let duration = sample.durationSeconds, duration.isFinite, duration > 0,
                  let answer = sample.timeToFirstAnswerSeconds, answer.isFinite, answer > 0 else { return false }
            return duration >= answer
        }) else { return nil }
        let values = samples.compactMap(\.durationSeconds).sorted(), middle = values.count / 2
        return values.count.isMultiple(of: 2) ? values[middle - 1] / 2 + values[middle] / 2 : values[middle]
    }
}

enum ComparisonRunState: String, Codable, Sendable {
    case running
    case completed
    case failed
    case cancelled
    case interrupted
}

struct ComparisonServerReceipt: Codable, Equatable, Sendable {
    let port: Int
    let pid: Int
    let modelIdentity: String
    let previewHash: String
    let startedAt: String
    let processStartedAt: String?

    func matches(_ server: ServerInfo) -> Bool {
        isValid && server.pid == pid && server.port == port && server.modelIdentity == modelIdentity
            && server.startedAt == startedAt && server.processStartedAt?.isEmpty == false
            && (processStartedAt == nil || server.processStartedAt == processStartedAt)
    }

    var isValid: Bool {
        (1...65535).contains(port) && pid > 0 && pid <= Int(Int32.max)
            && !modelIdentity.isEmpty && !previewHash.isEmpty && !startedAt.isEmpty
    }

    init(port: Int, pid: Int, modelIdentity: String, previewHash: String, startedAt: String, processStartedAt: String? = nil) {
        self.port = port; self.pid = pid; self.modelIdentity = modelIdentity
        self.previewHash = previewHash; self.startedAt = startedAt
        self.processStartedAt = processStartedAt
    }

    init(response: [String: Any], modelPath: String, port: Int, previewHash: String) throws {
        guard let receipt = response["receipt"] as? [String: Any], let pid = receipt.int("pid"),
              receipt.int("port") == port, receipt.string("preview_hash") == previewHash,
              let identity = receipt.string("path") ?? receipt.string("repo"), let started = receipt.string("started_at") else {
            throw WorkflowEvidenceError.invalid("The confirmed server did not return its ownership receipt.")
        }
        self.init(port: port, pid: pid, modelIdentity: identity, previewHash: previewHash, startedAt: started,
                  processStartedAt: receipt.string("process_started_at"))
        let samePath = identity.hasPrefix("/") && modelPath.hasPrefix("/")
            && URL(fileURLWithPath: identity).resolvingSymlinksInPath() == URL(fileURLWithPath: modelPath).resolvingSymlinksInPath()
        guard isValid, samePath || HFRepoID.serveIdentity(for: identity) == HFRepoID.serveIdentity(for: modelPath) else {
            throw WorkflowEvidenceError.invalid("The confirmed server receipt does not match the requested model.")
        }
    }
}

struct ComparisonCleanup: Codable, Equatable, Sendable {
    let server: ComparisonServerReceipt
    var completionState: ComparisonRunState
    var isValid: Bool { server.isValid && [.failed, .cancelled, .interrupted].contains(completionState) }
}

struct ComparisonRun: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let promptSetID: String
    let promptSetName: String
    let useCase: UseCase?
    let variants: [String]
    var results: [VariantResult]
    let startedAt: Date
    var finishedAt: Date?
    var state: ComparisonRunState
    /// The comparison mode; nil (a run saved before modes existed) is chat.
    var mode: ComparisonMode? = nil
    /// The prompts this run replayed, kept so the results grid still shows
    /// them after the prompt set is edited. All new runs snapshot their cohort.
    var promptEntries: [PromptEntry]? = nil
    /// Saved media input basenames in this run's inputs folder, keyed by prompt id.
    /// Nil identifies older runs that did not record user-picked inputs.
    var inputArtifacts: [String: String]? = nil
    /// Explicit human task-outcome review, independent of speed and canary checks.
    var qualityReviews: [String: ComparisonQualityReview]? = nil
    var strataOptions: [String: StrataComparisonOptions]? = nil
    var laneConfigurations: [ComparisonLaneConfiguration]? = nil
    var settingsSearchGoal: StrataSettingsSearchGoal? = nil
    var pendingServerCleanup: ComparisonCleanup? = nil
    /// Only indexed history entries omit output bodies; never render them as excerpts.
    var historyDetailsOmitted: Bool? = nil

    var settingsSearchCandidateID: String? { settingsSearchAssessment.candidateID }

    var settingsSearchAssessment: StrataSettingsSearchAssessment {
        guard state == .completed, effectiveMode == .chat, hasValidLaneIdentities, let goal = settingsSearchGoal,
              let lanes = laneConfigurations, goal.matches(lanes), results.count == 4,
              Set(results.map(\.id)) == Set(lanes.map(\.id)), let prompts = promptEntries, !prompts.isEmpty,
              Set(prompts.map(\.id)).count == prompts.count else {
            return .unavailable("Complete the four-lane settings search with its recorded prompt cohort.")
        }
        var fingerprints: Set<[String]> = []
        var cacheWork: [String: PromptProcessingEvidence] = [:]
        for lane in lanes {
            guard let result = results.first(where: { $0.id == lane.id }), result.error == nil, result.modelPath == lane.modelPath,
                  result.modelSignature == lane.modelSignature,
                  let evidence = result.servingEvidence, evidence.runtime == "strata",
                  let model = evidence.modelFingerprint, !model.isEmpty, let runtime = evidence.runtimeFingerprint, !runtime.isEmpty,
                  evidence.contextTokens == goal.contextTokens, evidence.expertMemoryGB == lane.strataOptions?.expertMemoryGB,
                  lane.strataOptions?.matches(evidence) == true,
                  let memory = result.systemMemory, memory.isValid,
                  result.samples.count == prompts.count, Set(result.samples.map(\.promptID)) == Set(prompts.map(\.id)) else {
                return .unavailable("Each lane needs matching runtime settings, valid memory evidence and the complete recorded prompt cohort.")
            }
            guard let review = qualityReviews?[lane.id], review.rubricID == ComparisonQualityReview.taskOutcomeRubric,
                  (1...5).contains(review.score) else {
                return .unavailable("Review every lane's task quality before choosing a suggestion.")
            }
            for sample in result.samples {
                guard let work = sample.promptProcessing, work.isValid, work.promptTokens == sample.promptTokens else {
                    return .unavailable("Cache work is missing or invalid for a recorded prompt. Run a new comparison to capture it.")
                }
                if let baseline = cacheWork[sample.promptID],
                   baseline.promptTokens != work.promptTokens || baseline.cachedTokens != work.cachedTokens || baseline.processedTokens != work.processedTokens {
                    return .unavailable("Recorded cache work differs between lanes. Compare the per-prompt cache counts before running again.")
                }
                cacheWork[sample.promptID] = work
            }
            fingerprints.insert([model, runtime])
        }
        guard fingerprints.count == 1, Set(results.compactMap { $0.systemMemory?.totalBytes }).count == 1 else {
            return .unavailable("Recorded model/runtime fingerprints or total system memory differ between lanes.")
        }
        let candidate = results.filter {
            ($0.systemMemory.map { Double($0.minimumAvailableBytes) / 1e9 >= goal.headroomGB } ?? false)
                && (qualityReviews?[$0.id]?.score ?? 0) >= 4 && goal.effectiveObjective.seconds(in: $0) != nil
        }.sorted { leftResult, rightResult in
            let left = goal.effectiveObjective.seconds(in: leftResult)!; let right = goal.effectiveObjective.seconds(in: rightResult)!
            return left == right
                ? (lanes.firstIndex(where: { $0.id == leftResult.id }) ?? 0) < (lanes.firstIndex(where: { $0.id == rightResult.id }) ?? 0)
                : left < right
        }.first?.id
        guard let candidate else {
            return .unavailable("No lane has a task score of 4 or 5, complete answers timed for \(goal.effectiveObjective.title.lowercased()) and the requested observed headroom.")
        }
        return .suggested(candidate)
    }

    var variantIdentities: [String] { hasValidLaneIdentities ? laneConfigurations?.map(\.id) ?? variants : variants }

    var hasValidLaneIdentities: Bool {
        if let lanes = laneConfigurations {
            return effectiveMode == .chat && lanes.map(\.modelPath) == variants
                && lanes.allSatisfy(\.isValid) && Set(lanes.map(\.id)).count == lanes.count
        }
        return Set(variants).count == variants.count
    }

    var hasCustomServingConfiguration: Bool {
        Set(variants).count != variants.count
            || laneConfigurations?.contains { $0.strataOptions.map { !$0.isDefault } == true || $0.runtime != nil } == true
            || strataOptions?.values.contains(where: { !$0.isDefault }) == true
            || results.contains { $0.servingEvidence?.hasCustomOptions == true }
    }

    var effectiveMode: ComparisonMode { mode ?? .chat }

    /// Completed chat on the model's ordinary serving settings. Recommendations, promotion, and showdown read this and nothing else.
    var feedsRecommendations: Bool {
        state == .completed && effectiveMode == .chat && !hasCustomServingConfiguration
    }

    /// Fastest eligible chat variant; raw speed alone cannot establish completion.
    var winner: VariantResult? {
        guard feedsRecommendations else { return nil }
        return results
            .filter { metricValue(of: $0) != nil && ChatComparisonPresentation.completion($0, in: self).isComplete }
            .sorted {
                ($0.aggregateTokensPerSecond ?? 0, -($0.aggregateTTFTSeconds ?? .infinity)) >
                ($1.aggregateTokensPerSecond ?? 0, -($1.aggregateTTFTSeconds ?? .infinity))
            }
            .first
    }

    /// The value the run's mode ranks a result by; only positive, finite values count.
    func metricValue(of result: VariantResult) -> Double? {
        result.error == nil ? effectiveMode.metricValue(of: result) : nil
    }

    /// Every measured result that equals the best value, so ties share the lead.
    /// Fastest lanes. In chat, only lanes that answered every prompt compete:
    /// a lane cut off at the token limit before answering is not a usable winner.
    var leaders: [VariantResult] {
        let eligible = effectiveMode == .chat ? results.filter(\.answeredEveryPrompt) : results
        let measured = eligible.compactMap { result in metricValue(of: result).map { (result, $0) } }
        let values = measured.map(\.1)
        guard let best = effectiveMode.primaryMetric.higherIsBetter ? values.max() : values.min() else { return [] }
        return measured.filter { $0.1 == best }.map(\.0)
    }
}

/// Display-only separation. The persisted output and line differences retain the
/// original text. An unclosed reasoning tag must never become an answer.
struct ChatRecordedText: Equatable {
    let answer: String
    let reasoning: String?
    let hasInlineReasoning: Bool

    init(_ raw: String) {
        // Ordinary replies have no tags. Avoid copying and scanning the full
        // reply as a Unicode substring for each cell and run summary.
        guard raw.utf8.contains(0x3C) else {
            answer = raw
            reasoning = nil
            hasInlineReasoning = false
            return
        }
        var remaining = raw[...], answer = "", thoughts: [String] = []
        while let opening = remaining.range(of: "<think>") {
            answer += remaining[..<opening.lowerBound]
            remaining = remaining[opening.upperBound...]
            if let closing = remaining.range(of: "</think>") {
                thoughts.append(String(remaining[..<closing.lowerBound]))
                remaining = remaining[closing.upperBound...]
            } else {
                thoughts.append(String(remaining)); remaining = ""; break
            }
        }
        answer += remaining
        hasInlineReasoning = !thoughts.isEmpty
        self.answer = hasInlineReasoning ? answer.trimmingCharacters(in: .whitespacesAndNewlines) : raw
        reasoning = thoughts.isEmpty ? nil : thoughts.joined(separator: "\n\n")
    }
}

enum ChatComparisonPresentation {
    static func hasNoOutput(_ run: ComparisonRun) -> Bool {
        run.state != .running && run.historyDetailsOmitted != true && !run.results.contains { result in
            result.samples.contains {
                !($0.fullOutput ?? $0.outputExcerpt).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    ($0.toolCalls ?? 0) > 0 || !($0.toolNames ?? []).isEmpty ||
                    $0.historyAnswerPresent == true || $0.historyOutputIsEmpty == false
            }
        }
    }
    static func recordedOutput(_ result: VariantResult, promptID: String) -> ComparisonDiff.Output? {
        guard let sample = result.samples.first(where: { $0.promptID == promptID }) else { return nil }
        return ComparisonDiff.Output(text: sample.fullOutput ?? sample.outputExcerpt, isExcerpt: sample.fullOutput == nil)
    }
    enum PromptOutcome: Equatable {
        case finished, tokenLimit, incomplete, blocked, unknown, notRecorded, waiting

        var label: String {
            switch self {
            case .finished: "Finished"
            case .tokenLimit: "Token limit"
            case .incomplete: "Incomplete"
            case .blocked: "Blocked"
            case .unknown: "Unknown"
            case .notRecorded: "Not recorded"
            case .waiting: "Waiting"
            }
        }
    }

    static func outcome(_ result: VariantResult?, prompt: PromptEntry, in run: ComparisonRun) -> PromptOutcome {
        guard let result else { return run.state == .running ? .waiting : .notRecorded }
        guard result.error == nil else { return .blocked }
        return outcome(result, prompt: prompt, in: run, matching: result.samples.filter { $0.promptID == prompt.id })
    }

    static func outcome(_ result: VariantResult?, prompt: PromptEntry, in run: ComparisonRun,
                        matching samples: [ComparisonSample]) -> PromptOutcome {
        guard let result else { return run.state == .running ? .waiting : .notRecorded }
        guard result.error == nil else { return .blocked }
        guard !samples.isEmpty else { return run.state == .running ? .waiting : .notRecorded }
        guard samples.count == 1, let sample = samples.first else { return .unknown }
        guard sample.error == nil else { return .blocked }
        guard let finish = sample.finishReason else { return .unknown }
        if finish == "length" { return .tokenLimit }
        if prompt.tool != nil {
            return finish == "tool_calls" && (sample.toolCalls ?? 0) > 0 && sample.toolCallsValid == sample.toolCalls
                ? .finished : .incomplete
        }
        guard sample.hasCompletedAnswer else { return .incomplete }
        let hasAnswer = sample.historyAnswerPresent ?? ChatRecordedText(sample.fullOutput ?? sample.outputExcerpt)
            .answer.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
        return hasAnswer ? .finished : .incomplete
    }

    struct Completion: Equatable {
        let finished: Int
        let total: Int?
        let label: String
        let isComplete: Bool
    }

    static func completion(_ result: VariantResult, in run: ComparisonRun) -> Completion {
        guard let prompts = run.promptEntries, !prompts.isEmpty,
              Set(prompts.map(\.id)).count == prompts.count else {
            return Completion(finished: 0, total: nil, label: result.error == nil ? "Completion unknown" : "Blocked", isComplete: false)
        }
        // Group once. Duplicate samples must still count as an unknown outcome.
        let samples = Dictionary(grouping: result.samples, by: \.promptID)
        let finished = prompts.reduce(into: 0) { count, prompt in
            if outcome(result, prompt: prompt, in: run, matching: samples[prompt.id] ?? []) == .finished {
                count += 1
            }
        }
        let complete = result.error == nil && finished == prompts.count && result.samples.count == prompts.count
        let label: String
        if result.error != nil { label = "Blocked" }
        else if complete { label = "\(finished)/\(prompts.count) finished" }
        else if result.samples.isEmpty { label = run.state == .running ? "Waiting" : "Not measured" }
        else if result.samples.contains(where: { $0.finishReason == nil && $0.error == nil }) {
            label = "\(finished)/\(prompts.count) finished · unknown outcomes"
        } else { label = "\(finished)/\(prompts.count) finished · incomplete" }
        return Completion(finished: finished, total: prompts.count, label: label, isComplete: complete)
    }

    /// The prompt's outcome and the run's; one line when they say the same thing, such as a lane blocked for the whole run.
    static func outcomeLines(prompt: PromptOutcome, run: Completion?) -> (prompt: String, run: String?) {
        guard let run else { return (prompt.label + " · this prompt", nil) }
        if run.label == prompt.label { return (prompt.label + " · entire run", nil) }
        return (prompt.label + " · this prompt", run.label + " · entire run")
    }

    static func readingResults(in run: ComparisonRun) -> [VariantResult] {
        run.results.filter { result in
            result.error == nil && result.samples.contains { $0.error == nil && !($0.fullOutput ?? $0.outputExcerpt).isEmpty }
        } + run.results.filter { result in
            result.error != nil || !result.samples.contains { $0.error == nil && !($0.fullOutput ?? $0.outputExcerpt).isEmpty }
        }
    }
}

struct ComparisonQualityReview: Codable, Equatable, Sendable {
    let score: Int
    let rubricID: String
    let reviewedAt: Date
    static let taskOutcomeRubric = "task-outcome-v1"
    static let musicListeningRubric = "music-listening-v1"
    static let musicRubric = "Your listening judgment across this run's prompts: 1 unusable · 2 severe issues · 3 usable with issues · 4 good with minor issues · 5 clean and matches the prompt. Speed does not establish musical quality."

    static func musicScoreTitle(_ score: Int) -> String {
        switch score {
        case 1: return "1 · Unusable"
        case 2: return "2 · Severe issues"
        case 3: return "3 · Usable with issues"
        case 4: return "4 · Good, minor issues"
        case 5: return "5 · Clean, matches prompt"
        default: return "Not reviewed"
        }
    }
    static let rubric = "1 unusable · 2 major corrections · 3 usable with corrections · 4 minor corrections · 5 meets task without corrections"

    static func taskScoreTitle(_ score: Int) -> String {
        switch score {
        case 1: "1 · Unusable"
        case 2: "2 · Major corrections"
        case 3: "3 · Usable with corrections"
        case 4: "4 · Minor corrections"
        case 5: "5 · Meets task without corrections"
        default: "Not reviewed"
        }
    }

    /// Task-specific inspection advice uses the existing task-outcome scale.
    static func taskGuidance(for mode: ComparisonMode) -> String {
        switch mode {
        case .chat: "Check correctness, usefulness, instruction following and any requested tool calls."
        case .vision: "Check whether the answer accurately describes the image and avoids invented details."
        case .videoUnderstanding: "Check whether the answer captures events, motion and sequence accurately."
        case .speechToText: "Compare the transcript with the audio for missing, substituted or invented words."
        case .textToSpeech: "Listen for intelligibility, pronunciation, natural delivery and audible artifacts."
        case .imageGeneration: "Inspect prompt match, visual coherence and unwanted artifacts."
        case .videoGeneration: "Inspect prompt match, motion, continuity between frames and unwanted artifacts."
        case .meshGeneration: "Inspect shape, silhouette, surface continuity and unwanted geometry against the input image. Timing does not measure shape quality."
        case .classification: "Check the wrong and low-confidence answers against the state. Accuracy counts only questions with an expected answer."
        case .musicGeneration: musicRubric
        }
    }
}

// MARK: - Output diffs (phase 2)

/// Pairs per-prompt outputs from two variants for the side-by-side diff view.
enum ComparisonDiff {
    struct Output: Equatable {
        let text: String
        let isExcerpt: Bool
    }

    struct Pair: Equatable, Identifiable {
        let promptID: String
        let left: String
        let right: String
        var leftIsExcerpt = false
        var rightIsExcerpt = false
        var id: String { promptID }
    }

    static func isAvailable(_ run: ComparisonRun) -> Bool {
        run.state == .completed && run.effectiveMode.outputKind == .text && run.results.count >= 2
    }

    static func output(_ result: VariantResult, promptID: String) -> Output? {
        guard result.error == nil, let sample = result.samples.first(where: { $0.promptID == promptID }),
              sample.error == nil else { return nil }
        return Output(text: sample.fullOutput ?? sample.outputExcerpt, isExcerpt: sample.fullOutput == nil)
    }

    static func pairs(_ left: VariantResult, _ right: VariantResult) -> [Pair] {
        guard left.id != right.id else { return [] }
        var seen = Set<String>()
        return left.samples.compactMap { sample in
            guard seen.insert(sample.promptID).inserted,
                  let a = output(left, promptID: sample.promptID),
                  let b = output(right, promptID: sample.promptID) else { return nil }
            return Pair(promptID: sample.promptID, left: a.text, right: b.text,
                leftIsExcerpt: a.isExcerpt, rightIsExcerpt: b.isExcerpt)
        }
    }

    /// The shared line differ uses quadratic storage. Keep long responses readable
    /// without running an unbounded diff during layout, and never silently truncate.
    static func differences(_ pair: Pair) -> [DiffLine]? {
        guard pair.left.count <= 20_000, pair.right.count <= 20_000 else { return nil }
        let a = pair.left.split(separator: "\n", omittingEmptySubsequences: false).count
        let b = pair.right.split(separator: "\n", omittingEmptySubsequences: false).count
        guard a <= 500, b <= 500 else { return nil }
        return LineDiff.diff(before: pair.left, after: pair.right)
    }
}

// MARK: - Per-model performance profile

/// Aggregated measured evidence for one model across all completed
/// comparison runs. Feeds the Model Details "Performance" surface so a
/// model's speed story is visible without opening individual runs.
struct ModelPerformanceProfile: Equatable {
    let runCount: Int
    let lastMeasuredAt: Date?
    let averageTokensPerSecond: Double?
    let bestTokensPerSecond: Double?
    let worstTokensPerSecond: Double?
    let bestTTFTSeconds: Double?
    let averagePrefillTokensPerSecond: Double?
    let bestPrefillTokensPerSecond: Double?

    /// Matches on exact path; when the caller knows the model's current
    /// signature, results recorded against a different signature are skipped
    /// so stale measurements never blend into the current profile.
    static func derive(
        modelPath: String,
        signature: String?,
        runs: [ComparisonRun]
    ) -> ModelPerformanceProfile? {
        let matches: [(measuredAt: Date, result: VariantResult)] = runs
            .filter(\.feedsRecommendations)
            .compactMap { run in
                guard let result = run.results.first(where: {
                    $0.modelPath == modelPath
                        && $0.error == nil
                        && (signature == nil || $0.modelSignature == nil || $0.modelSignature == signature)
                }) else { return nil }
                return (run.finishedAt ?? run.startedAt, result)
            }
        guard !matches.isEmpty else { return nil }
        let tpsValues = matches.compactMap { $0.result.aggregateTokensPerSecond }
        let ttftValues = matches.compactMap { $0.result.aggregateTTFTSeconds }
        let prefillValues = matches.compactMap { $0.result.aggregatePrefillTokensPerSecond }
        return ModelPerformanceProfile(
            runCount: matches.count,
            lastMeasuredAt: matches.map(\.measuredAt).max(),
            averageTokensPerSecond: tpsValues.isEmpty ? nil : tpsValues.reduce(0, +) / Double(tpsValues.count),
            bestTokensPerSecond: tpsValues.max(),
            worstTokensPerSecond: tpsValues.min(),
            bestTTFTSeconds: ttftValues.min(),
            averagePrefillTokensPerSecond: prefillValues.isEmpty ? nil : prefillValues.reduce(0, +) / Double(prefillValues.count),
            bestPrefillTokensPerSecond: prefillValues.max()
        )
    }
}

enum ComparisonAggregation {    static func medianTokensPerSecond(_ samples: [ComparisonSample]) -> Double? {
        let values = samples.compactMap(\.tokensPerSecond).sorted()
        guard !values.isEmpty else { return nil }
        let mid = values.count / 2
        if values.count % 2 == 1 { return values[mid] }
        return (values[mid - 1] + values[mid]) / 2
    }

    static func bestTTFT(_ samples: [ComparisonSample]) -> Double? {
        samples.compactMap(\.timeToFirstTokenSeconds).min()
    }

    static func medianPrefillTokensPerSecond(_ samples: [ComparisonSample]) -> Double? {
        let values = samples.compactMap(\.prefillTokensPerSecond).sorted()
        guard !values.isEmpty else { return nil }
        let mid = values.count / 2
        if values.count % 2 == 1 { return values[mid] }
        return (values[mid - 1] + values[mid]) / 2
    }

    static func sample(from probe: ProbeSample, promptID: String) -> ComparisonSample {
        ComparisonSample(
            promptID: promptID,
            outputExcerpt: String(probe.text.prefix(280)),
            tokensPerSecond: decodeTokensPerSecond(probe),
            timeToFirstTokenSeconds: probe.timeToFirstTokenSeconds,
            error: nil,
            promptTokens: probe.promptTokens,
            prefillTokensPerSecond: probe.prefillTokensPerSecond,
            toolCalls: probe.toolCalls,
            toolNames: probe.toolNames,
            toolCallsValid: probe.toolCallsValid,
            fullOutput: probe.text,
            reasoningText: probe.reasoningText,
            finishReason: probe.finishReason,
            completionTokens: probe.completionTokens,
            metricsEstimated: probe.metricsEstimated,
            timeToFirstAnswerSeconds: probe.timeToFirstAnswerSeconds,
            durationSeconds: probe.durationSeconds,
            draftTokens: probe.draftTokens,
            promptProcessing: probe.promptProcessing
        )
    }

    /// Decode speed over the post-first-token window, mirroring the canary
    /// suite's metric so recommendation evidence is comparable across
    /// verification and comparison runs.
    private static func decodeTokensPerSecond(_ sample: ProbeSample) -> Double? {
        sample.decodeTokensPerSecond
    }
}
