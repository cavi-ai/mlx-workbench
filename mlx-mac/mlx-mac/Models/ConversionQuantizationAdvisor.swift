import Foundation

/// Engine-supplied precision advisory from `convert start` preview (`quantization_advisory`).
struct EngineQuantizationAdvisory: Codable, Equatable, Sendable {
    let code: String
    let severity: String
    let sourceQuantization: String
    let sourceBits: Int?
    let targetBits: Int
    let alreadyMLX: Bool
    let baseModelRepo: String?
    let message: String
    let recommendation: String

    enum CodingKeys: String, CodingKey {
        case code, severity, message, recommendation
        case sourceQuantization = "source_quantization"
        case sourceBits = "source_bits"
        case targetBits = "target_bits"
        case alreadyMLX = "already_mlx"
        case baseModelRepo = "base_model_repo"
    }

    init(
        code: String,
        severity: String,
        sourceQuantization: String,
        sourceBits: Int?,
        targetBits: Int,
        alreadyMLX: Bool,
        baseModelRepo: String?,
        message: String,
        recommendation: String
    ) {
        self.code = code
        self.severity = severity
        self.sourceQuantization = sourceQuantization
        self.sourceBits = sourceBits
        self.targetBits = targetBits
        self.alreadyMLX = alreadyMLX
        self.baseModelRepo = baseModelRepo
        self.message = message
        self.recommendation = recommendation
    }

    init?(dictionary: [String: Any]) {
        guard let code = dictionary["code"] as? String,
              let sourceQuantization = dictionary["source_quantization"] as? String,
              let message = dictionary["message"] as? String,
              let recommendation = dictionary["recommendation"] as? String,
              let targetBits = dictionary.int("target_bits") else {
            return nil
        }
        self.code = code
        self.severity = (dictionary["severity"] as? String) ?? "warning"
        self.sourceQuantization = sourceQuantization
        self.sourceBits = dictionary.int("source_bits")
        self.targetBits = targetBits
        self.alreadyMLX = (dictionary["already_mlx"] as? Bool) ?? false
        self.baseModelRepo = dictionary["base_model_repo"] as? String
        self.message = message
        self.recommendation = recommendation
    }
}

/// Source precision classified from a GGUF header, filename token, or config.json.
struct SourcePrecision: Equatable, Sendable {
    let label: String
    let effectiveBits: Int?
    let isQuantized: Bool
    let isAlreadyMLX: Bool

    var isFullPrecision: Bool { !isQuantized && (effectiveBits ?? 0) >= 16 }

    var badgeText: String {
        if !isQuantized, let bits = effectiveBits, bits >= 16 {
            return "\(label) · Full precision"
        }
        if isAlreadyMLX {
            return "\(label) · MLX quantized"
        }
        if let bits = effectiveBits {
            return "\(label) · \(bits)-bit quantized"
        }
        return "\(label) · Quantized"
    }

    func isAllowed(targetBits: Int) -> Bool {
        guard let effectiveBits else { return true }
        return targetBits <= effectiveBits
    }

    func shortUnavailableTag(for targetBits: Int) -> String? {
        guard !isAllowed(targetBits: targetBits) else { return nil }
        return targetBits >= 16 ? "Needs FP\(targetBits)" : "Needs ≥\(targetBits)-bit"
    }

    func disabledReason(for targetBits: Int) -> String? {
        guard !isAllowed(targetBits: targetBits) else { return nil }
        let targetLabel = targetBits >= 16 ? "FP\(targetBits)" : "\(targetBits)-bit"
        if !isQuantized {
            return "Source is \(label) (\(effectiveBits ?? 16)-bit); \(targetLabel) cannot add precision beyond source weights."
        }
        if targetBits >= 16 {
            return "Needs full-precision (FP16/BF16) weights — cannot restore precision from \(label)."
        }
        let bitNote = effectiveBits.map { " (\($0)-bit)" } ?? ""
        return "Needs at least \(targetBits)-bit or full-precision (FP16/BF16) weights — cannot upscale from \(label)\(bitNote)."
    }

    func bestAllowedBits(preferred: Int, among available: [Int]) -> Int? {
        let allowed = available.filter { isAllowed(targetBits: $0) }
        guard !allowed.isEmpty else { return nil }
        if allowed.contains(preferred) { return preferred }
        return allowed.max()
    }

    static func parse(quantization: String?, filename: String? = nil, isMLX: Bool = false) -> SourcePrecision? {
        if let direct = classifyToken(quantization, isMLX: isMLX) {
            return direct
        }
        if let filename, let token = extractQuantToken(from: filename),
           let parsed = classifyToken(token, isMLX: isMLX) {
            return parsed
        }
        return nil
    }

    /// Reads `<path>/config.json` (up to 1 MiB) off the view path to detect packed MLX/HF weights.
    static func inspectLocalCheckpoint(at path: String, fileManager: FileManager = .default) -> SourcePrecision? {
        let expanded = NSString(string: path).expandingTildeInPath
        let configURL = URL(fileURLWithPath: expanded).appendingPathComponent("config.json")
        guard let attrs = try? fileManager.attributesOfItem(atPath: configURL.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 0, size.int64Value <= 1_048_576,
              let data = try? Data(contentsOf: configURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let quant = raw["quantization"] as? [String: Any], !quant.isEmpty {
            let bits = quant.int("bits")
            let label = bits.map { "\($0)-bit MLX" } ?? "MLX quantized"
            return SourcePrecision(label: label, effectiveBits: bits, isQuantized: true, isAlreadyMLX: true)
        }
        if let qc = raw["quantization_config"] as? [String: Any], !qc.isEmpty {
            let method = (qc["quant_method"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lowered = method.lowercased()
            var bits = qc.int("bits")
            if bits == nil {
                if ["fp8", "fbgemm_fp8", "finegrained_fp8"].contains(lowered) || (qc["load_in_8bit"] as? Bool) == true {
                    bits = 8
                } else if ["mxfp4", "nvfp4"].contains(lowered) || (qc["load_in_4bit"] as? Bool) == true {
                    bits = 4
                }
            }
            let label = !method.isEmpty ? method.uppercased() : (bits.map { "\($0)-bit" } ?? "Quantized")
            return SourcePrecision(label: label, effectiveBits: bits, isQuantized: true, isAlreadyMLX: false)
        }
        return nil
    }

    private static func classifyToken(_ raw: String?, isMLX: Bool) -> SourcePrecision? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.caseInsensitiveCompare("unknown") != .orderedSame else {
            return nil
        }
        let upper = trimmed.uppercased()
        if ["F32", "FP32", "FLOAT32"].contains(upper) {
            return SourcePrecision(label: upper, effectiveBits: 32, isQuantized: false, isAlreadyMLX: false)
        }
        if ["F16", "FP16", "FLOAT16", "BF16", "BFLOAT16"].contains(upper) {
            return SourcePrecision(label: upper, effectiveBits: 16, isQuantized: false, isAlreadyMLX: false)
        }
        if let mlxMatch = upper.range(of: #"^(\d+)\s*-?\s*BITS?(?:\s+MLX)?$"#, options: .regularExpression) {
            let digits = upper[mlxMatch].prefix(while: \.isNumber)
            if let bits = Int(digits), bits > 0 {
                return SourcePrecision(label: trimmed, effectiveBits: bits, isQuantized: true, isAlreadyMLX: isMLX || upper.contains("MLX"))
            }
        }
        if ["MXFP8", "FP8", "FBGEMM_FP8", "FINEGRAINED_FP8"].contains(upper) || matches(upper, #"^Q8(?:_[0-9A-Z]+)*$"#) {
            return SourcePrecision(label: upper, effectiveBits: 8, isQuantized: true, isAlreadyMLX: isMLX)
        }
        if matches(upper, #"^Q6(?:_[0-9A-Z]+)*$"#) {
            return SourcePrecision(label: upper, effectiveBits: 6, isQuantized: true, isAlreadyMLX: isMLX)
        }
        if matches(upper, #"^Q5(?:_[0-9A-Z]+)*$"#) {
            return SourcePrecision(label: upper, effectiveBits: 5, isQuantized: true, isAlreadyMLX: isMLX)
        }
        if ["MXFP4", "NVFP4"].contains(upper) || matches(upper, #"^(?:Q4|IQ4)(?:_[0-9A-Z]+)*$"#) {
            return SourcePrecision(label: upper, effectiveBits: 4, isQuantized: true, isAlreadyMLX: isMLX)
        }
        if matches(upper, #"^(?:Q3|IQ3)(?:_[0-9A-Z]+)*$"#) {
            return SourcePrecision(label: upper, effectiveBits: 3, isQuantized: true, isAlreadyMLX: isMLX)
        }
        if matches(upper, #"^(?:Q2|IQ2|TQ2)(?:_[0-9A-Z]+)*$"#) {
            return SourcePrecision(label: upper, effectiveBits: 2, isQuantized: true, isAlreadyMLX: isMLX)
        }
        if matches(upper, #"^(?:IQ1|TQ1)(?:_[0-9A-Z]+)*$"#) {
            return SourcePrecision(label: upper, effectiveBits: 1, isQuantized: true, isAlreadyMLX: isMLX)
        }
        return nil
    }

    private static func extractQuantToken(from filename: String) -> String? {
        let name = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let pattern = #"(?<![A-Za-z0-9])(IQ[1-4](?:_[A-Z0-9]+)*|Q[2-8](?:_[0-9KMSL]+)*|TQ[12]_0|MXFP[48]|NVFP4|FBGEMM_FP8|FINEGRAINED_FP8|FP8|BF16|FP16|F16|FP32|F32|[2-8]-?bit)(?![A-Za-z0-9])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        guard let match = regex.matches(in: name, range: range).last,
              let swiftRange = Range(match.range(at: 1), in: name) else {
            return nil
        }
        return String(name[swiftRange])
    }

    private static func matches(_ string: String, _ pattern: String) -> Bool {
        string.range(of: pattern, options: .regularExpression) != nil
    }
}

/// User-facing double-quantization warning & advice shown before preview/confirm.
struct ConversionQuantizationAdvisory: Equatable, Sendable {
    let title: String
    let detail: String
    let recommendation: String
    let requiresAcknowledgement: Bool
    let sourcePrecision: SourcePrecision?

    static func evaluate(
        source: SourcePrecision?,
        targetBits: Int,
        engineAdvisory: EngineQuantizationAdvisory? = nil
    ) -> ConversionQuantizationAdvisory? {
        let targetLabel = targetBits >= 16 ? "FP\(targetBits)" : "\(targetBits)-bit"
        if let engineAdvisory {
            let title = engineAdvisory.alreadyMLX
                ? "Source is already quantized for MLX"
                : "Double-quantization warning (\(engineAdvisory.sourceQuantization) → MLX \(targetLabel))"
            return ConversionQuantizationAdvisory(
                title: title,
                detail: engineAdvisory.message,
                recommendation: engineAdvisory.recommendation,
                requiresAcknowledgement: true,
                sourcePrecision: source
            )
        }
        guard let source, source.isQuantized else { return nil }
        if source.isAlreadyMLX {
            return ConversionQuantizationAdvisory(
                title: "Source is already quantized for MLX",
                detail: "This checkpoint is already a quantized MLX model (\(source.label)). Re-quantizing to MLX \(targetLabel) degrades quality.",
                recommendation: "Use the existing MLX model directly, or convert from full-precision (FP16/BF16) weights to build a fresh conversion.",
                requiresAcknowledgement: true,
                sourcePrecision: source
            )
        }
        return ConversionQuantizationAdvisory(
            title: "Double-quantization warning (\(source.label) → MLX \(targetLabel))",
            detail: "This source is already quantized (\(source.label)). Converting it to MLX \(targetLabel) dequantizes and re-quantizes the weights, compounding quality loss.",
            recommendation: "For best MLX \(targetLabel) quality, convert from full-precision (FP16/BF16) weights instead, or use a published MLX build.",
            requiresAcknowledgement: true,
            sourcePrecision: source
        )
    }
}

/// Local higher-precision sources and Hugging Face / Discover links to avoid double quantization.
struct HigherPrecisionRecovery: Equatable {
    let localSources: [LibraryModel]
    let upstreamBaseRepo: String?
    let sourceGGUFRepo: String?
    let discoverQuery: String?

    var hasAnyAction: Bool {
        !localSources.isEmpty || upstreamBaseRepo != nil || sourceGGUFRepo != nil || discoverQuery != nil
    }

    static func resolve(
        source: LibraryModel?,
        workflow: ConversionWorkflow,
        allModels: [LibraryModel]
    ) -> HigherPrecisionRecovery {
        let sourcePrecision = SourcePrecision.parse(
            quantization: source?.item.quantization ?? workflow.sourceQuantization,
            filename: workflow.sourcePath
        )
        let currentBits = sourcePrecision?.effectiveBits ?? 0
        let cohort = source.flatMap { ModelFamilyReview.namedCohort($0) }
            ?? workflow.sourceRepo.flatMap { ModelFamilyReview.namedCohort(name: $0) }
            ?? ModelFamilyReview.namedCohort(name: URL(fileURLWithPath: workflow.sourcePath).deletingPathExtension().lastPathComponent)
        let normalizedKey = source?.item.modelKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = normalizedKey.flatMap { $0.isEmpty || $0 == source?.item.architecture?.lowercased() ? nil : $0 }
        let upstreamBaseRepo = normalizeRepo(source?.item.identity?.baseModelRepo)
            ?? normalizeRepo(workflow.quantizationAdvisory?.baseModelRepo)
        let sourceGGUFRepo = normalizeRepo(source?.item.repo).flatMap { candidate in
            candidate.caseInsensitiveCompare(upstreamBaseRepo ?? "") == .orderedSame ? nil : candidate
        }

        let candidates = allModels.filter { candidate in
            guard candidate.item.path != source?.item.path,
                  candidate.readiness == .needsConversion,
                  candidate.item.readable != false,
                  !candidate.item.isCompanion,
                  candidate.item.draft == nil else {
                return false
            }
            guard let precision = SourcePrecision.parse(
                quantization: candidate.item.quantization,
                filename: candidate.item.path
            ) else {
                return false
            }
            let strictlyHigherPrecision: Bool
            if sourcePrecision?.isFullPrecision == true {
                strictlyHigherPrecision = false
            } else if precision.isFullPrecision {
                strictlyHigherPrecision = true
            } else if let candidateBits = precision.effectiveBits {
                strictlyHigherPrecision = candidateBits > currentBits
            } else {
                strictlyHigherPrecision = false
            }
            guard strictlyHigherPrecision else { return false }

            let candidateBase = normalizeRepo(candidate.item.identity?.baseModelRepo)
            let candidateCohort = ModelFamilyReview.namedCohort(candidate)
            let matchesCohort = cohort != nil && cohort == candidateCohort
            let conflictingCohort = cohort != nil && candidateCohort != nil && cohort != candidateCohort
            let matchesKey = !conflictingCohort && key != nil
                && candidate.item.modelKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key
                && key != candidate.item.architecture?.lowercased()
            let matchesBase = upstreamBaseRepo != nil && candidateBase?.caseInsensitiveCompare(upstreamBaseRepo!) == .orderedSame
            return matchesCohort || matchesKey || matchesBase
        }.sorted { lhs, rhs in
            let lhsPrecision = SourcePrecision.parse(quantization: lhs.item.quantization, filename: lhs.item.path)
            let rhsPrecision = SourcePrecision.parse(quantization: rhs.item.quantization, filename: rhs.item.path)
            if (lhsPrecision?.isFullPrecision ?? false) != (rhsPrecision?.isFullPrecision ?? false) {
                return lhsPrecision?.isFullPrecision == true
            }
            let lhsBits = lhsPrecision?.effectiveBits ?? 0
            let rhsBits = rhsPrecision?.effectiveBits ?? 0
            if lhsBits != rhsBits { return lhsBits > rhsBits }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        let discoverQuery = cleanDiscoverQuery(
            upstreamBaseRepo: upstreamBaseRepo,
            sourceName: source?.displayName ?? workflow.sourceRepo ?? URL(fileURLWithPath: workflow.sourcePath).deletingPathExtension().lastPathComponent
        )
        return HigherPrecisionRecovery(
            localSources: Array(candidates.prefix(2)),
            upstreamBaseRepo: upstreamBaseRepo,
            sourceGGUFRepo: sourceGGUFRepo,
            discoverQuery: discoverQuery
        )
    }

    static func normalizeRepo(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let repo: String
        if let url = URL(string: trimmed), url.scheme != nil {
            guard url.scheme?.lowercased() == "https",
                  url.host?.lowercased() == "huggingface.co" || url.host?.lowercased() == "hf.co" else {
                return nil
            }
            let parts = url.path.split(separator: "/").map(String.init)
            guard parts.count >= 2 else { return nil }
            repo = "\(parts[0])/\(parts[1])"
        } else {
            repo = trimmed
        }
        return repo.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil ? repo : nil
    }

    static func cleanDiscoverQuery(upstreamBaseRepo: String?, sourceName: String?) -> String? {
        let base = upstreamBaseRepo?.split(separator: "/").last.map(String.init) ?? sourceName
        guard var value = base?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if value.lowercased().hasSuffix(".gguf") {
            value = String(value.dropLast(".gguf".count))
        }
        let stripPattern = #"[-_.](?:GGUF|MLX|IQ[1-4](?:_[A-Z0-9]+)*|Q[2-8](?:_[0-9KMSL]+)*|TQ[12]_0|MXFP[48]|NVFP4|BF16|FP16|F16|FP32|F32|[2-8]-?bits?)$"#
        while let range = value.range(of: stripPattern, options: [.regularExpression, .caseInsensitive]) {
            value.removeSubrange(range)
        }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
        return value.isEmpty ? nil : value
    }
}

enum ConversionQuantizationAdvisor {
    static func evaluate(
        source: SourcePrecision?,
        targetBits: Int,
        engineAdvisory: EngineQuantizationAdvisory? = nil
    ) -> ConversionQuantizationAdvisory? {
        ConversionQuantizationAdvisory.evaluate(source: source, targetBits: targetBits, engineAdvisory: engineAdvisory)
    }

    /// GGUF files in the same repository with strictly higher precision (full precision first), excluding companion projectors.
    static func higherPrecisionGGUFFiles(selected: String?, files: [IntakeGGUFFile]) -> [IntakeGGUFFile] {
        let selectedPrecision = selected.flatMap { SourcePrecision.parse(quantization: nil, filename: $0) }
        guard selectedPrecision?.isFullPrecision != true else { return [] }
        let selectedBits = selectedPrecision?.effectiveBits ?? 0

        return files.compactMap { file -> (file: IntakeGGUFFile, precision: SourcePrecision)? in
            let lowered = file.name.lowercased()
            guard file.name != selected,
                  !lowered.contains("mmproj"),
                  !lowered.contains("projector"),
                  let precision = SourcePrecision.parse(quantization: nil, filename: file.name) else {
                return nil
            }
            if precision.isFullPrecision || (precision.effectiveBits ?? 0) > selectedBits {
                return (file, precision)
            }
            return nil
        }.sorted { lhs, rhs in
            if lhs.precision.isFullPrecision != rhs.precision.isFullPrecision {
                return lhs.precision.isFullPrecision
            }
            let lhsBits = lhs.precision.effectiveBits ?? 0
            let rhsBits = rhs.precision.effectiveBits ?? 0
            if lhsBits != rhsBits { return lhsBits > rhsBits }
            return lhs.file.name.localizedStandardCompare(rhs.file.name) == .orderedAscending
        }.map(\.file)
    }
}
