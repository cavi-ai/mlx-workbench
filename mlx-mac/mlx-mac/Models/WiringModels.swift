import Foundation

// MARK: - Wiring models
//
// Cross-client Wiring (premium spec 02): point installed clients at a locally
// served model by writing each client's own config file — atomically, with
// backup and rollback. The app never becomes a runtime authority for any
// client; it only writes the clients' native config formats.

/// What clients get pointed at. Sourced from authoritative serve status
/// (or later the always-on endpoint), never from free-text guesses.
struct WireEndpoint: Equatable, Sendable {
    let baseURL: String        // e.g. http://127.0.0.1:8766/v1
    let modelName: String
    let apiKeySHA256: String?
    /// Every model this address routes by name; `modelName` is the default.
    let models: [String]

    init(baseURL: String, modelName: String, apiKeySHA256: String? = nil, models: [String]? = nil) {
        self.baseURL = baseURL
        self.modelName = modelName
        self.apiKeySHA256 = apiKeySHA256
        self.models = models ?? [modelName]
    }

    init?(server: ServerInfo) {
        guard server.supportsChatCompletions, server.state?.lowercased() == "running", let port = server.port, (1...65535).contains(port),
              !server.modelIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let hash = server.apiKeySHA256 {
            guard hash.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                  let pid = server.pid, pid > 0 else { return nil }
        }
        self.init(baseURL: "http://127.0.0.1:\(port)/v1", modelName: server.modelIdentity,
                  apiKeySHA256: server.apiKeySHA256)
    }
}

struct ClientWiringRequest: Equatable {
    let modelPath: String
    let preferredPort: Int?
    var expectedServer: ServerInfo? = nil

    static func forServer(_ server: ServerInfo) -> Self? {
        guard WireEndpoint(server: server) != nil else { return nil }
        return Self(modelPath: server.modelIdentity, preferredPort: server.port, expectedServer: server)
    }
}

enum ClientWiringSelection {
    static func matchingServers(request: ClientWiringRequest, servers: [ServerInfo]) -> [ServerInfo] {
        if let expected = request.expectedServer {
            guard WireEndpoint(server: expected) != nil, request.modelPath == expected.modelIdentity,
                  request.preferredPort == expected.port else { return [] }
            return servers.filter { sameServer(expected, $0) }
        }
        return servers.filter { WireEndpoint(server: $0) != nil && $0.matchesUnadaptedModel(request.modelPath)
            && (request.preferredPort == nil || $0.port == request.preferredPort) }
    }

    static func sameServer(_ before: ServerInfo, _ current: ServerInfo) -> Bool {
        WireEndpoint(server: current) != nil && before.sameProcess(as: current)
    }
}

struct ClientInstallation: Equatable, Sendable {
    let clientID: String
    let displayName: String
    /// Absolute config path; nil for advisory-only clients.
    let configPath: String?
    /// Advisory clients own their state (LM Studio, Ollama); the app shows
    /// guidance instead of writing files.
    let advisoryOnly: Bool
    let advisoryNote: String?
}

// MARK: - Current endpoint reading

enum ClientConfigCredential: Equatable, Sendable {
    case missing
    case external
    case savedDigest(String)

    func matches(_ requiredDigest: String?) -> Bool {
        guard let requiredDigest else { return true }
        switch self {
        case .missing: return false
        case .external: return true
        case .savedDigest(let digest): return digest == requiredDigest
        }
    }
}

/// A local endpoint one client config points at: the base URL and the model names beside it.
struct ClientConfigEntry: Equatable, Sendable {
    let baseURL: String
    let models: [String]
    let credential: ClientConfigCredential

    init(baseURL: String, models: [String], credential: ClientConfigCredential = .missing) {
        self.baseURL = baseURL
        self.models = models
        self.credential = credential
    }
}

/// What one client's allowlisted config file says, never what the client uses.
/// Only scheme, host, port, path, model names and a digest of a saved key leave the reader.
enum ClientConfigReading: Equatable, Sendable {
    case fileAbsent
    case unreadable(String)
    case noWorkbenchEntry
    case entries([ClientConfigEntry])
    /// A Workbench entry exists but the client's default model selects another provider.
    case notDefault([ClientConfigEntry])
}

struct ClientConfigStatus: Equatable, Sendable {
    let reading: ClientConfigReading
    /// The config path is a symbolic link; a read follows it, a write refuses it.
    let isLinked: Bool
}

/// Config evidence only; a matching config does not prove the client used it.
struct ClientSetupDiagnosis: Equatable {
    let message: String
    let canPreview: Bool

    static func make(clientID: String, status: ClientConfigStatus?, servers: [ServerInfo], serverStatusAvailable: Bool = true) -> Self {
        guard let status else { return Self(message: "Refresh to check this config.", canPreview: false) }
        if status.isLinked { return Self(message: "Linked config. Review the link manually; Workbench cannot repair it.", canPreview: false) }
        switch status.reading {
        case .fileAbsent:
            if clientID == "continue" {
                return Self(message: "No Continue JSON config found. Use Continue’s setup guide for its YAML format.", canPreview: false)
            }
            return Self(message: "Config is missing. Review creation for the selected endpoint.", canPreview: true)
        case .unreadable(let reason):
            return Self(message: "Config needs manual review: \(reason).", canPreview: false)
        case .noWorkbenchEntry:
            return Self(message: "No local endpoint is configured.", canPreview: true)
        case .notDefault:
            return Self(message: "A local entry exists, but another provider is selected.", canPreview: true)
        case .entries(let entries):
            guard serverStatusAvailable else {
                return Self(message: "Config has a local endpoint. Server status is unavailable; check setup again.", canPreview: false)
            }
            let matches = entries.compactMap { ClientEndpointMatch.match($0, servers: servers) }
            if matches.contains(where: { if case .missingKey = $0 { return true }; return false }) {
                return Self(message: "Config has no saved API key for a running endpoint that requires one. Review setup to write the key.", canPreview: true)
            }
            if matches.contains(where: { if case .otherKey = $0 { return true }; return false }) {
                return Self(message: "Config points at a running endpoint with another API key. Review setup to write the current key.", canPreview: true)
            }
            if !matches.isEmpty && matches.allSatisfy({ if case .live = $0 { return true }; return false }) {
                return Self(message: "Config matches a running endpoint. Client execution has not been tested.", canPreview: true)
            }
            return Self(message: "Configured endpoint is not running, has changed, or is ambiguous. Start it in Run or review a new endpoint.", canPreview: true)
        }
    }
}

enum ClientEndpointURL {
    /// The port of a base URL a Workbench server can serve: http, 127.0.0.1 or localhost,
    /// an explicit port, path /v1 or /v1/, and no query, fragment or userinfo.
    static func port(of baseURL: String) -> Int? {
        guard let parts = URLComponents(string: baseURL),
              parts.scheme == "http",
              let host = parts.host, host == "127.0.0.1" || host == "localhost",
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.path == "/v1" || parts.path == "/v1/",
              let port = parts.port, (1...65535).contains(port) else { return nil }
        return port
    }
}

/// How one config entry relates to the running Workbench servers.
enum ClientEndpointMatch: Equatable, Sendable {
    case live(port: Int, model: String)
    case noWorkbenchServer(port: Int)
    case otherModel(port: Int, configured: String, serving: String)
    /// The server serves a model the entry names but no longer accepts the entry's saved key.
    case otherKey(port: Int, model: String)
    case missingKey(port: Int, model: String)
    case ambiguous(port: Int)

    var port: Int {
        switch self {
        case .live(let port, _), .noWorkbenchServer(let port),
             .otherModel(let port, _, _), .otherKey(let port, _), .missingKey(let port, _),
             .ambiguous(let port): return port
        }
    }

    static func match(_ entry: ClientConfigEntry, servers: [ServerInfo]) -> ClientEndpointMatch? {
        guard let port = ClientEndpointURL.port(of: entry.baseURL) else { return nil }
        let running = servers.filter { $0.state?.lowercased() == "running" && $0.port == port }
        switch running.count {
        case 0: return .noWorkbenchServer(port: port)
        case 1:
            let serving = running[0].modelIdentity
            if entry.models.contains(serving) {
                if !entry.credential.matches(running[0].apiKeySHA256) {
                    if entry.credential == .missing { return .missingKey(port: port, model: serving) }
                    return .otherKey(port: port, model: serving)
                }
                return .live(port: port, model: serving)
            }
            return .otherModel(port: port, configured: entry.models.first ?? "", serving: serving)
        default: return .ambiguous(port: port)
        }
    }
}

struct ClientEditPlan: Equatable, Identifiable, Sendable {
    let clientID: String
    let displayName: String
    let configPath: String
    /// Current file contents; nil means the file will be created.
    let before: String?
    let after: String
    let summary: String
    /// True when the write normalizes/reformats the file (e.g. JSONC → JSON).
    /// Surfaced in the UI so the user consents to reformatting.
    let rewritesFile: Bool
    var credentialInstruction: String? = nil

    var id: String { clientID }

    /// Unified line diff with secret-looking values redacted — display only;
    /// `after` remains the full truth for the write.
    var redactedDiff: [DiffLine] {
        LineDiff.diff(
            before: SecretRedaction.redact(before ?? ""),
            after: SecretRedaction.redact(after)
        )
    }
}

struct ClientEditReceipt: Codable, Equatable, Sendable {
    let clientID: String
    let configPath: String
    let backupPath: String?
    /// SHA-256 of the contents written when this wiring created the file;
    /// nil when the file existed before or the receipt predates this field.
    var createdFileSHA256: String? = nil
    /// Contents actually written, including configs that already existed.
    /// Older receipts without this evidence require manual backup recovery.
    var writtenFileSHA256: String? = nil
    let appliedAt: Date
    var credentialInstruction: String? = nil
}

struct WiringTransaction: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let previewHash: String
    let endpointBaseURL: String
    let modelName: String
    let appliedAt: Date
    var receipts: [ClientEditReceipt]
    /// Clients skipped or failed during apply, with the reason.
    var failures: [String]
    var rolledBackAt: Date?
    /// Successful restores are never repeated when another client needs retry.
    var rolledBackConfigPaths: [String]? = nil

    /// Apply outcome only; failure details are presented separately.
    var resultSummary: String {
        let failed = "\(failures.count) \(failures.count == 1 ? "client" : "clients") failed."
        guard !receipts.isEmpty else {
            return failures.isEmpty ? "No clients were wired." : "No clients were wired. \(failed)"
        }
        if failures.isEmpty {
            return "Wired \(receipts.count) \(receipts.count == 1 ? "client" : "clients") to \(modelName)."
        }
        return "Wired \(receipts.count) of \(receipts.count + failures.count) clients to \(modelName). \(failed)"
    }
}

// MARK: - Line diff

enum DiffLineKind: Equatable, Sendable {
    case context
    case added
    case removed
}

struct DiffLine: Equatable, Sendable {
    let kind: DiffLineKind
    let text: String
}

/// Minimal LCS line diff — config files are small, so the quadratic DP is fine.
enum LineDiff {
    static func diff(before: String, after: String) -> [DiffLine] {
        let a = before.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let b = after.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j]
                    ? table[i + 1][j + 1] + 1
                    : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var lines: [DiffLine] = []
        var i = 0, j = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] {
                lines.append(DiffLine(kind: .context, text: a[i]))
                i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                lines.append(DiffLine(kind: .removed, text: a[i]))
                i += 1
            } else {
                lines.append(DiffLine(kind: .added, text: b[j]))
                j += 1
            }
        }
        while i < a.count { lines.append(DiffLine(kind: .removed, text: a[i])); i += 1 }
        while j < b.count { lines.append(DiffLine(kind: .added, text: b[j])); j += 1 }
        return lines
    }
}

// MARK: - Secret redaction

/// Display-side redaction for diffs: any line assigning a key/token/secret
/// value shows `•••` instead of the value, while preserving secret-free
/// environment-variable references such as `${MLX_AGENT_API_KEY}`.
enum SecretRedaction {
    private static let sensitiveMarkers = ["api_key", "apikey", "api-key", "token", "secret", "authorization"]
    private static let envReferencePattern =
        #"^(?:os\.environ(?:\[["'][A-Z][A-Z0-9_]{0,127}["']\]|/[A-Z][A-Z0-9_]{0,127})|\$\{[A-Z][A-Z0-9_]{0,127}\}|\$[A-Z][A-Z0-9_]{0,127}|\{env:[A-Z][A-Z0-9_]{0,127}\}|env:[A-Z][A-Z0-9_]{0,127})$"#

    static func isEnvVarReference(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.range(of: envReferencePattern, options: .regularExpression) != nil
    }

    static func redact(_ text: String) -> String {
        var tripleQuote: String?
        var blockIndent: Int?
        return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).map { line in
            if let quote = tripleQuote {
                if line.contains(quote) { tripleQuote = nil }
                return "•••"
            }
            let indent = line.prefix { $0 == " " || $0 == "\t" }.count
            if let depth = blockIndent {
                if line.trimmingCharacters(in: .whitespaces).isEmpty || indent > depth { return "•••" }
                blockIndent = nil
            }
            let redacted = redactLine(line)
            if redacted != line, let delimiter = line.firstIndex(where: { $0 == ":" || $0 == "=" }) {
                let value = line[line.index(after: delimiter)...].trimmingCharacters(in: .whitespaces)
                for quote in ["\"\"\"", "'''"] where value.hasPrefix(quote) && !value.dropFirst(3).contains(quote) { tripleQuote = quote }
                if value.hasPrefix("|") || value.hasPrefix(">") { blockIndent = indent }
            }
            return redacted
        }.joined(separator: "\n")
    }

    private static func redactLine(_ line: String) -> String {
        guard let delimiter = line.firstIndex(where: { $0 == ":" || $0 == "=" }),
              sensitiveMarkers.contains(where: { line.lowercased().contains($0) }) else { return line }
        let valueStart = line.index(after: delimiter)
        var rawValue = line[valueStart...].trimmingCharacters(in: .whitespaces)
        if rawValue.hasSuffix(",") { rawValue = String(rawValue.dropLast()).trimmingCharacters(in: .whitespaces) }
        if rawValue.count >= 2,
           ((rawValue.hasPrefix("\"") && rawValue.hasSuffix("\"")) || (rawValue.hasPrefix("'") && rawValue.hasSuffix("'"))) {
            let unquoted = String(rawValue.dropFirst().dropLast())
            if isEnvVarReference(unquoted) { return line }
        } else if isEnvVarReference(rawValue) {
            return line
        }
        return String(line[..<valueStart]) + " \"•••\""
    }
}
