import Foundation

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

    func reply(model: String, prompt: String, schema: ReplySchema? = nil) async throws -> String {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf8.count <= 8192 else { throw Issue.prompt }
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
