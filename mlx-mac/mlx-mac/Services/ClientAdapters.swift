import Foundation
import Yams

// MARK: - Client adapters
//
// One adapter per supported client. Adapters are pure: they take the current
// file contents (nil if missing) plus the endpoint and produce the new
// contents. All file I/O, hashing, backups, and drift checks live in
// WiringCoordinator. Write targets are each client's well-known config file,
// in its standard folder or one the user chose, at its real location.

/// Where writable clients keep their config: a folder the user chose, else the standard one,
/// with every symbolic link in the path followed to the real location.
struct ClientConfigLocations: @unchecked Sendable {
    static let storageKey = "clientConfigDirectories"
    /// The user's chosen folders, kept in the app's preferences; a hosted unit-test process never reads them.
    static var live: ClientConfigLocations {
        ClientConfigLocations(defaults: WorkbenchStatePaths.isHostedUnitTest() ? nil : .standard)
    }
    /// Standard folders only; nothing is chosen or kept.
    static let standardFolders = ClientConfigLocations(defaults: nil)
    let defaults: UserDefaults?

    func directory(for clientID: String) -> String? {
        (defaults?.dictionary(forKey: Self.storageKey) as? [String: String])?[clientID]
    }

    func setDirectory(_ path: String?, for clientID: String) {
        guard let defaults else { return }
        var all = defaults.dictionary(forKey: Self.storageKey) as? [String: String] ?? [:]
        all[clientID] = path
        defaults.set(all, forKey: Self.storageKey)
    }

    /// The real path: each symbolic link is followed, missing trailing components are kept and a link that
    /// loops returns the path unchanged, so the write refuses it.
    static func resolve(_ path: String, fileManager: FileManager = .default) -> String {
        // Components are walked by hand: URL standardization drops a leading /private, which undoes the
        // system's own /var -> private/var link.
        var pending = path.split(separator: "/").map(String.init)
        var resolved: [String] = []
        var links = 0
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component == "." { continue }
            if component == ".." { _ = resolved.popLast(); continue }
            guard let target = try? fileManager.destinationOfSymbolicLink(atPath: "/" + (resolved + [component]).joined(separator: "/")) else {
                resolved.append(component)
                continue
            }
            links += 1
            guard links <= 32 else { return path }
            if target.hasPrefix("/") { resolved = [] }
            pending = target.split(separator: "/").map(String.init) + pending
        }
        return "/" + resolved.joined(separator: "/")
    }
}

struct ClientAdapter: Sendable {
    let clientID: String
    let displayName: String
    /// Path relative to the user's home directory; nil for advisory-only.
    let relativeConfigPath: String?
    let advisoryOnly: Bool
    let advisoryNote: String?
    /// Native credential destination. nil means keys belong in the client's own credential store
    /// or are referenced via an environment variable (e.g. `${MLX_AGENT_API_KEY}`) with `credentialInstruction`.
    var apiKeyPlan: (@Sendable (_ config: String, _ key: String) throws -> String)? = nil
    var credentialInstruction: String? = nil
    var normalizesFormatting = false
    var validate: (@Sendable (String) throws -> Void)? = nil
    /// The inverse of `plan`: the local endpoints a config's contents point at.
    let read: @Sendable (_ contents: String) -> ClientConfigReading
    let plan: @Sendable (_ before: String?, _ endpoint: WireEndpoint) throws -> String

    func authenticatedPlan(_ before: String?, _ endpoint: WireEndpoint, key: String?) throws -> String {
        let after = try plan(before, endpoint)
        guard endpoint.apiKeySHA256 != nil else { return after }
        guard let key, EndpointCredentialStore.digest(key) == endpoint.apiKeySHA256 else {
            throw WiringError.credentialUnavailable
        }
        if let apiKeyPlan { return try apiKeyPlan(after, key) }
        guard credentialInstruction != nil else { throw WiringError.credentialUnsupported(client: displayName) }
        return after
    }

    /// The config file at its real location: in `directory` when the user chose one, else at its standard path.
    func configPath(home: URL, directory: String? = nil) -> String? {
        guard !advisoryOnly, let relativeConfigPath else { return nil }
        let standard = home.appendingPathComponent(relativeConfigPath)
        let chosen = directory.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(standard.lastPathComponent) }
        return ClientConfigLocations.resolve((chosen ?? standard).path)
    }

    /// A supported setup target, independent of whether its directory exists.
    func configurationInstallation(home: URL, directory: String? = nil) -> ClientInstallation? {
        guard let path = configPath(home: home, directory: directory) else { return nil }
        return ClientInstallation(clientID: clientID, displayName: displayName, configPath: path,
                                  advisoryOnly: false, advisoryNote: nil)
    }

    func installation(home: URL, directory: String? = nil, fileManager: FileManager = .default) -> ClientInstallation? {
        if advisoryOnly {
            // Advisory rows only appear when the client looks installed.
            guard let marker = relativeConfigPath,
                  fileManager.fileExists(atPath: home.appendingPathComponent(marker).path) else {
                return nil
            }
            return ClientInstallation(
                clientID: clientID,
                displayName: displayName,
                configPath: nil,
                advisoryOnly: true,
                advisoryNote: advisoryNote
            )
        }
        guard let path = configPath(home: home, directory: directory) else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        // Positive detection: the config file exists, or its parent directory
        // does — except home-root files (e.g. ~/.aider.conf.yml), whose parent
        // is home itself and would always "detect". A chosen folder is the client's.
        let directoryIsClientOwned = directory != nil || ![home.standardizedFileURL.path, home.path,
            ClientConfigLocations.resolve(home.path, fileManager: fileManager)].contains(parent)
        guard fileManager.fileExists(atPath: path)
                || (directoryIsClientOwned && fileManager.fileExists(atPath: parent)) else {
            return nil
        }
        return ClientInstallation(
            clientID: clientID,
            displayName: displayName,
            configPath: path,
            advisoryOnly: false,
            advisoryNote: nil
        )
    }
}

enum ClientAdapters {
    static let providerID = "mlx-agent"
    /// Fills a client's required key field when the endpoint has no key.
    static let unprotectedKey = "workbench"

    static func configCredential(_ value: Any?) -> ClientConfigCredential {
        guard let value, !(value is NSNull) else { return .missing }
        guard let key = value as? String else { return .external }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .missing }
        guard !trimmed.hasPrefix("$"), !trimmed.hasPrefix("{"),
              !SecretRedaction.isEnvVarReference(trimmed) else { return .external }
        return .savedDigest(EndpointCredentialStore.digest(key))
    }

    static let all: [ClientAdapter] = [opencode, continue_, zed, aider, AgentClientAdapters.openclaw,
        AgentClientAdapters.hermes, AgentClientAdapters.codex, AgentClientAdapters.claude, lmStudio, ollama]

    static let opencode = ClientAdapter(
        clientID: "opencode",
        displayName: "opencode",
        relativeConfigPath: ".config/opencode/opencode.jsonc",
        advisoryOnly: false,
        advisoryNote: nil,
        apiKeyPlan: { contents, key in
            var config = try JSONCTolerant.parse(contents)
            var providers = config["providers"] as? [String: Any] ?? [:]
            var local = providers[providerID] as? [String: Any] ?? [:]
            var settings = local["settings"] as? [String: Any] ?? [:]
            settings["apiKey"] = key
            local["settings"] = settings; providers[providerID] = local; config["providers"] = providers
            return try JSONCTolerant.serialize(config)
        },
        read: { contents in
            readJSON(contents) { config in
                guard let local = (config["providers"] as? [String: Any])?[providerID] as? [String: Any],
                      let settings = local["settings"] as? [String: Any],
                      let baseURL = settings["baseURL"] as? String,
                      ClientEndpointURL.port(of: baseURL) != nil else { return .noWorkbenchEntry }
                let credential = settings["apiKey"].map(configCredential) ?? .external
                let prefix = "\(providerID)/"
                var models = ((local["models"] as? [String: Any])?.keys.sorted()) ?? []
                if let selected = config["model"] as? String {
                    guard selected.hasPrefix(prefix) else {
                        return .notDefault([ClientConfigEntry(baseURL: baseURL, models: models, credential: credential)])
                    }
                    models = [String(selected.dropFirst(prefix.count))]
                }
                return .entries([ClientConfigEntry(baseURL: baseURL, models: models, credential: credential)])
            }
        }
    ) { before, endpoint in
        var config = try parseOrEmpty(before)
        // opencode rewrites a loaded config without `$schema`; writing it keeps a created file unchanged for rollback.
        if config["$schema"] == nil || (config["$schema"] as? String)?.isEmpty == true {
            config["$schema"] = "https://opencode.ai/config.json"
        }
        var providers = (config["providers"] as? [String: Any]) ?? [:]
        let existing = providers[providerID] as? [String: Any]
        // Exactly the endpoint's models; settings of names that remain carry over.
        let previous = (existing?["models"] as? [String: Any]) ?? [:]
        var models: [String: Any] = [:]
        for name in endpoint.models + [endpoint.modelName] { models[name] = previous[name] ?? [String: Any]() }
        var entry = existing ?? [:]
        entry["name"] = "mlx-agent (local)"
        entry["package"] = "aisdk:@ai-sdk/openai-compatible"
        var settings = entry["settings"] as? [String: Any] ?? [:]
        settings["baseURL"] = endpoint.baseURL
        settings["apiKey"] = unprotectedKey
        entry["settings"] = settings
        entry["models"] = models
        providers[providerID] = entry
        config["providers"] = providers
        config["model"] = "\(providerID)/\(endpoint.modelName)"
        return try JSONCTolerant.serialize(config)
    }

    static let continue_ = ClientAdapter(
        clientID: "continue",
        displayName: "Continue",
        relativeConfigPath: ".continue/config.json",
        advisoryOnly: false,
        advisoryNote: nil,
        apiKeyPlan: { contents, key in
            var config = try JSONCTolerant.parse(contents)
            var models = config["models"] as? [[String: Any]] ?? []
            guard !models.isEmpty else { throw WiringError.credentialUnsupported(client: "Continue") }
            models[models.count - 1]["apiKey"] = key
            config["models"] = models
            return try JSONCTolerant.serialize(config)
        },
        read: { contents in
            readJSON(contents) { config in
                var entries: [ClientConfigEntry] = []
                for model in (config["models"] as? [[String: Any]]) ?? [] {
                    guard model["provider"] as? String == "openai",
                          let baseURL = model["apiBase"] as? String,
                          ClientEndpointURL.port(of: baseURL) != nil else { continue }
                    let name = (model["model"] as? String).map { [$0] } ?? []
                    let credential = configCredential(model["apiKey"])
                    if let index = entries.firstIndex(where: { $0.baseURL == baseURL && $0.credential == credential }) {
                        let previous = entries[index].models
                        entries[index] = ClientConfigEntry(
                            baseURL: baseURL, models: previous + name.filter { !previous.contains($0) }, credential: credential)
                    } else {
                        entries.append(ClientConfigEntry(baseURL: baseURL, models: name, credential: credential))
                    }
                }
                return entries.isEmpty ? .noWorkbenchEntry : .entries(entries)
            }
        }
    ) { before, endpoint in
        var config = try parseOrEmpty(before)
        var models = (config["models"] as? [[String: Any]]) ?? []
        models.removeAll { ($0["title"] as? String) == endpoint.modelName }
        models.append([
            "title": endpoint.modelName,
            "provider": "openai",
            "model": endpoint.modelName,
            "apiBase": endpoint.baseURL,
        ])
        config["models"] = models
        return try JSONCTolerant.serialize(config)
    }

    static let zed = ClientAdapter(
        clientID: "zed",
        displayName: "Zed",
        relativeConfigPath: ".config/zed/settings.json",
        advisoryOnly: false,
        advisoryNote: nil,
        credentialInstruction: "Finish API-key setup in Zed: open Agent Settings, choose the OpenAI provider and paste this endpoint’s inference key. Zed keeps it in its system keychain.",
        read: { contents in
            readJSON(contents) { config in
                let openai = (config["language_models"] as? [String: Any])?["openai"] as? [String: Any]
                guard let baseURL = openai?["api_url"] as? String,
                      ClientEndpointURL.port(of: baseURL) != nil else { return .noWorkbenchEntry }
                let models = ((openai?["available_models"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
                return .entries([ClientConfigEntry(baseURL: baseURL, models: models, credential: .external)])
            }
        }
    ) { before, endpoint in
        var config = try parseOrEmpty(before)
        var languageModels = (config["language_models"] as? [String: Any]) ?? [:]
        languageModels["openai"] = [
            "api_url": endpoint.baseURL,
            "available_models": [[
                "name": endpoint.modelName,
                "display_name": endpoint.modelName,
                "max_tokens": 32000,
            ]],
        ]
        config["language_models"] = languageModels
        return try JSONCTolerant.serialize(config)
    }

    static let aider = ClientAdapter(
        clientID: "aider",
        displayName: "Aider",
        relativeConfigPath: ".aider.conf.yml",
        advisoryOnly: false,
        advisoryNote: nil,
        apiKeyPlan: { contents, key in
            var lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            lines.removeAll { $0.hasPrefix("openai-api-key:") }
            if lines.last == "" { lines.removeLast() }
            let encoded = try JSONSerialization.data(withJSONObject: key, options: .fragmentsAllowed)
            lines.append("openai-api-key: " + String(decoding: encoded, as: UTF8.self))
            return lines.joined(separator: "\n") + "\n"
        },
        read: { contents in
            let lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let base = yamlValue("openai-api-base", in: lines),
                  ClientEndpointURL.port(of: base) != nil else { return .noWorkbenchEntry }
            // The key is written JSON-quoted, so its line is decoded as YAML to undo escapes.
            let keyLine = lines.last { $0.hasPrefix("openai-api-key:") }
            let credential = configCredential(keyLine.flatMap { (try? Yams.load(yaml: $0)) as? [String: Any] }?["openai-api-key"])
            guard let model = yamlValue("model", in: lines) else {
                return .entries([ClientConfigEntry(baseURL: base, models: [], credential: credential)])
            }
            guard model.hasPrefix("openai/") else {
                return .notDefault([ClientConfigEntry(baseURL: base, models: [], credential: credential)])
            }
            return .entries([ClientConfigEntry(baseURL: base, models: [String(model.dropFirst("openai/".count))], credential: credential)])
        }
    ) { before, endpoint in
        // Minimal top-level YAML key update: replace existing keys in place,
        // append missing ones. No full YAML parse — comments and other keys
        // are preserved byte-for-byte.
        var lines = (before ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let updates: [(key: String, value: String)] = [
            ("openai-api-base", endpoint.baseURL),
            ("model", "openai/\(endpoint.modelName)"),
        ]
        for update in updates {
            if let index = lines.firstIndex(where: { $0.hasPrefix("\(update.key):") }) {
                lines[index] = "\(update.key): \(update.value)"
            } else {
                if lines.last == "" { lines.removeLast() }
                lines.append("\(update.key): \(update.value)")
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
    }

    static let lmStudio = ClientAdapter(
        clientID: "lmstudio",
        displayName: "LM Studio",
        relativeConfigPath: ".lmstudio",
        advisoryOnly: true,
        advisoryNote: "LM Studio owns its model state. Point it at the converted output directory from Library instead of editing its config.",
        read: { _ in .noWorkbenchEntry },
        plan: { before, _ in before ?? "" }
    )

    static let ollama = ClientAdapter(
        clientID: "ollama",
        displayName: "Ollama",
        relativeConfigPath: ".ollama",
        advisoryOnly: true,
        advisoryNote: "Ollama serves its own registry. The local endpoint from this app is OpenAI-compatible; use it directly from clients instead.",
        read: { _ in .noWorkbenchEntry },
        plan: { before, _ in before ?? "" }
    )

    /// Parses JSONC and hands the object to `extract`; parse failures become fixed reasons that quote no file content.
    private static func readJSON(_ contents: String, _ extract: ([String: Any]) -> ClientConfigReading) -> ClientConfigReading {
        if contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .noWorkbenchEntry }
        do {
            return extract(try JSONCTolerant.parse(contents))
        } catch JSONCTolerant.ParseError.invalidJSON(let detail) where detail == "top level is not an object" {
            return .unreadable("Top level isn't an object")
        } catch {
            return .unreadable("Isn't valid JSON")
        }
    }

    /// The value of the first top-level `key:` line, matching how `plan` finds it: trimmed, unquoted, without a trailing comment.
    private static func yamlValue(_ key: String, in lines: [String]) -> String? {
        guard let line = lines.first(where: { $0.hasPrefix("\(key):") }) else { return nil }
        let raw = line.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
        if let quote = raw.first, quote == "\"" || quote == "'" {
            let rest = raw.dropFirst()
            guard let end = rest.firstIndex(of: quote) else { return String(rest) }
            return String(rest[..<end])
        }
        let uncommented = raw.hasPrefix("#") ? "" : (raw.components(separatedBy: " #").first ?? raw)
        return uncommented.trimmingCharacters(in: .whitespaces)
    }

    private static func parseOrEmpty(_ before: String?) throws -> [String: Any] {
        guard let before, !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return [:]
        }
        return try JSONCTolerant.parse(before)
    }
}

// MARK: - Reading a client config file

/// Produces a client's config status from its allowlisted path. Called off the main actor.
typealias ClientConfigSource = @Sendable (_ path: String, _ adapter: ClientAdapter) async -> ClientConfigStatus

enum ClientConfigFile {
    /// Larger files are reported unreadable instead of parsed.
    static let sizeLimit = 1_048_576

    static let live: ClientConfigSource = { path, adapter in
        await Task.detached(priority: .utility) { load(path: path, adapter: adapter) }.value
    }

    static func load(path: String, adapter: ClientAdapter, fileManager: FileManager = .default) -> ClientConfigStatus {
        let isLinked = (try? fileManager.destinationOfSymbolicLink(atPath: path)) != nil
        func status(_ reading: ClientConfigReading) -> ClientConfigStatus {
            ClientConfigStatus(reading: reading, isLinked: isLinked)
        }
        guard fileManager.fileExists(atPath: path) else { return status(.fileAbsent) }
        guard let attributes = try? fileManager.attributesOfItem(atPath: path),
              let size = attributes[.size] as? Int else { return status(.unreadable("Couldn't be read")) }
        guard size <= sizeLimit else { return status(.unreadable("Larger than 1 MB")) }
        guard let data = fileManager.contents(atPath: path) else { return status(.unreadable("Couldn't be read")) }
        guard let text = String(data: data, encoding: .utf8) else { return status(.unreadable("Isn't UTF-8 text")) }
        return status(adapter.read(text))
    }
}

// MARK: - OpenCode setup check

/// Whether OpenCode's global config lists a model that a running Workbench chat server serves.
enum OpenCodeSetupCheck {
    enum Result: Equatable, Sendable {
        case ready
        case noWorkbenchEntry
        /// The Workbench entry's port has no running chat server serving a model the entry lists.
        case notServing(port: Int)
        /// The entry's model is served on this port, but its saved API key is no longer accepted there.
        case keyChanged(port: Int)
        case unreadable(String)
    }

    /// OpenCode's global config files in load order; a later file wins on conflicting keys.
    static let fileNames = ["config.json", "opencode.json", "opencode.jsonc"]

    static func run(home: URL, directory: String? = nil, servers: [ServerInfo], frontDoor: WireEndpoint? = nil) -> Result {
        result(reading(home: home, directory: directory), servers: servers, frontDoor: frontDoor)
    }

    /// The files in the folder setup writes to, deep-merged in load order and read like the file setup writes.
    static func reading(home: URL, directory: String? = nil, fileManager: FileManager = .default) -> ClientConfigReading {
        let adapter = ClientAdapters.opencode
        guard let path = adapter.configPath(home: home, directory: directory) else { return .fileAbsent }
        let folder = (path as NSString).deletingLastPathComponent
        var merged: [String: Any] = [:]
        var found = false
        for name in fileNames {
            let file = (folder as NSString).appendingPathComponent(name)
            guard fileManager.fileExists(atPath: file) else { continue }
            guard let size = (try? fileManager.attributesOfItem(atPath: file))?[.size] as? Int, size <= ClientConfigFile.sizeLimit,
                  let data = fileManager.contents(atPath: file), let text = String(data: data, encoding: .utf8) else {
                return .unreadable("\(name) couldn't be read")
            }
            found = true
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            guard let object = try? JSONCTolerant.parse(text) else { return .unreadable("\(name) isn't valid JSON") }
            merged = merge(merged, object)
        }
        guard found else { return .fileAbsent }
        guard let text = try? JSONCTolerant.serialize(merged) else { return .unreadable("Couldn't be read") }
        return adapter.read(text)
    }

    /// An entry is ready when exactly one running chat server on its port serves a model it lists,
    /// or when it points at the running front door, which routes a model it lists.
    /// A saved key that differs from the current one is never ready.
    static func result(_ reading: ClientConfigReading, servers: [ServerInfo], frontDoor: WireEndpoint? = nil) -> Result {
        let chat = servers.filter { WireEndpoint(server: $0) != nil }
        switch reading {
        case .fileAbsent, .noWorkbenchEntry:
            return .noWorkbenchEntry
        case .unreadable(let reason):
            return .unreadable(reason)
        case .entries(let entries), .notDefault(let entries):
            let doorPort = frontDoor.flatMap { ClientEndpointURL.port(of: $0.baseURL) }
            let routed = entries.filter { entry in
                guard let frontDoor, let doorPort else { return false }
                return ClientEndpointURL.port(of: entry.baseURL) == doorPort && entry.models.contains(where: frontDoor.models.contains)
            }
            let doorKey = frontDoor?.apiKeySHA256
            if routed.contains(where: { $0.credential.matches(doorKey) }) { return .ready }
            let matches = entries.compactMap { ClientEndpointMatch.match($0, servers: chat) }
            if matches.contains(where: { if case .live = $0 { return true }; return false }) { return .ready }
            if let doorPort, !routed.isEmpty { return .keyChanged(port: doorPort) }
            if let changed = matches.first(where: {
                switch $0 {
                case .otherKey, .missingKey: return true
                default: return false
                }
            }) {
                return .keyChanged(port: changed.port)
            }
            return matches.first.map { .notServing(port: $0.port) } ?? .noWorkbenchEntry
        }
    }

    private static func merge(_ base: [String: Any], _ overlay: [String: Any]) -> [String: Any] {
        base.merging(overlay) { old, new in
            guard let old = old as? [String: Any], let new = new as? [String: Any] else { return new }
            return merge(old, new)
        }
    }
}
