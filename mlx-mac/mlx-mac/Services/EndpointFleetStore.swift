import Foundation

// MARK: - EndpointFleetStore
//
// Owns `endpoint-fleet.json`: loading, validated saves and setting an unreadable file aside.

struct EndpointFleetLoad: Equatable {
    let config: EndpointFleetConfig
    /// Non-nil when an existing fleet file could not be read (corrupt JSON
    /// or schema mismatch). The file stays in place until it is set aside.
    let problem: String?
}

struct EndpointFleetStore {
    let fleetStore: JSONStore<EndpointFleetConfig>
    private let fileManager: FileManager

    init(
        fleetStore: JSONStore<EndpointFleetConfig>,
        fileManager: FileManager = .default
    ) {
        self.fleetStore = fleetStore
        self.fileManager = fileManager
    }

    func load() -> EndpointFleetLoad {
        guard fileManager.fileExists(atPath: fleetStore.url.path) else {
            return EndpointFleetLoad(config: .empty, problem: nil)
        }
        do {
            return EndpointFleetLoad(config: try fleetStore.load().first ?? .empty, problem: nil)
        } catch {
            return EndpointFleetLoad(
                config: .empty,
                problem: "Saved endpoint fleet is unavailable: \(error.localizedDescription)"
            )
        }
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
}
