import Foundation

// MARK: - AppConfig
//
// Persistent app configuration: the Config record, its load/save module,
// tolerant coercion of on-disk JSON, and agent health. Split out of
// AppHost.swift; behavior is unchanged.
//
// Path math note: this file lives one level deeper than AppHost.swift
// (Services/), so repo-root derivation climbs four directories, not three.

struct Config: Codable, Equatable, Sendable {
    var schemaVersion: String
    var ggufRoots: [String]
    var mlxRoots: [String]
    var outputDir: String
    var mlxAgentPath: String
    var quarantineDir: String
    var qBits: Int
    var signatures: Bool
    var host: String
    var port: Int
    // Premium feature toggles (specs 01–08). All have defaults, so configs
    // written before these keys existed keep working.
    var verificationEnabled: Bool
    var watchEnabled: Bool
    var fitReserveGB: Double
    var reclaimStaleDays: Int
    var comparisonMaxTokens: Int

    static let SCHEMA_VERSION = "1.0"
    static let Q_BITS_CHOICES: Set<Int> = [2, 3, 4, 5, 6, 8, 16, 32]
    static let MAX_ROOTS = 32
    static let LOOPBACK_HOSTS: Set<String> = ["127.0.0.1", "localhost", "::1"]
    static let FIT_RESERVE_RANGE: ClosedRange<Double> = 0...16
    // 2…365: 1 collides with JSON bool coercion (true → 1).
    static let STALE_DAYS_RANGE: ClosedRange<Int> = 2...365
    static let COMPARISON_MAX_TOKENS_RANGE: ClosedRange<Int> = 64...4096

    // Snake-case on disk, matching the coerce()/encode() contract.
    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case ggufRoots = "gguf_roots"
        case mlxRoots = "mlx_roots"
        case outputDir = "output_dir"
        case mlxAgentPath = "mlx_agent_path"
        case quarantineDir = "quarantine_dir"
        case qBits = "q_bits"
        case signatures, host, port
        case verificationEnabled = "verification_enabled"
        case watchEnabled = "watch_enabled"
        case fitReserveGB = "fit_reserve_gb"
        case reclaimStaleDays = "reclaim_stale_days"
        case comparisonMaxTokens = "comparison_max_tokens"
    }

    /// New installations scan the managed destination; other locations are explicit.
    static func defaults(ggufRoots: [String]? = nil) -> Config {
        return Config(
            schemaVersion: SCHEMA_VERSION,
            ggufRoots: ggufRoots ?? [],
            mlxRoots: [],
            outputDir: Path.home().appendingPathComponent("models/mlx").path,
            mlxAgentPath: discoverAgentPath(),
            quarantineDir: defaultQuarantineDir(),
            qBits: 4,
            signatures: true,
            host: "127.0.0.1",
            port: 8765,
            verificationEnabled: true,
            watchEnabled: true,
            fitReserveGB: 4,
            reclaimStaleDays: ReclaimAdvisor.defaultStaleDays,
            comparisonMaxTokens: 512
        )
    }

    /// Existing default model folders, then LM Studio's configured downloads folder;
    /// a folder at or inside an earlier one is skipped.
    static func discoverGgufRoots(home: URL = WorkbenchStatePaths.userHome()) -> [String] {
        let candidates = [
            home.appendingPathComponent(".cache/huggingface/hub"),
            home.appendingPathComponent(".cache/lm-studio/models"),
            home.appendingPathComponent(".lmstudio/models"),
            home.appendingPathComponent(".models"),
            home.appendingPathComponent("models"),
            home.appendingPathComponent("Models"),
        ] + [LMStudioShelfResolver.downloadsFolder(home: home)].compactMap { $0 }
        let fm = FileManager.default
        var roots: [String] = []
        for candidate in candidates {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue,
                  !roots.contains(where: { AppHost.isPath(candidate.path, within: $0, fileIdentity: AppHost.fileIdentity) })
            else { continue }
            roots.append(candidate.path)
        }
        return roots
    }

    static func defaultQuarantineDir() -> String {
        if let xdgData = ProcessInfo.processInfo.environment["XDG_DATA_HOME"] {
            return URL(fileURLWithPath: xdgData).appendingPathComponent("mlx-workbench/quarantine").path
        }
        return Path.home().appendingPathComponent(".local/share/mlx-workbench/quarantine").path
    }

    static func discoverAgentPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        sourceRoot: URL? = WorkbenchPython.buildSourceRoot(),
        bundledAgentPath: () -> String? = { try? BundledRuntime.included()?.existingAgentPath() }
    ) -> String {
        if let override = environment["MLX_AGENT_HOME"] {
            let root = Path.expandedURL(override)
            let script = root.appendingPathComponent("scripts/mlx-agent")
            if FileManager.default.fileExists(atPath: script.path) {
                return root.path
            }
        }

        if let here = sourceRoot {
            let vendor = here.appendingPathComponent("vendor/mlx-agent")
            let script = vendor.appendingPathComponent("scripts/mlx-agent")
            if FileManager.default.fileExists(atPath: script.path) {
                return vendor.path
            }

            for candidate in [
                here.deletingLastPathComponent().appendingPathComponent("mlx-agent"),
                here.appendingPathComponent("mlx-agent"),
            ] {
                let script = candidate.appendingPathComponent("scripts/mlx-agent")
                if FileManager.default.fileExists(atPath: script.path) {
                    return candidate.path
                }
            }
        }

        if let bundled = bundledAgentPath(), !bundled.isEmpty {
            return bundled
        }

        return ""
    }
}

enum ConfigError: LocalizedError {
    case invalidHost(String)
    case invalidPort(Int)

    var errorDescription: String? {
        switch self {
        case .invalidHost(let host):
            let displayHost = host.isEmpty ? "127.0.0.1" : host
            return "Invalid host \"\(displayHost)\"; use 127.0.0.1, localhost, or ::1."
        case .invalidPort(let port):
            return "Invalid port \"\(port)\"; valid ports are 1-65535."
        }
    }
}

// MARK: - ConfigModule

struct ConfigModule: Sendable {
    private let configEnv = "MLX_WORKBENCH_CONFIG"
    private let agentEnv = "MLX_AGENT_HOME"
    /// Test seam: ProcessInfo caches the environment at process start, so
    /// setenv-based overrides are invisible. Tests inject the path directly.
    private let pathOverride: String?

    init(pathOverride: String? = nil) {
        self.pathOverride = pathOverride
    }

    func configPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let pathOverride { return pathOverride }
        if WorkbenchStatePaths.isHostedUnitTest(environment) {
            return WorkbenchStatePaths.hostedTestRoot.appendingPathComponent(".config/mlx-workbench/config.json").path
        }
        if let override = environment[configEnv] {
            return Path.expandedURL(override).path
        }
        if let base = environment["XDG_CONFIG_HOME"] {
            return URL(fileURLWithPath: base).appendingPathComponent("mlx-workbench/config.json").path
        }
        return Path.home().appendingPathComponent(".config/mlx-workbench/config.json").path
    }

    func vendorAgentPath() -> String {
        guard let root = WorkbenchPython.buildSourceRoot() else { return "" }
        let candidate = root.appendingPathComponent("vendor/mlx-agent")
        let script = candidate.appendingPathComponent("scripts/mlx-agent")
        if FileManager.default.fileExists(atPath: script.path) {
            return candidate.path
        }
        return ""
    }

    func load() -> Config {
        let location = URL(fileURLWithPath: configPath())
        do {
            let data = try Data(contentsOf: location)
            let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            return coerce(dict)
        } catch {
            let discovered = Config.discoverGgufRoots()
            return Config.defaults(ggufRoots: discovered.isEmpty ? nil : discovered)
        }
    }

    func save(_ value: Config) throws -> Config {
        try save(value, preserving: [])
    }

    func saveSetupRoots(_ value: Config) throws -> Config {
        let url = URL(fileURLWithPath: configPath())
        if FileManager.default.fileExists(atPath: url.path) {
            let current = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            if let old = current?["gguf_roots"] as? [String], !old.isEmpty, old != value.ggufRoots {
                throw WorkflowEvidenceError.invalid("The configured folders changed. Review Settings.")
            }
        }
        _ = try save(value, preserving: Set(encode(value).keys).subtracting(["gguf_roots"]))
        guard let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              stored["gguf_roots"] as? [String] == value.ggufRoots else {
            throw WorkflowEvidenceError.invalid("Could not confirm the saved model folders.")
        }
        return coerce(stored)
    }

    func saveSettings(_ value: Config) throws -> Config {
        try save(value, preserving: ["host", "port"])
    }

    private func save(_ value: Config, preserving keys: Set<String>) throws -> Config {
        let merged = coerce(encode(value))
        let location = URL(fileURLWithPath: configPath())
        let legacyTemporary = location.appendingPathExtension(".tmp")
        for url in [location, location.appendingPathExtension("tmp"), legacyTemporary] {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSFilePathErrorKey: url.path])
            }
        }
        try FileManager.default.createDirectory(
            at: location.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var persisted: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: location.path) {
            let existing = try JSONSerialization.jsonObject(with: Data(contentsOf: location))
            guard let dictionary = existing as? [String: Any] else {
                throw CocoaError(.propertyListReadCorrupt)
            }
            persisted = dictionary
        }
        var fields = encode(merged)
        if !keys.isEmpty {
            let stored = encode(coerce(persisted))
            for key in keys where persisted[key] != nil { fields[key] = stored[key] }
        }
        persisted.merge(fields) { _, managed in managed }
        let data = try JSONSerialization.data(withJSONObject: persisted, options: [.sortedKeys, .prettyPrinted])
        // Unique temp + replace-on-existing: re-saving a config that already
        // exists must succeed (moveItem refuses to overwrite), and a stale
        // temp from a crashed save can never block the next one.
        let temp = location.appendingPathExtension("tmp-\(UUID().uuidString)")
        do {
            try data.write(to: temp, options: .atomic)
            if FileManager.default.fileExists(atPath: location.path) {
                _ = try FileManager.default.replaceItemAt(
                    location, withItemAt: temp,
                    backupItemName: nil, options: .usingNewMetadataOnly
                )
            } else {
                try FileManager.default.moveItem(at: temp, to: location)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        // Litter from the pre-replace fixed-name temp writer, if any.
        try? FileManager.default.removeItem(at: legacyTemporary)
        return coerce(persisted)
    }

    func scanRoots(value: Config, home: URL = WorkbenchStatePaths.userHome()) -> [String] {
        return value.ggufRoots
    }

    func discoverGgufRoots() -> [String] {
        return Config.discoverGgufRoots()
    }
}

// MARK: - Coercion

/// GGUF roots are discovered only when `dict` holds no valid `gguf_roots` list.
func coerce(_ dict: [String: Any], discoverGgufRoots: () -> [String] = { Config.discoverGgufRoots() }) -> Config {
    func expand(_ value: String) -> String {
        return value.hasPrefix("~") ? NSString(string: value).expandingTildeInPath : value
    }

    var storedGgufRoots: [String]?
    if let ggufRoots = dict["gguf_roots"] as? [String] {
        let cleaned = ggufRoots
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { expand($0) }
        if cleaned.count <= Config.MAX_ROOTS {
            storedGgufRoots = cleaned
        }
    }
    var merged = Config.defaults(ggufRoots: storedGgufRoots ?? [])

    if let mlxRoots = dict["mlx_roots"] as? [String] {
        let cleaned = mlxRoots
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { expand($0) }
        if cleaned.count <= Config.MAX_ROOTS {
            merged.mlxRoots = cleaned
        }
    }

    if let outputDir = dict["output_dir"] as? String {
        merged.outputDir = outputDir.trimmingCharacters(in: .whitespaces).isEmpty
            ? "" : expand(outputDir)
    }

    if let host = dict["host"] as? String {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.isEmpty {
            merged.host = normalized
        }
    }
    if !Config.LOOPBACK_HOSTS.contains(merged.host) {
        merged.host = "127.0.0.1"
    }

    if let mlxAgentPath = dict["mlx_agent_path"] as? String {
        merged.mlxAgentPath = mlxAgentPath.trimmingCharacters(in: .whitespaces).isEmpty
            ? "" : expand(mlxAgentPath)
    }

    if let quarantineDir = dict["quarantine_dir"] as? String {
        merged.quarantineDir = expand(quarantineDir)
    }

    if let qBits = jsonInt(dict, "q_bits"), Config.Q_BITS_CHOICES.contains(qBits) {
        merged.qBits = qBits
    }

    if let signatures = jsonBool(dict, "signatures") {
        merged.signatures = signatures
    }

    if let port = jsonInt(dict, "port"), (1...65535).contains(port) {
        merged.port = port
    }

    if let verificationEnabled = jsonBool(dict, "verification_enabled") {
        merged.verificationEnabled = verificationEnabled
    }
    if let watchEnabled = jsonBool(dict, "watch_enabled") {
        merged.watchEnabled = watchEnabled
    }
    if let reserve = jsonDouble(dict, "fit_reserve_gb"), Config.FIT_RESERVE_RANGE.contains(reserve) {
        merged.fitReserveGB = reserve
    }
    if let days = jsonInt(dict, "reclaim_stale_days"), Config.STALE_DAYS_RANGE.contains(days) {
        merged.reclaimStaleDays = days
    }
    if let maxTokens = jsonInt(dict, "comparison_max_tokens"), Config.COMPARISON_MAX_TOKENS_RANGE.contains(maxTokens) {
        merged.comparisonMaxTokens = maxTokens
    }

    if merged.mlxAgentPath.isEmpty {
        merged.mlxAgentPath = Config.discoverAgentPath()
    }

    return merged
}

private func encode(_ config: Config) -> [String: Any] {
    return [
        "schema_version": config.schemaVersion,
        "gguf_roots": config.ggufRoots,
        "mlx_roots": config.mlxRoots,
        "output_dir": config.outputDir,
        "mlx_agent_path": config.mlxAgentPath,
        "quarantine_dir": config.quarantineDir,
        "q_bits": config.qBits,
        "signatures": config.signatures,
        "host": config.host,
        "port": config.port,
        "verification_enabled": config.verificationEnabled,
        "watch_enabled": config.watchEnabled,
        "fit_reserve_gb": config.fitReserveGB,
        "reclaim_stale_days": config.reclaimStaleDays,
        "comparison_max_tokens": config.comparisonMaxTokens,
    ]
}

private func isJSONBool(_ value: Any) -> Bool {
    return CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
}

private func jsonBool(_ dict: [String: Any], _ key: String) -> Bool? {
    guard let raw = dict[key], isJSONBool(raw) else { return nil }
    return raw as? Bool
}

private func jsonInt(_ dict: [String: Any], _ key: String) -> Int? {
    guard let raw = dict[key], !isJSONBool(raw) else { return nil }
    return raw as? Int
}

private func jsonDouble(_ dict: [String: Any], _ key: String) -> Double? {
    guard let raw = dict[key], !isJSONBool(raw) else { return nil }
    return raw as? Double
}

// MARK: - Path Helpers

enum Path {
    static func home() -> URL {
        return URL(fileURLWithPath: NSHomeDirectory())
    }

    static func expandedURL(_ path: String) -> URL {
        if path.hasPrefix("~") {
            return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        }
        return URL(fileURLWithPath: path)
    }
}

// MARK: - Agent Health

enum AgentHealth: Equatable {
    case notConfigured
    case notFound(path: String, cli: String)
    case notUsable(path: String, cli: String, reason: String)
    case ready(path: String, cli: String)
}
