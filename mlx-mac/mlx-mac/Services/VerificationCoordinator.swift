import Foundation

// MARK: - VerificationCoordinator
//
// Owns the Conversion Quality Gate. When the model workflow confirms a fresh
// MLX output via rescan, the coordinator serves it on an ephemeral loopback
// port, runs the canary suite, persists a VerificationReport, and resolves
// the workflow record (verified / verificationFailed / completed-unverified).
// Reports vouch for exact bytes: a signature match is required for the
// "verified" status to hold.

@MainActor
protocol ConversionCompletionVerifying: AnyObject {
    func beginVerification(recordID: UUID, modelPath: String, signature: String?)
}

@MainActor
final class VerificationCoordinator: ObservableObject {
    @Published private(set) var reports: [VerificationReport] = [] {
        didSet { rebuildReportIndex() }
    }
    private var reportsByCanonicalPath: [String: VerificationReport] = [:]
    @Published private(set) var activeModelPath: String?
    @Published private(set) var queuedModelPaths: [String] = []
    @Published private(set) var progressMessage: String?
    @Published private(set) var lastError: String?
    /// The canonical model path whose verification produced `lastError`.
    @Published private(set) var lastErrorModelPath: String?
    /// Most recent verification run error keyed by canonical model path, until cleared by rerun, pass, or user dismiss.
    @Published private(set) var errorsByCanonicalPath: [String: String] = [:]
    @Published private(set) var persistenceError: String?
    @Published private(set) var isLoadingHistory = false

    private let probe: ServeProbe
    private let store: VerificationStore
    private let now: () -> Date
    private let historyQueue = DispatchQueue(label: "verification-history", qos: .utility)
    private var historyLoadTask: Task<Void, Never>?
    private var hasLoadedHistory = false
    private var queuedTargets: [(path: String, signature: String?, runtime: String?)] = []
    private var activeTask: Task<Void, Never>?
    private var activeRunID: UUID?

    static func supportsVerification(for taskType: ModelTaskType?) -> Bool {
        switch taskType {
        case nil, .textLLM, .visionLanguage, .speechToText, .classification, .imageGeneration:
            return true
        case .embedding, .textToSpeech, .musicGeneration, .sourceSeparation, .imageSegmentation, .videoGeneration, .meshGeneration, .visionProjector, .speculativeDraft, .other:
            return false
        }
    }

    static func unsupportedReason(for taskType: ModelTaskType?) -> String? {
        guard let taskType, !supportsVerification(for: taskType) else { return nil }
        return "Automated verification is not available for \(taskType.title.lowercased()) models yet."
    }

    /// Resolution callback into the model workflow. Set by `attach(to:)`.
    var onResolution: ((UUID, VerificationResolution) async -> Void)?
    /// Called after every completed probe run — stamps usage evidence for the
    /// Disk Pressure Advisor.
    var onReport: ((VerificationReport) -> Void)?
    /// Environment fingerprint provider (spec 08): recorded on every report
    /// so macOS/MLX drift can mark old evidence stale. Default: none.
    var environmentFingerprint: () -> String? = { nil }
    /// The library's model type for a path; speech-to-text and classification models take their own canary.
    var taskType: (String) -> ModelTaskType? = { _ in nil }
    /// Speech canary dependencies; without them speech models are reported unverifiable.
    var speech: SpeechCanaryRunner?
    /// Answers the decision canary (model path, request file); without it classification models are unverifiable.
    var decide: (@Sendable (String, URL) async throws -> DecisionResult)?
    /// Renders the image canary (model path, output PNG, request); without it image models are unverifiable.
    var render: (@Sendable (String, URL, ImageRequest) async throws -> GenerationResult)?
    /// Optional probe used for vision-language models so templates requiring reasoning aren't forced into `--thinking off`.
    var visionProbe: ServeProbe?
    /// Sends the agent canary's requests; without it text models get no agent-readiness evidence.
    var agent: (any AgentEndpointProbing)?
    /// Optional per-model preferred runtime (for example `"splash"` or `"strata"` when configured on an endpoint).
    var preferredRuntime: (String) -> String? = { _ in nil }
    /// Optional runtime-specific probe factory used when an explicit or preferred runtime is set.
    var runtimeProbe: ((String) -> ServeProbe)?
    /// Notified whenever a server-backed verification finishes, fails, or cancels so server lists reconcile immediately.
    var onServerLifecycleChanged: (@MainActor () async -> Void)?

    init(probe: ServeProbe, store: VerificationStore, now: @escaping () -> Date = Date.init) {
        self.probe = probe
        self.store = store
        self.now = now
        loadHistory()
    }

    private func loadHistory() {
        guard historyLoadTask == nil else { return }
        isLoadingHistory = true
        let store = store, queue = historyQueue
        historyLoadTask = Task { [weak self] in
            let result = await WorkbenchIO.perform(on: queue) { Result { try store.load().sorted { $0.finishedAt > $1.finishedAt } } }
            guard let self else { return }
            defer { self.isLoadingHistory = false; self.historyLoadTask = nil }
            do {
                self.reports = try result.get()
                self.hasLoadedHistory = true; self.persistenceError = nil
            } catch {
                self.persistenceError = "Saved verification reports are unavailable: \(AppHost.render(error))"
            }
        }
    }

    func waitForHistory() async {
        if !hasLoadedHistory, historyLoadTask == nil { loadHistory() }
        await historyLoadTask?.value
    }

    /// Link this coordinator to the model workflow so completed conversions
    /// route through verification and outcomes resolve the workflow record.
    func attach(to workflow: ModelWorkflowCoordinator) {
        workflow.completionVerifier = self
        onResolution = { [weak workflow] recordID, resolution in
            await workflow?.resolveVerification(recordID: recordID, resolution: resolution)
        }
    }

    /// Unlink (Settings toggle off). In-flight verification still completes
    /// and persists its report; the workflow record resolves to completed.
    func detach(from workflow: ModelWorkflowCoordinator) {
        if workflow.completionVerifier === self {
            workflow.completionVerifier = nil
        }
        onResolution = nil
    }

    /// Manual re-verification for any model (no workflow record attached).
    func verifyNow(modelPath: String, signature: String?, runtime: String? = nil) {
        guard activeModelPath == nil else {
            lastError = "Another verification is already in progress."
            lastErrorModelPath = canonical(modelPath)
            return
        }
        run(modelPath: modelPath, signature: signature, recordID: nil, explicitRuntime: runtime)
    }

    func isQueued(_ modelPath: String) -> Bool {
        queuedModelPaths.contains(canonical(modelPath))
    }

    /// Runs immediately when idle, otherwise appends to the sequential verification queue without duplicating.
    func enqueue(modelPath: String, signature: String?, runtime: String? = nil) {
        let target = canonical(modelPath)
        guard activeModelPath != target, !queuedModelPaths.contains(target) else { return }
        if activeModelPath == nil {
            run(modelPath: modelPath, signature: signature, recordID: nil, explicitRuntime: runtime)
        } else {
            queuedTargets.append((path: modelPath, signature: signature, runtime: runtime))
            queuedModelPaths = queuedTargets.map { canonical($0.path) }
        }
    }

    func verifyBatch(_ targets: [(path: String, signature: String?)]) {
        for target in targets {
            enqueue(modelPath: target.path, signature: target.signature)
        }
    }

    func removeFromQueue(modelPath: String) {
        let target = canonical(modelPath)
        queuedTargets.removeAll { canonical($0.path) == target }
        queuedModelPaths = queuedTargets.map { canonical($0.path) }
    }

    func cancelVerification() {
        queuedTargets.removeAll()
        queuedModelPaths = []
        guard let activeTask else { return }
        activeTask.cancel()
        progressMessage = "Cancelling verification."
    }

    func dismissError(for path: String? = nil) {
        if let path {
            let key = canonical(path)
            errorsByCanonicalPath.removeValue(forKey: key)
            if lastErrorModelPath == key {
                lastError = nil
                lastErrorModelPath = nil
            }
        } else {
            lastError = nil
            lastErrorModelPath = nil
            errorsByCanonicalPath.removeAll()
        }
    }

    func status(for path: String, signature: String?) -> VerificationStatus {
        if let activeModelPath, activeModelPath == canonical(path) { return .inProgress }
        guard let report = latestReport(for: path) else { return .unverified }
        if let signature, let reportSignature = report.modelSignature, signature != reportSignature {
            return .stale(report)
        }
        switch report.outcome {
        case .passed: return .verified(report)
        case .failed, .error: return .failed(report)
        case .keptDespiteFailure: return .keptAnyway(report)
        }
    }

    /// Explicit user override: keep a model whose verification failed.
    /// Resolves the linked workflow record back to plain `.completed`.
    func keepAnyway(recordID: UUID) async {
        await waitForHistory()
        guard activeModelPath == nil, hasLoadedHistory, let report = reports.first(where: {
            $0.workflowRecordID == recordID && $0.outcome != .passed && $0.outcome != .keptDespiteFailure
        }) else { return }
        var updated = report
        updated.outcome = .keptDespiteFailure
        let key = canonical(report.modelPath)
        activeModelPath = key
        progressMessage = "Saving verification override."
        defer { activeModelPath = nil; progressMessage = nil; drainQueue() }
        do {
            try await persist(updated)
            errorsByCanonicalPath.removeValue(forKey: key)
            if lastErrorModelPath == key {
                lastError = nil
                lastErrorModelPath = nil
            }
            await onResolution?(recordID, .keptAnyway)
        } catch {
            let rendered = AppHost.render(error)
            errorsByCanonicalPath[key] = rendered
            lastError = rendered
            lastErrorModelPath = key
        }
    }

    /// Explicit user override by model path for manual verifications without a workflow record.
    func keepAnyway(modelPath: String, signature: String?) async {
        await waitForHistory()
        let key = canonical(modelPath)
        guard activeModelPath == nil, hasLoadedHistory,
              let report = latestReport(for: key),
              report.outcome != .passed && report.outcome != .keptDespiteFailure,
              signature == nil || report.modelSignature == nil || report.modelSignature == signature else { return }
        if let recordID = report.workflowRecordID {
            await keepAnyway(recordID: recordID)
            return
        }
        var updated = report
        updated.outcome = .keptDespiteFailure
        activeModelPath = key
        progressMessage = "Saving verification override."
        defer { activeModelPath = nil; progressMessage = nil; drainQueue() }
        do {
            try await persist(updated)
            errorsByCanonicalPath.removeValue(forKey: key)
            if lastErrorModelPath == key {
                lastError = nil
                lastErrorModelPath = nil
            }
        } catch {
            let rendered = AppHost.render(error)
            errorsByCanonicalPath[key] = rendered
            lastError = rendered
            lastErrorModelPath = key
        }
    }

    /// Why the latest verification of this model could not produce a verdict, if it could not.
    func runError(for path: String) -> String? {
        let key = canonical(path)
        if let mapped = errorsByCanonicalPath[key] { return mapped }
        guard let lastErrorModelPath else { return nil }
        return lastErrorModelPath == key ? lastError : nil
    }

    func latestReport(for path: String) -> VerificationReport? {
        guard !reportsByCanonicalPath.isEmpty else { return nil }
        return reportsByCanonicalPath[canonical(path)]
    }

    private func rebuildReportIndex() {
        var indexed: [String: VerificationReport] = [:]
        indexed.reserveCapacity(reports.count)
        for report in reports {
            let key = canonical(report.modelPath)
            if let existing = indexed[key] {
                if report.finishedAt > existing.finishedAt {
                    indexed[key] = report
                }
            } else {
                indexed[key] = report
            }
        }
        reportsByCanonicalPath = indexed
    }

    private func canonical(_ path: String) -> String {
        if path.hasPrefix("/") || path.hasPrefix("~") {
            return HFRepoID.serveIdentity(for: path)
        }
        return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    private func persist(_ report: VerificationReport) async throws {
        let store = store
        do {
            try await WorkbenchIO.perform(on: historyQueue) { Result { try store.upsert(report) } }.get()
        } catch {
            let message = "Verification report could not be saved: \(AppHost.render(error))"
            persistenceError = message
            throw WorkflowEvidenceError.invalid(message)
        }
        if let index = reports.firstIndex(where: { $0.id == report.id }) {
            reports[index] = report
        } else {
            reports.insert(report, at: 0)
        }
        persistenceError = nil
    }
}

extension VerificationCoordinator: ConversionCompletionVerifying {
    func beginVerification(recordID: UUID, modelPath: String, signature: String?) {
        guard activeModelPath == nil else {
            Task { await onResolution?(recordID, .unavailable(reason: "Another verification is already in progress.")) }
            return
        }
        run(modelPath: modelPath, signature: signature, recordID: recordID)
    }

    private func run(modelPath: String, signature: String?, recordID: UUID?, explicitRuntime: String? = nil) {
        let target = canonical(modelPath)
        let kind = taskType(modelPath)
        let speech = self.speech
        let decide = self.decide
        let render = self.render
        let resolvedRuntime = explicitRuntime ?? preferredRuntime(modelPath)
        let selectedProbe: ServeProbe = {
            if let rt = resolvedRuntime, rt != "auto", let custom = runtimeProbe?(rt) {
                return custom
            }
            return kind == .visionLanguage ? (visionProbe ?? probe) : probe
        }()
        let agent = kind == .textLLM ? self.agent : nil
        let runID = UUID()
        activeRunID = runID
        activeModelPath = target
        switch kind {
        case .speechToText: progressMessage = "Transcribing a spoken canary sentence."
        case .classification: progressMessage = "Routing a canary support ticket."
        case .imageGeneration: progressMessage = "Rendering a canary image."
        default:
            progressMessage = resolvedRuntime == "splash"
                ? "Starting Splash verification server."
                : "Starting verification server."
        }
        errorsByCanonicalPath.removeValue(forKey: target)
        if lastErrorModelPath == target {
            lastError = nil
            lastErrorModelPath = nil
        }

        let usesProbeServer = (kind == nil || kind == .textLLM || kind == .visionLanguage)
        activeTask = Task { [now] in
            defer {
                if usesProbeServer {
                    Task { @MainActor [weak self] in
                        await self?.onServerLifecycleChanged?()
                    }
                }
                if self.activeRunID == runID {
                    activeTask = nil
                    activeModelPath = nil
                    progressMessage = nil
                    activeRunID = nil
                    drainQueue()
                }
            }
            let startedAt = now()
            do {
                try Task.checkCancellation()
                guard Self.supportsVerification(for: kind) else {
                    throw WorkflowEvidenceError.invalid(Self.unsupportedReason(for: kind) ?? "Automated verification is not available for this model type.")
                }
                await waitForHistory()
                try Task.checkCancellation()
                guard hasLoadedHistory else {
                    throw WorkflowEvidenceError.invalid(persistenceError ?? "Saved verification reports are unavailable.")
                }
                try Task.checkCancellation()
                let canaries: [CanaryResult]
                let metricsEstimated: Bool
                var loadSeconds: Double? = nil
                var latencySeconds: Double? = nil
                var runtime: String? = nil
                if kind == .speechToText {
                    guard let speech else { throw SpeechCanaryError.unavailable }
                    let clip = try await speech.synthesize(SpeechCanary.phrase)
                    defer { try? FileManager.default.removeItem(at: clip) }
                    let transcription = try await speech.transcribe(modelPath, clip, SpeechCanary.language)
                    canaries = [SpeechCanary.evaluate(transcription)]
                    latencySeconds = transcription.seconds
                    metricsEstimated = false
                } else if kind == .classification {
                    guard let decide else { throw DecisionCanaryError.unavailable }
                    let request = FileManager.default.temporaryDirectory
                        .appendingPathComponent("decision-canary-\(UUID().uuidString).json")
                    try Data(DecisionCanary.request.utf8).write(to: request)
                    defer { try? FileManager.default.removeItem(at: request) }
                    let decision = try await decide(modelPath, request)
                    canaries = [DecisionCanary.evaluate(decision)]
                    loadSeconds = decision.loadSeconds
                    latencySeconds = decision.seconds
                    metricsEstimated = false
                } else if kind == .imageGeneration {
                    guard let render else { throw ImageCanaryError.unavailable }
                    let image = FileManager.default.temporaryDirectory
                        .appendingPathComponent("image-canary-\(UUID().uuidString).png")
                    defer { try? FileManager.default.removeItem(at: image) }
                    let generated = try await render(modelPath, image, ImageCanary.request)
                    canaries = [ImageCanary.evaluate(generated)]
                    loadSeconds = generated.loadSeconds
                    latencySeconds = generated.seconds
                    metricsEstimated = false
                } else {
                    let result = try await selectedProbe.run(modelPath: modelPath)
                    canaries = CanarySuite.cases.compactMap { kase -> CanaryResult? in
                        result.samples[kase.id].map { CanarySuite.evaluate(kase, sample: $0) }
                    }
                    loadSeconds = result.startupSeconds
                    latencySeconds = CanarySuite.medianDuration(result.samples.values.map(\.durationSeconds))
                    runtime = result.servingEvidence?.summary ?? result.servingEvidence?.runtime
                    metricsEstimated = result.samples.values.contains(where: \.metricsEstimated)
                }
                let finishedAt = now()
                let failedIDs = canaries.filter { !$0.passed }.map(\.id)
                let outcome: VerificationOutcome = failedIDs.isEmpty ? .passed : .failed(canaryIDs: failedIDs)
                let report = VerificationReport(
                    id: UUID(),
                    modelPath: target,
                    modelSignature: signature,
                    workflowRecordID: recordID,
                    suiteVersion: CanarySuite.version,
                    canaries: canaries,
                    tokensPerSecond: CanarySuite.aggregateTokensPerSecond(canaries),
                    timeToFirstTokenSeconds: CanarySuite.aggregateTTFT(canaries),
                    metricsEstimated: metricsEstimated,
                    startedAt: startedAt,
                    finishedAt: finishedAt,
                    outcome: outcome,
                    environmentFingerprint: self.environmentFingerprint(),
                    loadSeconds: loadSeconds,
                    latencySeconds: latencySeconds,
                    runtime: runtime
                )
                try Task.checkCancellation()
                progressMessage = "Saving verification report."
                try await persist(report)
                errorsByCanonicalPath.removeValue(forKey: target)
                onReport?(report)
                if let recordID {
                    switch outcome {
                    case .passed:
                        await onResolution?(recordID, .passed(summary: reportSummary(report)))
                    case .failed:
                        await onResolution?(recordID, .failed(summary: reportSummary(report)))
                    case .error, .keptDespiteFailure:
                        break
                    }
                }
                if let agent, outcome == .passed, !Task.isCancelled {
                    await recordAgentReadiness(report, agent: agent, probe: selectedProbe)
                }
            } catch is CancellationError {
                if let recordID {
                    await onResolution?(recordID, .unavailable(reason: "Verification was cancelled."))
                }
            } catch {
                if Task.isCancelled { return }
                let rendered = AppHost.render(error)
                errorsByCanonicalPath[target] = rendered
                lastError = rendered
                lastErrorModelPath = target
                if let recordID {
                    await onResolution?(recordID, .unavailable(reason: rendered))
                }
            }
        }
    }

    private func drainQueue() {
        guard activeModelPath == nil, !queuedTargets.isEmpty else { return }
        let next = queuedTargets.removeFirst()
        queuedModelPaths = queuedTargets.map { canonical($0.path) }
        run(modelPath: next.path, signature: next.signature, recordID: nil, explicitRuntime: next.runtime)
    }

    /// Runs the agent canary after the task verdict is published and saves its
    /// evidence on the same report; a failure here never changes that verdict.
    private func recordAgentReadiness(_ report: VerificationReport, agent: any AgentEndpointProbing, probe selectedProbe: ServeProbe? = nil) async {
        progressMessage = "Checking agent tool calls."
        let readiness: AgentReadiness
        do {
            readiness = try await (selectedProbe ?? probe).runAgentCanary(modelPath: report.modelPath, agent: agent)
        } catch {
            readiness = AgentReadiness(suiteVersion: AgentCanary.version, settings: AgentCanary.settings,
                                       contextTokens: nil, checks: [], error: AppHost.render(error))
        }
        var updated = report
        updated.agentReadiness = readiness
        progressMessage = "Saving agent readiness."
        do { try await persist(updated) } catch { lastError = AppHost.render(error); lastErrorModelPath = canonical(report.modelPath) }
    }

    private func reportSummary(_ report: VerificationReport) -> String {
        var parts = [report.outcome.summary]
        if let tps = report.tokensPerSecond {
            parts.append(String(format: "%.1f tok/s", tps) + (report.metricsEstimated ? " (estimated)" : ""))
        } else if let latency = report.latencySeconds {
            parts.append(String(format: "%.1fs", latency))
        }
        if let ttft = report.timeToFirstTokenSeconds {
            parts.append(String(format: "TTFT %.2fs", ttft))
        }
        if let load = report.loadSeconds {
            parts.append(String(format: "load %.1fs", load))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Speech canary

struct SpeechCanaryRunner: Sendable {
    /// Speaks a sentence into an audio file.
    let synthesize: @Sendable (String) async throws -> URL
    /// Transcribes (model path, audio file, language).
    let transcribe: @Sendable (String, URL, String) async throws -> TranscriptionResult
}

enum SpeechCanaryError: LocalizedError {
    case unavailable
    case toolFailed(String, Int32, detail: String = "")

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Speech verification is not available in this build."
        case let .toolFailed(tool, status, detail):
            return "\(tool) exited with status \(status) while making the canary clip." + (detail.isEmpty ? "" : "\n" + detail)
        }
    }
}

enum ImageCanaryError: LocalizedError {
    case unavailable

    var errorDescription: String? { "Image verification is not available in this build." }
}

enum DecisionCanaryError: LocalizedError {
    case unavailable

    var errorDescription: String? { "Decision verification is not available in this build." }
}

/// Makes the canary clip with the system voice: `say` to AIFF, `afconvert` to 16 kHz mono WAV.
enum SpeechClipSynthesizer {
    static func make(phrase: String, directory: URL = FileManager.default.temporaryDirectory) async throws -> URL {
        let stem = directory.appendingPathComponent("speech-canary-\(UUID().uuidString)")
        let aiff = stem.appendingPathExtension("aiff")
        let wav = stem.appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: aiff) }
        try await run("/usr/bin/say", ["-o", aiff.path, phrase])
        try await run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path])
        return wav
    }

    static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval = 30) async throws {
        let output = try await BoundedProcessCapture.runAsync(executable: URL(fileURLWithPath: tool),
            arguments: arguments, timeout: timeout)
        guard output.status == 0 else {
            throw SpeechCanaryError.toolFailed(URL(fileURLWithPath: tool).lastPathComponent, output.status,
                detail: String(output.stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2048)))
        }
    }
}
