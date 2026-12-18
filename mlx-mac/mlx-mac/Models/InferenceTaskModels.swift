import Foundation

enum AudioGenerationPurpose: String, CaseIterable, Identifiable, Sendable {
    case music, soundEffects, ambience
    var id: String { rawValue }
    var label: String {
        switch self {
        case .music: return "Music"
        case .soundEffects: return "Sound effects"
        case .ambience: return "Ambience"
        }
    }
    private var prefix: String {
        switch self {
        case .music: return ""
        case .soundEffects: return "Sound effects only. No music, instruments, melody, rhythm, vocals or speech. "
        case .ambience: return "Environmental ambience only. No music, instruments, melody, rhythm, vocals or speech. "
        }
    }
    func caption(_ description: String) -> String { prefix + description }
    static func restore(_ caption: String) -> (Self, String) {
        for purpose in [Self.soundEffects, .ambience] where caption.hasPrefix(purpose.prefix) {
            return (purpose, String(caption.dropFirst(purpose.prefix.count)))
        }
        return (.music, caption)
    }
}

enum TaskKind: Equatable, Sendable {
    case classification
    case embedding
    case meshGeneration
    case musicGeneration
    case sourceSeparation
    case transcribe
    case speak
    case imageGeneration
    case imageSegmentation
    case imageUnderstanding
    case videoUnderstanding
    case videoGeneration
    case unsupported(String)

    var wireValue: String {
        switch self {
        case .classification: "classification"
        case .embedding: "embedding"
        case .meshGeneration: "mesh_generation"
        case .musicGeneration: "music_generation"
        case .sourceSeparation: "source_separation"
        case .transcribe: "transcribe"
        case .speak: "speak"
        case .imageGeneration: "image_generation"
        case .imageSegmentation: "image_segmentation"
        case .imageUnderstanding: "image_understanding"
        case .videoUnderstanding: "video_understanding"
        case .videoGeneration: "video_generation"
        case .unsupported(let value): value
        }
    }

    var isSupported: Bool {
        switch self {
        case .classification, .embedding, .meshGeneration, .musicGeneration, .sourceSeparation, .transcribe, .speak, .imageGeneration, .imageSegmentation, .imageUnderstanding, .videoUnderstanding, .videoGeneration: true
        case .unsupported: false
        }
    }
}

enum TaskProtocolError: Error, LocalizedError {
    case invalidRequest
    case invalidIdentifier
    case unsupportedCapability

    var errorDescription: String? {
        switch self {
        case .invalidRequest: "The task request does not match a supported task schema."
        case .invalidIdentifier: "Task identifiers must be canonical UUIDs."
        case .unsupportedCapability: "This mlx-agent task contract is not supported by this version of Workbench."
        }
    }
}

struct TaskEngineError: Error, LocalizedError, Sendable {
    let detail: TaskErrorDetail
    let task: TaskRecord?
    var errorDescription: String? { detail.message }
    var code: String { detail.code }
    var remediation: String { detail.remediation }
}

struct TaskStartOutcomeUnknown: Error, LocalizedError, Sendable {
    var errorDescription: String? { "The agent started, but Workbench could not read the task ID. Check Recent tasks before retrying." }
}

extension TaskKind: Codable {
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        switch value {
        case "classification": self = .classification
        case "embedding": self = .embedding
        case "mesh_generation": self = .meshGeneration
        case "music_generation": self = .musicGeneration
        case "source_separation": self = .sourceSeparation
        case "transcribe": self = .transcribe
        case "speak": self = .speak
        case "image_generation": self = .imageGeneration
        case "image_segmentation": self = .imageSegmentation
        case "image_understanding": self = .imageUnderstanding
        case "video_understanding": self = .videoUnderstanding
        case "video_generation": self = .videoGeneration
        default: self = .unsupported(value)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }
}

enum TaskState: Equatable, Sendable {
    case starting
    case running
    case succeeded
    case failed
    case cancelled
    case unsupported(String)

    var wireValue: String {
        switch self {
        case .starting: "starting"
        case .running: "running"
        case .succeeded: "succeeded"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .unsupported(let value): value
        }
    }

    var isSupported: Bool {
        if case .unsupported = self { return false }
        return true
    }

    var isActive: Bool { self == .starting || self == .running }
}

extension TaskState: Codable {
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        switch value {
        case "starting": self = .starting
        case "running": self = .running
        case "succeeded": self = .succeeded
        case "failed": self = .failed
        case "cancelled": self = .cancelled
        default: self = .unsupported(value)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }
}

enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    var objectValue: [String: JSONValue]? { if case .object(let value) = self { value } else { nil } }
    var arrayValue: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
    var integerValue: Int? {
        if case .number(let value) = self, value.isFinite, value.rounded(.towardZero) == value { Int(exactly: value) } else { nil }
    }
    fileprivate var isStateValue: Bool {
        switch self {
        case .string, .object, .array: true
        case .null, .bool, .number: false
        }
    }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer(), container.decodeNil() {
            self = .null
        } else if let container = try? decoder.singleValueContainer(), let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let container = try? decoder.singleValueContainer(), let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let container = try? decoder.singleValueContainer(), let value = try? container.decode(String.self) {
            self = .string(value)
        } else if var container = try? decoder.unkeyedContainer() {
            var values: [JSONValue] = []
            while !container.isAtEnd { values.append(try container.decode(JSONValue.self)) }
            self = .array(values)
        } else {
            let container = try decoder.container(keyedBy: JSONKey.self)
            var values: [String: JSONValue] = [:]
            for key in container.allKeys { values[key.stringValue] = try container.decode(JSONValue.self, forKey: key) }
            self = .object(values)
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer(); try container.encodeNil()
        case .bool(let value):
            var container = encoder.singleValueContainer(); try container.encode(value)
        case .number(let value):
            var container = encoder.singleValueContainer(); try container.encode(value)
        case .string(let value):
            var container = encoder.singleValueContainer(); try container.encode(value)
        case .array(let values):
            var container = encoder.unkeyedContainer()
            for value in values { try container.encode(value) }
        case .object(let values):
            var container = encoder.container(keyedBy: JSONKey.self)
            for (key, value) in values { try container.encode(value, forKey: JSONKey(stringValue: key)!) }
        }
    }

    private struct JSONKey: CodingKey, Hashable {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
}

struct TaskRequest: Codable, Equatable, Sendable {
    let schema: String
    let kind: TaskKind
    let modelPath: String
    let parameters: [String: JSONValue]

    init(kind: TaskKind, modelPath: String, parameters: [String: JSONValue]) {
        self.schema = [.embedding, .meshGeneration, .sourceSeparation, .imageSegmentation, .transcribe, .speak, .imageGeneration, .imageUnderstanding, .videoUnderstanding, .videoGeneration].contains(kind) ? "task-request/2" : "task-request/1"
        self.kind = kind
        self.modelPath = modelPath
        self.parameters = parameters
    }

    var isSupported: Bool {
        switch (schema, kind) {
        case ("task-request/1", .classification), ("task-request/1", .musicGeneration),
             ("task-request/2", .transcribe), ("task-request/2", .speak),
             ("task-request/2", .imageGeneration), ("task-request/2", .imageUnderstanding): true
        case ("task-request/2", .videoUnderstanding), ("task-request/2", .videoGeneration): true
        case ("task-request/2", .embedding), ("task-request/2", .meshGeneration),
             ("task-request/2", .sourceSeparation), ("task-request/2", .imageSegmentation): true
        default: false
        }
    }

    func validate() throws {
        guard isSupported, Self.absolutePath(modelPath) else { throw TaskProtocolError.invalidRequest }
        switch kind {
        case .embedding:
            try EmbeddingTaskDraft.validate(parameters)
        case .meshGeneration:
            try MeshGenerationTaskDraft.validate(parameters)
        case .classification:
            guard Set(parameters.keys) == ["state", "questions"],
                  let state = parameters["state"], state.isStateValue,
                  let questions = parameters["questions"]?.objectValue, !questions.isEmpty else {
                throw TaskProtocolError.invalidRequest
            }
            for question in questions.values {
                guard let fields = question.objectValue,
                      let type = fields["type"]?.stringValue,
                      fields["instructions"] != nil else { throw TaskProtocolError.invalidRequest }
                let criteria = fields["criteria"]
                switch type {
                case "choice":
                    guard (criteria?.arrayValue?.count ?? criteria?.objectValue?.count ?? 0) >= 2 else { throw TaskProtocolError.invalidRequest }
                case "score":
                    guard (criteria?.arrayValue?.count ?? 0) >= 2 else { throw TaskProtocolError.invalidRequest }
                case "noul":
                    guard criteria == nil || criteria?.objectValue != nil else { throw TaskProtocolError.invalidRequest }
                default: throw TaskProtocolError.invalidRequest
                }
            }
        case .musicGeneration:
            typealias Rules = InferenceSettings.Music
            let allowed: Set<String> = [
                "caption", "lyrics", "duration", "steps", "seed", "bpm", "time_signature",
                "reference", "key", "keep_caption", "guidance", "shift", "planner_mode",
                "planner_temp", "language", "lora", "task", "source", "cover_strength",
                "repaint_start", "repaint_end", "tracks",
            ]
            guard Set(parameters.keys).isSubset(of: allowed),
                  let caption = parameters["caption"]?.stringValue, Rules.caption.accepts(caption),
                  parameters["lyrics"] == nil || parameters["lyrics"]?.stringValue.map(Rules.lyrics.accepts) == true,
                  parameters["duration"] == nil || parameters["duration"]?.numberValue.map(Rules.duration.accepts) == true,
                  parameters["steps"] == nil || parameters["steps"]?.integerValue.map({ (1...64).contains($0) }) == true,
                  parameters["seed"] == nil || parameters["seed"]?.integerValue.map(InferenceSettings.seed.accepts) == true,
                  parameters["bpm"] == nil || parameters["bpm"]?.integerValue.map({ (30...300).contains($0) }) == true,
                  parameters["time_signature"] == nil || parameters["time_signature"]?.integerValue.map({ [2, 3, 4, 6].contains($0) }) == true,
                  parameters["key"] == nil || parameters["key"]?.stringValue != nil,
                  parameters["keep_caption"] == nil || parameters["keep_caption"]?.boolValue != nil,
                  parameters["guidance"] == nil || parameters["guidance"]?.numberValue.map({ $0.isFinite && (0.0...20.0).contains($0) }) == true,
                  parameters["shift"] == nil || parameters["shift"]?.numberValue.map({ $0.isFinite && (0.1...10.0).contains($0) }) == true,
                  parameters["planner_mode"] == nil || parameters["planner_mode"]?.stringValue.map({ ["auto", "off"].contains($0) }) == true,
                  parameters["planner_temp"] == nil || parameters["planner_temp"]?.numberValue.map({ $0.isFinite && (0.0...2.0).contains($0) }) == true,
                  parameters["language"] == nil || parameters["language"]?.stringValue != nil,
                  parameters["lora"] == nil || parameters["lora"]?.stringValue.map(Self.absolutePath) == true,
                  parameters["reference"] == nil || parameters["reference"]?.stringValue.map(Self.absolutePath) == true,
                  parameters["source"] == nil || parameters["source"]?.stringValue.map(Self.absolutePath) == true,
                  parameters["task"] == nil || parameters["task"]?.stringValue.map({ ["text2music", "cover", "repaint", "complete"].contains($0) }) == true,
                  parameters["cover_strength"] == nil || parameters["cover_strength"]?.numberValue.map({ $0.isFinite && (0.0...1.0).contains($0) }) == true,
                  parameters["repaint_start"] == nil || parameters["repaint_start"]?.numberValue.map({ $0.isFinite && $0 >= 0 }) == true,
                  parameters["repaint_end"] == nil || parameters["repaint_end"]?.numberValue.map({ $0.isFinite && $0 >= 0 }) == true,
                  parameters["tracks"] == nil || parameters["tracks"]?.arrayValue.map({ !$0.isEmpty && $0.allSatisfy({ $0.stringValue != nil }) }) == true else {
                throw TaskProtocolError.invalidRequest
            }
        case .sourceSeparation:
            guard Set(parameters.keys).isSubset(of: ["audio_path", "part", "prompt", "anchors"]),
                  let audioPath = parameters["audio_path"]?.stringValue,
                  Self.absolutePath(audioPath),
                  parameters["part"] == nil || parameters["part"]?.stringValue.map({ ["stem", "rest"].contains($0) }) == true else {
                throw TaskProtocolError.invalidRequest
            }
            if let prompt = parameters["prompt"] {
                guard let text = prompt.stringValue else { throw TaskProtocolError.invalidRequest }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.count <= 500,
                      !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                    throw TaskProtocolError.invalidRequest
                }
            }
            if let anchors = parameters["anchors"] {
                guard let prompt = parameters["prompt"]?.stringValue, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let rows = anchors.arrayValue, (1...64).contains(rows.count) else {
                    throw TaskProtocolError.invalidRequest
                }
                var spans: [(Double, Double)] = []
                for rowValue in rows {
                    guard let row = rowValue.arrayValue, row.count == 3,
                          let sign = row[0].stringValue, sign == "+" || sign == "-",
                          let start = row[1].numberValue, let end = row[2].numberValue,
                          start.isFinite, end.isFinite, start >= 0, end <= 10, start < end,
                          !spans.contains(where: { $0.0 < end && start < $0.1 }) else {
                        throw TaskProtocolError.invalidRequest
                    }
                    spans.append((start, end))
                }
            }
        case .imageSegmentation:
            guard Set(parameters.keys).isSubset(of: ["image_path", "box", "mask_threshold", "points", "labels"]),
                  let imagePath = parameters["image_path"]?.stringValue, Self.absolutePath(imagePath),
                  let boxValues = parameters["box"]?.arrayValue, boxValues.count == 4 else {
                throw TaskProtocolError.invalidRequest
            }
            let box = boxValues.compactMap(\.integerValue)
            guard box.count == 4, box[0] >= 0, box[1] >= 0, box[0] < box[2], box[1] < box[3],
                  let threshold = parameters["mask_threshold"]?.numberValue, threshold.isFinite else {
                throw TaskProtocolError.invalidRequest
            }
            let points = parameters["points"]?.arrayValue ?? []
            let labels = parameters["labels"]?.arrayValue ?? []
            guard (parameters["points"] == nil) == (parameters["labels"] == nil),
                  points.count == labels.count else { throw TaskProtocolError.invalidRequest }
            for (ptVal, lblVal) in zip(points, labels) {
                guard let pt = ptVal.arrayValue, pt.count == 2,
                      let x = pt[0].integerValue, let y = pt[1].integerValue, x >= 0, y >= 0,
                      let label = lblVal.integerValue, label == 0 || label == 1 else {
                    throw TaskProtocolError.invalidRequest
                }
            }
        case .transcribe:
            guard Set(parameters.keys).isSubset(of: ["audio_path", "language", "words", "prompt", "temperature", "delay_ms", "frame_len"]),
                  let audioPath = parameters["audio_path"]?.stringValue,
                  Self.absolutePath(audioPath),
                  parameters["language"] == nil || parameters["language"]?.stringValue != nil,
                  parameters["words"] == nil || parameters["words"]?.boolValue != nil,
                  parameters["prompt"] == nil || parameters["prompt"]?.stringValue.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 2000 }) == true,
                  parameters["temperature"] == nil || parameters["temperature"]?.numberValue.map({ $0.isFinite && (0.0...2.0).contains($0) }) == true,
                  parameters["delay_ms"] == nil || parameters["delay_ms"]?.integerValue.map({ (0...10_000).contains($0) }) == true,
                  parameters["frame_len"] == nil || parameters["frame_len"]?.numberValue.map({ $0.isFinite && (0.01...60.0).contains($0) }) == true else {
                throw TaskProtocolError.invalidRequest
            }
        case .speak:
            guard Set(parameters.keys).isSubset(of: ["text", "voice", "speed", "lang_code", "ref_audio", "ref_text", "instruct", "temperature", "top_p", "seed"]),
                  let text = parameters["text"]?.stringValue,
                  parameters["voice"] == nil || parameters["voice"]?.stringValue != nil,
                  parameters["speed"] == nil || parameters["speed"]?.numberValue != nil,
                  parameters["lang_code"] == nil || parameters["lang_code"]?.stringValue != nil,
                  parameters["ref_audio"] == nil || parameters["ref_audio"]?.stringValue.map(Self.absolutePath) == true,
                  parameters["ref_text"] == nil || (parameters["ref_audio"] != nil && parameters["ref_text"]?.stringValue.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 2000 }) == true),
                  parameters["instruct"] == nil || parameters["instruct"]?.stringValue.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 1000 }) == true,
                  parameters["temperature"] == nil || parameters["temperature"]?.numberValue.map({ $0.isFinite && (0.0...2.0).contains($0) }) == true,
                  parameters["top_p"] == nil || parameters["top_p"]?.numberValue.map({ $0.isFinite && $0 > 0.0 && $0 <= 1.0 }) == true,
                  parameters["seed"] == nil || parameters["seed"]?.integerValue.map({ (0...4_294_967_295).contains($0) }) == true else {
                throw TaskProtocolError.invalidRequest
            }
            _ = text
        case .imageGeneration:
            guard Set(parameters.keys).isSubset(of: ["prompt", "width", "height", "steps", "seed"]),
                  parameters["prompt"]?.stringValue != nil,
                  ["width", "height", "steps", "seed"].allSatisfy({ parameters[$0] == nil || parameters[$0]?.integerValue != nil }) else {
                throw TaskProtocolError.invalidRequest
            }
        case .imageUnderstanding:
            guard Set(parameters.keys).isSubset(of: ["image_path", "prompt", "max_tokens", "temperature", "max_pixels"]),
                  let imagePath = parameters["image_path"]?.stringValue, Self.absolutePath(imagePath),
                  parameters["prompt"]?.stringValue != nil,
                  ["max_tokens", "max_pixels"].allSatisfy({ parameters[$0] == nil || parameters[$0]?.integerValue != nil }),
                  parameters["temperature"] == nil || parameters["temperature"]?.numberValue?.isFinite == true else {
                throw TaskProtocolError.invalidRequest
            }
        case .videoUnderstanding:
            guard Set(parameters.keys).isSubset(of: ["video_path", "prompt", "fps", "temperature", "max_tokens", "max_pixels"]),
                  let videoPath = parameters["video_path"]?.stringValue, Self.absolutePath(videoPath),
                  parameters["prompt"]?.stringValue != nil,
                  ["max_tokens", "max_pixels"].allSatisfy({ parameters[$0] == nil || parameters[$0]?.integerValue != nil }),
                  parameters["fps"] == nil || parameters["fps"]?.numberValue?.isFinite == true,
                  parameters["temperature"] == nil || parameters["temperature"]?.numberValue?.isFinite == true else {
                throw TaskProtocolError.invalidRequest
            }
        case .videoGeneration:
            guard Set(parameters.keys).isSubset(of: ["prompt", "width", "height", "frames", "fps", "steps", "seed", "denoiser_cache", "cache_memory_mib", "image", "audio", "audio_start"]),
                  parameters["prompt"]?.stringValue != nil,
                  ["width", "height", "frames", "steps", "seed"].allSatisfy({ parameters[$0] == nil || parameters[$0]?.integerValue != nil }),
                  parameters["fps"] == nil || parameters["fps"]?.numberValue?.isFinite == true,
                  parameters["image"] == nil || parameters["image"]?.stringValue.map(Self.absolutePath) == true,
                  parameters["audio"] == nil || parameters["audio"]?.stringValue.map(Self.absolutePath) == true,
                  parameters["audio_start"] == nil || parameters["audio_start"]?.numberValue?.isFinite == true else {
                throw TaskProtocolError.invalidRequest
            }
            try MediaReuseSettings.validate(parameters)
        case .unsupported:
            throw TaskProtocolError.invalidRequest
        }
    }

    private static func absolutePath(_ value: String) -> Bool {
        value.hasPrefix("/") && !value.unicodeScalars.contains(where: { $0.value < 0x20 })
    }

    enum CodingKeys: String, CodingKey {
        case schema, kind, parameters
        case modelPath = "model_path"
    }
}

struct TaskArtifactReference: Codable, Equatable, Sendable {
    let path: String
    let sha256: String
    let bytes: Int
}

/// The named conditioning inputs of a `task-run/3` record.
struct TaskInputArtifacts: Codable, Equatable, Sendable {
    let image: TaskArtifactReference?
    let audio: TaskArtifactReference?
    let imagePath: TaskArtifactReference?
    let views: [TaskArtifactReference]?
    let guide: TaskArtifactReference?

    enum CodingKeys: String, CodingKey {
        case image, audio, views, guide
        case imagePath = "image_path"
    }

    /// Mesh tasks name a source image with optional views and guide; video tasks name an image, audio or both.
    func isValid(for kind: TaskKind) -> Bool {
        switch kind {
        case .meshGeneration:
            imagePath != nil && image == nil && audio == nil && (views.map { (1...15).contains($0.count) } ?? true)
        case .videoGeneration:
            imagePath == nil && views == nil && guide == nil
        default: false
        }
    }

    /// The inputs in engine order, for display.
    var summary: String {
        var names: [String] = []
        if image != nil { names.append("image") }
        if audio != nil { names.append("audio") }
        if imagePath != nil { names.append("input image") }
        if let views { names.append(views.count == 1 ? "1 view image" : "\(views.count) view images") }
        if guide != nil { names.append("guide mesh") }
        return names.joined(separator: ", ")
    }
}

struct TaskErrorDetail: Codable, Equatable, Sendable {
    let code: String
    let message: String
    let remediation: String
}

struct TaskIdentitySummary: Codable, Equatable, Sendable {
    let backend: String?
    let backendVersion: String?
    let engineVersion: String?
    let pythonVersion: String?
    let modelFingerprint: String?

    enum CodingKeys: String, CodingKey {
        case backend
        case backendVersion = "backend_version"
        case engineVersion = "engine_version"
        case pythonVersion = "python_version"
        case modelFingerprint = "model_fingerprint"
    }
}

struct TaskProcessReference: Codable, Equatable, Sendable {
    let pid: Int
    let identity: String?
}

struct TaskProgress: Decodable, Equatable, Sendable {
    enum Phase: String, Decodable, Sendable { case generating, finalizing }

    let phase: Phase
    let completedSteps: Int
    let totalSteps: Int
    let elapsedSeconds: Double

    private enum CodingKeys: String, CodingKey {
        case schema, phase
        case completedSteps = "completed_steps"
        case totalSteps = "total_steps"
        case elapsedSeconds = "elapsed_seconds"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try fields.decode(String.self, forKey: .schema)
        phase = try fields.decode(Phase.self, forKey: .phase)
        completedSteps = try fields.decode(Int.self, forKey: .completedSteps)
        totalSteps = try fields.decode(Int.self, forKey: .totalSteps)
        elapsedSeconds = try fields.decode(Double.self, forKey: .elapsedSeconds)
        guard schema == "task-progress/1", totalSteps > 0, (0...totalSteps).contains(completedSteps),
              elapsedSeconds.isFinite, elapsedSeconds >= 0,
              phase != .finalizing || completedSteps == totalSteps else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: fields, debugDescription: "Invalid task progress")
        }
    }
}

struct TaskRecord: Codable, Equatable, Sendable {
    let schema: String
    let id: String
    let kind: TaskKind
    let state: TaskState
    let modelPath: String
    let createdAt: String
    let startedAt: String?
    let completedAt: String?
    let cancelRequested: Bool
    let identity: TaskIdentitySummary
    let request: TaskArtifactReference
    let result: TaskArtifactReference?
    let error: TaskErrorDetail?
    let supervisor: TaskProcessReference?
    let execution: TaskProcessReference?
    let executionUnresolved: Bool
    let inputArtifact: TaskArtifactReference?
    let inputArtifacts: TaskInputArtifacts?
    // Optional status telemetry is independent of the durable task record.
    var progress: TaskProgress? = nil

    var isSupported: Bool {
        switch (schema, kind) {
        case ("task-run/1", .classification), ("task-run/1", .musicGeneration),
             ("task-run/2", .transcribe), ("task-run/2", .speak),
             ("task-run/2", .imageGeneration), ("task-run/2", .imageUnderstanding),
             ("task-run/2", .videoGeneration), ("task-run/2", .videoUnderstanding),
             ("task-run/2", .embedding), ("task-run/2", .meshGeneration),
             ("task-run/2", .sourceSeparation), ("task-run/2", .imageSegmentation): state.isSupported && inputArtifacts == nil
        case ("task-run/3", .videoGeneration), ("task-run/3", .meshGeneration):
            state.isSupported && inputArtifact == nil && inputArtifacts?.isValid(for: kind) == true
        default: false
        }
    }

    enum CodingKeys: String, CodingKey {
        case schema, id, kind, state, identity, request, result, error, supervisor, execution
        case inputArtifact = "input_artifact"
        case inputArtifacts = "input_artifacts"
        case modelPath = "model_path"
        case createdAt = "created_at"
        case startedAt = "started_at"
        case completedAt = "completed_at"
        case cancelRequested = "cancel_requested"
        case executionUnresolved = "execution_unresolved"
    }
}

struct InferenceTaskSubmission: Equatable {
    let id: UUID
    let kind: TaskKind
    let modelPath: String
    let startedAt: Date
    var outcomeUnknown = false
}

struct InferenceTaskActivitySnapshot: Equatable {
    var submission: InferenceTaskSubmission? = nil
    var records: [TaskRecord] = []
    var statusError: String? = nil
    var recoveryCoverageNote: String? = nil
    var acceptedTaskIDs: [UUID: String] = [:]
    var unavailableTaskIDs: Set<String> = []
}

struct TaskPage: Codable, Equatable, Sendable {
    let tasks: [TaskRecord]
    let hasMore: Bool
    enum CodingKeys: String, CodingKey { case tasks; case hasMore = "has_more" }
}

struct TaskResultResponse: Codable, Equatable, Sendable {
    let task: TaskRecord
    let artifact: TaskArtifactReference
    let inline: Bool
    let result: JSONValue?
}

struct TaskCapability: Codable, Equatable, Sendable {
    let kind: TaskKind
    let resultSchema: String
    let cancellation: Bool
    let requiresLocalModel: Bool
    let modelVerification: Bool?
    let requestSchema: String?
    let runSchema: String?
    var denoiserCache: MediaReuseCapability? = nil
    enum CodingKeys: String, CodingKey {
        case kind, cancellation
        case resultSchema = "result_schema"
        case requiresLocalModel = "requires_local_model"
        case modelVerification = "model_verification"
        case requestSchema = "request_schema"
        case runSchema = "run_schema"
        case denoiserCache = "denoiser_cache"
    }
}

struct TaskCapabilities: Codable, Equatable, Sendable {
    let schema: String
    let requestSchema: String
    let runSchema: String
    let tasks: [TaskCapability]
    var model: MediaSettingsBinding? = nil
    var isSupported: Bool {
        schema == "task-capabilities/1" && requestSchema == "task-request/1" && runSchema == "task-run/1"
    }
    func unavailabilityReason(for request: TaskRequest) -> String? {
        guard isSupported else {
            return "The engine advertises an incompatible task contract: \(schema), \(requestSchema), \(runSchema)."
        }
        guard request.isSupported else {
            return "Workbench cannot submit \(request.schema) for \(request.kind.wireValue)."
        }
        guard let capability = tasks.first(where: { $0.kind == request.kind }) else {
            return "The engine does not advertise \(request.kind.wireValue) tasks."
        }
        guard capability.requiresLocalModel else {
            return "The engine does not support \(request.kind.wireValue) with a local model."
        }
        let advertisedRequest = capability.requestSchema ?? requestSchema
        guard advertisedRequest == request.schema else {
            return "The engine's \(request.kind.wireValue) task expects \(advertisedRequest); Workbench sends \(request.schema)."
        }
        let expectedRun = request.schema == "task-request/2" ? "task-run/2" : "task-run/1"
        let advertisedRun = capability.runSchema ?? runSchema
        guard advertisedRun == expectedRun else {
            return "The engine's \(request.kind.wireValue) task returns \(advertisedRun); Workbench reads \(expectedRun)."
        }
        return nil
    }
    func requestSchema(for kind: TaskKind) -> String? { tasks.first(where: { $0.kind == kind })?.requestSchema ?? requestSchema }
    func runSchema(for kind: TaskKind) -> String? { tasks.first(where: { $0.kind == kind })?.runSchema ?? runSchema }
    enum CodingKeys: String, CodingKey {
        case schema, tasks, model
        case requestSchema = "request_schema"
        case runSchema = "run_schema"
    }
}

struct TaskModelVerification: Codable, Equatable, Sendable {
    let id: String
    let modelPath: String
    let modelFingerprint: String
    let matches: Bool

    enum CodingKeys: String, CodingKey {
        case id, matches
        case modelPath = "model_path"
        case modelFingerprint = "model_fingerprint"
    }
}

struct TaskAnswerProjection: Equatable, Sendable {
    let type: String?
    let choice: String?
    let score: Double?
    let noul: Double?
    let legend: [String: JSONValue]?
    let probabilities: [String: JSONValue]?
    let confidence: Double?
    let activityProbability: Double?

    fileprivate init(value: JSONValue) {
        let fields = value.objectValue ?? [:]
        type = fields["type"]?.stringValue
        choice = fields["choice"]?.stringValue
        score = fields["score"]?.numberValue
        noul = fields["noul"]?.numberValue
        legend = fields["legend"]?.objectValue
        probabilities = fields["probabilities"]?.objectValue
        confidence = fields["confidence"]?.numberValue
        activityProbability = fields["laya"]?.objectValue?["act_probability"]?.numberValue
    }
}

struct TaskResultProjection: Equatable, Sendable {
    let raw: JSONValue
    let answers: [String: TaskAnswerProjection]

    init(raw: JSONValue) {
        self.raw = raw
        answers = raw.objectValue?["answers"]?.objectValue?.mapValues(TaskAnswerProjection.init(value:)) ?? [:]
    }
}

extension JSONValue {
    var stringValue: String? { if case .string(let value) = self { value } else { nil } }
    var numberValue: Double? { if case .number(let value) = self { value } else { nil } }
    var boolValue: Bool? { if case .bool(let value) = self { value } else { nil } }
}
