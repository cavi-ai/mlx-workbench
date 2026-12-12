import Foundation

struct ServingProfileComparisonSetup: Identifiable, Equatable {
    let id = UUID()
    let baseline: ServingProfile
    let candidate: ServingProfile

    init(baseline: ServingProfile, candidate: ServingProfile) throws {
        guard baseline.isValid, candidate.isValid, baseline.id != candidate.id,
              baseline.modelPath == candidate.modelPath, baseline.options != candidate.options else {
            throw WorkflowEvidenceError.invalid("Choose two different profile configurations for the same local model.")
        }
        self.baseline = baseline; self.candidate = candidate
    }

    func lanes(signature: String?) -> [ComparisonLaneConfiguration] {
        [baseline, candidate].map { profile in
            ComparisonLaneConfiguration(id: UUID().uuidString, modelPath: profile.modelPath, modelSignature: signature,
                strataOptions: profile.options, servingProfileID: profile.id, servingProfileName: profile.name)
        }
    }
}

struct ServingProfileCopyDraft {
    let original: ServingProfile
    var name: String
    var options: StrataComparisonOptions

    init(original: ServingProfile) {
        self.original = original
        name = String(original.name.prefix(75)) + " copy"
        options = original.options
    }
    var hasChanges: Bool { name != String(original.name.prefix(75)) + " copy" || options != original.options }
    var validationError: String? { ServingProfile.nameValidationError(name) ?? options.validationError }
}

/// A read-only view of the currently saved source comparison, not a fresh measurement.
struct ServingProfileComparisonEvidence: Identifiable {
    let profile: ServingProfile
    let run: ComparisonRun
    let result: VariantResult
    var id: UUID { profile.id }
    var memory: SystemMemoryEvidence? { result.systemMemory.flatMap { $0.isValid ? $0 : nil } }
    var taskReview: ComparisonQualityReview? {
        guard let review = run.qualityReviews?[result.id], review.rubricID == ComparisonQualityReview.taskOutcomeRubric,
              (1...5).contains(review.score) else { return nil }
        return review
    }

    init(profile: ServingProfile, run: ComparisonRun) throws {
        guard profile.isValid, profile.sourceRunID == run.id, let laneID = profile.sourceLaneID,
              run.state == .completed, run.effectiveMode == .chat, run.results.filter({ $0.id == laneID }).count == 1,
              let result = run.results.first(where: { $0.id == laneID }), result.error == nil, result.modelPath == profile.modelPath,
              let serving = result.servingEvidence, serving.runtime == profile.effectiveRuntime,
              (profile.isSplash || profile.options.matches(serving)) else {
            throw WorkflowEvidenceError.invalid("The source comparison no longer matches this profile's model, lane or settings.")
        }
        if let proof = profile.verification {
            guard serving.modelFingerprint == proof.modelFingerprint, serving.runtimeFingerprint == proof.runtimeFingerprint else {
                throw WorkflowEvidenceError.invalid("The source comparison fingerprints differ from this profile's verification. Review the comparison in Compare.")
            }
        }
        self.profile = profile; self.run = run; self.result = result
    }
}

struct ServingProfileChoice: Identifiable {
    let profile: ServingProfile
    let evidence: ServingProfileComparisonEvidence?
    let evidenceUnavailableReason: String?
    var id: UUID { profile.id }
}

struct ServingProfileMemoryReview: Identifiable {
    let profile: ServingProfile
    let estimatedBytes: Int64
    let memory: MemorySnapshot?
    let capturedAt: Date
    let verificationMatches: Bool
    var id: UUID { profile.id }

    init(profile: ServingProfile, plan: [String: Any], memory: MemorySnapshot?, capturedAt: Date) throws {
        let estimatedBytesValue: Int?
        if profile.isSplash {
            estimatedBytesValue = plan.int("splash_weight_bytes")
                ?? (plan["splash_max_memory_gb"] as? NSNumber).map { Int($0.doubleValue * 1_000_000_000) }
        } else {
            estimatedBytesValue = plan.int("strata_memory_estimate_bytes")
        }
        guard profile.isValid, plan.string("path") == profile.modelPath,
              let evidence = ProbeServingEvidence(plan: plan), evidence.runtime == profile.effectiveRuntime,
              evidence.modelFingerprint?.isEmpty == false, evidence.runtimeFingerprint?.isEmpty == false,
              (profile.isSplash || profile.options.matches(evidence)),
              let bytes = estimatedBytesValue, bytes > 0 else {
            throw WorkflowEvidenceError.invalid("The runtime preview did not return a memory estimate for this profile's model and settings.")
        }
        self.profile = profile; estimatedBytes = Int64(bytes); self.capturedAt = capturedAt
        if let memory, memory.totalBytes > 0, (0...memory.totalBytes).contains(memory.availableBytes) { self.memory = memory }
        else { self.memory = nil }
        verificationMatches = (try? profile.validate(plan: plan)) != nil
    }
}

struct ServingProfileVerification: Codable, Equatable, Sendable {
    let options: StrataComparisonOptions
    let modelFingerprint: String
    let runtimeFingerprint: String
    let suiteVersion: Int
    let canaries: [CanaryResult]
    let verifiedAt: Date
    var answerBudget: Int? = 1024

    var passed: Bool {
        suiteVersion == CanarySuite.version && answerBudget == 1024 && !modelFingerprint.isEmpty && !runtimeFingerprint.isEmpty
            && canaries.count == CanarySuite.cases.count && canaries.allSatisfy(\.passed)
            && Set(canaries.map(\.id)) == Set(CanarySuite.cases.map(\.id))
    }
}

struct ServingProfile: Codable, Equatable, Identifiable, Sendable {
    static let supportedRuntimes: Set<String> = ["strata", "splash"]

    let id: UUID
    var name: String
    let modelPath: String
    var options: StrataComparisonOptions
    var verification: ServingProfileVerification? = nil
    var sourceRunID: UUID? = nil
    var sourceLaneID: String? = nil
    /// Runtime this profile targets ("strata" or "splash"). Absent in legacy profiles, which target Strata.
    var runtime: String? = nil

    var effectiveRuntime: String { runtime ?? "strata" }
    var isSplash: Bool { effectiveRuntime == "splash" }
    var isStrata: Bool { effectiveRuntime == "strata" }

    var isValid: Bool {
        Self.nameValidationError(name) == nil
            && Self.supportedRuntimes.contains(effectiveRuntime)
            && modelPath.hasPrefix("/") && !modelPath.unicodeScalars.contains { $0.value < 32 }
            && (isSplash || options.validationError == nil)
    }
    static func nameValidationError(_ name: String) -> String? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Enter a profile name." }
        guard name.count <= 80 else { return "Use no more than 80 characters." }
        guard !name.unicodeScalars.contains(where: { $0.value < 32 }) else { return "Use a name without control characters." }
        return nil
    }
    var hasPassedVerification: Bool { isValid && verification?.passed == true && verification?.options == options }

    func validate(plan: [String: Any]) throws {
        guard hasPassedVerification, let proof = verification,
              let evidence = ProbeServingEvidence(plan: plan), evidence.runtime == effectiveRuntime,
              evidence.modelFingerprint == proof.modelFingerprint, evidence.runtimeFingerprint == proof.runtimeFingerprint,
              (isSplash || options.matches(evidence)) else {
            throw WorkflowEvidenceError.invalid("This serving profile needs verification for the current model, runtime and settings.")
        }
    }

    func preview(api: WorkbenchAPI, port: Int?, jit: Bool = false, policy: EndpointMemoryPolicy? = nil, apiKeySHA256: String? = nil, inference: LocalInferenceOptions = .init()) async throws -> [String: Any] {
        guard hasPassedVerification else { throw WorkflowEvidenceError.invalid("Verify the serving profile before previewing it.") }
        guard inference.validationError == nil, ServeLaunch.profileAllows(accelerationRequested: inference.accelerationRequested, thinkingOff: inference.thinkingOff, sharedPrefixCacheRequested: inference.sharedPrefixCacheRequested) else {
            throw WorkflowEvidenceError.invalid("Serving profiles use their own decoding controls.")
        }
        let plan = try await api.servePreview(repo: modelPath, runtime: effectiveRuntime, port: port,
                                              jit: jit, memoryPolicy: policy, strataOptions: isStrata ? options : nil, maximumTokens: inference.maximumTokens, apiKeySHA256: apiKeySHA256, requestDefaults: inference)
        try validate(plan: plan)
        return plan
    }

    func start(api: WorkbenchAPI, port: Int?, hash: String, jit: Bool = false, policy: EndpointMemoryPolicy? = nil, apiKeySHA256: String? = nil, inference: LocalInferenceOptions = .init()) async throws -> [String: Any] {
        let plan = try await preview(api: api, port: port, jit: jit, policy: policy, apiKeySHA256: apiKeySHA256, inference: inference)
        guard plan.string("preview_hash") == hash else {
            throw WorkflowEvidenceError.invalid("The serving profile preview changed. Preview it again before confirming.")
        }
        return try await api.serveStart(repo: modelPath, runtime: effectiveRuntime, port: port, previewHash: hash,
                                       jit: jit, memoryPolicy: policy, timeout: 960, strataOptions: isStrata ? options : nil, maximumTokens: inference.maximumTokens, apiKeySHA256: apiKeySHA256, requestDefaults: inference)
    }

    /// Receipt ownership is established by serve status; bind its exact confirmed plan as well.
    static func matchesReceipt(_ server: ServerInfo, previewHash: String?, startedAt: String? = nil) -> Bool {
        guard let previewHash, !previewHash.isEmpty, let pid = server.pid, let port = server.port,
              !server.modelIdentity.isEmpty, let location = server.receipt,
              let attributes = try? FileManager.default.attributesOfItem(atPath: location),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= 65536,
              let data = try? Data(contentsOf: URL(fileURLWithPath: location)),
              let receipt = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return receipt["preview_hash"] as? String == previewHash && receipt["pid"] as? Int == pid
            && receipt["port"] as? Int == port
            && (receipt["path"] ?? receipt["repo"]) as? String == server.modelIdentity
            && (startedAt == nil || receipt["started_at"] as? String == startedAt)
    }
}

extension ServeLifecycle {
    static func verifiedProfile(_ profile: ServingProfile, api: WorkbenchAPI, apiKeySHA256: String? = nil, inference: LocalInferenceOptions = .init()) -> ServeLifecycle {
        var lifecycle = live(api: api, runtime: profile.effectiveRuntime, strataOptions: profile.isStrata ? profile.options : nil, acceleration: inference, apiKeySHA256: apiKeySHA256)
        lifecycle.authenticated = { digest in .verifiedProfile(profile, api: api, apiKeySHA256: digest, inference: inference) }
        lifecycle.configured = { options in .verifiedProfile(profile, api: api, apiKeySHA256: apiKeySHA256, inference: options) }
        lifecycle.reviewedPreview = { path, port in
            guard path == profile.modelPath else { throw WorkflowEvidenceError.invalid("Serving profile model changed.") }
            let plan = try await profile.preview(api: api, port: port, apiKeySHA256: apiKeySHA256, inference: inference)
            return ProbeServePreview(hash: plan.string("preview_hash") ?? "", evidence: ProbeServingEvidence(plan: plan))
        }
        lifecycle.preview = { path, port in
            guard path == profile.modelPath else { throw WorkflowEvidenceError.invalid("Serving profile model changed.") }
            return try await profile.preview(api: api, port: port, apiKeySHA256: apiKeySHA256, inference: inference).string("preview_hash") ?? ""
        }
        lifecycle.start = { path, port, hash in
            guard path == profile.modelPath else { throw WorkflowEvidenceError.invalid("Serving profile model changed.") }
            _ = try await profile.start(api: api, port: port, hash: hash, apiKeySHA256: apiKeySHA256, inference: inference)
        }
        lifecycle.startWithReceipt = { path, port, hash in
            guard path == profile.modelPath else { throw WorkflowEvidenceError.invalid("Serving profile model changed.") }
            let response = try await profile.start(api: api, port: port, hash: hash, apiKeySHA256: apiKeySHA256, inference: inference)
            return try? ComparisonServerReceipt(response: response, modelPath: path, port: port, previewHash: hash)
        }
        lifecycle.jitPreview = { path, port, policy in
            guard path == profile.modelPath else { throw WorkflowEvidenceError.invalid("Serving profile model changed.") }
            return try await profile.preview(api: api, port: port, jit: true, policy: policy, apiKeySHA256: apiKeySHA256, inference: inference).string("preview_hash") ?? ""
        }
        lifecycle.jitStart = { path, port, hash, policy in
            guard path == profile.modelPath else { throw WorkflowEvidenceError.invalid("Serving profile model changed.") }
            _ = try await profile.start(api: api, port: port, hash: hash, jit: true, policy: policy, apiKeySHA256: apiKeySHA256, inference: inference)
        }
        lifecycle.jitStartWithReceipt = { path, port, hash, policy in
            guard path == profile.modelPath else { throw WorkflowEvidenceError.invalid("Serving profile model changed.") }
            let response = try await profile.start(api: api, port: port, hash: hash, jit: true, policy: policy, apiKeySHA256: apiKeySHA256, inference: inference)
            return try? ComparisonServerReceipt(response: response, modelPath: path, port: port, previewHash: hash)
        }
        return lifecycle
    }
}

@MainActor
final class ServingProfileCoordinator: ObservableObject {
    @Published private(set) var profiles: [ServingProfile] = []
    @Published private(set) var activeID: UUID?
    @Published private(set) var lastError: String?
    /// Without an authoritative endpoint reference check, removal is refused.
    var removalGuard: ((UUID) throws -> Void)?
    var suggestionSource: ((ComparisonRun) async throws -> VariantResult)?
    var comparisonSource: ((UUID) async throws -> ComparisonRun?)?
    var measuredSource: ((ComparisonRun, String) async throws -> VariantResult)?
    var memoryPreview: ((ServingProfile) async throws -> [String: Any])?
    private let store: JSONStore<ServingProfile>
    private let probe: @Sendable (StrataComparisonOptions) -> ServeProbe
    private let runtimeProbe: (@Sendable (ServingProfile) -> ServeProbe)?
    private var creatingUpdateReplacements = false

    init(
        store: JSONStore<ServingProfile>,
        probe: @escaping @Sendable (StrataComparisonOptions) -> ServeProbe,
        runtimeProbe: (@Sendable (ServingProfile) -> ServeProbe)? = nil
    ) {
        self.store = store; self.probe = probe; self.runtimeProbe = runtimeProbe
        do { profiles = try store.load() }
        catch { lastError = "Serving profiles could not be loaded: \(AppHost.render(error))" }
    }

    @discardableResult
    func saveLane(run: ComparisonRun, laneID: String, name: String) -> ServingProfile? {
        do {
            guard run.state == .completed, run.effectiveMode == .chat,
                  let result = run.results.first(where: { $0.id == laneID }), result.error == nil,
                  let evidence = result.servingEvidence, ServingProfile.supportedRuntimes.contains(evidence.runtime) else {
                throw WorkflowEvidenceError.invalid("Select a successful Strata or Splash lane with recorded serving settings.")
            }
            let profile: ServingProfile
            if evidence.runtime == "splash" {
                profile = ServingProfile(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), modelPath: result.modelPath,
                    options: StrataComparisonOptions(), sourceRunID: run.id, sourceLaneID: result.id, runtime: "splash")
            } else {
                guard let speculation = evidence.speculation, let context = evidence.contextTokens else {
                    throw WorkflowEvidenceError.invalid("Select a successful Strata lane with recorded serving settings.")
                }
                profile = ServingProfile(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), modelPath: result.modelPath,
                    options: run.laneConfigurations?.first(where: { $0.id == laneID })?.strataOptions
                        ?? run.strataOptions?[result.modelPath]
                        ?? StrataComparisonOptions(speculation: speculation, expertMemoryGB: evidence.expertMemoryGB, contextTokens: context, decoding: speculation ? nil : evidence.decoding),
                    sourceRunID: run.id, sourceLaneID: result.id)
            }
            guard profile.isValid, (profile.isSplash || profile.options.matches(evidence)) else { throw WorkflowEvidenceError.invalid("Enter a profile name of 1–80 characters and valid settings matching the recorded lane.") }
            try store.upsert(profile, id: \.id)
            profiles = try store.load()
            lastError = nil
            return profile
        } catch { lastError = AppHost.render(error); return nil }
    }

    @discardableResult
    func createProfile(name: String, modelPath: String, options: StrataComparisonOptions) -> ServingProfile? {
        do {
            guard activeID == nil else { throw WorkflowEvidenceError.invalid("Wait for profile verification to finish.") }
            let profile = ServingProfile(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), modelPath: modelPath, options: options)
            guard profile.isValid else { throw WorkflowEvidenceError.invalid(ServingProfile.nameValidationError(name) ?? options.validationError ?? "Choose a local model path.") }
            try store.upsert(profile, id: \.id)
            profiles = try store.load(); lastError = nil
            return profile
        } catch { lastError = AppHost.render(error); return nil }
    }

    func resolve(_ requested: ServingProfile) throws -> ServingProfile {
        guard activeID != requested.id else { throw WorkflowEvidenceError.invalid("Profile verification is in progress.") }
        guard let current = try store.load().first(where: { $0.id == requested.id }),
              current.modelPath == requested.modelPath, current.options == requested.options, current.hasPassedVerification else {
            throw WorkflowEvidenceError.invalid("The current serving profile requires verification.")
        }
        return current
    }

    func comparisonEvidence(for requested: ServingProfile) async throws -> ServingProfileComparisonEvidence {
        guard let current = try store.load().first(where: { $0.id == requested.id }),
              current.modelPath == requested.modelPath, current.options == requested.options else {
            throw WorkflowEvidenceError.invalid("The serving profile changed or is no longer available. Select it again.")
        }
        guard let id = current.sourceRunID, current.sourceLaneID != nil else {
            throw WorkflowEvidenceError.invalid("This profile has no recorded source comparison.")
        }
        guard let comparisonSource, let run = try await comparisonSource(id) else {
            throw WorkflowEvidenceError.invalid("The source comparison is unavailable. The profile and its canary verdict are unchanged.")
        }
        try Task.checkCancellation()
        guard try store.load().first(where: { $0.id == current.id }) == current else {
            throw WorkflowEvidenceError.invalid("The serving profile changed while its evidence was loading. Select it again.")
        }
        return try ServingProfileComparisonEvidence(profile: current, run: run)
    }

    /// Read saved snapshots only on an explicit chooser action; never measure or persist here.
    func profileChoices(modelPath: String) async throws -> [ServingProfileChoice] {
        let saved = try store.load()
        guard Set(saved.map(\.id)).count == saved.count else {
            throw WorkflowEvidenceError.invalid("Saved profiles contain repeated identities. Profile selection is unavailable.")
        }
        var choices: [ServingProfileChoice] = []
        for profile in saved where profile.modelPath == modelPath {
            do {
                guard let id = profile.sourceRunID, profile.sourceLaneID != nil else {
                    throw WorkflowEvidenceError.invalid("No source comparison recorded.")
                }
                guard let comparisonSource, let run = try await comparisonSource(id) else {
                    throw WorkflowEvidenceError.invalid("The recorded source comparison is unavailable.")
                }
                choices.append(ServingProfileChoice(profile: profile,
                    evidence: try ServingProfileComparisonEvidence(profile: profile, run: run), evidenceUnavailableReason: nil))
            } catch {
                let reason: String
                if case WorkflowEvidenceError.invalid(let message) = error { reason = message }
                else { reason = "The saved comparison could not be read. Open Compare to inspect it." }
                choices.append(ServingProfileChoice(profile: profile, evidence: nil, evidenceUnavailableReason: reason))
            }
        }
        try Task.checkCancellation()
        guard try store.load() == saved else { throw WorkflowEvidenceError.invalid("Profiles changed. Refresh their current evidence.") }
        profiles = saved
        return choices
    }

    func selectChoice(_ choice: ServingProfileChoice, modelPath: String) async throws -> ServingProfile {
        guard activeID == nil else { throw WorkflowEvidenceError.invalid("Wait for profile verification to finish.") }
        let saved = try store.load()
        let matches = saved.filter { $0.id == choice.id }
        guard Set(saved.map(\.id)).count == saved.count, matches.count == 1, let current = matches.first, current == choice.profile,
              current.isValid, current.modelPath == modelPath else {
            throw WorkflowEvidenceError.invalid("The profile changed or is no longer available. Refresh profiles before selecting.")
        }
        if let displayed = choice.evidence {
            let currentEvidence = try await comparisonEvidence(for: current)
            guard currentEvidence.run == displayed.run else {
                throw WorkflowEvidenceError.invalid("The comparison evidence changed. Refresh profiles before selecting.")
            }
        }
        try Task.checkCancellation()
        guard activeID == nil, try store.load() == saved else {
            throw WorkflowEvidenceError.invalid("Profiles changed. Refresh their current evidence.")
        }
        profiles = saved
        return current
    }

    func memoryReview(for choice: ServingProfileChoice,
                      memoryProbe: @escaping @Sendable () -> MemorySnapshot? = MemorySnapshot.probe) async throws -> ServingProfileMemoryReview {
        let profile = try await selectChoice(choice, modelPath: choice.profile.modelPath)
        guard let memoryPreview else { throw WorkflowEvidenceError.invalid("The runtime memory preview is unavailable.") }
        let plan = try await memoryPreview(profile)
        try Task.checkCancellation()
        let memory = await Task.detached(priority: .utility) { memoryProbe() }.value
        let capturedAt = Date()
        try Task.checkCancellation()
        _ = try await selectChoice(choice, modelPath: profile.modelPath)
        return try ServingProfileMemoryReview(profile: profile, plan: plan, memory: memory, capturedAt: capturedAt)
    }

    @discardableResult
    func createCopy(_ draft: ServingProfileCopyDraft) -> ServingProfile? {
        do {
            guard activeID == nil else { throw WorkflowEvidenceError.invalid("Wait for profile verification to finish.") }
            if let error = draft.validationError { throw WorkflowEvidenceError.invalid(error) }
            guard draft.original.isValid else { throw WorkflowEvidenceError.invalid("The source profile is invalid.") }
            let sameSettings = draft.options == draft.original.options
            let copy = ServingProfile(id: UUID(), name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                modelPath: draft.original.modelPath, options: draft.options,
                sourceRunID: sameSettings ? draft.original.sourceRunID : nil,
                sourceLaneID: sameSettings ? draft.original.sourceLaneID : nil)
            guard try store.insert(copy, requiring: draft.original, id: \.id) else {
                throw WorkflowEvidenceError.invalid("The source profile changed or is no longer available. Reopen Customize copy.")
            }
            profiles = try store.load(); lastError = nil
            return copy
        } catch { lastError = AppHost.render(error); return nil }
    }

    /// Keep the previous revision's profiles intact and verify new identities against the new source.
    func createUpdateReplacements(expected: [ServingProfile], modelPath: String) async throws -> [UUID: ServingProfile] {
        guard activeID == nil, !creatingUpdateReplacements else {
            throw WorkflowEvidenceError.invalid("Wait for profile verification to finish before updating models.")
        }
        creatingUpdateReplacements = true
        defer { creatingUpdateReplacements = false }
        do {
            var sources: [ServingProfile] = []
            for original in expected {
                if let duplicate = sources.first(where: { $0.id == original.id }) {
                    guard duplicate == original else { throw WorkflowEvidenceError.invalid("The source profile snapshots disagree. Review the update again.") }
                } else { sources.append(original) }
            }
            if sources.isEmpty { return [:] }
            let copies = sources.map { original in
                ServingProfile(id: UUID(), name: original.name, modelPath: modelPath, options: original.options)
            }
            guard sources.allSatisfy({ $0.isValid && $0.modelPath != modelPath }), copies.allSatisfy(\.isValid) else {
                throw WorkflowEvidenceError.invalid("Select a new local model source and valid serving profiles before updating.")
            }
            try store.mutate { saved in
                guard Set(saved.map(\.id)).count == saved.count,
                      sources.allSatisfy({ source in saved.filter { $0.id == source.id } == [source] }),
                      copies.allSatisfy({ copy in !saved.contains { $0.id == copy.id } }) else {
                    throw WorkflowEvidenceError.invalid("A source profile changed or is no longer available. Review the model update again.")
                }
                saved.append(contentsOf: copies)
            }
            profiles = try store.load()
            var replacements: [UUID: ServingProfile] = [:]
            for (original, copy) in zip(sources, copies) {
                try Task.checkCancellation()
                guard activeID == nil else { throw WorkflowEvidenceError.invalid("Profile verification is already running.") }
                await verify(id: copy.id, expectedEvidence: nil, beforePublishing: nil, requiredSources: sources)
                try Task.checkCancellation()
                let saved = try store.load()
                profiles = saved
                guard sources.allSatisfy({ source in saved.filter { $0.id == source.id } == [source] }) else {
                    throw WorkflowEvidenceError.invalid("A source profile changed during verification. The previous model was kept.")
                }
                guard lastError == nil, let verified = saved.first(where: { $0.id == copy.id }),
                      verified.modelPath == modelPath, verified.options == original.options,
                      verified.sourceRunID == nil, verified.sourceLaneID == nil, verified.hasPassedVerification else {
                    throw WorkflowEvidenceError.invalid(lastError ?? "The updated serving profile did not pass the complete canary suite. The previous model was kept.")
                }
                replacements[original.id] = verified
            }
            lastError = nil
            return replacements
        } catch {
            lastError = AppHost.render(error)
            throw error
        }
    }

    func prepareComparison(baseline: ServingProfile, candidate: ServingProfile) throws -> ServingProfileComparisonSetup {
        guard activeID == nil else { throw WorkflowEvidenceError.invalid("Wait for profile verification to finish.") }
        let current = try store.load()
        guard current.filter({ $0.id == baseline.id }) == [baseline], current.filter({ $0.id == candidate.id }) == [candidate] else {
            throw WorkflowEvidenceError.invalid("A profile changed or is no longer available. Reopen Compare profiles.")
        }
        return try ServingProfileComparisonSetup(baseline: baseline, candidate: candidate)
    }

    private func measuredBinding(run: ComparisonRun, laneID: String) async throws -> (ServingProfile, VariantResult) {
        guard activeID == nil, let measuredSource else { throw WorkflowEvidenceError.invalid("Measured-profile verification is unavailable or already running.") }
        let result = try await measuredSource(run, laneID)
        try Task.checkCancellation()
        guard activeID == nil else { throw WorkflowEvidenceError.invalid("Profile verification is already running.") }
        let currentProfiles = try store.load()
        guard let lane = run.laneConfigurations?.first(where: { $0.id == laneID }), let id = lane.servingProfileID,
              currentProfiles.filter({ $0.id == id }).count == 1, let current = currentProfiles.first(where: { $0.id == id }), current.isValid,
              current.modelPath == lane.modelPath, current.options == lane.strataOptions else {
            throw WorkflowEvidenceError.invalid("The current profile no longer matches the measured model and settings.")
        }
        return (current, result)
    }

    func prepareMeasuredVerification(run: ComparisonRun, laneID: String) async throws -> ServingProfile {
        try await measuredBinding(run: run, laneID: laneID).0
    }

    func verifyMeasuredLane(run: ComparisonRun, laneID: String, original: ServingProfile) async {
        do {
            let (current, result) = try await measuredBinding(run: run, laneID: laneID)
            guard current == original, let measuredSource, let evidence = result.servingEvidence else {
                throw WorkflowEvidenceError.invalid("The profile changed. Reopen its measured verification.")
            }
            let changed = try store.update(id: original.id, keyPath: \.id) { saved in
                guard saved == original else { throw WorkflowEvidenceError.invalid("The profile changed before verification.") }
                var linked = saved; linked.sourceRunID = run.id; linked.sourceLaneID = laneID; linked.verification = nil
                return linked
            }
            guard changed else { throw WorkflowEvidenceError.invalid("The profile is no longer available.") }
            profiles = try store.load()
            await verify(id: original.id, expectedEvidence: evidence, beforePublishing: { _ = try await measuredSource(run, laneID) })
        } catch { lastError = AppHost.render(error) }
    }

    func createSuggestedProfile(run: ComparisonRun, name: String) async -> ServingProfile? {
        do {
            guard activeID == nil, let suggestionSource else { throw WorkflowEvidenceError.invalid("Suggestion verification is unavailable or already running.") }
            let result = try await suggestionSource(run)
            try Task.checkCancellation()
            guard activeID == nil else { throw WorkflowEvidenceError.invalid("Profile verification is already running.") }
            return saveLane(run: run, laneID: result.id, name: name)
        } catch { lastError = AppHost.render(error); return nil }
    }

    func verifySuggestion(run: ComparisonRun, profileID: UUID) async {
        do {
            guard activeID == nil, let suggestionSource else { throw WorkflowEvidenceError.invalid("Suggestion verification is unavailable or already running.") }
            let result = try await suggestionSource(run)
            try Task.checkCancellation()
            guard activeID == nil else { throw WorkflowEvidenceError.invalid("Profile verification is already running.") }
            guard let evidence = result.servingEvidence, evidence.contextTokens != nil, evidence.speculation != nil,
                  let profile = try store.load().first(where: { $0.id == profileID }), profile.sourceRunID == run.id,
                  profile.sourceLaneID == result.id, profile.modelPath == result.modelPath,
                  profile.options.matches(evidence) else {
                throw WorkflowEvidenceError.invalid("The saved profile no longer matches this suggestion.")
            }
            await verify(id: profileID, expectedEvidence: evidence, beforePublishing: { _ = try await suggestionSource(run) })
        } catch { lastError = AppHost.render(error) }
    }

    @discardableResult
    func profileForManagement(_ id: UUID) -> ServingProfile? {
        do {
            guard activeID == nil else { throw WorkflowEvidenceError.invalid("Wait for profile verification to finish.") }
            let loaded = try store.load()
            profiles = loaded
            guard let current = loaded.first(where: { $0.id == id }) else {
                throw WorkflowEvidenceError.invalid("The serving profile is no longer available.")
            }
            lastError = nil
            return current
        } catch { lastError = AppHost.render(error); return nil }
    }

    @discardableResult
    func rename(_ original: ServingProfile, name: String) -> ServingProfile? {
        do {
            guard activeID == nil else { throw WorkflowEvidenceError.invalid("Wait for profile verification to finish.") }
            if let error = ServingProfile.nameValidationError(name) { throw WorkflowEvidenceError.invalid(error) }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != original.name else { throw WorkflowEvidenceError.invalid("Choose a different profile name.") }
            var renamed = original; renamed.name = trimmed
            let changed = try store.update(id: original.id, keyPath: \.id) { current in
                guard current == original else { throw WorkflowEvidenceError.invalid("The profile changed. Reopen Rename to use its current name.") }
                return renamed
            }
            guard changed else { throw WorkflowEvidenceError.invalid("The serving profile is no longer available.") }
            profiles = try store.load(); lastError = nil
            return renamed
        } catch { lastError = AppHost.render(error); return nil }
    }

    @discardableResult
    func remove(_ original: ServingProfile) -> Bool {
        do {
            guard activeID == nil else { throw WorkflowEvidenceError.invalid("Wait for profile verification to finish.") }
            guard let removalGuard else { throw WorkflowEvidenceError.invalid("Endpoint references could not be checked. The profile was kept.") }
            let changed = try store.update(id: original.id, keyPath: \.id) { current in
                guard current == original else { throw WorkflowEvidenceError.invalid("The profile changed. Review it again before removal.") }
                try removalGuard(original.id)
                return nil
            }
            guard changed else { throw WorkflowEvidenceError.invalid("The serving profile is no longer available.") }
            profiles = try store.load(); lastError = nil
            return true
        } catch { lastError = AppHost.render(error); return false }
    }

    /// Uses the existing canaries with an explicit 1,024-token answer budget for thinking models.
    func verify(id: UUID, expectedEvidence: ProbeServingEvidence? = nil, beforePublishing: (() async throws -> Void)? = nil) async {
        await verify(id: id, expectedEvidence: expectedEvidence, beforePublishing: beforePublishing, requiredSources: [])
    }

    private func verify(id: UUID, expectedEvidence: ProbeServingEvidence?, beforePublishing: (() async throws -> Void)?,
                        requiredSources: [ServingProfile]) async {
        guard activeID == nil, let saved = profiles.first(where: { $0.id == id }), saved.isValid else { return }
        var original = saved
        activeID = id; lastError = nil
        defer { activeID = nil }
        do {
            if original.verification != nil {
                var cleared = original; cleared.verification = nil
                let invalidated = try store.update(id: id, keyPath: \.id) { current in
                    guard current == saved else { throw WorkflowEvidenceError.invalid("The profile changed before verification.") }; return cleared
                }
                guard invalidated else { throw WorkflowEvidenceError.invalid("The profile is no longer available.") }
                original = cleared; profiles = try store.load()
            }
            let prompts = CanarySuite.cases.map { ProbePrompt(id: $0.id, prompt: $0.prompt, maxTokens: max(1024, $0.maxTokens)) }
            var selectedProbe = runtimeProbe?(original) ?? probe(original.options)
            selectedProbe.expectedServingEvidence = expectedEvidence
            let outcome = try await selectedProbe.run(modelPath: original.modelPath, prompts: prompts)
            guard let evidence = outcome.servingEvidence, evidence.runtime == original.effectiveRuntime,
                  let model = evidence.modelFingerprint, let runtime = evidence.runtimeFingerprint,
                  (original.isSplash || original.options.matches(evidence)) else {
                throw WorkflowEvidenceError.invalid("The verification server did not record the selected settings and fingerprints.")
            }
            let canaries = CanarySuite.cases.map { kase -> CanaryResult in
                guard let sample = outcome.samples[kase.id] else {
                    return CanaryResult(id: kase.id, title: kase.title, passed: false, failureReason: "Canary response missing.",
                                        responseExcerpt: "", tokensPerSecond: nil, timeToFirstTokenSeconds: nil)
                }
                let evaluated = CanarySuite.evaluate(kase, sample: sample)
                guard sample.finishReason == "stop" else {
                    return CanaryResult(id: kase.id, title: kase.title, passed: false, failureReason: "The answer did not finish normally.",
                        responseExcerpt: evaluated.responseExcerpt, tokensPerSecond: evaluated.tokensPerSecond,
                        timeToFirstTokenSeconds: evaluated.timeToFirstTokenSeconds)
                }
                return evaluated
            }
            let proof = ServingProfileVerification(options: original.options, modelFingerprint: model, runtimeFingerprint: runtime,
                suiteVersion: CanarySuite.version, canaries: canaries, verifiedAt: Date())
            try await beforePublishing?()
            try Task.checkCancellation()
            var updated = original; updated.verification = proof
            try store.mutate { saved in
                guard saved.filter({ $0.id == id }) == [original], let index = saved.firstIndex(where: { $0.id == id }) else {
                    throw WorkflowEvidenceError.invalid("The profile changed during verification. Verify its current settings.")
                }
                guard requiredSources.allSatisfy({ source in saved.filter { $0.id == source.id } == [source] }) else {
                    throw WorkflowEvidenceError.invalid("A source profile changed during verification. The previous model was kept.")
                }
                saved[index] = updated
            }
            profiles = try store.load()
            if !proof.passed { lastError = "Profile verification failed. Inspect the recorded canary failures before serving." }
        } catch {
            lastError = AppHost.render(error)
            // A failed re-verification never leaves a previous passing verdict in use.
            do {
                _ = try store.update(id: id, keyPath: \.id) { current in
                    guard current == original else { return current }
                    var invalidated = current; invalidated.verification = nil; return invalidated
                }
                profiles = try store.load()
            } catch { profiles = []; lastError = "Serving profile state could not be saved: \(AppHost.render(error))" }
        }
    }
}
