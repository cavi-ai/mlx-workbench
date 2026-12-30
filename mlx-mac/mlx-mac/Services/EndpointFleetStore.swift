import Foundation

// MARK: - EndpointFleetStore
//
// Fleet persistence (spec 09 P1): the `endpoint-fleet.json` store plus the
// one-time migration from the legacy single-endpoint `endpoint-config.json`.
// The legacy file is a read-only migration source — it is never written or
// deleted, so a downgrade finds it untouched (same discipline as quarantine
// and corrupt-queue preservation).

struct EndpointFleetLoad: Equatable {
    let config: EndpointFleetConfig
    /// Non-nil when an existing fleet file could not be read (corrupt JSON
    /// or schema mismatch). The file stays in place until it is set aside.
    let problem: String?
}

struct EndpointFleetStore {
    let fleetStore: JSONStore<EndpointFleetConfig>
    let legacyStore: JSONStore<EndpointConfig>
    private let fileManager: FileManager

    init(
        fleetStore: JSONStore<EndpointFleetConfig>,
        legacyStore: JSONStore<EndpointConfig>,
        fileManager: FileManager = .default
    ) {
        self.fleetStore = fleetStore
        self.legacyStore = legacyStore
        self.fileManager = fileManager
    }

    /// Derive the fleet store location beside the legacy config file.
    static func defaultFleetStore(
        legacyStore: JSONStore<EndpointConfig>
    ) -> JSONStore<EndpointFleetConfig> {
        JSONStore<EndpointFleetConfig>(
            fileURL: legacyStore.url
                .deletingLastPathComponent()
                .appendingPathComponent("endpoint-fleet.json")
        )
    }

    func load() -> EndpointFleetLoad {
        if fileManager.fileExists(atPath: fleetStore.url.path) {
            do {
                var config = (try fleetStore.load().first ?? .empty).migratingRoleDefaults()
                config.roleDefaults = nil
                return EndpointFleetLoad(config: config, problem: nil)
            } catch {
                return EndpointFleetLoad(
                    config: .empty,
                    problem: "Saved endpoint fleet is unavailable: \(error.localizedDescription)"
                )
            }
        }
        return migrateLegacy()
    }

    /// Validate invariants, then persist. Validation failures throw before
    /// anything touches disk.
    func save(_ config: EndpointFleetConfig) throws {
        try config.validated()
        try fleetStore.replaceAll([config])
    }

    /// Moves the fleet file to a timestamped sibling and saves an empty fleet in its place.
    /// If the empty fleet cannot be saved, the original file is moved back.
    func setAside(at date: Date = Date()) throws -> URL {
        let source = fleetStore.url
        try JSONStore<EndpointFleetConfig>.refuseSymlink(source, fileManager: fileManager)
        let kept = unreadableSibling(of: source, at: date)
        try fileManager.moveItem(at: source, to: kept)
        do {
            try save(.empty)
        } catch {
            try? fileManager.moveItem(at: kept, to: source)
            throw error
        }
        return kept
    }

    private func unreadableSibling(of source: URL, at date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let directory = source.deletingLastPathComponent()
        let base = "endpoint-fleet.unreadable-\(formatter.string(from: date))"
        var candidate = directory.appendingPathComponent("\(base).json")
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base)-\(suffix).json")
            suffix += 1
        }
        return candidate
    }

    // MARK: - migration

    private func migrateLegacy() -> EndpointFleetLoad {
        guard let legacy = try? legacyStore.load().first,
              legacy.enabled || !legacy.modelPath.isEmpty else {
            return EndpointFleetLoad(config: .empty, problem: nil)
        }
        let migrated = EndpointFleetConfig(
            slots: [EndpointSlot(
                enabled: legacy.enabled,
                port: legacy.port,
                modelPath: legacy.modelPath,
                role: nil
            )],
            installedAtLogin: legacy.installedAtLogin
        )
        // Persist the migration so it happens once; a save failure is
        // non-fatal (the in-memory config is still correct).
        try? save(migrated)
        return EndpointFleetLoad(config: migrated, problem: nil)
    }
}
