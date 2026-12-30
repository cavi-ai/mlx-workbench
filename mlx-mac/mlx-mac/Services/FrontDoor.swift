import Foundation

extension WorkbenchAPI {
    /// Runs the front door until it stops; it exits with the app through `--watch-parent`.
    func frontDoorRun(port: Int, keySHA256: String?, fleetFilePath: String? = nil) async throws {
        var args = ["serve", "front-door", "--port", String(port)]
        if let keySHA256, !keySHA256.isEmpty {
            args.append(contentsOf: ["--api-key-sha256", keySHA256])
        } else {
            args.append("--open-loopback")
        }
        if let fleetFilePath, !fleetFilePath.isEmpty {
            args.append(contentsOf: ["--fleet-file", fleetFilePath])
        }
        if !receiptDirectory.isEmpty {
            args.append(contentsOf: ["--receipts-dir", receiptDirectory])
        }
        args.append(contentsOf: ["--json", "--watch-parent"])
        _ = try await raw(args, timeout: .infinity, cancellable: true)
    }

    func frontDoorRun(port: Int, keySHA256: String) async throws {
        try await frontDoorRun(port: port, keySHA256: Optional(keySHA256), fleetFilePath: nil)
    }
}

/// One model route advertised by the front door at `/v1/models`.
struct FrontDoorRoute: Equatable, Sendable, Identifiable {
    let id: String
    let taskKinds: [String]

    init(id: String, taskKinds: [String] = []) {
        self.id = id
        self.taskKinds = taskKinds
    }

    var isTyped: Bool { !taskKinds.isEmpty }
    var isChat: Bool { taskKinds.isEmpty }
}

/// Two or more enabled fleet slots sharing the front door key advertise the same model name,
/// which causes the front door to omit the model from `/v1/models` and return `409 ambiguous_model`.
struct FrontDoorCollision: Equatable, Sendable, Identifiable {
    let modelName: String
    let ports: [Int]
    var id: String { modelName }

    var warningMessage: String {
        let portList = ports.map { ":\($0)" }.joined(separator: ", ")
        return "Model \"\(modelName)\" is served by multiple Workbench API endpoints (\(portList)). Requests will fail with 409 ambiguous_model until only one endpoint uses the Workbench API key for this model."
    }
}

/// The app-owned front door while it answers model listings (authenticated or open loopback).
struct FrontDoorListener: Equatable, Sendable {
    let port: Int
    let apiKeySHA256: String?
    let routes: [FrontDoorRoute]

    init(port: Int, apiKeySHA256: String? = nil, routes: [FrontDoorRoute]) {
        self.port = port
        self.apiKeySHA256 = apiKeySHA256
        self.routes = routes
    }

    init(port: Int, apiKeySHA256: String? = nil, models: [String]) {
        self.init(port: port, apiKeySHA256: apiKeySHA256, routes: models.map { FrontDoorRoute(id: $0) })
    }

    /// Chat-compatible model IDs (routes without typed `task_kinds`).
    var models: [String] { chatModels }
    var chatModels: [String] { routes.filter(\.isChat).map(\.id) }
    var typedRoutes: [FrontDoorRoute] { routes.filter(\.isTyped) }
    var allModelIDs: [String] { routes.map(\.id) }
    var apiBase: String { "http://127.0.0.1:\(port)/v1" }
}

/// Owns one `mlx-agent serve front-door` child on loopback. Routes and their lifecycle stay with each endpoint.
@MainActor
final class FrontDoorCoordinator: ObservableObject {
    typealias Run = @Sendable (_ port: Int, _ keySHA256: String) async throws -> Void
    typealias RunUnified = @Sendable (_ port: Int, _ keySHA256: String?, _ fleetFilePath: String?) async throws -> Void
    typealias Routes = @Sendable (_ port: Int, _ token: String) async throws -> [FrontDoorRoute]
    typealias RoutesUnified = @Sendable (_ port: Int, _ token: String?) async throws -> [FrontDoorRoute]
    typealias Models = @Sendable (_ port: Int, _ token: String) async throws -> [String]

    @Published private(set) var listening: FrontDoorListener?
    @Published private(set) var collisions: [FrontDoorCollision] = []
    @Published private(set) var error: String?
    @Published private var activeKeyFileProblem: String?
    @Published private var digestKeyFileProblem: String?
    @Published private(set) var busy = false
    var fleetFileURL: URL?
    private let token: @Sendable (String) async throws -> String
    private let keyFile: @Sendable (String) throws -> Void
    private let run: RunUnified
    private let fetchRoutes: RoutesUnified
    private let portInUse: @Sendable (Int) async -> Bool
    private let diagnostics: DiagnosticsLog
    private var session: Task<Void, Never>?
    private var endpointRefresh: Task<Void, Never>?
    private var generation = UUID()
    private var stopping = false

    init(api: WorkbenchAPI,
         token: @escaping @Sendable (String) async throws -> String = { hash in
             try await Task.detached(priority: .utility) { try EndpointCredentialStore.token(for: hash) }.value
         },
         keyFile: @escaping @Sendable (String) throws -> Void = { _ = try EndpointCredentialStore.materializePrivateKeyFile($0) },
         run: Run? = nil,
         routes: Routes? = nil,
         portInUse: @escaping @Sendable (Int) async -> Bool = FrontDoorCoordinator.livePortInUse,
         diagnostics: DiagnosticsLog = .shared) {
        self.token = token
        self.keyFile = keyFile
        if let run {
            self.run = { port, key, _ in
                try await run(port, key ?? "")
            }
        } else {
            self.run = { port, key, fleetFilePath in
                try await api.frontDoorRun(port: port, keySHA256: key, fleetFilePath: fleetFilePath)
            }
        }
        if let routes {
            self.fetchRoutes = { port, key in
                try await routes(port, key ?? "")
            }
        } else {
            self.fetchRoutes = FrontDoorCoordinator.liveRoutesUnified
        }
        self.portInUse = portInUse
        self.diagnostics = diagnostics
    }

    convenience init(api: WorkbenchAPI,
                     token: @escaping @Sendable (String) async throws -> String = { hash in
                         try await Task.detached(priority: .utility) { try EndpointCredentialStore.token(for: hash) }.value
                     },
                     keyFile: @escaping @Sendable (String) throws -> Void = { _ = try EndpointCredentialStore.materializePrivateKeyFile($0) },
                     run: Run? = nil,
                     models: @escaping Models,
                     portInUse: @escaping @Sendable (Int) async -> Bool = FrontDoorCoordinator.livePortInUse,
                     diagnostics: DiagnosticsLog = .shared) {
        self.init(api: api, token: token, keyFile: keyFile, run: run,
                  routes: { port, key in try await models(port, key).map { FrontDoorRoute(id: $0) } },
                  portInUse: portInUse, diagnostics: diagnostics)
    }

    var isRunning: Bool { session != nil }

    var keyFileProblem: String? {
        let problems = [activeKeyFileProblem, digestKeyFileProblem].compactMap { $0 }
        return problems.isEmpty ? nil : problems.joined(separator: "\n")
    }

    /// The front door as a client address: defaults to the first chat-capable model and exposes only chat-capable models.
    var endpoint: WireEndpoint? {
        guard session != nil, let listening, let firstChat = listening.chatModels.first else { return nil }
        return WireEndpoint(baseURL: listening.apiBase, modelName: firstChat, apiKeySHA256: listening.apiKeySHA256, models: listening.chatModels)
    }

    func updateCollisions(slots: [EndpointSlot], frontDoorKeySHA256: String?) {
        let updated = Self.detectCollisions(slots: slots, frontDoorKeySHA256: frontDoorKeySHA256)
        if collisions != updated { collisions = updated }
    }

    func startProtected(using endpoint: EndpointSupervisor) async {
        guard !busy, session == nil else { return }
        if endpoint.fleet.frontDoor == nil {
            do {
                try await endpoint.ensureWorkbenchKey()
            } catch {
                self.error = AppHost.render(error)
                return
            }
        }
        guard let settings = endpoint.fleet.frontDoor else {
            error = "The Workbench API key is unavailable."
            return
        }
        await start(settings)
    }

    func start(_ settings: FrontDoorSettings) async {
        await start(port: settings.port, apiKeySHA256: settings.apiKeySHA256, fleetFileURL: fleetFileURL)
    }

    func start(port: Int, apiKeySHA256: String? = nil, fleetFileURL: URL? = nil) async {
        guard !busy, session == nil else { return }
        busy = true; error = nil
        defer { busy = false }
        let effectiveFleetPath = (fleetFileURL ?? self.fleetFileURL)?.path
        guard !(await portInUse(port)) else {
            error = "Port \(port) is in use on 127.0.0.1. Choose another Workbench API port."; return
        }
        let key: String?
        if let apiKeySHA256, !apiKeySHA256.isEmpty {
            do { key = try await token(apiKeySHA256) }
            catch { self.error = "The Workbench API key is unavailable in Keychain."; return }
        } else {
            key = nil
        }
        if let key {
            do {
                try keyFile(key)
                digestKeyFileProblem = nil
            } catch {
                digestKeyFileProblem = keyFileFailure(error, path: Self.keyFilePath(for: key))
            }
        } else {
            digestKeyFileProblem = nil
        }
        let id = UUID(); generation = id
        session = Task { [weak self, run] in
            do {
                try await run(port, apiKeySHA256, effectiveFleetPath)
                guard let self, self.generation == id else { return }
                self.ended(nil)
            } catch {
                guard let self, self.generation == id else { return }
                self.ended(error)
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while session != nil, generation == id, ProcessInfo.processInfo.systemUptime < deadline {
            if let discovered = try? await fetchRoutes(port, key), session != nil, generation == id {
                listening = FrontDoorListener(port: port, apiKeySHA256: apiKeySHA256, routes: discovered); return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if session != nil, generation == id {
            await end()
            error = "The Workbench API did not answer on port \(port). Start it again."
        }
    }

    func syncActiveKeyFile(for digest: String?, write: (String) throws -> Void = {
        try EndpointCredentialStore.syncActiveAgentKeyFile(for: $0)
    }) {
        do {
            if let digest { try write(digest) }
            activeKeyFileProblem = nil
        } catch {
            activeKeyFileProblem = keyFileFailure(error, path: EndpointCredentialStore.activeAgentKeyFileURL.path)
        }
    }

    private func keyFileFailure(_ error: Error, path: String) -> String {
        diagnostics.record(.keys, "Could not write the Workbench API key file at \(path)", error: error)
        var reason = AppHost.render(error)
        while reason.hasSuffix(".") { reason.removeLast() }
        return "The Workbench API key file could not be written to \(path): \(reason). Clients that read the file cannot connect until it is written."
    }

    /// The file the default key writer targets: named by the key digest, beside the active key file.
    private static func keyFilePath(for key: String) -> String {
        EndpointCredentialStore.activeAgentKeyFileURL.deletingLastPathComponent()
            .appendingPathComponent("\(EndpointCredentialStore.digest(key)).key").path
    }

    /// Read the routed models again; endpoints join and leave as they start and stop.
    func refresh() async {
        guard !busy, session != nil, let current = listening else { return }
        busy = true; defer { busy = false }
        do {
            let resolvedToken: String?
            if let digest = current.apiKeySHA256, !digest.isEmpty {
                resolvedToken = try await token(digest)
            } else {
                resolvedToken = nil
            }
            let discovered = try await fetchRoutes(current.port, resolvedToken)
            if session != nil, listening == current { listening = FrontDoorListener(port: current.port, apiKeySHA256: current.apiKeySHA256, routes: discovered) }
            error = nil
        } catch { self.error = "The Workbench API model list is unavailable: \(AppHost.render(error))" }
    }

    func refreshAfterEndpointChange() {
        endpointRefresh?.cancel()
        guard listening != nil else { return }
        let id = generation
        endpointRefresh = Task { [weak self] in
            // A model-list read can start discovery and still return cached routes.
            // Give the engine's five-second cache and twelve-second discovery wait time to elapse.
            let delays: [Duration] = [.zero, .milliseconds(5_100), .seconds(1), .seconds(12)]
            for delay in delays {
                if delay != .zero {
                    do { try await Task.sleep(for: delay) }
                    catch { return }
                }
                guard !Task.isCancelled, let self, self.generation == id else { return }
                await self.refresh()
            }
        }
    }

    func stop() async {
        guard !busy, session != nil else { return }
        busy = true; defer { busy = false }
        await end()
        error = nil
    }

    /// Restarts a running Workbench API on `settings`. True when it is not running, or is listening with the new key
    /// digest; false when an operation stays in flight or the restart did not come back on that digest.
    func restart(_ settings: FrontDoorSettings) async -> Bool {
        for _ in 0..<60 where busy { try? await Task.sleep(for: .milliseconds(250)) }
        guard !busy else { return false }
        guard session != nil else { return true }
        await stop()
        await start(settings)
        return session != nil && listening?.apiKeySHA256 == settings.apiKeySHA256
    }

    private func end() async {
        let running = session
        endpointRefresh?.cancel(); endpointRefresh = nil
        stopping = true; generation = UUID(); session = nil; listening = nil
        running?.cancel()
        await running?.value
        stopping = false
    }

    private func ended(_ failure: Error?) {
        endpointRefresh?.cancel(); endpointRefresh = nil
        session = nil; listening = nil
        guard !stopping else { return }
        if let failure, !(failure is CancellationError) {
            let bridge = failure as? BridgeError
            error = bridge?.errorDescription ?? AppHost.render(failure)
        } else {
            error = "The Workbench API stopped. Start it again."
        }
    }

    /// Mirrors `mlx_agent.jit_serve.public_model_name` so collision checks match backend route table keys.
    nonisolated static func publicModelName(for localPath: String) -> String {
        let trimmed = localPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let url = URL(fileURLWithPath: trimmed).standardized
        let parent = url.deletingLastPathComponent()
        let grandParent = parent.deletingLastPathComponent()
        if parent.lastPathComponent == "snapshots",
           grandParent.lastPathComponent.hasPrefix("models--") {
            let suffix = String(grandParent.lastPathComponent.dropFirst("models--".count))
            return suffix.replacingOccurrences(of: "--", with: "/")
        }
        return url.lastPathComponent
    }

    /// Detects duplicate public model names among enabled fleet slots sharing the front door key digest.
    nonisolated static func detectCollisions(slots: [EndpointSlot], frontDoorKeySHA256: String?) -> [FrontDoorCollision] {
        guard let digest = frontDoorKeySHA256, !digest.isEmpty else { return [] }
        var portsByModel: [String: [Int]] = [:]
        for slot in slots where slot.enabled && slot.apiKeySHA256 == digest {
            let name = publicModelName(for: slot.modelPath)
            guard !name.isEmpty else { continue }
            portsByModel[name, default: []].append(slot.port)
        }
        return portsByModel.compactMap { modelName, ports in
            guard ports.count > 1 else { return nil }
            return FrontDoorCollision(modelName: modelName, ports: ports.sorted())
        }
        .sorted { $0.modelName < $1.modelName }
    }

    nonisolated static func parseRoutes(from data: Data) throws -> [FrontDoorRoute] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["data"] as? [[String: Any]] else { throw HostHTTPError.invalidResponse }
        return rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            let rawKinds = row["task_kinds"] as? [Any] ?? []
            let taskKinds = rawKinds.compactMap { ($0 as? String).flatMap { $0.isEmpty ? nil : $0 } }
            return FrontDoorRoute(id: id, taskKinds: taskKinds)
        }
    }

    nonisolated static let liveRoutesUnified: RoutesUnified = { port, token in
        let host = ModelHost(name: "Workbench API", provider: .openAICompatible, baseURL: "http://127.0.0.1:\(port)")
        let data = try await HostHTTPClient().request(host: host, path: "v1/models", token: token, maximumBytes: 1_048_576, timeout: 5)
        return try parseRoutes(from: data)
    }

    nonisolated static let liveRoutes: Routes = { port, token in
        try await liveRoutesUnified(port, token.isEmpty ? nil : token)
    }

    nonisolated static let liveModels: Models = { port, token in
        try await liveRoutes(port, token).filter(\.isChat).map(\.id)
    }

    nonisolated static let livePortInUse: @Sendable (Int) async -> Bool = { port in
        let host = ModelHost(name: "Workbench API", provider: .openAICompatible, baseURL: "http://127.0.0.1:\(port)")
        do { _ = try await HostHTTPClient().request(host: host, path: "health", maximumBytes: 4_096, timeout: 2); return true }
        catch HostHTTPError.requestFailed, HostHTTPError.notListening { return false }
        catch { return true }
    }
}
