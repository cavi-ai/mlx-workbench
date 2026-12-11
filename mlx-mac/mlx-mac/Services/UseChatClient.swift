import CryptoKit
import Foundation

typealias UseStreamUpdate = @Sendable (String, String) async throws -> Void

struct UseChatClient: Sendable {
    var prepare: @Sendable (ServerInfo) async throws -> String?
    var assertCurrent: @Sendable (ServerInfo) async throws -> Void
    var stream: @Sendable (ServerInfo, [[String: JSONValue]], UseRequestDefaults, String?, @escaping UseStreamUpdate) async throws -> ProbeSample

    private static func canonicalPath(_ path: String) -> String {
        let expanded = NSString(string: path).expandingTildeInPath
        var existing = URL(fileURLWithPath: expanded).standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path) {
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { return existing.path }
            missing.insert(existing.lastPathComponent, at: 0)
            existing = parent
        }
        return missing.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.path
    }

    static func supports(_ server: ServerInfo) -> Bool {
        let hasPath = !(server.path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasRepo = !(server.repo?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        guard server.supportsChatCompletions,
              server.state == "running",
              (server.pid ?? 0) > 0,
              let port = server.port, (1...65535).contains(port),
              hasPath || hasRepo,
              !server.modelIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let directory = server.receiptsDirectory, directory.hasPrefix("/"),
              let receipt = server.receipt, receipt.hasPrefix("/"),
              !(server.processStartedAt?.isEmpty ?? true),
              !(server.startedAt?.isEmpty ?? true) else {
            return false
        }
        let expectedReceipt = URL(fileURLWithPath: directory)
            .appendingPathComponent(".mlx-agent-receipts/serve/\(port).json")
            .path
        return canonicalPath(receipt) == canonicalPath(expectedReceipt)
    }

    static func supportsImages(_ server: ServerInfo?) -> Bool { server?.runtime == "mlx-vlm" }

    static func matches(_ server: ServerInfo, modelPath: String) -> Bool {
        let target = modelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        if let path = server.path, !path.isEmpty {
            if Quarantine.resolve(path) == Quarantine.resolve(target)
                || canonicalPath(path) == canonicalPath(target) {
                return true
            }
            if !target.hasPrefix("/"), !target.hasPrefix("~") {
                return [server.repo, server.modelIdentity]
                    .compactMap { $0 }
                    .contains { !$0.isEmpty && ($0 == target || HFRepoID.matches($0, target)) }
            }
            return false
        }
        return [server.repo, server.modelIdentity]
            .compactMap { $0 }
            .contains { candidate in
                !candidate.isEmpty && (candidate == target || HFRepoID.matches(candidate, target))
            }
    }

    static func live(
        api: WorkbenchAPI,
        httpClient: HostHTTPClient = HostHTTPClient(),
        sessionFactory: @escaping @Sendable () -> URLSession = { HostHTTPClient.session() },
        credential: @escaping @Sendable (String) throws -> String = EndpointCredentialStore.token
    ) -> Self {
        let check: @Sendable (ServerInfo) async throws -> Void = { expected in
            guard supports(expected), let directory = expected.receiptsDirectory else { throw UseSessionError.noEndpoint }
            let candidates = try await api.serveStatus(receiptsDirectory: directory).filter { $0.port == expected.port }
            guard candidates.count == 1, let current = candidates.first, supports(current),
                  expected.sameProcess(as: current), expected.path == current.path,
                  expected.repo == current.repo,
                  expected.receiptsDirectory == current.receiptsDirectory else { throw UseSessionError.changed }
            try Task.checkCancellation()
        }
        return Self(prepare: { server in
            try await check(server)
            guard let port = server.port, (1...65535).contains(port) else { throw UseSessionError.changed }
            let token: String?
            if let hash = server.apiKeySHA256 {
                let value = try await Task.detached(priority: .utility) { try credential(hash) }.value
                guard SHA256.hash(data: Data(value.utf8)).map({ String(format: "%02x", $0) }).joined() == hash else { throw UseSessionError.changed }
                token = value
            } else { token = nil }
            let host = ModelHost(name: "Chat", provider: .openAICompatible, baseURL: "http://127.0.0.1:\(port)")
            let data = try await httpClient.request(host: host, path: "/v1/models", token: token, maximumBytes: 1_048_576, timeout: 10)
            struct Inventory: Decodable { let data: [Model] }
            struct Model: Decodable { let id: String }
            let inventory = try JSONDecoder().decode(Inventory.self, from: data)
            let expectedIDs = Set([server.modelIdentity, server.repo, server.path].compactMap { $0 }.filter { !$0.isEmpty })
            guard !expectedIDs.isEmpty else { throw UseSessionError.changed }
            // Eager local-path mlx_lm.server enumerates HF cache repos rather than the local directory path,
            // so HTTP 200 /v1/models with an intact receipt confirms liveness; JIT and --repo servers must list the model ID.
            if server.jit == true || (server.path?.isEmpty ?? true) {
                guard inventory.data.contains(where: { expectedIDs.contains($0.id) }) else { throw UseSessionError.changed }
            }
            return token
        }, assertCurrent: check, stream: { server, messages, settings, token, update in
            guard let port = server.port, (1...65535).contains(port),
                  let baseURL = URL(string: "http://127.0.0.1:\(port)") else { throw UseSessionError.changed }
            let model = [server.modelIdentity, server.path, server.repo]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? ""
            guard !model.isEmpty else { throw UseSessionError.changed }
            let session = sessionFactory()
            defer { session.invalidateAndCancel() }
            return try await OpenAIEndpointProber(session: session, requestTimeout: 120, bearerToken: token,
                maximumResponseBytes: 8_388_608, maximumLineBytes: 1_048_576)
                .conversation(baseURL: baseURL, model: model,
                              messages: messages, settings: settings, onUpdate: update)
        })
    }
}

struct UseChatRequest {
    static func messages(session: UseSession, prompt: String, images: [UseImage], inputs: UseImageStore,
                         server: ServerInfo) async throws -> [[String: JSONValue]] {
        try session.settings.validate()
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.utf8.count <= 32768 else { throw UseSessionError.history }
        let prior = session.turns.filter { $0.state.suppliesContext }
        let imageBytes = (prior.flatMap(\.images) + images).reduce(0) { $0 + $1.bytes }
        guard imageBytes <= 8_388_608 else { throw UseSessionError.requestTooLarge }
        guard imageBytes == 0 || UseChatClient.supportsImages(server) else { throw UseSessionError.imageUnsupported }
        var messages: [[String: JSONValue]] = []
        if !session.settings.systemPrompt.isEmpty { messages.append(["role": .string("system"), "content": .string(session.settings.systemPrompt)]) }
        for turn in prior {
            messages.append(try await userMessage(turn.prompt, turn.images, inputs: inputs))
            messages.append(["role": .string("assistant"), "content": .string(turn.answer)])
        }
        messages.append(try await userMessage(prompt, images, inputs: inputs))
        return messages
    }
    private static func userMessage(_ text: String, _ images: [UseImage], inputs: UseImageStore) async throws -> [String: JSONValue] {
        if images.isEmpty { return ["role": .string("user"), "content": .string(text)] }
        var parts: [JSONValue] = [.object(["type": .string("text"), "text": .string(text)])]
        for image in images {
            parts.append(.object(["type": .string("image_url"), "image_url": .object(["url": .string(try await inputs.dataURL(image))])]))
        }
        return ["role": .string("user"), "content": .array(parts)]
    }
}
