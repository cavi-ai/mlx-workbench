import Foundation

protocol InferenceTaskAPI: Sendable {
    func taskCapabilities() async throws -> TaskCapabilities
    func taskMediaCapabilities(modelPath: String) async throws -> TaskCapabilities
    func taskStart(_ request: TaskRequest) async throws -> TaskRecord
    func taskStatus(id: String) async throws -> TaskRecord
    func taskList(limit: Int) async throws -> TaskPage
    func taskActiveList() async throws -> TaskPage
    func taskResult(id: String) async throws -> TaskResultResponse
    func taskCancel(id: String) async throws -> TaskRecord
    func taskVerifyModel(id: String) async throws -> TaskModelVerification
}

extension InferenceTaskAPI {
    func taskMediaCapabilities(modelPath: String) async throws -> TaskCapabilities { try await taskCapabilities() }
    func taskActiveList() async throws -> TaskPage { try await taskList(limit: 100) }
}

enum ClassificationQuestionType: String, CaseIterable, Identifiable, Sendable {
    case choice, score, noul
    var id: String { rawValue }
    var title: String { rawValue == "noul" ? "True or false" : rawValue.capitalized }
}

extension DecisionQuestion.Option: ExpressibleByStringLiteral {
    init(stringLiteral label: String) { self.init(label: label) }
}

struct ClassificationQuestionDraft: Identifiable, Equatable, Sendable {
    var id = UUID()
    var name = "Question"
    var instructions = ""
    var type: ClassificationQuestionType = .choice
    /// Choice: labels with optional descriptions. Score: level descriptions, lowest first.
    var options: [DecisionQuestion.Option] = ["billing", "other"]
    var falseDescription = ""
    var trueDescription = ""

    var error: String? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Add a name and instructions." }
        let labels = options.map { $0.label.trimmingCharacters(in: .whitespacesAndNewlines) }
        switch type {
        case .choice:
            guard labels.count >= 2, !labels.contains(""), Set(options.map(\.label)).count == options.count else { return "Choice questions need at least two distinct option labels." }
        case .score:
            guard labels.count >= 2, !labels.contains("") else { return "Score questions need at least two level descriptions." }
        case .noul: break
        }
        return nil
    }

    var value: JSONValue {
        var fields: [String: JSONValue] = ["type": .string(type.rawValue), "instructions": .string(instructions)]
        switch type {
        case .choice:
            // Every classification backend accepts object criteria (label to description); not every one accepts a label list.
            fields["criteria"] = .object(Dictionary(options.map { option in
                let detail = option.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return (option.label, detail.isEmpty ? JSONValue.null : .string(detail))
            }, uniquingKeysWith: { first, _ in first }))
        case .score: fields["criteria"] = .array(options.map { .string($0.label) })
        case .noul:
            let descriptions = ["false": falseDescription, "true": trueDescription].filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !descriptions.isEmpty { fields["criteria"] = .object(descriptions.mapValues(JSONValue.string)) }
        }
        return .object(fields)
    }
}

extension ClassificationQuestionDraft {
    /// A test-set question as an editable draft; its expected answer stays with the set.
    init(_ question: DecisionQuestion) {
        self.init(name: question.name, instructions: question.instructions,
                  type: ClassificationQuestionType(rawValue: question.kind.rawValue) ?? .choice,
                  options: question.kind == .noul ? [] : question.options,
                  falseDescription: question.falseText ?? "", trueDescription: question.trueText ?? "")
    }
}

struct ClassificationDraft: Equatable, Sendable {
    /// The test-set entry the fields were loaded from.
    struct Source: Equatable, Sendable {
        let setID: String
        let entryID: String
    }

    var state = "" { didSet { if state != oldValue { edited() } } }
    var questions = [ClassificationQuestionDraft()] { didSet { if questions != oldValue { edited() } } }
    /// Nil for Custom: nothing was loaded from a set, or a field changed after loading.
    var source: Source?
    /// Validation messages show only after an edit or a start attempt.
    var showsValidation = false

    /// The first built-in classification set's first entry, so a fresh panel starts without typing.
    static let starter: ClassificationDraft = {
        var draft = ClassificationDraft()
        for set in ClassificationSets.builtin { if draft.load(set) { break } }
        return draft
    }()

    /// Errors in the state or the question list, before any single question's error.
    var formError: String? {
        guard !state.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Describe the state or support request to classify." }
        guard !questions.isEmpty else { return "Add at least one question." }
        guard Set(questions.map(\.name)).count == questions.count else { return "Question names must be unique." }
        return nil
    }

    var validationError: String? { formError ?? questions.lazy.compactMap(\.error).first }

    var displayedError: String? { showsValidation ? validationError : nil }

    private mutating func edited() {
        source = nil
        showsValidation = true
    }

    /// Loads one entry of a classification test set (the first when `entryID` is nil); false leaves the draft unchanged.
    @discardableResult
    mutating func load(_ set: PromptSet, entryID: String? = nil) -> Bool {
        let entry = entryID == nil ? set.prompts.first : set.prompts.first(where: { $0.id == entryID })
        guard set.effectiveMode == .classification, let entry, let decisions = entry.decisionQuestions, !decisions.isEmpty else { return false }
        let loaded = ClassificationDraft(state: entry.text, questions: decisions.map { ClassificationQuestionDraft($0) },
                                         source: Source(setID: set.id, entryID: entry.id))
        guard loaded.validationError == nil else { return false }
        self = loaded
        return true
    }

    func request(modelPath: String) throws -> TaskRequest {
        guard validationError == nil else { throw TaskProtocolError.invalidRequest }
        let definitions = Dictionary(uniqueKeysWithValues: questions.map { ($0.name, $0.value) })
        let request = TaskRequest(kind: .classification, modelPath: modelPath,
                                  parameters: ["state": .string(state), "questions": .object(definitions)])
        try request.validate()
        return request
    }

    mutating func load(_ request: TaskRequest) throws {
        guard request.kind == .classification,
              let state = request.parameters["state"]?.stringValue,
              let questions = request.parameters["questions"]?.objectValue else { throw TaskProtocolError.invalidRequest }
        var drafts: [ClassificationQuestionDraft] = []
        for (name, raw) in questions.sorted(by: { $0.key < $1.key }) {
            guard let fields = raw.objectValue,
                  Set(fields.keys).isSubset(of: ["type", "instructions", "criteria"]),
                  let typeRaw = fields["type"]?.stringValue,
                  let type = ClassificationQuestionType(rawValue: typeRaw),
                  let instructions = fields["instructions"]?.stringValue else { throw TaskProtocolError.invalidRequest }
            var draft = ClassificationQuestionDraft(name: name, instructions: instructions, type: type)
            switch type {
            case .choice where fields["criteria"]?.objectValue != nil:
                let criteria = fields["criteria"]?.objectValue ?? [:]
                guard criteria.values.allSatisfy({ $0 == .null || $0.stringValue != nil }) else { throw TaskProtocolError.invalidRequest }
                draft.options = criteria.keys.sorted().map { DecisionQuestion.Option(label: $0, detail: criteria[$0]?.stringValue) }
            case .choice, .score:
                guard let labels = fields["criteria"]?.arrayValue?.compactMap(\.stringValue), labels.count == fields["criteria"]?.arrayValue?.count else { throw TaskProtocolError.invalidRequest }
                draft.options = labels.map { DecisionQuestion.Option(label: $0) }
            case .noul:
                let criteria = fields["criteria"]?.objectValue ?? [:]
                if let value = criteria["false"]?.stringValue { draft.falseDescription = value }
                if let value = criteria["true"]?.stringValue { draft.trueDescription = value }
                guard criteria.keys.allSatisfy({ ["false", "true"].contains($0) }), criteria.values.allSatisfy({ $0.stringValue != nil }) else { throw TaskProtocolError.invalidRequest }
            }
            guard draft.error == nil else { throw TaskProtocolError.invalidRequest }
            drafts.append(draft)
        }
        guard !drafts.isEmpty else { throw TaskProtocolError.invalidRequest }
        self.state = state
        self.questions = drafts
        source = nil
        showsValidation = false
    }
}

struct MusicTaskDraft: Equatable, Sendable {
    var caption = ""
    var lyrics = ""
    var duration = 15.0
    var steps = 30
    var seed = 42
    var purpose = AudioGenerationPurpose.music

    var validationError: String? {
        guard !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Describe the audio to generate." }
        return InferenceSettings.problem {
            try InferenceSettings.Music.caption.check(purpose.caption(caption))
            if purpose == .music, !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { try InferenceSettings.Music.lyrics.check(lyrics) }
            try InferenceSettings.Music.duration.check(duration)
            try InferenceSettings.Music.steps.check(steps)
            try InferenceSettings.seed.check(seed)
        }
    }

    func request(modelPath: String) throws -> TaskRequest {
        guard validationError == nil else { throw TaskProtocolError.invalidRequest }
        var parameters: [String: JSONValue] = ["caption": .string(purpose.caption(caption)), "duration": .number(duration), "steps": .number(Double(steps)), "seed": .number(Double(seed))]
        if purpose != .music { parameters["lyrics"] = .string("[instrumental]") }
        else if !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parameters["lyrics"] = .string(lyrics) }
        let request = TaskRequest(kind: .musicGeneration, modelPath: modelPath, parameters: parameters)
        try request.validate()
        return request
    }

    mutating func load(_ request: TaskRequest) throws {
        guard request.kind == .musicGeneration,
              let caption = request.parameters["caption"]?.stringValue else { throw TaskProtocolError.invalidRequest }
        var draft = MusicTaskDraft()
        (draft.purpose, draft.caption) = AudioGenerationPurpose.restore(caption)
        draft.lyrics = request.parameters["lyrics"]?.stringValue ?? ""
        draft.duration = request.parameters["duration"]?.numberValue ?? 15
        draft.steps = request.parameters["steps"]?.integerValue ?? 30
        draft.seed = request.parameters["seed"]?.integerValue ?? 42
        try request.validate()
        guard draft.validationError == nil else { throw TaskProtocolError.invalidRequest }
        self = draft
    }
}

struct TranscribeTaskDraft: Equatable, Sendable {
    var audioPath = ""
    var language = ""

    var validationError: String? {
        guard audioPath.hasPrefix("/"), !audioPath.unicodeScalars.contains(where: { $0.value < 0x20 }) else {
            return "Choose a readable local audio file."
        }
        return nil
    }

    func request(modelPath: String) throws -> TaskRequest {
        guard validationError == nil else { throw TaskProtocolError.invalidRequest }
        var parameters: [String: JSONValue] = ["audio_path": .string(audioPath)]
        if !language.isEmpty { parameters["language"] = .string(language) }
        let request = TaskRequest(kind: .transcribe, modelPath: modelPath, parameters: parameters)
        try request.validate()
        return request
    }

    mutating func load(_ request: TaskRequest, retainedAudioPath: String) throws {
        guard request.kind == .transcribe else { throw TaskProtocolError.invalidRequest }
        var parameters = request.parameters
        parameters["audio_path"] = .string(retainedAudioPath)
        let reused = TaskRequest(kind: .transcribe, modelPath: request.modelPath, parameters: parameters)
        try reused.validate()
        audioPath = retainedAudioPath
        language = parameters["language"]?.stringValue ?? ""
    }
}

struct SpeakTaskDraft: Equatable, Sendable {
    var text = ""
    var voice = ""
    var speed = ""
    var languageCode = ""

    var validationError: String? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Enter text to speak." }
        return InferenceSettings.problem {
            try InferenceSettings.Speech.text.check(text)
            _ = try InferenceSettings.Speech.speed.value(speed)
        }
    }
    /// Any field was filled in; an untouched form shows no validation message.
    var hasInput: Bool { !(text.isEmpty && voice.isEmpty && speed.isEmpty && languageCode.isEmpty) }

    func request(modelPath: String) throws -> TaskRequest {
        guard validationError == nil else { throw TaskProtocolError.invalidRequest }
        var parameters: [String: JSONValue] = ["text": .string(text)]
        if !voice.isEmpty { parameters["voice"] = .string(voice) }
        if let value = try InferenceSettings.Speech.speed.value(speed) { parameters["speed"] = .number(value) }
        if !languageCode.isEmpty { parameters["lang_code"] = .string(languageCode) }
        let request = TaskRequest(kind: .speak, modelPath: modelPath, parameters: parameters)
        try request.validate()
        return request
    }

    mutating func load(_ request: TaskRequest) throws {
        guard request.kind == .speak else { throw TaskProtocolError.invalidRequest }
        try request.validate()
        text = request.parameters["text"]?.stringValue ?? ""
        voice = request.parameters["voice"]?.stringValue ?? ""
        speed = request.parameters["speed"]?.numberValue.map { String($0) } ?? ""
        languageCode = request.parameters["lang_code"]?.stringValue ?? ""
    }
}

struct ImageGenerationTaskDraft: Equatable, Sendable {
    var prompt = ""
    var width = String(InferenceSettings.ImageGeneration.defaults.width)
    var height = String(InferenceSettings.ImageGeneration.defaults.height)
    var steps = String(InferenceSettings.ImageGeneration.defaults.steps)
    var seed = String(InferenceSettings.ImageGeneration.defaults.seed)

    var settingsSummary: String {
        let defaults = InferenceSettings.ImageGeneration.defaults
        func display(_ raw: String, fallback: Int) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? String(fallback) : trimmed
        }
        return "\(display(width, fallback: defaults.width)) × \(display(height, fallback: defaults.height)) · \(display(steps, fallback: defaults.steps)) steps · seed \(display(seed, fallback: defaults.seed))"
    }

    var validationError: String? {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Describe the image to generate." }
        return InferenceSettings.problem {
            try InferenceSettings.ImageGeneration.prompt.check(prompt)
            _ = try settings()
        }
    }

    func request(modelPath: String) throws -> TaskRequest {
        guard validationError == nil else { throw TaskProtocolError.invalidRequest }
        var parameters = try settings()
        parameters["prompt"] = .string(prompt)
        let request = TaskRequest(kind: .imageGeneration, modelPath: modelPath, parameters: parameters)
        try request.validate()
        return request
    }

    mutating func load(_ request: TaskRequest) throws {
        guard request.kind == .imageGeneration else { throw TaskProtocolError.invalidRequest }
        try request.validate()
        prompt = request.parameters["prompt"]?.stringValue ?? ""
        width = request.parameters["width"]?.integerValue.map(String.init) ?? ""
        height = request.parameters["height"]?.integerValue.map(String.init) ?? ""
        steps = request.parameters["steps"]?.integerValue.map(String.init) ?? ""
        seed = request.parameters["seed"]?.integerValue.map(String.init) ?? ""
    }

    /// Entered settings only; blank fields are left to the engine planner.
    private func settings() throws -> [String: JSONValue] {
        typealias Rules = InferenceSettings.ImageGeneration
        var values: [String: JSONValue] = [:]
        if let value = try Rules.width.value(width) { values["width"] = .number(Double(value)) }
        if let value = try Rules.height.value(height) { values["height"] = .number(Double(value)) }
        if let value = try Rules.steps.value(steps) { values["steps"] = .number(Double(value)) }
        if let value = try InferenceSettings.seed.value(seed) { values["seed"] = .number(Double(value)) }
        return values
    }
}

struct ImageUnderstandingTaskDraft: Equatable, Sendable {
    var imagePath = ""
    var prompt = ""
    var maxTokens = ""
    var temperature = ""
    var maxPixels = ""

    var validationError: String? {
        guard imagePath.hasPrefix("/"), !imagePath.unicodeScalars.contains(where: { $0.value < 0x20 }) else {
            return "Choose a local image file."
        }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Ask a question about the image." }
        return InferenceSettings.problem {
            try InferenceSettings.Understanding.prompt.check(prompt)
            _ = try settings()
        }
    }

    func request(modelPath: String) throws -> TaskRequest {
        guard validationError == nil else { throw TaskProtocolError.invalidRequest }
        var parameters = try settings()
        parameters["image_path"] = .string(imagePath)
        parameters["prompt"] = .string(prompt)
        let request = TaskRequest(kind: .imageUnderstanding, modelPath: modelPath, parameters: parameters)
        try request.validate()
        return request
    }

    mutating func load(_ request: TaskRequest, retainedImagePath: String) throws {
        guard request.kind == .imageUnderstanding else { throw TaskProtocolError.invalidRequest }
        var parameters = request.parameters
        parameters["image_path"] = .string(retainedImagePath)
        let reused = TaskRequest(kind: .imageUnderstanding, modelPath: request.modelPath, parameters: parameters)
        try reused.validate()
        imagePath = retainedImagePath
        prompt = request.parameters["prompt"]?.stringValue ?? ""
        maxTokens = request.parameters["max_tokens"]?.integerValue.map(String.init) ?? ""
        temperature = request.parameters["temperature"]?.numberValue.map { String($0) } ?? ""
        maxPixels = request.parameters["max_pixels"]?.integerValue.map(String.init) ?? ""
    }

    /// Entered settings only; blank fields are left to the engine planner.
    private func settings() throws -> [String: JSONValue] {
        typealias Rules = InferenceSettings.Understanding
        var values: [String: JSONValue] = [:]
        if let value = try Rules.maxTokens.value(maxTokens) { values["max_tokens"] = .number(Double(value)) }
        if let value = try Rules.temperature.value(temperature) { values["temperature"] = .number(value) }
        if let value = try Rules.maxPixels.value(maxPixels) { values["max_pixels"] = .number(Double(value)) }
        return values
    }
}

struct VideoUnderstandingTaskDraft: Equatable, Sendable {
    var videoPath = ""
    var prompt = ""
    var fps = ""
    var temperature = ""
    var maxTokens = ""
    var maxPixels = ""

    var validationError: String? {
        guard videoPath.hasPrefix("/"), !videoPath.unicodeScalars.contains(where: { $0.value < 0x20 }) else {
            return "Choose a local video file."
        }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Ask a question about the video." }
        return InferenceSettings.problem {
            try InferenceSettings.Understanding.prompt.check(prompt)
            _ = try settings()
        }
    }

    func request(modelPath: String) throws -> TaskRequest {
        guard validationError == nil else { throw TaskProtocolError.invalidRequest }
        var parameters = try settings()
        parameters["video_path"] = .string(videoPath)
        parameters["prompt"] = .string(prompt)
        let request = TaskRequest(kind: .videoUnderstanding, modelPath: modelPath, parameters: parameters)
        try request.validate()
        return request
    }

    mutating func load(_ request: TaskRequest, retainedVideoPath: String) throws {
        guard request.kind == .videoUnderstanding else { throw TaskProtocolError.invalidRequest }
        var parameters = request.parameters
        parameters["video_path"] = .string(retainedVideoPath)
        let reused = TaskRequest(kind: .videoUnderstanding, modelPath: request.modelPath, parameters: parameters)
        try reused.validate()
        videoPath = retainedVideoPath
        prompt = request.parameters["prompt"]?.stringValue ?? ""
        fps = request.parameters["fps"]?.numberValue.map { String($0) } ?? ""
        temperature = request.parameters["temperature"]?.numberValue.map { String($0) } ?? ""
        maxTokens = request.parameters["max_tokens"]?.integerValue.map(String.init) ?? ""
        maxPixels = request.parameters["max_pixels"]?.integerValue.map(String.init) ?? ""
    }

    /// Entered settings only; blank fields are left to the engine planner.
    private func settings() throws -> [String: JSONValue] {
        typealias Rules = InferenceSettings.Understanding
        var values: [String: JSONValue] = [:]
        if let value = try Rules.videoFPS.value(fps) { values["fps"] = .number(value) }
        if let value = try Rules.temperature.value(temperature) { values["temperature"] = .number(value) }
        if let value = try Rules.maxTokens.value(maxTokens) { values["max_tokens"] = .number(Double(value)) }
        if let value = try Rules.maxPixels.value(maxPixels) { values["max_pixels"] = .number(Double(value)) }
        return values
    }
}

struct VideoGenerationTaskDraft: Equatable, Sendable {
    var prompt = ""
    var width = ""
    var height = ""
    var frames = ""
    var fps = ""
    var steps = ""
    var seed = ""
    var reuse = MediaReuseSettings()

    var validationError: String? {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Describe the video to generate." }
        return InferenceSettings.problem {
            try InferenceSettings.VideoGeneration.prompt.check(prompt)
            _ = try settings()
        }
    }

    func request(modelPath: String) throws -> TaskRequest {
        guard validationError == nil else { throw TaskProtocolError.invalidRequest }
        var parameters = try settings()
        parameters["prompt"] = .string(prompt)
        let request = TaskRequest(kind: .videoGeneration, modelPath: modelPath, parameters: parameters)
        try request.validate()
        return request
    }

    mutating func load(_ request: TaskRequest) throws {
        guard request.kind == .videoGeneration else { throw TaskProtocolError.invalidRequest }
        try request.validate()
        prompt = request.parameters["prompt"]?.stringValue ?? ""
        width = request.parameters["width"]?.integerValue.map(String.init) ?? ""
        height = request.parameters["height"]?.integerValue.map(String.init) ?? ""
        frames = request.parameters["frames"]?.integerValue.map(String.init) ?? ""
        fps = request.parameters["fps"]?.integerValue.map(String.init)
            ?? request.parameters["fps"]?.numberValue.map { String($0) } ?? ""
        steps = request.parameters["steps"]?.integerValue.map(String.init) ?? ""
        seed = request.parameters["seed"]?.integerValue.map(String.init) ?? ""
        reuse = try MediaReuseSettings(parameters: request.parameters)
    }

    /// Entered settings only; blank fields are left to the engine planner.
    private func settings() throws -> [String: JSONValue] {
        typealias Rules = InferenceSettings.VideoGeneration
        var values: [String: JSONValue] = [:]
        if let value = try Rules.width.value(width) { values["width"] = .number(Double(value)) }
        if let value = try Rules.height.value(height) { values["height"] = .number(Double(value)) }
        if let value = try Rules.frames.value(frames) { values["frames"] = .number(Double(value)) }
        if let value = try Rules.fps.value(fps) { values["fps"] = .number(Double(value)) }
        if let value = try Rules.steps.value(steps) { values["steps"] = .number(Double(value)) }
        if let value = try InferenceSettings.seed.value(seed) { values["seed"] = .number(Double(value)) }
        values.merge(try reuse.parameters) { _, value in value }
        return values
    }
}

@MainActor
final class InferenceTaskCoordinator: ObservableObject {
    @Published var classificationDraft = ClassificationDraft.starter
    @Published private(set) var importedClassification: TaskRecipe?
    @Published var embeddingDraft = EmbeddingTaskDraft()
    @Published var meshGenerationDraft = MeshGenerationTaskDraft()
    @Published var musicDraft = MusicTaskDraft()
    @Published var transcribeDraft = TranscribeTaskDraft()
    @Published var speakDraft = SpeakTaskDraft()
    @Published var imageGenerationDraft = ImageGenerationTaskDraft()
    @Published var imageUnderstandingDraft = ImageUnderstandingTaskDraft()
    @Published var videoUnderstandingDraft = VideoUnderstandingTaskDraft()
    @Published var videoGenerationDraft = VideoGenerationTaskDraft()
    @Published private(set) var recent: [TaskRecord] = []
    @Published private(set) var hasMoreRecent = false
    @Published private(set) var selectedTask: TaskRecord?
    @Published private(set) var selectedResult: TaskResultResponse?
    @Published private(set) var selectedRequest: TaskRequest?
    @Published private(set) var verifiedResult: VerifiedTaskArtifact?
    @Published private(set) var verifiedOutput: VerifiedTaskArtifact?
    @Published private(set) var verifiedInput: VerifiedTaskArtifact?
    @Published private(set) var embeddingResult: EmbeddingTaskResult?
    @Published private(set) var busy = false
    @Published private(set) var activity = InferenceTaskActivitySnapshot()
    @Published private(set) var recoveringActiveTasks = false
    @Published private(set) var startOutcomeUnknown = false
    @Published private(set) var error: String?
    @Published private(set) var needsEngineSetup = false
    @Published private(set) var historyError: String?
    @Published private(set) var resultReadError: String?
    @Published private var reviewedUncoveredSubmissionID: UUID?
    @Published private var statusReadErrors: [String: String] = [:]
    @Published private(set) var cancellationPending = false
    @Published private(set) var lastReusedTaskKind: TaskKind?
    @Published private(set) var reuseRevision = UUID()
    @Published var mediaReview: MediaReuseReview?
    let mediaCapabilities: MediaReuseCapabilities
    let audio = AudioClipPlayer()
    let video = VideoComparisonPlayer()

    private let api: any InferenceTaskAPI
    private let artifactRoot: URL
    private let fileManager: FileManager
    private let clearsUncertainStartOnRefresh: Bool
    private let pollInterval: Duration
    private var recoveryRead: Task<Void, Never>?
    private var recoveryError: String?
    private var activeInventoryHasMore = false
    private var historyRead: Task<Void, Never>?
    private var historyPageRead: Task<TaskPage, Error>?
    private var ledgerSettlementRead: Task<Void, Never>?
    private var statusReads: [String: Task<Void, Never>] = [:]
    private var localPollers: [String: Task<Void, Never>] = [:]
    private var initialSettlementChecks: [String: Task<Void, Never>] = [:]
    private var lastSettlementCheck: [String: ContinuousClock.Instant] = [:]
    private var nextStatusCheck: [String: ContinuousClock.Instant] = [:]
    private var consecutiveStatusFailures: [String: Int] = [:]
    private var lastTaskProgress: [String: TaskProgress] = [:]
    private let clock = ContinuousClock()
    private var recordRevision: UInt64 = 0
    private var recordRevisions: [String: UInt64] = [:]
    private var selectedTaskID: String?
    private var selectionRevision = UUID()
    private var inspectionRevision = UUID()
    private var cancellingIDs: Set<String> = []
    // Served sessions keep polling bound to a visible, origin-verified route.
    private var pollingTask: Task<Void, Never>?
    private var pollingOwners: Set<String> = []
    private var pollingTaskID: String?

    init(api: any InferenceTaskAPI, artifactRoot: URL, fileManager: FileManager = .default,
         pollInterval: Duration = .seconds(2), clearsUncertainStartOnRefresh: Bool = true) {
        self.api = api
        self.mediaCapabilities = MediaReuseCapabilities(api: api)
        self.artifactRoot = artifactRoot
        self.fileManager = fileManager
        self.pollInterval = pollInterval
        self.clearsUncertainStartOnRefresh = clearsUncertainStartOnRefresh
    }

    deinit {
        pollingTask?.cancel()
        for poller in localPollers.values { poller.cancel() }
        for check in initialSettlementChecks.values { check.cancel() }
    }

    var tracksLocalActivity: Bool { clearsUncertainStartOnRefresh }
    var hasActiveLocalTask: Bool { tracksLocalActivity && activity.records.contains { $0.state.isActive } }
    var canStart: Bool { !busy && !startOutcomeUnknown && !recoveringActiveTasks && !hasActiveLocalTask }
    var selectedStatusError: String? { selectedTask.flatMap { statusReadErrors[$0.id] } }
    var readError: String? { historyError ?? selectedStatusError ?? resultReadError }
    var reviewableUncertainSubmissionID: UUID? {
        guard tracksLocalActivity, startOutcomeUnknown, !busy, !recoveringActiveTasks, !hasActiveLocalTask,
              reviewedUncoveredSubmissionID == activity.submission?.id else { return nil }
        return reviewedUncoveredSubmissionID
    }

    var activeModelPaths: Set<String> {
        if tracksLocalActivity {
            return Set(activity.records.filter { $0.state.isActive }.map(\.modelPath))
                .union(activity.submission.map { [$0.modelPath] } ?? [])
        }
        return Set(recent.filter { $0.state.isActive }.map(\.modelPath))
            .union(selectedTask.flatMap { $0.state.isActive ? [$0.modelPath] : nil } ?? [])
    }

    func seedHistory(_ records: [TaskRecord], submissionUnresolved: Bool) {
        recent = records.sorted { $0.createdAt > $1.createdAt }
        startOutcomeUnknown = submissionUnresolved
    }

    func setSubmissionUnresolved(_ value: Bool) {
        startOutcomeUnknown = value
        if !value { error = nil }
    }

    func copyDrafts(from other: InferenceTaskCoordinator) {
        mediaReview = nil
        classificationDraft = other.classificationDraft
        embeddingDraft = other.embeddingDraft
        meshGenerationDraft = other.meshGenerationDraft
        musicDraft = other.musicDraft
        transcribeDraft = other.transcribeDraft
        speakDraft = other.speakDraft
        imageGenerationDraft = other.imageGenerationDraft
        imageUnderstandingDraft = other.imageUnderstandingDraft
        videoUnderstandingDraft = other.videoUnderstandingDraft
        videoGenerationDraft = other.videoGenerationDraft
    }

    /// Discover durable local jobs at app launch, including ones outside Recent tasks.
    @discardableResult
    func beginActiveTaskRecovery() -> Task<Void, Never>? {
        guard tracksLocalActivity else { return nil }
        if let recoveryRead { return recoveryRead }
        recoveringActiveTasks = true
        let revision = recordRevision
        let api = self.api
        let read = Task { [weak self] in
            do {
                let page = try await api.taskActiveList()
                guard let self else { return }
                for record in page.tasks where record.state.isActive && (self.recordRevisions[record.id] ?? 0) <= revision {
                    self.remember(record, fromHistory: true)
                }
                self.activeInventoryHasMore = page.hasMore
                self.recoveryError = nil
            } catch { self?.recoveryError = "Could not recover active tasks. \(AppHost.render(error))" }
            self?.recoveryRead = nil
            self?.recoveringActiveTasks = false
            self?.publishActivityStatusError()
        }
        recoveryRead = read
        return read
    }

    func retryFailedActiveTaskDiscovery() async {
        guard recoveryError != nil else { return }
        await beginActiveTaskRecovery()?.value
    }

    func refreshRecent() async {
        if let historyRead { await historyRead.value; return }
        let revision = recordRevision
        let uncertainSubmission = activity.submission.flatMap { $0.outcomeUnknown ? $0 : nil }
        if uncertainSubmission != nil { reviewedUncoveredSubmissionID = nil }
        let read = Task { [weak self] in
            guard let self else { return }
            var history: TaskPage?
            do {
                let page = try await self.readRecentTaskPage()
                history = page
                let wasActive = self.selectedTask?.state.isActive == true
                self.applyHistory(page, since: revision)
                self.historyError = nil
                if wasActive, let selected = self.selectedTask, selected.state == .succeeded {
                    await self.inspectSelected(id: selected.id)
                }
            } catch { self.historyError = AppHost.render(error) }
            if self.tracksLocalActivity, uncertainSubmission != nil || self.recoveryError != nil || self.activeInventoryHasMore {
                await self.beginActiveTaskRecovery()?.value
                if self.recoveryError == nil, let uncertainSubmission,
                   self.activity.submission?.id == uncertainSubmission.id {
                    if !self.activeInventoryHasMore || history.map({ Self.history($0, covers: uncertainSubmission.startedAt) }) == true {
                        self.clearUncertainSubmission()
                    } else if history != nil {
                        self.reviewedUncoveredSubmissionID = uncertainSubmission.id
                        self.error = "Start outcome unknown. The available history does not reach the attempted start."
                    }
                }
            }
            self.historyRead = nil
        }
        historyRead = read
        await read.value
    }

    private func readRecentTaskPage() async throws -> TaskPage {
        if let historyPageRead { return try await historyPageRead.value }
        let api = self.api
        let read = Task { try await api.taskList(limit: 100) }
        historyPageRead = read
        defer { historyPageRead = nil }
        return try await read.value
    }

    private static func history(_ page: TaskPage, covers submissionDate: Date) -> Bool {
        if !page.hasMore { return true }
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let plain = Date.ISO8601FormatStyle()
        return page.tasks.contains { record in
            guard isCanonicalID(record.id),
                  let createdAt = (try? fractional.parse(record.createdAt)) ?? (try? plain.parse(record.createdAt)) else { return false }
            return createdAt <= submissionDate
        }
    }

    @discardableResult
    func allowAnotherSubmission(afterReview id: UUID) -> Bool {
        guard reviewableUncertainSubmissionID == id else { return false }
        clearUncertainSubmission()
        return true
    }

    private func clearUncertainSubmission() {
        reviewedUncoveredSubmissionID = nil
        startOutcomeUnknown = false
        activity.submission = nil
        error = nil
    }

    func selectTask(id: String) async {
        guard let record = knownRecord(id) else { return }
        beginSelection(id: id, record: record)
        if record.state.isActive { await refresh(id: id) }
        else if record.state == .succeeded { await inspectSelected(id: id) }
    }

    private func beginSelection(id: String, record: TaskRecord?) {
        stopPlayback()
        selectedTaskID = id
        selectionRevision = UUID()
        selectedTask = record
        selectedResult = nil
        selectedRequest = nil
        verifiedResult = nil
        verifiedOutput = nil
        verifiedInput = nil
        embeddingResult = nil
        resultReadError = nil
    }

    func start(kind: TaskKind, model: LibraryModel, review: MediaReuseReview? = nil) async {
        guard canStart else { return }
        if kind == .classification { classificationDraft.showsValidation = true }
        needsEngineSetup = false
        guard model.readiness == .ready, kind.modelTaskType != nil, model.item.task?.type == kind.modelTaskType else {
            error = "Choose a Ready model with the matching task type."
            return
        }
        let request: TaskRequest
        do {
            switch kind {
            case .embedding: request = try embeddingDraft.request(modelPath: model.item.path)
            case .meshGeneration: request = try meshGenerationDraft.request(modelPath: model.item.path)
            case .classification: request = try classificationDraft.request(modelPath: model.item.path)
            case .musicGeneration: request = try musicDraft.request(modelPath: model.item.path)
            case .transcribe: request = try transcribeDraft.request(modelPath: model.item.path)
            case .speak: request = try speakDraft.request(modelPath: model.item.path)
            case .imageGeneration: request = try imageGenerationDraft.request(modelPath: model.item.path)
            case .imageUnderstanding: request = try imageUnderstandingDraft.request(modelPath: model.item.path)
            case .videoUnderstanding: request = try videoUnderstandingDraft.request(modelPath: model.item.path)
            case .videoGeneration: request = try videoGenerationDraft.request(modelPath: model.item.path)
            case .unsupported: throw TaskProtocolError.invalidRequest
            }
        }
        catch { self.error = AppHost.render(error); return }
        if let review, review.request != request {
            mediaReview = nil
            error = "The generation settings changed. Review this job again."
            return
        }
        stopPlayback()
        busy = true
        cancellationPending = false
        error = nil
        startOutcomeUnknown = false
        let submission = InferenceTaskSubmission(id: UUID(), kind: kind, modelPath: request.modelPath, startedAt: Date())
        let selectionAtStart = selectionRevision
        if tracksLocalActivity { activity.submission = submission }
        var invokedStart = false
        defer {
            busy = false
            cancellationPending = false
            if !startOutcomeUnknown && activity.submission?.id == submission.id { activity.submission = nil }
        }
        do {
            let adaptive = request.parameters["denoiser_cache"]?.stringValue == "adaptive"
            let capabilities = adaptive ? try await api.taskMediaCapabilities(modelPath: request.modelPath) : try await api.taskCapabilities()
            guard !cancellationPending, !Task.isCancelled else { mediaReview = nil; return }
            if adaptive { mediaCapabilities.record(capabilities, path: request.modelPath) }
            if let reason = capabilities.unavailabilityReason(for: request) {
                needsEngineSetup = true
                error = "\(reason) Open Health and run the setup assistant to select a compatible engine, then try again. Your inputs are retained."
                return
            }
            if adaptive {
                try capabilities.validateReuse(request)
                guard let binding = capabilities.model else { throw TaskProtocolError.invalidRequest }
                if let review {
                    guard review.binding == binding else {
                        mediaReview = nil
                        error = "The model config changed. Refresh its settings and review this job again."
                        return
                    }
                } else {
                    mediaReview = MediaReuseReview(request: request, binding: binding)
                    return
                }
            }
            mediaReview = nil
            guard !hasActiveLocalTask, !recoveringActiveTasks else { return }
            invokedStart = true
            let record = try await api.taskStart(request)
            guard Self.isCanonicalID(record.id) else { throw TaskStartOutcomeUnknown() }
            if !recordMatchesRequest(record, request: request) {
                remember(record)
                if selectionRevision == selectionAtStart { beginSelection(id: record.id, record: knownRecord(record.id)) }
                error = "The engine returned a task whose type or model does not match this request. Its recorded ID is available for inspection."
                return
            }
            await acceptStartedRecord(record, submissionID: submission.id, selectionAtStart: selectionAtStart)
        } catch is TaskStartOutcomeUnknown {
            startOutcomeUnknown = true
            if tracksLocalActivity { activity.submission?.outcomeUnknown = true }
            error = "Start outcome unknown. Refresh Recent tasks before starting again."
            if tracksLocalActivity {
                Task { [weak self] in await self?.refreshRecent() }
            }
        } catch let engine as TaskEngineError {
            if invokedStart, let known = engine.task, Self.isCanonicalID(known.id) {
                if recordMatchesRequest(known, request: request) {
                    await acceptStartedRecord(known, submissionID: submission.id, selectionAtStart: selectionAtStart)
                } else { remember(known) }
            }
            error = engine.localizedDescription
        } catch {
            mediaReview = nil
            self.error = AppHost.render(error)
        }
    }

    private func recordMatchesRequest(_ record: TaskRecord, request: TaskRequest) -> Bool {
        record.isSupported && record.kind == request.kind
            && Quarantine.resolve(record.modelPath) == Quarantine.resolve(request.modelPath)
    }

    private func acceptStartedRecord(_ record: TaskRecord, submissionID: UUID, selectionAtStart: UUID) async {
        remember(record, acceptingSubmissionID: submissionID)
        if selectionRevision == selectionAtStart { beginSelection(id: record.id, record: knownRecord(record.id)) }
        if tracksLocalActivity, record.state.isActive { scheduleInitialSettlementCheck(id: record.id) }
        if cancellationPending && record.state.isActive { await cancel(id: record.id) }
        else if record.state == .succeeded, selectedTaskID == record.id { await inspectSelected(id: record.id) }
    }

    func requestCancelDuringStart() { if busy { cancellationPending = true } }

    func cancel(id: String) async {
        guard let known = knownRecord(id), known.state.isActive, !known.cancelRequested,
              cancellingIDs.insert(id).inserted else { return }
        defer { cancellingIDs.remove(id) }
        cancellationPending = false
        do {
            var record = try await api.taskCancel(id: id)
            try validateRecord(record, for: id, known: known)
            if record.state.isActive { record.progress = knownRecord(id)?.progress }
            remember(record)
            error = nil
            if record.state == .succeeded, selectedTaskID == id { await inspectSelected(id: id) }
        }
        catch { self.error = "Cancel requested; current engine status could not be read: \(AppHost.render(error))" }
    }

    func refresh(id: String) async {
        guard Self.isCanonicalID(id) else { return }
        if let current = statusReads[id] { await current.value; return }
        let api = self.api
        let revision = recordRevisions[id]
        let known = knownRecord(id)
        let read = Task { [weak self] in
            var readFailed = false
            var readSuccess = false
            do {
                let record = try await api.taskStatus(id: id)
                guard let self else { return }
                if self.recordRevisions[id] == revision {
                    try self.validateRecord(record, for: id, known: known)
                    guard record.state.isSupported || known?.state.isActive != true else { throw TaskProtocolError.unsupportedCapability }
                    self.statusReadErrors[id] = nil
                    self.consecutiveStatusFailures[id] = nil
                    self.remember(record)
                    readSuccess = record.state == .succeeded
                }
            } catch {
                if let self, self.recordRevisions[id] == revision {
                    readFailed = true
                    self.statusReadErrors[id] = AppHost.render(error)
                    if self.localPollers[id] != nil {
                        self.consecutiveStatusFailures[id] = min((self.consecutiveStatusFailures[id] ?? 0) + 1, 4)
                    }
                }
            }
            guard let self else { return }
            self.scheduleNextStatusCheck(id: id)
            self.publishActivityStatusError()
            if readFailed { await self.reconcileLocalTaskLedger(for: id) }
            self.statusReads[id] = nil
            if readSuccess, self.selectedTaskID == id, self.selectedTask?.state == .succeeded, self.selectedResult == nil {
                await self.inspectSelected(id: id)
            }
        }
        statusReads[id] = read
        await read.value
    }

    func inspect(id: String) async {
        guard Self.isCanonicalID(id) else { return }
        if selectedTaskID != id { beginSelection(id: id, record: knownRecord(id)) }
        if selectedTask == nil { await refresh(id: id); return }
        await inspectSelected(id: id)
    }

    private func inspectSelected(id: String) async {
        guard selectedTaskID == id, let record = selectedTask, record.state == .succeeded else { return }
        let selection = selectionRevision
        let inspection = UUID()
        inspectionRevision = inspection
        do {
            let response = try await api.taskResult(id: id)
            try validateRecord(response.task, for: id, known: record)
            guard response.task.state == .succeeded else { throw TaskArtifactVerificationError.unavailable }
            let json = try await TaskArtifactVerifier.verify(reference: response.artifact, taskID: id, root: artifactRoot)
            let payload = try verifiedResultPayload(response, artifact: json)
            var output: VerifiedTaskArtifact?
            var input: VerifiedTaskArtifact?
            var embedding: EmbeddingTaskResult?
            if response.task.kind == .embedding {
                guard let payload else { throw TaskArtifactVerificationError.invalidJSON }
                embedding = try await Task.detached(priority: .userInitiated) { try EmbeddingTaskResult(raw: payload) }.value
            }
            if response.task.kind == .meshGeneration {
                guard payload?.objectValue?["schema"]?.stringValue == "mesh/1",
                      let raw = payload?.objectValue?["output_artifact"],
                      let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(raw)),
                      URL(fileURLWithPath: reference.path).lastPathComponent == "output.glb" else {
                    throw TaskArtifactVerificationError.invalidReference
                }
                output = try await TaskArtifactVerifier.verifyMesh(reference: reference, taskID: id, root: artifactRoot)
            }
            if response.task.kind == .speak || response.task.kind == .musicGeneration,
               let raw = payload?.objectValue?["output_artifact"],
               let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(raw)) {
                if URL(fileURLWithPath: reference.path).lastPathComponent == "output.wav" {
                    output = try await TaskArtifactVerifier.verify(reference: reference, taskID: id, root: artifactRoot)
                }
            }
            if response.task.kind == .imageGeneration,
               let raw = payload?.objectValue?["output_artifact"],
               let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(raw)) {
                guard URL(fileURLWithPath: reference.path).lastPathComponent == "output.png" else {
                    throw TaskArtifactVerificationError.invalidReference
                }
                output = try await TaskArtifactVerifier.verifyPNG(reference: reference, taskID: id, root: artifactRoot)
            }
            if response.task.kind == .videoGeneration,
               let raw = payload?.objectValue?["output_artifact"],
               let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(raw)) {
                guard URL(fileURLWithPath: reference.path).lastPathComponent == "output.mp4" else {
                    throw TaskArtifactVerificationError.invalidReference
                }
                output = try await TaskArtifactVerifier.verifyVideo(reference: reference, taskID: id, root: artifactRoot)
            }
            if let recorded = response.task.inputArtifacts {
                guard recorded.isValid(for: response.task.kind),
                      let returned = payload?.objectValue?["input_artifacts"],
                      let named = try? JSONDecoder().decode(TaskInputArtifacts.self, from: JSONEncoder().encode(returned)),
                      named == recorded else { throw TaskArtifactVerificationError.invalidReference }
                if let image = recorded.imagePath {
                    input = try await TaskArtifactVerifier.verifyImage(reference: image, taskID: id, root: artifactRoot)
                }
            } else if response.task.kind == .transcribe || response.task.kind == .imageUnderstanding || response.task.kind == .meshGeneration {
                guard let recorded = response.task.inputArtifact,
                      let returned = payload?.objectValue?["input_artifact"],
                      let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(returned)),
                      reference == recorded else { throw TaskArtifactVerificationError.invalidReference }
                input = response.task.kind != .transcribe
                    ? try await TaskArtifactVerifier.verifyImage(reference: recorded, taskID: id, root: artifactRoot)
                    : try await TaskArtifactVerifier.verify(reference: recorded, taskID: id, root: artifactRoot)
            }
            if response.task.kind == .videoUnderstanding {
                guard let recorded = response.task.inputArtifact,
                      let returned = payload?.objectValue?["input_artifact"],
                      let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(returned)),
                      reference == recorded else { throw TaskArtifactVerificationError.invalidReference }
                input = try await TaskArtifactVerifier.verifyVideo(reference: recorded, taskID: id, root: artifactRoot)
            }
            var savedRequest: TaskRequest?
            if response.task.kind == .meshGeneration || response.task.kind == .videoGeneration,
               let artifact = try? await TaskArtifactVerifier.verify(reference: response.task.request, taskID: id, root: artifactRoot),
               let data = artifact.json.flatMap({ try? JSONEncoder().encode($0) }),
               let request = try? JSONDecoder().decode(TaskRequest.self, from: data),
               (try? request.validate()) != nil, request.kind == response.task.kind,
               request.modelPath == response.task.modelPath { savedRequest = request }
            guard selectionRevision == selection, inspectionRevision == inspection, selectedTask?.result == record.result else { return }
            selectedResult = response
            selectedRequest = savedRequest
            verifiedResult = json
            verifiedOutput = output
            verifiedInput = input
            embeddingResult = embedding
            resultReadError = nil
        } catch {
            if selectionRevision == selection, inspectionRevision == inspection { resultReadError = AppHost.render(error) }
        }
    }

    func reuse(id: String, for model: LibraryModel) async {
        guard let record = recent.first(where: { $0.id == id }) ?? (selectedTask?.id == id ? selectedTask : nil) else {
            error = "This task is no longer in Recent tasks. Refresh the list and try again."
            return
        }
        guard model.readiness == .ready, model.item.task?.type == record.kind.modelTaskType,
              model.item.path == record.modelPath else {
            error = "Reuse requires a Ready model with the same task type. The saved result remains available."
            return
        }
        guard record.inputArtifacts == nil else {
            error = "Reuse is unavailable for tasks with conditioning inputs. The saved result remains available."
            return
        }
        do {
            let verification = try await api.taskVerifyModel(id: id)
            guard verification.matches, Quarantine.resolve(verification.modelPath) == Quarantine.resolve(model.item.path) else {
                error = "The saved task belongs to a different model identity. The result remains available."
                return
            }
            let artifact = try await TaskArtifactVerifier.verify(reference: record.request, taskID: id, root: artifactRoot)
            guard let request = artifact.request, request.kind == record.kind, Quarantine.resolve(request.modelPath) == Quarantine.resolve(model.item.path) else { throw TaskProtocolError.invalidRequest }
            switch request.kind {
            case .embedding: try embeddingDraft.load(request)
            case .meshGeneration:
                guard let input = record.inputArtifact else { throw TaskArtifactVerificationError.unavailable }
                _ = try await TaskArtifactVerifier.verifyImage(reference: input, taskID: id, root: artifactRoot)
                try meshGenerationDraft.load(request, retainedImagePath: input.path)
            case .classification: try classificationDraft.load(request)
            case .musicGeneration: try musicDraft.load(request)
            case .transcribe:
                guard let input = record.inputArtifact else { throw TaskArtifactVerificationError.unavailable }
                _ = try await TaskArtifactVerifier.verify(reference: input, taskID: id, root: artifactRoot)
                try transcribeDraft.load(request, retainedAudioPath: input.path)
            case .speak: try speakDraft.load(request)
            case .imageGeneration: try imageGenerationDraft.load(request)
            case .imageUnderstanding:
                guard let input = record.inputArtifact else { throw TaskArtifactVerificationError.unavailable }
                _ = try await TaskArtifactVerifier.verifyImage(reference: input, taskID: id, root: artifactRoot)
                try imageUnderstandingDraft.load(request, retainedImagePath: input.path)
            case .videoGeneration: try videoGenerationDraft.load(request)
            case .videoUnderstanding:
                guard let input = record.inputArtifact else { throw TaskArtifactVerificationError.unavailable }
                _ = try await TaskArtifactVerifier.verifyVideo(reference: input, taskID: id, root: artifactRoot)
                try videoUnderstandingDraft.load(request, retainedVideoPath: input.path)
            case .unsupported: throw TaskProtocolError.invalidRequest
            }
            lastReusedTaskKind = request.kind
            reuseRevision = UUID()
            error = nil
        } catch { self.error = "This task request cannot be safely reused: \(AppHost.render(error))" }
    }

    func export(id: String, to destination: URL) async throws {
        let response = try await api.taskResult(id: id)
        let result = try await TaskArtifactVerifier.verify(reference: response.artifact, taskID: id, root: artifactRoot)
        guard let raw = try verifiedResultPayload(response, artifact: result), case .object(let fields) = raw else { throw TaskArtifactVerificationError.invalidJSON }
        if response.task.kind == .embedding { _ = try EmbeddingTaskResult(raw: raw) }
        let safeFields = fields.filter { key, _ in
            let normalized = key.lowercased()
            return !normalized.contains("path") && !normalized.contains("artifact")
                && !["audio", "model", "request", "input", "prompt", "command", "argv"].contains(normalized)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(JSONValue.object(safeFields))
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
    }

    func exportRequest(id: String, to destination: URL) async throws {
        let response = try await api.taskResult(id: id)
        let artifact = try await TaskArtifactVerifier.verify(reference: response.task.request, taskID: id, root: artifactRoot)
        guard let json = artifact.json else { throw TaskArtifactVerificationError.invalidRequest }
        let request = try JSONDecoder().decode(TaskRequest.self, from: JSONEncoder().encode(json))
        try request.validate()
        guard request.kind == response.task.kind, request.modelPath == response.task.modelPath else { throw TaskArtifactVerificationError.invalidRequest }
        try await TaskArtifactVerifier.exportFile(reference: response.task.request, taskID: id, root: artifactRoot, to: destination)
    }

    func exportAudio(id: String, to destination: URL) async throws {
        let response = try await api.taskResult(id: id)
        guard response.task.kind == .speak || response.task.kind == .musicGeneration else {
            throw TaskArtifactVerificationError.unavailable
        }
        let result = try await TaskArtifactVerifier.verify(reference: response.artifact, taskID: id, root: artifactRoot)
        guard let raw = try verifiedResultPayload(response, artifact: result)?.objectValue?["output_artifact"],
              let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(raw)) else {
            throw TaskArtifactVerificationError.unavailable
        }
        guard URL(fileURLWithPath: reference.path).lastPathComponent == "output.wav" else {
            throw TaskArtifactVerificationError.invalidReference
        }
        let output = try await TaskArtifactVerifier.verify(reference: reference, taskID: id, root: artifactRoot)
        guard output.url.pathExtension.lowercased() == "wav" else { throw TaskArtifactVerificationError.invalidReference }
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.copyItem(at: output.url, to: destination)
    }

    func exportMesh(id: String, to destination: URL) async throws {
        let response = try await api.taskResult(id: id)
        guard response.task.kind == .meshGeneration else { throw TaskArtifactVerificationError.unavailable }
        let result = try await TaskArtifactVerifier.verify(reference: response.artifact, taskID: id, root: artifactRoot)
        guard let payload = try verifiedResultPayload(response, artifact: result)?.objectValue,
              payload["schema"]?.stringValue == "mesh/1", let raw = payload["output_artifact"],
              let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(raw)),
              URL(fileURLWithPath: reference.path).lastPathComponent == "output.glb" else {
            throw TaskArtifactVerificationError.invalidReference
        }
        try await TaskArtifactVerifier.exportMesh(reference: reference, taskID: id, root: artifactRoot, to: destination)
    }

    func exportImage(id: String, to destination: URL) async throws {
        let response = try await api.taskResult(id: id)
        guard response.task.kind == .imageGeneration else { throw TaskArtifactVerificationError.unavailable }
        let result = try await TaskArtifactVerifier.verify(reference: response.artifact, taskID: id, root: artifactRoot)
        guard let raw = try verifiedResultPayload(response, artifact: result)?.objectValue?["output_artifact"],
              let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(raw)) else {
            throw TaskArtifactVerificationError.unavailable
        }
        guard URL(fileURLWithPath: reference.path).lastPathComponent == "output.png" else {
            throw TaskArtifactVerificationError.invalidReference
        }
        let output = try await TaskArtifactVerifier.verifyPNG(reference: reference, taskID: id, root: artifactRoot)
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.copyItem(at: output.url, to: destination)
    }

    func exportVideo(id: String, to destination: URL) async throws {
        let response = try await api.taskResult(id: id)
        guard response.task.kind == .videoGeneration else { throw TaskArtifactVerificationError.unavailable }
        let result = try await TaskArtifactVerifier.verify(reference: response.artifact, taskID: id, root: artifactRoot)
        guard let raw = try verifiedResultPayload(response, artifact: result)?.objectValue?["output_artifact"],
              let reference = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(raw)) else {
            throw TaskArtifactVerificationError.unavailable
        }
        guard URL(fileURLWithPath: reference.path).lastPathComponent == "output.mp4" else {
            throw TaskArtifactVerificationError.invalidReference
        }
        let output = try await TaskArtifactVerifier.verifyVideo(reference: reference, taskID: id, root: artifactRoot)
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.copyItem(at: output.url, to: destination)
    }

    func startPolling(id: String, owner: String = "default") {
        guard !tracksLocalActivity else { return }
        guard selectedTask?.id == id, selectedTask?.state.isActive == true else {
            stopPolling(owner: owner)
            return
        }
        pollingOwners.insert(owner)
        guard pollingTaskID != id || pollingTask == nil else { return }
        cancelPollingTask()
        pollingTaskID = id
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.pollInterval else { return }
                do { try await Task.sleep(for: interval) } catch { return }
                guard !Task.isCancelled, let self,
                      self.selectedTask?.id == id, self.selectedTask?.state.isActive == true else { return }
                await self.refresh(id: id)
            }
            if !Task.isCancelled, let self, self.pollingTaskID == id {
                self.pollingTask = nil
                self.pollingTaskID = nil
            }
        }
    }

    func stopPolling(owner: String) {
        pollingOwners.remove(owner)
        if pollingOwners.isEmpty { cancelPollingTask() }
    }

    func stopPolling() {
        pollingOwners.removeAll()
        cancelPollingTask()
    }

    private func cancelPollingTask() {
        pollingTask?.cancel()
        pollingTask = nil
        pollingTaskID = nil
    }

    func stopPlayback() { audio.stop(); video.stop() }

    func stageRecipe(_ recipe: TaskRecipe, modelPath: String) throws {
        guard !busy else { throw TaskRecipeError.changed }
        let request = try recipe.request(modelPath)
        switch recipe.kind {
        case .classification:
            var draft = ClassificationDraft()
            try draft.load(request)
            classificationDraft = draft
            importedClassification = recipe
        case .musicGeneration:
            var draft = MusicTaskDraft()
            try draft.load(request)
            musicDraft = draft
        default: throw TaskRecipeError.unsupported
        }
    }

    /// A review only describes the selected terminal record. Never transfer a rating to a later run.
    func reviewInput(for task: TaskRecord) async throws -> TaskReviewInput {
        let selection = selectionRevision
        guard selectedTask == task, selectedStatusError == nil, resultReadError == nil,
              let shown = selectedResult, shown.task.id == task.id, shown.artifact == task.result,
              verifiedResult?.reference == shown.artifact else { throw TaskRecipeError.changed }
        let latest = try await api.taskResult(id: task.id)
        try validateRecord(latest.task, for: task.id, known: task)
        guard latest.artifact == shown.artifact, latest.task.result == task.result,
              latest.task.state == .succeeded, !latest.task.cancelRequested,
              !latest.task.executionUnresolved, latest.task.error == nil else { throw TaskRecipeError.changed }
        let input = try await TaskReviewInput.verify(task, root: artifactRoot)
        guard selection == selectionRevision, selectedTask == task, selectedResult == shown,
              selectedStatusError == nil, resultReadError == nil,
              input.evidence.audioHash == verifiedOutput?.reference.sha256 else { throw TaskRecipeError.changed }
        return input
    }

    private func verifiedResultPayload(_ response: TaskResultResponse, artifact: VerifiedTaskArtifact) throws -> JSONValue? {
        guard let verified = artifact.json else {
            guard response.result == nil else { throw TaskArtifactVerificationError.invalidJSON }
            return nil
        }
        if let inline = response.result, inline != verified { throw TaskArtifactVerificationError.invalidJSON }
        return verified
    }

    func isDraftValid(for kind: TaskKind) -> Bool {
        switch kind {
        case .embedding: embeddingDraft.validationError == nil
        case .meshGeneration: meshGenerationDraft.validationError == nil
        case .classification: classificationDraft.validationError == nil
        case .musicGeneration: musicDraft.validationError == nil
        case .transcribe: transcribeDraft.validationError == nil
        case .speak: speakDraft.validationError == nil
        case .imageGeneration: imageGenerationDraft.validationError == nil
        case .imageUnderstanding: imageUnderstandingDraft.validationError == nil
        case .videoUnderstanding: videoUnderstandingDraft.validationError == nil
        case .videoGeneration: videoGenerationDraft.validationError == nil
        case .unsupported: false
        }
    }

    private static func isCanonicalID(_ id: String) -> Bool { UUID(uuidString: id)?.uuidString.lowercased() == id }

    private func knownRecord(_ id: String) -> TaskRecord? {
        if selectedTask?.id == id { return selectedTask }
        return activity.records.first { $0.id == id } ?? recent.first { $0.id == id }
    }

    private func validateRecord(_ record: TaskRecord, for id: String, known: TaskRecord?) throws {
        guard record.id == id else { throw TaskProtocolError.invalidIdentifier }
        if let known {
            guard record.kind == known.kind, record.modelPath == known.modelPath,
                  record.createdAt == known.createdAt, record.request == known.request,
                  record.identity == known.identity else { throw TaskProtocolError.unsupportedCapability }
        }
    }

    private func canReconcileLocalReceipt(_ record: TaskRecord, includeRunning: Bool = false) -> Bool {
        guard tracksLocalActivity, record.isSupported,
              let current = knownRecord(record.id), current.state.isActive, record.schema == current.schema,
              (try? validateRecord(record, for: current.id, known: current)) != nil else { return false }
        if record.state.isActive { return includeRunning && current.state == .starting && record.state == .running }
        return record.completedAt?.isEmpty == false
    }

    private func scheduleInitialSettlementCheck(id: String) {
        let delay = min(pollInterval * 2, .seconds(4))
        let api = self.api
        // Start the read independently of the window's rendering and the ordinary status poll.
        initialSettlementChecks[id] = Task.detached(priority: .userInitiated) { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            let page = try? await api.taskList(limit: 100)
            guard !Task.isCancelled else { return }
            await self?.applyInitialSettlement(page, id: id)
        }
    }

    private func applyInitialSettlement(_ page: TaskPage?, id: String) async {
        initialSettlementChecks[id] = nil
        guard let record = page?.tasks.first(where: { $0.id == id }),
              canReconcileLocalReceipt(record, includeRunning: true) else { return }
        remember(record, fromHistory: true)
        if record.state == .succeeded, selectedTaskID == id { await inspectSelected(id: id) }
    }

    private func reconcileLocalTaskLedger(for id: String) async {
        guard tracksLocalActivity, knownRecord(id)?.state.isActive == true else { return }
        if let ledgerSettlementRead { await ledgerSettlementRead.value; return }
        let now = clock.now
        if let previous = lastSettlementCheck[id], previous.duration(to: now) < .seconds(15) { return }
        for record in activity.records where record.state.isActive { lastSettlementCheck[record.id] = now }
        let read = Task { [weak self] in
            guard let self else { return }
            guard let page = try? await self.readRecentTaskPage() else {
                self.ledgerSettlementRead = nil
                return
            }
            var selectedSettlementID: String?
            for record in page.tasks where self.canReconcileLocalReceipt(record, includeRunning: true) {
                self.remember(record, fromHistory: true)
                if self.selectedTaskID == record.id, record.state == .succeeded { selectedSettlementID = record.id }
            }
            self.ledgerSettlementRead = nil
            if let selectedSettlementID { await self.inspectSelected(id: selectedSettlementID) }
        }
        ledgerSettlementRead = read
        await read.value
    }

    private func applyHistory(_ page: TaskPage, since revision: UInt64) {
        var listed: Set<String> = []
        var rows: [TaskRecord] = []
        for record in page.tasks where Self.isCanonicalID(record.id) && listed.insert(record.id).inserted {
            // The engine never transitions a terminal receipt. A matching terminal row may settle
            // a record even if a status reply advanced its active state during this read.
            if (recordRevisions[record.id] ?? 0) <= revision || canReconcileLocalReceipt(record) {
                rows.append(remember(record, fromHistory: true, updateRecent: false) ?? record)
            } else if let known = knownRecord(record.id) {
                rows.append(known)
            }
        }
        rows += recent.filter { record in
            !listed.contains(record.id) && (recordRevisions[record.id] ?? 0) > revision
        }
        let historyIDs = Set(rows.map(\.id))
        rows += activity.records.filter { $0.state.isActive && !historyIDs.contains($0.id) }
        recent = rows.sorted(by: Self.newestFirst)
        hasMoreRecent = page.hasMore
        let retained = Set(recent.map(\.id) + activity.records.map(\.id) + Array(statusReads.keys) + [selectedTaskID].compactMap { $0 })
        recordRevisions = recordRevisions.filter { retained.contains($0.key) }
        statusReadErrors = statusReadErrors.filter { retained.contains($0.key) }
    }

    @discardableResult
    private func remember(_ input: TaskRecord, fromHistory: Bool = false, updateRecent: Bool = true,
                          acceptingSubmissionID: UUID? = nil) -> TaskRecord? {
        var record = input
        guard Self.isCanonicalID(record.id) else { return nil }
        let previous = knownRecord(record.id)
        guard (try? validateRecord(record, for: record.id, known: previous)) != nil else { return previous }
        if let previous, previous.state.isSupported {
            if !previous.state.isActive, previous.state != record.state { return previous }
            if !record.state.isSupported { return previous }
            if previous.state == .running, record.state == .starting { return previous }
            if previous.cancelRequested, !record.cancelRequested, record.state.isActive { return previous }
            if fromHistory && record.state.isActive { record.progress = record.progress ?? previous.progress }
        }
        if tracksLocalActivity {
            if record.state.isActive, let progress = record.progress { lastTaskProgress[record.id] = progress }
            if !record.state.isActive {
                let lastProgress = lastTaskProgress.removeValue(forKey: record.id) ?? previous?.progress
                record.progress = record.progress ?? lastProgress
                if record.state.isSupported, statusReadErrors[record.id] != nil { statusReadErrors[record.id] = nil }
            }
        }
        if previous != record {
            recordRevision &+= 1
            recordRevisions[record.id] = recordRevision
        }
        if selectedTaskID == record.id, selectedTask != record { selectedTask = record }
        if updateRecent {
            if let index = recent.firstIndex(where: { $0.id == record.id }) {
                if recent[index] != record { recent[index] = record }
            }
            else { recent.insert(record, at: 0) }
        }
        if tracksLocalActivity {
            var updated = activity
            updated.records.removeAll { $0.id == record.id }
            updated.records.append(record)
            updated.records.sort(by: Self.newestFirst)
            let settled = updated.records.filter { !$0.state.isActive }.prefix(8)
            let kept = Set(settled.map(\.id))
            updated.records.removeAll { !$0.state.isActive && !kept.contains($0.id) }
            let ids = Set(updated.records.map(\.id))
            updated.acceptedTaskIDs = updated.acceptedTaskIDs.filter { ids.contains($0.value) }
            if let acceptingSubmissionID {
                updated.acceptedTaskIDs = updated.acceptedTaskIDs.filter { $0.value != record.id }
                updated.acceptedTaskIDs[acceptingSubmissionID] = record.id
                updated.submission = nil
            }
            if updated != activity { activity = updated }
            updateLocalPoller(for: record)
        } else if pollingTaskID == record.id && !record.state.isActive {
            stopPolling()
        }
        return record
    }

    private static func newestFirst(_ lhs: TaskRecord, _ rhs: TaskRecord) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.id > rhs.id
    }

    private func updateLocalPoller(for record: TaskRecord) {
        let id = record.id
        guard record.state.isActive else {
            localPollers.removeValue(forKey: id)?.cancel()
            initialSettlementChecks.removeValue(forKey: id)?.cancel()
            lastSettlementCheck[id] = nil
            nextStatusCheck[id] = nil
            consecutiveStatusFailures[id] = nil
            publishActivityStatusError()
            return
        }
        guard localPollers[id] == nil else { return }
        scheduleNextStatusCheck(id: id)
        localPollers[id] = Task { [weak self] in
            while !Task.isCancelled {
                guard let deadline = self?.nextStatusCheck[id] else { return }
                do { try await Task.sleep(until: deadline, clock: ContinuousClock()) } catch { return }
                guard let self, !Task.isCancelled, let next = self.nextStatusCheck[id] else { return }
                if next <= self.clock.now { await self.refresh(id: id) }
            }
        }
    }

    private func scheduleNextStatusCheck(id: String) {
        guard tracksLocalActivity, knownRecord(id)?.state.isActive == true else { return }
        let multiplier = 1 << (consecutiveStatusFailures[id] ?? 0)
        nextStatusCheck[id] = clock.now.advanced(by: min(pollInterval * multiplier, .seconds(30)))
    }

    private func publishActivityStatusError() {
        guard tracksLocalActivity else { return }
        let unavailable = activity.records.filter { $0.state.isActive && statusReadErrors[$0.id] != nil }
        var updated = activity
        updated.unavailableTaskIDs = Set(unavailable.map(\.id))
        updated.statusError = recoveryError ?? unavailable.first.flatMap { statusReadErrors[$0.id] }
        updated.recoveryCoverageNote = activeInventoryHasMore ? "The engine returned a limited list. Older active jobs may be outside this list." : nil
        if updated != activity { activity = updated }
    }
}

extension TaskKind {
    var modelTaskType: ModelTaskType? {
        switch self {
        case .embedding: .embedding
        case .meshGeneration: .meshGeneration
        case .classification: .classification
        case .musicGeneration: .musicGeneration
        case .transcribe: .speechToText
        case .speak: .textToSpeech
        case .imageGeneration: .imageGeneration
        case .imageUnderstanding: .visionLanguage
        case .videoUnderstanding: .visionLanguage
        case .videoGeneration: .videoGeneration
        case .unsupported: nil
        }
    }
}
