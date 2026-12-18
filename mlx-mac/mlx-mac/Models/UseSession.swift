import CoreFoundation
import CryptoKit
import Foundation

enum UseMode: String, Codable, Sendable, CaseIterable {
    case chat, tasks
    var title: String { self == .chat ? "Chat" : "Model task" }
    static func modes(for model: LibraryModel) -> [Self] {
        guard model.readiness == .ready, model.item.draft == nil, !model.item.isCompanion else { return [] }
        switch model.item.task?.type {
        case .textLLM: return [.chat]
        case .visionLanguage: return [.chat, .tasks]
        case .classification, .embedding, .meshGeneration, .musicGeneration, .sourceSeparation,
             .speechToText, .textToSpeech, .imageGeneration, .imageSegmentation, .videoGeneration: return [.tasks]
        default: return []
        }
    }
}

struct UseRequestDefaults: Codable, Equatable, Sendable {
    var maximumTokens = 1024
    var temperature = 0.7
    var topP: Double? = nil
    var topK: Int? = nil
    var minP: Double? = nil
    var repetitionPenalty: Double? = nil
    var presencePenalty: Double? = nil
    var frequencyPenalty: Double? = nil
    var seed: Int? = nil
    var systemPrompt = ""
    var schema: ReplySchema?
    func validate() throws {
        try schema?.validate()
        guard (1...1_048_576).contains(maximumTokens), temperature.isFinite, (0...2).contains(temperature),
              systemPrompt.utf8.count <= 8192 else { throw UseSessionError.settings }
        if let topP, (!topP.isFinite || !(0.0...1.0).contains(topP)) { throw UseSessionError.settings }
        if let topK, !(0...200).contains(topK) { throw UseSessionError.settings }
        if let minP, (!minP.isFinite || !(0.0...1.0).contains(minP)) { throw UseSessionError.settings }
        if let repetitionPenalty, (!repetitionPenalty.isFinite || !(1.0...2.0).contains(repetitionPenalty)) { throw UseSessionError.settings }
        if let presencePenalty, (!presencePenalty.isFinite || !(-2.0...2.0).contains(presencePenalty)) { throw UseSessionError.settings }
        if let frequencyPenalty, (!frequencyPenalty.isFinite || !(-2.0...2.0).contains(frequencyPenalty)) { throw UseSessionError.settings }
        if let seed, !(0...2_147_483_647).contains(seed) { throw UseSessionError.settings }
    }
}

struct UseImage: Codable, Equatable, Identifiable, Sendable {
    let sha256: String
    let name: String
    let mimeType: String
    let bytes: Int
    var id: String { sha256 }
    var filename: String { sha256 + (mimeType == "image/png" ? ".png" : ".jpg") }
}

enum UseTurnState: String, Codable, Sendable {
    case sending, complete, limited, interrupted, failed, stoppedWaiting
    var title: String {
        switch self {
        case .sending: "Answering…"
        case .complete: "Answer complete"
        case .limited: "Response limit reached"
        case .interrupted: "Answer interrupted"
        case .failed: "Request failed"
        case .stoppedWaiting: "Stopped waiting"
        }
    }
    var suppliesContext: Bool { self == .complete || self == .limited }
    var canRetry: Bool { self == .interrupted || self == .failed || self == .stoppedWaiting }
}

struct UseTurn: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var createdAt = Date()
    let prompt: String
    let images: [UseImage]
    let endpoint: ServerInfo
    let settings: UseRequestDefaults
    var answer = ""
    var reasoning = ""
    var state: UseTurnState = .sending
    var notice: String?
    var retryOf: UUID?
    var source: LocalTextSource?
    var promptBytes: Int { prompt.utf8.count + (source?.text.utf8.count ?? 0) }
}

struct UseSession: Codable, Identifiable, Equatable, Sendable {
    static let defaultChatTitle = "New conversation"

    /// A chat starts under the model name. A blank name keeps the historical title so the record stays valid.
    static func chatTitle(for modelName: String) -> String {
        let name = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return defaultChatTitle }
        return String(name.prefix(200))
    }

    var id = UUID()
    var schema: Int = 1
    var title: String
    var modelPath: String
    var modelName: String
    var mode: UseMode
    var endpoint: ServerInfo?
    var settings = UseRequestDefaults()
    var draft = ""
    var draftImages: [UseImage] = []
    var draftSource: LocalTextSource?
    var turns: [UseTurn] = []
    var updatedAt = Date()
    var wasSending = false
    var imageHashes: Set<String> = []

    var allImages: [UseImage] { draftImages + turns.flatMap(\.images) }
    var summary: Self {
        var value = self
        value.imageHashes = Set(allImages.map(\.sha256))
        value.draft = ""; value.draftImages = []; value.draftSource = nil; value.turns = []
        return value
    }
    var exportCopy: Self {
        var copy = self
        copy.draftSource?.path = nil
        for index in copy.turns.indices { copy.turns[index].source?.path = nil }
        return copy
    }
    func validate() throws {
        guard draftSource?.valid != false, schema == 1, modelPath.hasPrefix("/"), !title.isEmpty, title.count <= 200,
              draft.utf8.count <= 32768, turns.count <= 100, draftImages.count <= 4,
              turns.reduce(0, { $0 + $1.promptBytes + $1.answer.utf8.count + $1.reasoning.utf8.count }) <= 8_388_608,
              allImages.allSatisfy({ $0.sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
                  && ["image/png", "image/jpeg"].contains($0.mimeType) && (1...8_388_608).contains($0.bytes) }),
              turns.allSatisfy({ $0.promptBytes <= 32768 && $0.source?.valid != false && $0.images.count <= 4 }) else { throw UseSessionError.history }
        try settings.validate()
        for turn in turns { try turn.settings.validate() }
    }
    func markdown() -> String {
        var lines = ["# " + title, "", "Model: " + modelName, ""]
        for turn in turns {
            lines += ["## You", "", turn.prompt, ""]
            if let source = turn.source { lines += [source.context, ""] }
            lines += turn.images.map { "Image: " + $0.name }
            lines += ["", "## " + modelName, "", turn.answer, "", "Status: " + turn.state.title,
                      "Server: " + turn.endpoint.modelIdentity + " · :" + String(turn.endpoint.port ?? 0), ""]
            if let notice = turn.notice { lines += [notice, ""] }
        }
        if !draft.isEmpty || !draftImages.isEmpty || draftSource != nil {
            lines += ["## Unsent draft", "", draft, ""] + draftImages.map { "Image: " + $0.name }
            if let draftSource { lines += [draftSource.context, ""] }
        }
        return lines.joined(separator: "\n")
    }
}

enum UseSessionError: LocalizedError {
    case settings, history, noEndpoint, changed, image, imageUnsupported, requestTooLarge, interrupted, busy, modelUnavailable
    var errorDescription: String? {
        switch self {
        case .busy: "Finish the current request or stop waiting before changing work sessions."
        case .modelUnavailable: "This model is unavailable. Choose a ready model in Library; recorded conversations and results remain available."
        case .settings: "Use a response limit of 1–32,768 tokens, temperature of 0–2 and system instructions of at most 8 KB."
        case .history: "This conversation exceeds the supported history limits or contains invalid saved data. Export it and start a new conversation."
        case .noEndpoint: "Select a running model server, or review a server start in Run."
        case .changed: "The selected server changed or stopped. Choose its current connection before sending. Your draft is retained."
        case .image: "Choose a PNG or JPEG image of at most 8 MB."
        case .imageUnsupported: "This server does not support image inputs. Select a vision server or start a text-only conversation."
        case .requestTooLarge: "This conversation is too large to send. Export it and start a new conversation."
        case .interrupted: "The response ended without confirmed completion. The partial answer is saved; try again only when you choose."
        }
    }
}

struct UseConnectionChoice: Identifiable {
    let server: ServerInfo
    let id: String
    init(_ server: ServerInfo) {
        self.server = server
        let fields = [server.receipt ?? "", server.path ?? "", String(server.port ?? 0), String(server.pid ?? 0),
                      server.processStartedAt ?? "", server.startedAt ?? "", server.apiKeySHA256 ?? ""]
        id = SHA256.hash(data: try! JSONEncoder().encode(fields)).map { String(format: "%02x", $0) }.joined()
    }
}

/// A local check on a recorded answer. Additional keys are permitted.
/// Only required top-level fields and the listed JSON types are supported.
enum ReplyContract {
    enum Kind: String, CaseIterable, Sendable {
        case string, number, boolean, object, array, null
    }

    struct Field: Equatable, Identifiable, Sendable {
        var id = UUID()
        var key: String
        var type: String
    }

    enum Result: Equatable, Sendable {
        case valid, invalid([String]), incomplete, unsupported(String)
        var title: String {
            switch self {
            case .valid: "Required fields passed"
            case .invalid: "Invalid reply"
            case .incomplete: "Incomplete reply"
            case .unsupported: "Unsupported check"
            }
        }
    }

    static func check(_ turn: UseTurn, fields: [Field]) -> Result {
        guard turn.state == .complete else { return .incomplete }
        guard (1...32).contains(fields.count), Set(fields.map(\.key)).count == fields.count,
              fields.allSatisfy({ !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  $0.key.utf8.count <= 128 && Kind(rawValue: $0.type) != nil }) else {
            return .unsupported("Choose 1–32 distinct top-level names up to 128 bytes and a supported type for each.")
        }
        guard turn.answer.utf8.count <= 1_048_576 else { return .unsupported("The local check accepts up to 1 MiB.") }
        guard let value = try? JSONSerialization.jsonObject(with: Data(turn.answer.utf8), options: .fragmentsAllowed) else {
            return .invalid(["$ · Expected a single JSON object without a Markdown fence."])
        }
        guard let object = value as? [String: Any] else { return .invalid(["$ · Expected an object."]) }
        var issues: [String] = []
        for field in fields {
            let path = "$[" + String(reflecting: field.key) + "]"
            guard let item = object[field.key] else { issues.append(path + " · Required field missing"); continue }
            let actual: Kind
            switch item {
            case is NSNull: actual = .null
            case let n as NSNumber: actual = CFGetTypeID(n) == CFBooleanGetTypeID() ? .boolean : .number
            case is String: actual = .string
            case is [Any]: actual = .array
            case is [String: Any]: actual = .object
            default: return .unsupported(path)
            }
            if actual.rawValue != field.type { issues.append("\(path) · Expected \(field.type), received \(actual.rawValue)") }
        }
        return issues.isEmpty ? .valid : .invalid(issues)
    }
}
