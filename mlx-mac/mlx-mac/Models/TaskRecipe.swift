import Foundation

/// Portable inputs are deliberately separate from the local verdict and artifact references.
/// The task request is still validated and executed through the normal engine workflow.
struct TaskRecipe: Codable, Equatable, Sendable {
    let schema: Int
    let kind: TaskKind
    let parameters: [String: JSONValue]
    let question: String?
    let expected: String?

    init(_ request: TaskRequest, question: String? = nil, expected: String? = nil) {
        schema = 1
        kind = request.kind
        parameters = request.parameters
        self.question = question
        self.expected = expected
    }

    static let limit = 65_536

    static func decode(_ data: Data, kind: TaskKind, modelPath: String) throws -> Self {
        guard data.count <= limit else { throw TaskRecipeError.unsupported }
        let value = try JSONDecoder().decode(Self.self, from: data)
        let raw = try JSONDecoder().decode(JSONValue.self, from: data)
        guard value.kind == kind, raw == (try JSONDecoder().decode(JSONValue.self, from: value.encoded())) else {
            throw TaskRecipeError.unsupported
        }
        _ = try value.request(modelPath)
        return value
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.limit else { throw TaskRecipeError.unsupported }
        return data
    }

    var choices: [String: [String]] {
        let questions = parameters["questions"]?.objectValue ?? [:]
        return questions.compactMapValues { value in
            guard let fields = value.objectValue, fields["type"]?.stringValue == "choice",
                  let labels = fields["criteria"]?.objectValue?.keys.sorted(), !labels.isEmpty else { return nil }
            return labels
        }
    }

    func request(_ path: String) throws -> TaskRequest {
        guard schema == 1 else { throw TaskRecipeError.unsupported }
        let request = TaskRequest(kind: kind, modelPath: path, parameters: parameters)
        try request.validate()
        // Decline unsupported fields or conversions which would silently change the draft.
        switch kind {
        case .classification:
            guard let question, let expected, choices[question]?.contains(expected) == true else {
                throw TaskRecipeError.criterion
            }
            var draft = ClassificationDraft()
            try draft.load(request)
            guard try draft.request(modelPath: path) == request else { throw TaskRecipeError.unsupported }
        case .musicGeneration:
            guard question == nil, expected == nil else { throw TaskRecipeError.unsupported }
            var draft = MusicTaskDraft()
            try draft.load(request)
            guard draft.purpose == .music, try draft.request(modelPath: path) == request else { throw TaskRecipeError.unsupported }
        default: throw TaskRecipeError.unsupported
        }
        return request
    }
}

enum TaskRecipeError: LocalizedError {
    case changed, unsupported, criterion, stale
    var errorDescription: String? {
        switch self {
        case .changed: "The task or its files changed. Reopen the result before reviewing it."
        case .unsupported: "Use a complete music request or a classification request with a named choice. The recipe must fit in 64 KiB."
        case .criterion: "Choose a question and an expected label, or rate how well the music matches its description."
        case .stale: "The previous review belongs to different evidence. It cannot be used for this result."
        }
    }
}

struct TaskReview: Codable, Equatable, Sendable {
    struct Evidence: Codable, Equatable, Sendable {
        let taskID: String
        let kind: TaskKind
        let createdAt: String
        let fingerprint: String
        let requestHash: String
        let resultHash: String
        let audioHash: String?
    }
    let evidence: Evidence
    let question: String?
    let expected: String?
    let rating: Int?
}

struct TaskReviewInput: Equatable, Sendable {
    let evidence: TaskReview.Evidence
    let request: TaskRequest
    let decisions: [String: String]

    static func verify(_ record: TaskRecord, root: URL) async throws -> Self {
        guard record.isSupported, record.state == .succeeded, !record.cancelRequested, !record.executionUnresolved,
              record.error == nil, let fingerprint = record.identity.modelFingerprint, !fingerprint.isEmpty,
              [.classification, .musicGeneration].contains(record.kind), let result = record.result,
              URL(fileURLWithPath: result.path).lastPathComponent == "result.json",
              record.request.bytes <= TaskRecipe.limit else { throw TaskRecipeError.changed }
        try Task.checkCancellation()
        let input = try await TaskArtifactVerifier.verify(reference: record.request, taskID: record.id, root: root)
        guard let request = input.request, request.kind == record.kind, request.modelPath == record.modelPath else {
            throw TaskRecipeError.changed
        }
        let output = try await TaskArtifactVerifier.verify(reference: result, taskID: record.id, root: root)
        guard let payload = output.json else { throw TaskRecipeError.changed }
        var audioHash: String?
        var decisions: [String: String] = [:]
        if request.kind == .musicGeneration {
            guard let raw = payload.objectValue?["output_artifact"],
                  let audio = try? JSONDecoder().decode(TaskArtifactReference.self, from: JSONEncoder().encode(raw)),
                  URL(fileURLWithPath: audio.path).lastPathComponent == "output.wav" else { throw TaskRecipeError.changed }
            _ = try await TaskArtifactVerifier.verify(reference: audio, taskID: record.id, root: root)
            audioHash = audio.sha256
            _ = try TaskRecipe(request).request(record.modelPath)
        } else {
            let choices = TaskRecipe(request).choices
            for (question, answer) in TaskResultProjection(raw: payload).answers {
                guard answer.type == nil || answer.type == "choice",
                      let label = answer.choice, choices[question]?.contains(label) == true else { continue }
                decisions[question] = label
            }
            guard let first = decisions.keys.sorted().first else { throw TaskRecipeError.unsupported }
            _ = try TaskRecipe(request, question: first, expected: decisions[first]).request(record.modelPath)
        }
        try Task.checkCancellation()
        let evidence = TaskReview.Evidence(taskID: record.id, kind: record.kind, createdAt: record.createdAt,
            fingerprint: fingerprint, requestHash: record.request.sha256, resultHash: result.sha256, audioHash: audioHash)
        return Self(evidence: evidence, request: request, decisions: decisions)
    }

    func verdict(_ review: TaskReview) throws -> String {
        guard review.evidence == evidence else { throw TaskRecipeError.stale }
        if request.kind == .musicGeneration {
            guard review.question == nil, review.expected == nil, let rating = review.rating,
                  (1...5).contains(rating), evidence.audioHash != nil else { throw TaskRecipeError.criterion }
            return "Your listening score · \(rating)/5 for matching the description"
        }
        guard review.rating == nil, let question = review.question, let expected = review.expected,
              TaskRecipe(request).choices[question]?.contains(expected) == true,
              let actual = decisions[question] else { throw TaskRecipeError.criterion }
        return actual == expected ? "Match · \(actual)" : "Mismatch · expected \(expected), received \(actual)"
    }
}

struct TaskReviewStore: Sendable {
    var file = JSONStore<TaskReview>.defaultFileURL("task-reviews.json")
    func load(for input: TaskReviewInput) async throws -> TaskReview? {
        let result = await WorkbenchIO.perform {
            Result { try JSONStore<TaskReview>(fileURL: file).load().first { $0.evidence.taskID == input.evidence.taskID } }
        }
        let review = try result.get()
        if let review { _ = try input.verdict(review) }
        return review
    }

    func save(_ review: TaskReview, for input: TaskReviewInput, replacing previous: TaskReview?) async throws {
        _ = try input.verdict(review)
        try Task.checkCancellation()
        let result = await WorkbenchIO.perform {
            Result {
                try JSONStore<TaskReview>(fileURL: file).mutate { rows in
                    guard rows.first(where: { $0.evidence.taskID == input.evidence.taskID }) == previous else {
                        throw TaskRecipeError.stale
                    }
                    rows.removeAll { $0.evidence.taskID == input.evidence.taskID }
                    rows.append(review)
                }
            }
        }
        try result.get()
    }
}
