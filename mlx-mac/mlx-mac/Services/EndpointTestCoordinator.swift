import Foundation

struct EndpointTestPresentation: Identifiable {
    let id = UUID()
    let server: ServerInfo
    var draft: String? = nil
}

struct EndpointTestClient: Sendable {
    var servers: @Sendable (ServerInfo) async throws -> [ServerInfo]
    var ask: @Sendable (ServerInfo, String, Int) async throws -> ProbeSample

    static func live(api: WorkbenchAPI,
                     credential: @escaping @Sendable (String) throws -> String = EndpointCredentialStore.token) -> Self {
        Self(servers: { server in
            if let directory = server.receiptsDirectory {
                return try await api.serveStatus(receiptsDirectory: directory, timeout: 8, useWorker: false)
            }
            return try await api.serveStatus(timeout: 8)
        }, ask: { server, prompt, limit in
            guard EndpointTestCoordinator.supports(server), let port = server.port,
                  let url = URL(string: "http://127.0.0.1:\(port)") else { throw EndpointTestError.changed }
            let session = HostHTTPClient.session()
            defer { session.invalidateAndCancel() }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await OpenAIEndpointProber(session: session, requestTimeout: 120,
                    bearerToken: try server.apiKeySHA256.map(credential),
                    maximumResponseBytes: 1_048_576, maximumLineBytes: 65_536)
                    .chat(baseURL: url, model: server.modelIdentity, prompt: prompt, maxTokens: limit)
            } onCancel: {
                session.invalidateAndCancel()
            }
        })
    }
}

private enum EndpointTestError: LocalizedError {
    case changed, occupied
    var errorDescription: String? {
        switch self {
        case .changed: "The endpoint changed or is unavailable. Close this window and choose Try a prompt from Serving again."
        case .occupied: "Wait for model operations to finish and refresh serving status before sending a prompt."
        }
    }
}

/// Numeric evidence copied only after the selected serving process is rechecked.
struct EndpointTestMetrics: Equatable {
    let durationSeconds: Double?
    let inputTokens: Int?
    let outputTokens: Int?
    let outputTokensEstimated: Bool
    let firstTokenSeconds: Double?
    let prefillRate: Double?
    let prefillRateEstimated: Bool
    let decodeRate: Double?

    init(sample: ProbeSample) {
        let duration = Self.nonnegative(sample.durationSeconds)
        self.durationSeconds = duration
        let reportedInput = sample.promptTokens.flatMap { $0 >= 0 ? $0 : nil }
        inputTokens = reportedInput
        outputTokens = sample.completionTokens.flatMap { $0 >= 0 ? $0 : nil }
        outputTokensEstimated = outputTokens != nil && sample.metricsEstimated
        firstTokenSeconds = Self.nonnegative(sample.timeToFirstTokenSeconds).flatMap { first in
            duration.flatMap { first <= $0 ? first : nil }
        }
        let measuredPrefill = sample.promptProcessing.flatMap { evidence in
            evidence.promptTokens == reportedInput ? evidence.tokensPerSecond : nil
        }
        let estimatedPrefill = firstTokenSeconds == nil ? nil : Self.nonnegative(sample.prefillTokensPerSecond)
        prefillRate = measuredPrefill ?? estimatedPrefill
        prefillRateEstimated = measuredPrefill == nil && estimatedPrefill != nil
        decodeRate = firstTokenSeconds == nil ? nil : Self.nonnegative(sample.decodeTokensPerSecond)
    }

    private static func nonnegative(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }
}

/// Activity retains request identity and timings without the prompt, answer, reasoning or raw errors.
struct EndpointTestActivity: Identifiable, Equatable {
    enum State: Equatable {
        case checkingEndpoint, waitingForAnswer, checkingResponse, cancelling
        case completed(String), endpointChanged, failed, stoppedWaiting, cancelledBeforeSend

        var isActive: Bool {
            switch self {
            case .checkingEndpoint, .waitingForAnswer, .checkingResponse, .cancelling: true
            default: false
            }
        }
    }

    let id = UUID()
    let model: String
    let port: Int
    let startedAt: Date
    var endedAt: Date?
    var state: State = .checkingEndpoint
    var metrics: EndpointTestMetrics?
}

/// One transient prompt against an explicitly selected running process. No server lifecycle or disk writes.
@MainActor
final class EndpointTestCoordinator: ObservableObject {
    @Published private(set) var isSending = false
    @Published private(set) var activeServer: ServerInfo?
    @Published private(set) var sample: ProbeSample?
    @Published private(set) var error: String?
    @Published private(set) var presentationID: UUID?
    @Published private(set) var activeActivity: EndpointTestActivity?
    @Published private(set) var recentActivity: [EndpointTestActivity] = []
    @Published private var detached: (id: UUID, server: ServerInfo, draft: String)?
    var detachedActivityID: UUID? { detached?.id }
    var canUseServer: (ServerInfo) -> Bool = { _ in true }
    private static let recentActivityLimit = 8
    private let client: EndpointTestClient
    private var task: Task<Void, Never>?
    private var discardResult = false
    private var presentationActivityID: UUID?
    private var presentationServer: ServerInfo?

    init(client: EndpointTestClient) { self.client = client }
    deinit { task?.cancel() }

    nonisolated static func supports(_ server: ServerInfo) -> Bool {
        server.supportsChatCompletions && server.state?.lowercased() == "running" && (server.pid ?? 0) > 0
            && (1...65535).contains(server.port ?? 0)
            && !server.modelIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated static func promptError(_ prompt: String) -> String? {
        let value = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return "Enter a prompt." }
        return value.count > 4000 ? "Keep the prompt to 4,000 characters or fewer." : nil
    }

    nonisolated static func outcome(_ sample: ProbeSample) -> String {
        if sample.finishReason == "length" { return "Token limit reached" }
        if sample.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "No answer text returned" }
        return sample.finishReason == "stop" ? "Answer returned" : "Completion not confirmed"
    }

    /// Synchronous ownership prevents dismissal between a Send click and task creation.
    @discardableResult
    func send(to server: ServerInfo, prompt: String, presentationID: UUID? = nil) -> Task<Void, Never>? {
        guard self.presentationID == presentationID, !isSending, detached == nil,
              presentationServer == nil || presentationServer == server else { return nil }
        reset(presentationID: presentationID)
        if let reason = Self.promptError(prompt) { error = reason; return nil }
        guard Self.supports(server), let port = server.port else { error = EndpointTestError.changed.localizedDescription; return nil }
        guard canUseServer(server) else { error = EndpointTestError.occupied.localizedDescription; return nil }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        isSending = true
        activeServer = server
        let activity = EndpointTestActivity(model: server.modelIdentity, port: port, startedAt: Date())
        activeActivity = activity
        presentationActivityID = activity.id
        task = Task { [weak self] in
            guard let self else { return }
            await self.perform(server: server, prompt: text)
        }
        return task
    }

    private func perform(server: ServerInfo, prompt: String) async {
        var didBeginRequest = false
        defer { isSending = false; activeServer = nil; task = nil }
        do {
            try Task.checkCancellation()
            try await checkIdentity(server)
            guard canUseServer(server) else { throw EndpointTestError.occupied }
            activeActivity?.state = .waitingForAnswer
            didBeginRequest = true
            let result = try await client.ask(server, prompt, 256)
            try Task.checkCancellation()
            activeActivity?.state = .checkingResponse
            try await checkIdentity(server)
            if !discardResult { sample = result }
            settleActivity(.completed(Self.outcome(result)), metrics: EndpointTestMetrics(sample: result))
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                settleActivity(didBeginRequest ? .stoppedWaiting : .cancelledBeforeSend)
                if !discardResult {
                    self.error = didBeginRequest ? "Stopped waiting. The server may still be finishing the request."
                        : "Cancelled before sending the request."
                }
            } else {
                if case EndpointTestError.changed = error { settleActivity(.endpointChanged) }
                else { settleActivity(.failed) }
                if !discardResult { self.error = error.localizedDescription }
            }
        }
    }

    private func settleActivity(_ state: EndpointTestActivity.State, metrics: EndpointTestMetrics? = nil) {
        guard var activity = activeActivity else { return }
        activity.state = state
        activity.endedAt = Date()
        activity.metrics = metrics
        recentActivity = [activity] + recentActivity.prefix(Self.recentActivityLimit - 1)
        activeActivity = nil
    }

    private func checkIdentity(_ expected: ServerInfo) async throws {
        let servers = try await client.servers(expected)
        try Task.checkCancellation()
        let candidates = servers.filter { $0.port == expected.port }
        guard candidates.count == 1, let current = candidates.first,
              Self.supports(current), expected.sameProcess(as: current) else {
            throw EndpointTestError.changed
        }
    }

    func cancel(presentationID: UUID? = nil) {
        guard self.presentationID == presentationID, detached == nil, let id = activeActivity?.id else { return }
        cancelActivity(id: id)
    }

    func cancelActivity(id: UUID) {
        guard activeActivity?.id == id, activeActivity?.state != .cancelling else { return }
        activeActivity?.state = .cancelling
        task?.cancel()
    }

    func activityID(presentationID: UUID) -> UUID? {
        self.presentationID == presentationID ? presentationActivityID : nil
    }

    /// The Activity row takes over observation. Keep one resumable draft and its response in memory.
    func revealActivity(presentationID: UUID, draft: String) -> UUID? {
        guard let id = activityID(presentationID: presentationID), let presentationServer else { return nil }
        detached = (id, presentationServer, draft)
        releasePresentation()
        return id
    }

    func reopenActivity(id: UUID) -> EndpointTestPresentation? {
        guard presentationID == nil, let detached, detached.id == id else { return nil }
        let presentation = EndpointTestPresentation(server: detached.server, draft: detached.draft)
        presentationID = presentation.id
        presentationServer = presentation.server
        presentationActivityID = id
        self.detached = nil
        return presentation
    }

    func open(_ server: ServerInfo) -> EndpointTestPresentation? {
        guard presentationID == nil, !isSending, Self.supports(server) else { return nil }
        detached = nil
        reset()
        let presentation = EndpointTestPresentation(server: server)
        presentationID = presentation.id
        presentationServer = server
        return presentation
    }

    func close(presentationID: UUID? = nil) {
        guard self.presentationID == presentationID, detached == nil else { return }
        cancel(presentationID: presentationID)
        releasePresentation()
        discardResult = true
        sample = nil
        error = nil
    }

    private func releasePresentation() {
        presentationID = nil
        presentationServer = nil
        presentationActivityID = nil
    }

    func reset(presentationID: UUID? = nil) {
        guard self.presentationID == presentationID, !isSending, detached == nil else { return }
        presentationActivityID = nil
        discardResult = false
        sample = nil
        error = nil
    }
}
