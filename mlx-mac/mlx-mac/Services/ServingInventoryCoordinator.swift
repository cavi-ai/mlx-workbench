import Foundation
import Observation

struct ServingHostSnapshot: Equatable {
    var inventories: [HostInventory] = []
    var errors: [String: String] = [:]
    var processIDs: [UUID: Int] = [:]
    var protectedDiscoveries: Set<String> = []
}

enum ServingActionKind: String {
    case unload, stop
    case releaseCache = "reclaim-cache"
    var title: String {
        switch self {
        case .unload: "Unload model"
        case .stop: "Stop server"
        case .releaseCache: "Release MLX cache"
        }
    }
}

enum ServingActionSurface { case window, menuBar }

struct ServingActionReview: Identifiable {
    let id = UUID()
    let service: ServingServiceObservation
    let action: ServingActionKind
    let surface: ServingActionSurface

    init(service: ServingServiceObservation, action: ServingActionKind, surface: ServingActionSurface = .window) {
        self.service = service; self.action = action; self.surface = surface
    }
}

/// Shared read-only observations; mutations remain with their engine or provider owner.
@MainActor
final class ServingInventoryCoordinator: ObservableObject {
    @Observable
    @MainActor
    final class StructuralState {
        var snapshot = ServingInventorySnapshot.empty
        var isRefreshing = false
        var isChanging = false
        var supportsEngineDiscovery = true
        var actionError: String?
        var actionErrorSurface: ServingActionSurface?

        func actionError(for surface: ServingActionSurface) -> String? {
            actionErrorSurface == surface ? actionError : nil
        }
    }

    let structural = StructuralState()
    @Published private(set) var snapshot = ServingInventorySnapshot.empty {
        didSet {
            if structural.snapshot != snapshot { structural.snapshot = snapshot }
        }
    }
    @Published private(set) var isRefreshing = false {
        didSet {
            if structural.isRefreshing != isRefreshing { structural.isRefreshing = isRefreshing }
        }
    }
    @Published private(set) var isChanging = false {
        didSet {
            if structural.isChanging != isChanging { structural.isChanging = isChanging }
        }
    }
    @Published private(set) var supportsEngineDiscovery = true {
        didSet {
            if structural.supportsEngineDiscovery != supportsEngineDiscovery {
                structural.supportsEngineDiscovery = supportsEngineDiscovery
            }
        }
    }
    @Published private(set) var actionReview: ServingActionReview?
    @Published private(set) var actionError: String? {
        didSet {
            if structural.actionError != actionError { structural.actionError = actionError }
        }
    }
    private var actionErrorSurface: ServingActionSurface? {
        didSet {
            if structural.actionErrorSurface != actionErrorSurface {
                structural.actionErrorSurface = actionErrorSurface
            }
        }
    }
    private var preparation: (id: UUID, surface: ServingActionSurface)?
    func actionError(for surface: ServingActionSurface) -> String? { actionErrorSurface == surface ? actionError : nil }
    @Published private(set) var processMemory: [Int: UInt64] = [:]
    @Published private(set) var processMemoryCapturedAt: Date?
    var mayChange: (ServingServiceObservation) -> Bool = { _ in true }
    var mutate: (ServingServiceObservation, ServingActionKind) async throws -> Void = { _, _ in
        throw WorkflowEvidenceError.invalid("Serving controls are unavailable.")
    }
    private let managedReceipts: String
    private let fetchEngine: () async throws -> ServingEngineSnapshot
    private let fetchHosts: (Bool) async -> ServingHostSnapshot
    private let now: () -> Date
    private let readMemory: ([Int]) async -> [Int: UInt64]?
    private var engineTask: Task<Result<ServingEngineSnapshot, Error>?, Never>?
    private var hostTask: Task<ServingHostSnapshot?, Never>?
    private let fetchFreshEngine: (() async throws -> ServingEngineSnapshot)?
    private var lastEngine: ServingEngineSnapshot?
    private var lastEngineCapturedAt: Date?
    private var engineError: String?
    private var lastHosts = ServingHostSnapshot()
    private var readingMemory = false

    init(managedReceipts: String, now: @escaping () -> Date = Date.init,
         initialHostRefreshDelay: Duration = .zero,
         fetchEngine: @escaping () async throws -> ServingEngineSnapshot,
         fetchHosts: @escaping (Bool) async -> ServingHostSnapshot = { _ in ServingHostSnapshot() },
         fetchFreshEngine: (() async throws -> ServingEngineSnapshot)? = nil,
         readMemory: @escaping ([Int]) async -> [Int: UInt64]? = { pids in
             let captured = await WorkbenchIO.perform { try? ProcessMemorySnapshot.probe(pids: pids.map(Int32.init)) }
             return captured.map { Dictionary(uniqueKeysWithValues: $0.processes.map { (Int($0.pid), $0.memoryBytes) }) }
         }) {
        self.managedReceipts = managedReceipts
        self.now = now
        self.untilHostRefresh = initialHostRefreshDelay
        self.fetchEngine = fetchEngine
        self.fetchHosts = fetchHosts
        self.fetchFreshEngine = fetchFreshEngine
        self.readMemory = readMemory
    }

    /// `fresh` reads a discovery that starts now; otherwise the shared snapshot may be reused.
    func refresh(refreshHosts: Bool = false, fresh: Bool = false) async {
        await refresh(refreshHosts: refreshHosts, fresh: fresh, backgroundTick: false)
    }

    private func refresh(refreshHosts: Bool, fresh: Bool, backgroundTick: Bool) async {
        async let engine = refreshEngine(fresh: fresh, backgroundTick: backgroundTick)
        if refreshHosts { _ = await refreshHostConnections(backgroundTick: backgroundTick) }
        else {
            applyHostSnapshot(await fetchHosts(false), ignoreTimestampOnlyDiff: backgroundTick)
        }
        _ = await engine
    }

    /// Use the raw results of the completed refresh, not retained display observations.
    func pathsForRemoval() async throws -> [String] {
        async let engineRead = refreshEngine(fresh: true)
        async let hostRead = refreshHostConnections()
        let (engineResult, hostResult) = await (engineRead, hostRead)
        try Task.checkCancellation()
        guard let engineResult, let hostResult else {
            throw ReclaimError.servingOwnershipUnavailable("Serving ownership refresh was interrupted. Refresh Serving, then retry model removal.")
        }
        switch engineResult {
        case .success(let engine):
            return try Self.pathsForRemoval(engine: engine, engineError: nil, hosts: hostResult, managedReceipts: managedReceipts)
        case .failure(let error):
            return try Self.pathsForRemoval(engine: nil, engineError: AppHost.render(error), hosts: hostResult, managedReceipts: managedReceipts)
        }
    }

    static func pathsForRemoval(engine: ServingEngineSnapshot?, engineError: String?,
                                hosts: ServingHostSnapshot, managedReceipts: String) throws -> [String] {
        var issues = hostIssues(hosts, engine: engine?.servers ?? [])
        if let engineError { issues["engine"] = engineError }
        if let engine { issues.merge(engine.errors) { _, newer in newer } }
        if !issues.isEmpty {
            let details = issues.keys.sorted().map { key in
                sourceName(key, hosts: hosts.inventories) + " — " + (issues[key] ?? "Unavailable")
            }.joined(separator: "\n")
            throw ReclaimError.servingOwnershipUnavailable(details)
        }
        guard let engine, engine.supportsDiscovery, engine.servers.allSatisfy({ !$0.modelIdentity.isEmpty }) else {
            throw ReclaimError.servingOwnershipUnavailable("Serving engine ownership could not be checked. Update the engine or refresh Serving, then retry model removal.")
        }
        let hostServices = ServingInventorySnapshot.make(engine: [], hosts: hosts.inventories,
            managedReceipts: managedReceipts, capturedAt: Date(), hostProcessIDs: hosts.processIDs).services
        let enginePaths = engine.servers.flatMap { [$0.modelIdentity] + [$0.repo, $0.path].compactMap { $0 } }
        return enginePaths + hostServices.filter(\.isLocal).flatMap { [$0.modelID] + [$0.modelPath].compactMap { $0 } }
    }

    /// Host errors that leave serving ownership unknown. A local listener that is a running
    /// engine server belongs to the engine, which reports its model; that server's own model
    /// list, which may need its API key, does not decide ownership.
    static func hostIssues(_ hosts: ServingHostSnapshot, engine: [ServerInfo]) -> [String: String] {
        hosts.errors.filter { key, _ in
            guard let inventory = hosts.inventories.first(where: { "host:" + $0.host.id.uuidString == key }),
                  let pid = hosts.processIDs[inventory.host.id],
                  let port = try? inventory.host.validatedURL().port else { return true }
            return !engine.contains { $0.pid == pid && $0.port == port && $0.state == "running" }
        }
    }

    func sourceName(_ key: String) -> String { Self.sourceName(key, hosts: lastHosts.inventories) }

    static func sourceName(_ key: String, hosts: [HostInventory]) -> String {
        if key == "local-listeners" { return "Local server discovery" }
        if key == "host-settings" { return "Saved model sources" }
        if key == "engine" || key == "engine-ownership" { return "Serving engine" }
        if let host = hosts.first(where: { "host:" + $0.host.id.uuidString == key })?.host {
            if let port = (try? host.validatedURL())?.port, host.name.hasSuffix(" · :\(port)") { return host.name }
            return host.name + " (" + host.baseURL + ")"
        }
        return key
    }

    private func refreshEngine(fresh: Bool = false, backgroundTick: Bool = false) async -> Result<ServingEngineSnapshot, Error>? {
        if let engineTask {
            let shared = await engineTask.value
            if !fresh { return shared }
            if let newer = self.engineTask { return await newer.value }
        }
        let fetchEngine = fresh ? fetchFreshEngine ?? self.fetchEngine : self.fetchEngine
        if !backgroundTick && !isRefreshing { isRefreshing = true }
        let task = Task<Result<ServingEngineSnapshot, Error>?, Never> { [weak self] in
            guard let self else { return nil }
            defer {
                engineTask = nil
                if hostTask == nil && isRefreshing { isRefreshing = false }
            }
            let outcome: Result<ServingEngineSnapshot, Error>
            var shouldPublish = true
            do {
                let result = try await fetchEngine()
                guard !Task.isCancelled else { return nil }
                let unchanged = backgroundTick
                    && snapshot.capturedAt != nil
                    && engineError == nil
                    && lastEngine.map { Self.engineSnapshotsEqual($0, result) } == true
                lastEngine = result
                if !unchanged {
                    lastEngineCapturedAt = now()
                    engineError = nil
                } else {
                    shouldPublish = false
                }
                if supportsEngineDiscovery != result.supportsDiscovery {
                    supportsEngineDiscovery = result.supportsDiscovery
                }
                outcome = .success(result)
            } catch {
                guard !Task.isCancelled else { return nil }
                let rendered = AppHost.render(error)
                let errorUnchanged = backgroundTick && snapshot.capturedAt != nil && engineError == rendered
                engineError = rendered
                shouldPublish = !errorUnchanged
                outcome = .failure(error)
            }
            if shouldPublish {
                publish(ignoreTimestampOnlyDiff: backgroundTick)
            }
            await refreshProcessMemory()
            return Task.isCancelled ? nil : outcome
        }
        engineTask = task
        return await task.value
    }

    private func refreshHostConnections(backgroundTick: Bool = false) async -> ServingHostSnapshot? {
        if let hostTask { return await hostTask.value }
        if !backgroundTick && !isRefreshing { isRefreshing = true }
        let task = Task<ServingHostSnapshot?, Never> { [weak self] in
            guard let self else { return nil }
            defer {
                hostTask = nil
                if engineTask == nil && isRefreshing { isRefreshing = false }
            }
            let result = await fetchHosts(true)
            guard !Task.isCancelled else { return nil }
            if applyHostSnapshot(result, ignoreTimestampOnlyDiff: backgroundTick) { await refreshProcessMemory() }
            return Task.isCancelled ? nil : result
        }
        hostTask = task
        return await task.value
    }

    @discardableResult
    private func applyHostSnapshot(_ result: ServingHostSnapshot, ignoreTimestampOnlyDiff: Bool = false) -> Bool {
        guard result != lastHosts else { return false }
        lastHosts = result
        publish(ignoreTimestampOnlyDiff: ignoreTimestampOnlyDiff)
        return true
    }

    private static func engineSnapshotsEqual(_ lhs: ServingEngineSnapshot, _ rhs: ServingEngineSnapshot) -> Bool {
        lhs.servers == rhs.servers && lhs.errors == rhs.errors && lhs.supportsDiscovery == rhs.supportsDiscovery
    }

    private static func isSemanticallyEqual(_ lhs: ServingInventorySnapshot, _ rhs: ServingInventorySnapshot) -> Bool {
        guard lhs.capturedAt != nil, rhs.capturedAt != nil,
              lhs.sourceErrors == rhs.sourceErrors,
              lhs.protectedDiscoveries == rhs.protectedDiscoveries,
              lhs.services.count == rhs.services.count else { return false }
        return zip(lhs.services, rhs.services).allSatisfy { left, right in
            guard left.server != nil && right.server != nil else { return left == right }
            let adjusted = ServingServiceObservation(
                id: right.id, sourceID: right.sourceID, providerName: right.providerName,
                modelID: right.modelID, modelPath: right.modelPath, baseURL: right.baseURL,
                runtime: right.runtime, residency: right.residency, isLocal: right.isLocal,
                isWorkbenchManaged: right.isWorkbenchManaged, modelProcessID: right.modelProcessID,
                reportedMemoryBytes: right.reportedMemoryBytes, server: right.server,
                host: right.host, hostedModel: right.hostedModel,
                capturedAt: left.capturedAt, hostProcessID: right.hostProcessID, stale: right.stale
            )
            return left == adjusted
        }
    }

    private func publish(ignoreTimestampOnlyDiff: Bool = false) {
        var next = ServingInventorySnapshot.make(engine: engineError == nil ? lastEngine?.servers ?? [] : [],
            hosts: lastHosts.inventories, managedReceipts: managedReceipts,
            capturedAt: lastEngineCapturedAt ?? now(), hostProcessIDs: lastHosts.processIDs)
        next.capturedAt = now()
        let rawErrors = lastHosts.errors.merging(lastEngine?.errors ?? [:]) { _, newer in newer }
        // A key requirement on an unsaved listener is expected during discovery.
        // Its unread inventory still matters to the separate model-removal check.
        let hostIssues = Self.hostIssues(lastHosts, engine: engineError == nil ? lastEngine?.servers ?? [] : [])
        next.protectedDiscoveries = hostIssues.filter { lastHosts.protectedDiscoveries.contains($0.key) }
        next.sourceErrors = hostIssues
            .filter { !lastHosts.protectedDiscoveries.contains($0.key) }
            .merging(lastEngine?.errors ?? [:]) { _, newer in newer }
        if let engineError { next.sourceErrors["engine"] = engineError }
        else if let engine = lastEngine, !engine.supportsDiscovery || engine.servers.contains(where: { $0.modelIdentity.isEmpty }) {
            next.sourceErrors["engine-ownership"] = "Serving ownership could not be checked. Update the engine or recheck connections before retrying model removal."
        }
        let freshIDs = Set(next.services.map(\.id))
        for prior in snapshot.services where !freshIDs.contains(prior.id) {
            let engineFailed = prior.sourceID.hasPrefix("engine:") &&
                (engineError != nil || (!prior.isWorkbenchManaged &&
                    (lastEngine?.supportsDiscovery == false || rawErrors["engine:local processes"] != nil || rawErrors["engine:discovery"] != nil)))
            if engineFailed || rawErrors[prior.sourceID] != nil {
                var stale = prior; stale.stale = true; next.services.append(stale)
            }
        }
        for index in next.services.indices where rawErrors[next.services[index].sourceID] != nil {
            next.services[index].stale = true
        }
        if ignoreTimestampOnlyDiff && Self.isSemanticallyEqual(snapshot, next) {
            return
        }
        snapshot = next
    }

    private func refreshProcessMemory() async {
        guard !readingMemory else { return }
        readingMemory = true
        defer { readingMemory = false }
        let pids = Set((snapshot.services.compactMap(\.modelProcessID) + lastHosts.processIDs.values + snapshot.services.compactMap { $0.server?.pid }).filter { $0 > 0 && $0 <= Int(Int32.max) })
        if pids.isEmpty {
            if !processMemory.isEmpty {
                processMemory = [:]
                processMemoryCapturedAt = now()
            }
            return
        }
        let captured = await readMemory(Array(pids))
        if let captured, captured != processMemory {
            processMemory = captured
            processMemoryCapturedAt = now()
        }
    }

    func prepare(_ action: ServingActionKind, service: ServingServiceObservation, surface: ServingActionSurface = .window) async {
        guard !isChanging, preparation == nil, actionReview == nil || actionReview?.surface == surface else { return }
        let token = UUID()
        preparation = (token, surface)
        defer { if preparation?.id == token { preparation = nil } }
        actionErrorSurface = surface
        actionError = nil
        actionReview = nil
        await refresh(refreshHosts: !service.isWorkbenchManaged)
        guard preparation?.id == token else { return }
        guard let fresh = snapshot.services.first(where: { $0.id == service.id }), !fresh.stale,
              mayChange(fresh), fresh.allows(action) else {
            actionError = "The service changed or is in use. Refresh and review it again."
            return
        }
        actionReview = ServingActionReview(service: fresh, action: action, surface: surface)
    }

    func cancelReview(surface: ServingActionSurface = .window) {
        guard !isChanging else { return }
        if preparation?.surface == surface { preparation = nil }
        if actionReview?.surface == surface { actionReview = nil }
    }

    func confirm(surface: ServingActionSurface = .window) async {
        guard !isChanging, let review = actionReview, review.surface == surface else { return }
        guard mayChange(review.service) else { actionError = "Finish work using this model before changing its server."; return }
        isChanging = true
        defer { isChanging = false }
        do {
            try await mutate(review.service, review.action)
            actionReview = nil
            actionError = nil
        } catch { actionError = AppHost.render(error) }
        await refresh(refreshHosts: !review.service.isWorkbenchManaged)
    }

    private var untilHostRefresh = Duration.zero

    /// One clock tick: engine inventory every tick, host connections every 30 s (180 s when idle).
    func refreshForTick(elapsed: Duration) async {
        let refreshHosts = untilHostRefresh <= .zero
        await refresh(refreshHosts: refreshHosts, fresh: false, backgroundTick: true)
        let hostInterval = Duration.seconds(discoveryIsIdle ? 180 : 30)
        untilHostRefresh = (refreshHosts ? hostInterval : min(untilHostRefresh, hostInterval)) - elapsed
    }

    private var discoveryIsIdle: Bool {
        supportsEngineDiscovery && snapshot.sourceErrors.isEmpty && lastHosts.processIDs.isEmpty
            && !snapshot.services.contains { $0.isLocal && ($0.server != nil || $0.residency == .loaded) }
    }

    func invalidateEngine() {
        engineTask?.cancel()
        engineError = "The selected engine changed. Waiting for serving discovery."
        publish()
    }

    func stopMonitoring() { engineTask?.cancel(); hostTask?.cancel() }
}
