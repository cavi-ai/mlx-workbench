import Darwin
import Foundation

// MARK: - EndpointFleetPersistence
//
// Stamp-cached load and drift-checked save for the supervisor's fleet file.
// EndpointFleetStore still owns JSON I/O and legacy migration.

struct EndpointFleetStamp: Equatable {
    let exists: Bool
    let dev: Int32
    let ino: UInt64
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int
    let ctimeSec: Int
    let ctimeNsec: Int

    static func capture(at url: URL) -> EndpointFleetStamp {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            return EndpointFleetStamp(exists: false, dev: 0, ino: 0, size: 0, mtimeSec: 0, mtimeNsec: 0, ctimeSec: 0, ctimeNsec: 0)
        }
        return EndpointFleetStamp(
            exists: true,
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec
        )
    }
}

final class EndpointFleetPersistence {
    let store: EndpointFleetStore
    let initialLoad: EndpointFleetLoad
    private var cached: (fleetStamp: EndpointFleetStamp, legacyStamp: EndpointFleetStamp, load: EndpointFleetLoad)?

    var fleetFileURL: URL { store.fleetStore.url }

    init(store: EndpointFleetStore) {
        self.store = store
        let loaded = store.load()
        self.initialLoad = loaded
        self.cached = (
            EndpointFleetStamp.capture(at: store.fleetStore.url),
            EndpointFleetStamp.capture(at: store.legacyStore.url),
            loaded
        )
    }

    func load() -> EndpointFleetLoad {
        let fleetStamp = EndpointFleetStamp.capture(at: store.fleetStore.url)
        let legacyStamp = EndpointFleetStamp.capture(at: store.legacyStore.url)
        if let cached,
           cached.fleetStamp == fleetStamp,
           cached.legacyStamp == legacyStamp {
            return cached.load
        }
        let loaded = store.load()
        cached = (
            EndpointFleetStamp.capture(at: store.fleetStore.url),
            EndpointFleetStamp.capture(at: store.legacyStore.url),
            loaded
        )
        return loaded
    }

    /// Persist `candidate` only when the on-disk fleet still matches `current`.
    func save(_ candidate: EndpointFleetConfig, matching current: EndpointFleetConfig) throws {
        let saved = load()
        guard saved.problem == nil else {
            throw WorkflowEvidenceError.invalid("Saved endpoint settings cannot be read. Set the file aside in Serving to start with no endpoints")
        }
        guard saved.config == current else {
            throw WorkflowEvidenceError.invalid("Saved endpoint settings changed on disk. Reopen Workbench before editing them")
        }
        try store.save(candidate)
        cached = (
            EndpointFleetStamp.capture(at: store.fleetStore.url),
            EndpointFleetStamp.capture(at: store.legacyStore.url),
            EndpointFleetLoad(config: candidate, problem: nil)
        )
    }

    /// Keeps the current fleet file under a sibling name and loads the empty fleet that replaces it.
    func setAside(at date: Date) throws -> (kept: URL, load: EndpointFleetLoad) {
        let kept = try store.setAside(at: date)
        invalidateCache()
        return (kept, load())
    }

    func invalidateCache() {
        cached = nil
    }
}
