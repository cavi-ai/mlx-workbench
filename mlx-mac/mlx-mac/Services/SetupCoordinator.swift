import Foundation

/// A summary of existing probes, independent of whether the assistant was reviewed.
struct SetupReadiness: Equatable {
    let agentReady: Bool
    let convertReady: Bool
    let serveReady: Bool

    var isReady: Bool { agentReady && convertReady && serveReady }
    var needsEngine: Bool { !agentReady }
    var needsRuntime: Bool { !convertReady || !serveReady }
    var title: String { isReady ? "Base checks passed" : "Setup needs attention" }
    var finishTitle: String { isReady ? "Scan my library" : "Finish for now" }
    var summary: String {
        isReady
            ? "The engine and base tools passed their checks. Scan the library to review model-specific readiness."
            : "Some base prerequisites still need attention. You can finish this review now and return through Health."
    }
    var runtimeMessage: String {
        switch (convertReady, serveReady) {
        case (true, true): return "Conversion and base serving tools passed their checks."
        case (false, true): return "Conversion tools need setup; base serving tools passed their checks."
        case (true, false): return "Base serving tools need setup; conversion tools passed their checks."
        case (false, false): return "Conversion and base serving tools need setup."
        }
    }
}

// MARK: - SetupCoordinator
//
// First-launch setup assistant state: a short ordered walk through the
// prerequisites the app already probes (agent, Python runtime, model roots),
// persisted once completed so it never nags again. Re-openable from Health.
// Read-only over AppHost's probes; the one mutation it drives (guided
// install) goes through the existing RuntimeInstaller.

@MainActor
final class SetupCoordinator: ObservableObject {
    enum Step: Int, CaseIterable, Identifiable {
        case agent, runtime, roots, done

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .agent: return "Connect mlx-agent"
            case .runtime: return "Python runtime"
            case .roots: return "Choose model roots"
            case .done: return "Review setup"
            }
        }

        var progressLabel: String { "Step \(rawValue + 1) of \(Self.allCases.count)" }
    }

    /// Persistence key for "the assistant has been completed once".
    static let completionKey = "mlx-workbench.setupCompleted.v1"

    @Published private(set) var step: Step = .agent
    @Published var isPresented: Bool

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isPresented = !defaults.bool(forKey: Self.completionKey)
    }

    enum RootSave: Equatable {
        case idle, saving([String]), saved([String]), failed([String], String)
    }

    @Published private(set) var roots: RootSave = .idle
    var saving: Bool { if case .saving = roots { return true }; return false }
    var needsRetry: Bool { if case .failed = roots { return true }; return false }

    func chooseRoots(_ selection: [String], save: @MainActor ([String]) async throws -> [String]) async {
        guard step == .roots, !saving, !selection.isEmpty else { return }
        roots = .saving(selection)
        do {
            let stored = try await save(selection)
            guard stored == selection else {
                roots = .failed(selection, "The saved folders changed. Review them before continuing.")
                return
            }
            roots = .saved(stored)
        } catch {
            roots = .failed(selection, error.localizedDescription)
        }
    }

    func skipFolders() {
        guard step == .roots, needsRetry else { return }
        roots = .idle
        advance()
    }

    var isFirst: Bool { step == .agent }
    var isLast: Bool { step == .done }

    func advance() {
        guard !saving, !needsRetry else { return }
        guard let next = Step(rawValue: step.rawValue + 1) else { return }
        step = next
    }

    func retreat() {
        guard !saving else { return }
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        step = previous
    }

    /// Record that the assistant was reviewed; readiness remains owned by live probes.
    func finish() {
        guard !saving, !needsRetry else { return }
        defaults.set(true, forKey: Self.completionKey)
        isPresented = false
    }

    /// Dismiss without completing; the assistant returns next launch.
    func dismiss() {
        guard !saving else { return }
        isPresented = false
    }

    func revisit(_ earlier: Step) {
        guard !saving else { return }
        guard earlier.rawValue < step.rawValue else { return }
        step = earlier
    }

    /// Re-open from Health ("Run setup assistant again").
    func presentAgain() {
        guard !saving else { return }
        roots = .idle
        step = .agent
        isPresented = true
    }
}

/// One suggestion from the committed scan. Never infer an endpoint from a port alone.
struct SetupNextStep: Equatable {
    enum Action: Equatable { case pending, retry, partial, sources, use, check, repair, inspect }
    let action: Action
    var path: String? = nil
    var server: ServerInfo? = nil

    static func select(scanning: Bool, failed: Bool, partial: Bool, models: [LibraryModel]?,
                       slots: [EndpointSlot], servers: [ServerInfo],
                       status: (LibraryModel) -> VerificationStatus) -> Self {
        if scanning { return Self(action: .pending) }
        if failed { return Self(action: .retry) }
        guard let models else { return Self(action: .pending) }
        if partial { return Self(action: .partial) }
        guard !models.isEmpty else { return Self(action: .sources) }
        for slot in slots where slot.enabled {
            guard let model = models.first(where: { $0.item.path == slot.modelPath }) else { continue }
            let current = servers.filter { $0.port == slot.port && $0.state == "running" }
            guard current.count == 1, let server = current.first,
                  UseChatClient.matches(server, modelPath: slot.modelPath) else { continue }
            let mode: UseMode = server.runtime == "tasks" ? .tasks : .chat
            guard UseMode.modes(for: model).contains(mode),
                  mode == .chat ? UseChatClient.supports(server) : (try? ServedTaskOrigin(server: server)) != nil
            else { continue }
            return Self(action: .use, path: slot.modelPath, server: server)
        }
        for model in models where !UseMode.modes(for: model).isEmpty {
            switch status(model) {
            case .unverified, .stale: return Self(action: .check, path: model.item.path)
            case .verified: return Self(action: .use, path: model.item.path)
            default: continue
            }
        }
        if let model = models.first(where: { $0.readiness == .needsRuntime }) {
            return Self(action: .repair, path: model.item.path)
        }
        return Self(action: .inspect, path: models.first?.item.path)
    }
}

enum SetupPurpose: String, CaseIterable {
    case use = "Use a model"
    case convert = "Convert files"
    case both = "Both"
}

enum SetupRequirements: Equatable {
    case checking, engine, reusable, incomplete(String)
    static func resolve(_ status: SetupReadiness, purpose: SetupPurpose, checking: Bool) -> Self {
        guard status.agentReady else { return .engine }
        guard !checking else { return .checking }
        let convert = purpose != .use && !status.convertReady
        let serve = purpose != .convert && !status.serveReady
        if convert && serve { return .incomplete("Conversion and serving tools need attention.") }
        if convert { return .incomplete("Conversion tools need attention.") }
        if serve { return .incomplete("Serving tools need attention.") }
        return .reusable
    }
}
