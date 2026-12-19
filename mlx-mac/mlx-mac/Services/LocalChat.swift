import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// A single unsaved exchange with a server the user already runs. Managed
/// conversations keep their separate receipt, credential and identity checks.
struct LocalChat: Sendable {
    enum Issue: LocalizedError {
        case inventory, changed, prompt, incomplete, protected, unsupported
        var errorDescription: String? {
            switch self {
            case .inventory: "No usable model IDs were returned. Check the server address and loaded models."
            case .changed: "The selected model is no longer listed. Check models again."
            case .prompt: "Write a message of up to 8 KiB."
            case .incomplete: "The server did not return a complete answer. Try a shorter request."
            case .protected: "This server requires access credentials. Use a configured connection for protected endpoints."
            case .unsupported: "The server rejected this request. Check its model and JSON schema support."
            }
        }
    }

    let host: ModelHost
    private let transport: HostHTTPClient

    init(address: String, transport: HostHTTPClient = HostHTTPClient()) throws {
        let input = ModelHost(name: "Quick chat", provider: .openAICompatible,
                              baseURL: address.trimmingCharacters(in: .whitespacesAndNewlines))
        let url = try input.validatedURL()
        guard url.path.isEmpty || url.path == "/" else { throw HostHTTPError.invalidURL }
        host = input
        self.transport = transport
    }

    func models() async throws -> [String] {
        let data: Data
        do {
            data = try await transport.request(host: host, path: "v1/models", maximumBytes: 1_048_576, timeout: 10)
        } catch HostHTTPError.httpStatus(401), HostHTTPError.httpStatus(403) { throw Issue.protected }
        return try Self.modelIDs(data)
    }

    static func modelIDs(_ data: Data) throws -> [String] {
        struct List: Decodable {
            struct Entry: Decodable { let id: String }
            let data: [Entry]
        }
        guard let rows = try? JSONDecoder().decode(List.self, from: data).data,
              (1...1024).contains(rows.count) else { throw Issue.inventory }
        let ids = rows.map(\.id)
        guard Set(ids).count == ids.count, ids.allSatisfy({ id in
            (1...4096).contains(id.utf8.count) && id == id.trimmingCharacters(in: .whitespacesAndNewlines) &&
                !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }) else { throw Issue.inventory }
        return ids
    }

    static func validatePrompt(_ prompt: String) throws {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf8.count <= 8192 else { throw Issue.prompt }
    }

    func reply(model: String, prompt: String, schema: ReplySchema? = nil) async throws -> String {
        try Self.validatePrompt(prompt)
        var request: [String: Any] = [
            "model": model, "messages": [["role": "user", "content": prompt]],
            "stream": false, "max_tokens": 512
        ]
        if let schema { request["response_format"] = try schema.responseFormat() }
        let body = try JSONSerialization.data(withJSONObject: request)
        guard try await models().contains(model) else { throw Issue.changed }
        try Task.checkCancellation()
        let data: Data
        do {
            data = try await transport.request(host: host, path: "v1/chat/completions", method: "POST",
                                               body: body, maximumBytes: 1_048_576, timeout: 120)
        } catch HostHTTPError.httpStatus(401), HostHTTPError.httpStatus(403) { throw Issue.protected }
        catch HostHTTPError.httpStatus(400), HostHTTPError.httpStatus(422) { throw Issue.unsupported }
        try Task.checkCancellation()
        return try Self.answer(data, schema: schema)
    }

    static func answer(_ data: Data, schema: ReplySchema?) throws -> String {
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String; let role: String; let refusal: String? }
                let message: Message
                let finish_reason: String
            }
            let choices: [Choice]
        }
        guard let result = try? JSONDecoder().decode(Response.self, from: data),
              result.choices.count == 1, let choice = result.choices.first, choice.finish_reason == "stop",
              choice.message.role == "assistant", choice.message.refusal == nil,
              !choice.message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Issue.incomplete
        }
        if let schema, !schema.accepts(choice.message.content) { throw ReplySchema.Issue.mismatch }
        return choice.message.content
    }
}

/// A fresh system session per Send. No engine, URL, credentials or persistent transcript.
enum OnDeviceChat {
    enum Availability: Equatable, Sendable {
        case ready, olderSystem, unsupported, disabled, preparing, unavailable

        var explanation: String {
            switch self {
            case .ready: "Apple’s on-device model answers on this Mac. No server or Python setup required."
            case .olderSystem: "On-device chat requires macOS 26 or later."
            case .unsupported: "Apple’s on-device model is unavailable on this Mac."
            case .disabled: "Apple Intelligence is off. Check Apple Intelligence & Siri in System Settings."
            case .preparing: "Apple’s on-device model is still getting ready. Check again in a few minutes."
            case .unavailable: "Apple’s on-device model is unavailable right now."
            }
        }
    }

    static func availability() async -> Availability {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return .ready
            case .unavailable(.deviceNotEligible): return .unsupported
            case .unavailable(.appleIntelligenceNotEnabled): return .disabled
            case .unavailable(.modelNotReady): return .preparing
            case .unavailable: return .unavailable
            }
        }
        #else
        if #available(macOS 26.0, *) { return .unavailable }
        #endif
        return .olderSystem
    }

    enum Issue: LocalizedError {
        case unavailable(Availability), incomplete

        var errorDescription: String? {
            switch self {
            case .unavailable(let status): status.explanation
            case .incomplete: "The on-device model couldn’t finish this reply. Try a shorter message in a supported language."
            }
        }
    }

    static func reply(to prompt: String, update: @MainActor @Sendable (String) -> Void) async throws -> String {
        try LocalChat.validatePrompt(prompt)
        try Task.checkCancellation()
        let status = await availability()
        guard status == .ready else { throw Issue.unavailable(status) }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            try Task.checkCancellation()
            let session = LanguageModelSession(model: SystemLanguageModel.default)
            let options = GenerationOptions(maximumResponseTokens: 512)
            var answer = ""
            do {
                for try await snapshot in session.streamResponse(to: prompt, options: options) {
                    try Task.checkCancellation()
                    // Each snapshot contains the whole reply so far.
                    answer = snapshot.content
                    await update(answer)
                }
            } catch {
                try Task.checkCancellation()
                let current = await availability()
                guard current == .ready else { throw Issue.unavailable(current) }
                throw Issue.incomplete
            }
            try Task.checkCancellation()
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Issue.incomplete }
            return answer
        }
        #endif
        throw Issue.unavailable(.olderSystem)
    }
}
