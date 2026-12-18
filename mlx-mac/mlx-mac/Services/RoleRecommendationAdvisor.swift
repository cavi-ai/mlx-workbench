import Foundation

/// Offline recommendation for assigning a ready Library model to one serving role.
struct RoleRecommendation: Identifiable, Equatable {
    let role: ServingRole
    let currentSlot: EndpointSlot?
    let proposedModel: LibraryModel
    let runnerUpModels: [LibraryModel]
    let fit: FitVerdict
    let verificationStatus: VerificationStatus
    let reasons: [String]
    let suggestedPort: Int

    var id: String { role.rawValue }

    var isAlreadyAssignedToRole: Bool {
        guard let currentSlot else { return false }
        return ServedModelsSelection.matches(currentSlot, model: proposedModel)
    }

    var fitsMemory: Bool {
        switch fit {
        case .fits, .tight: return true
        case .wontFit, .unknown: return false
        }
    }
}

/// Pure offline advisor that matches ready Library models across all 12 serving roles
/// using memory fit, task/architecture affinity, verification, and local benchmarks.
enum RoleRecommendationAdvisor {
    static func recommend(
        models: [LibraryModel],
        slots: [EndpointSlot],
        liveServers: [ServerInfo],
        reservedPorts: Set<Int> = [],
        memory: MemorySnapshot?,
        hardware: HardwareProfile,
        reserveGB: Double,
        verificationStatus: (LibraryModel) -> VerificationStatus,
        benchmarks: [RecommendationBenchmarkResult] = [],
        preferredModelIDs: [UseCase: String] = [:],
        hiddenModelIDs: Set<String> = []
    ) -> [RoleRecommendation] {
        let readyModels = models.filter {
            $0.readiness == .ready
                && ModelTaskPresentation.supportsEndpoint($0)
                && !hiddenModelIDs.contains($0.item.path)
        }
        guard !readyModels.isEmpty else { return [] }

        let reserveBytes = Int64(max(0, reserveGB) * 1_000_000_000)
        var claimedModelPaths = Set(slots.filter { $0.role != nil }.map(\.modelPath))
        var claimedPorts = reservedPorts
        for slot in slots { claimedPorts.insert(slot.port) }
        for server in liveServers { if let p = server.port { claimedPorts.insert(p) } }

        var resultsByRole: [ServingRole: RoleRecommendation] = [:]
        // Assign specialist roles before general chat so specialist models (coding, reasoning, vision)
        // aren't claimed prematurely by the general role.
        let orderedRoles = ServingRole.allCases.filter { $0 != .general } + [.general]
        for role in orderedRoles {
            let currentSlot = slots.first { $0.role == role }
            let eligible = readyModels.filter { model in
                ServingRolesPresentation.accepts(role, model)
                    && !slots.contains { $0.role != nil && $0.role != role && ServedModelsSelection.matches($0, model: model) }
            }
            guard !eligible.isEmpty else { continue }

            let scored: [(model: LibraryModel, score: Int, fit: FitVerdict, status: VerificationStatus, reasons: [String])] = eligible.map { model in
                let fit = FitAdvisor.verdict(
                    modelBytes: model.item.bytes,
                    contextTokens: FitAdvisor.defaultContextTokens,
                    parameters: model.item.parameters,
                    hardware: hardware,
                    memory: memory,
                    reserveBytes: reserveBytes
                )
                let status = verificationStatus(model)
                let (score, reasons) = scoreCandidate(
                    model: model,
                    role: role,
                    fit: fit,
                    status: status,
                    benchmarks: benchmarks,
                    preferredModelIDs: preferredModelIDs,
                    alreadyClaimed: claimedModelPaths.contains(model.item.path) && !(currentSlot.map { ServedModelsSelection.matches($0, model: model) } ?? false)
                )
                return (model, score, fit, status, reasons)
            }.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.model.displayName.localizedStandardCompare(rhs.model.displayName) == .orderedAscending
            }

            guard let best = scored.first else { continue }
            let port: Int
            if let currentSlot {
                port = currentSlot.port
            } else {
                let preferred = role.defaultPort
                let picked = ServeView.nextUsablePort(
                    preferred: preferred,
                    slots: slots,
                    servers: liveServers,
                    reservedPorts: claimedPorts
                ) ?? preferred
                claimedPorts.insert(picked)
                port = picked
            }
            claimedModelPaths.insert(best.model.item.path)

            resultsByRole[role] = RoleRecommendation(
                role: role,
                currentSlot: currentSlot,
                proposedModel: best.model,
                runnerUpModels: scored.map(\.model),
                fit: best.fit,
                verificationStatus: best.status,
                reasons: best.reasons,
                suggestedPort: port
            )
        }
        return ServingRole.allCases.compactMap { resultsByRole[$0] }
    }

    private static func scoreCandidate(
        model: LibraryModel,
        role: ServingRole,
        fit: FitVerdict,
        status: VerificationStatus,
        benchmarks: [RecommendationBenchmarkResult],
        preferredModelIDs: [UseCase: String],
        alreadyClaimed: Bool
    ) -> (Int, [String]) {
        var score = 0
        var reasons: [String] = []

        switch fit {
        case .fits(let headroom):
            score += 40
            reasons.append(String(format: "Fits memory (%.1f GB headroom)", headroom))
        case .tight(let headroom):
            score += 15
            reasons.append(String(format: "Tight memory fit (%.1f GB headroom)", headroom))
        case .unknown:
            score += 5
        case .wontFit:
            score -= 100
            reasons.append("Exceeds current free memory")
        }

        switch status {
        case .verified:
            score += 25
            reasons.append("Verified")
        case .keptAnyway:
            score += 5
            reasons.append("Kept despite failed check")
        case .unverified, .inProgress:
            break
        case .stale:
            score -= 5
        case .failed:
            score -= 40
            reasons.append("Failed verification")
        }

        if let useCase = useCase(for: role) {
            if model.capabilities.contains(useCase) {
                score += 30
                reasons.append("Supports \(role.title)")
            }
            if preferredModelIDs[useCase] == model.item.path {
                score += 15
                reasons.append("Saved preference")
            }
            let matchingBenchmarks = benchmarks.filter { $0.useCase == useCase && $0.modelID == model.item.path }
            if let bestBench = matchingBenchmarks.max(by: { ($0.tokensPerSecond ?? 0) < ($1.tokensPerSecond ?? 0) }),
               let tps = bestBench.tokensPerSecond {
                score += 20
                reasons.append(String(format: "Measured %.0f tok/s in Compare", tps))
            }
        } else {
            score += 20
            reasons.append("Matches \(role.title) task")
        }

        if hasRoleKeywordMatch(model: model, role: role) {
            score += 20
            if useCase(for: role) != nil {
                reasons.append("Specialized for \(role.title.lowercased())")
            }
        }
        if role == .general && (hasRoleKeywordMatch(model: model, role: .coding) || hasRoleKeywordMatch(model: model, role: .reasoning)) {
            score -= 15
        }

        if !model.item.path.lowercased().hasSuffix(".gguf") && (model.item.servingRuntime == nil || model.item.servingRuntime == "mlx" || model.item.path.localizedCaseInsensitiveContains("mlx")) {
            score += 10
        }

        if !alreadyClaimed {
            score += 20
        }

        return (score, Array(reasons.prefix(3)))
    }

    private static func useCase(for role: ServingRole) -> UseCase? {
        switch role {
        case .general: return .generalChat
        case .coding: return .coding
        case .reasoning: return .reasoning
        case .vision: return .vision
        default: return nil
        }
    }

    private static func hasRoleKeywordMatch(model: LibraryModel, role: ServingRole) -> Bool {
        let haystack = (model.displayName + " " + model.item.name + " " + (model.item.architecture ?? "")).lowercased()
        let tokens = Set(haystack.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        switch role {
        case .coding:
            if isNonChatAudioCodec(model) { return false }
            return ["code", "coder", "coding", "codellama", "starcoder", "devstral", "codestral"]
                .contains { tokens.contains($0) }
        case .reasoning:
            return ["r1", "o1", "o3"].contains { tokens.contains($0) }
                || ["think", "reason", "qwq"].contains { haystack.contains($0) }
        case .vision:
            return tokens.contains("vl")
                || ["vision", "llava", "pixtral", "internvl", "minicpm"].contains { haystack.contains($0) }
        case .embedding:
            return ["e5", "bge", "gte"].contains { tokens.contains($0) }
                || ["embed", "nomic", "minilm"].contains { haystack.contains($0) }
        case .general:
            return tokens.contains("it")
                || ["instruct", "chat"].contains { haystack.contains($0) }
        default:
            return false
        }
    }

    /// Identifies neural audio codecs / tokenizers / vocoders that must never be recommended for chat/coding roles.
    static func isNonChatAudioCodec(_ model: LibraryModel) -> Bool {
        let haystack = (model.displayName + " " + model.item.name + " " + model.item.path + " " + (model.item.architecture ?? "")).lowercased()
        let tokens = Set(haystack.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        if !tokens.isDisjoint(with: ["codec", "encodec", "dac", "snac", "mimi", "vocoder", "s3tokenizer", "s3tokenizerv2"]) {
            return true
        }
        return haystack.contains("audio-tokenizer") || haystack.contains("speech-tokenizer") || haystack.contains("s3tokenizer")
    }
}
