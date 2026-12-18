import Foundation

/// Reads model-declared generation and context defaults from `generation_config.json` and `config.json` on disk.
struct ModelGenerationDefaults: Equatable, Sendable {
    var temperature: Double?
    var topP: Double?
    var topK: Int?
    var minP: Double?
    var repetitionPenalty: Double?
    var maxPositionEmbeddings: Int?
    var maxNewTokens: Int?
    var doSample: Bool?

    private static let maxJSONBytes = 1_048_576

    var hasAnyValue: Bool {
        temperature != nil || topP != nil || topK != nil || minP != nil
            || repetitionPenalty != nil || maxPositionEmbeddings != nil || maxNewTokens != nil
    }

    var summaryChips: [String] {
        var chips: [String] = []
        if let ctx = maxPositionEmbeddings {
            chips.append("Context \(Self.compactTokens(ctx))")
        }
        if let temperature {
            chips.append("Temp \(Self.decimal(temperature))")
        }
        if let topP {
            chips.append("Top-p \(Self.decimal(topP))")
        }
        if let topK {
            chips.append("Top-k \(topK)")
        }
        if let minP {
            chips.append("Min-p \(Self.decimal(minP))")
        }
        if let repetitionPenalty {
            chips.append("Repeat \(Self.decimal(repetitionPenalty))")
        }
        return chips
    }

    static func compactTokens(_ tokens: Int) -> String {
        if tokens >= 1_048_576 && tokens % 1_048_576 == 0 {
            return "\(tokens / 1_048_576)M"
        }
        if tokens >= 1024 && tokens % 1024 == 0 {
            return "\(tokens / 1024)K"
        }
        return tokens.formatted()
    }

    static func decimal(_ value: Double) -> String {
        let rounded = (value * 1000).rounded() / 1000
        return String(format: "%g", rounded)
    }

    /// Reads generation and architecture config files without executing repository code.
    nonisolated static func read(modelPath: String) -> ModelGenerationDefaults? {
        let expanded = NSString(string: modelPath).expandingTildeInPath
        guard !expanded.isEmpty else { return nil }
        let root = URL(fileURLWithPath: expanded, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }

        let gen = readJSONObject(at: root.appendingPathComponent("generation_config.json")) ?? [:]
        let cfg = readJSONObject(at: root.appendingPathComponent("config.json")) ?? [:]
        let textCfg = (cfg["text_config"] as? [String: Any]) ?? [:]

        func number(_ key: String) -> Double? {
            for dict in [gen, cfg, textCfg] {
                if let num = dict[key] as? NSNumber, !(dict[key] is Bool) {
                    let v = num.doubleValue
                    if v.isFinite { return v }
                }
            }
            return nil
        }

        func integer(_ key: String) -> Int? {
            for dict in [gen, cfg, textCfg] {
                if let num = dict[key] as? NSNumber, !(dict[key] is Bool) {
                    let v = num.doubleValue
                    if v.isFinite, v >= Double(Int.min), v <= Double(Int.max) {
                        return num.intValue
                    }
                }
            }
            return nil
        }

        let temp = number("temperature").flatMap { LocalInferenceBounds.temperature.contains($0) ? $0 : nil }
        let topP = number("top_p").flatMap { LocalInferenceBounds.topP.contains($0) ? $0 : nil }
        let topK = integer("top_k").flatMap { LocalInferenceBounds.topK.contains($0) ? $0 : nil }
        let minP = number("min_p").flatMap { LocalInferenceBounds.minP.contains($0) ? $0 : nil }
        let repPenalty = number("repetition_penalty").flatMap { LocalInferenceBounds.repetitionPenalty.contains($0) ? $0 : nil }
        let contextLength = ["max_position_embeddings", "n_positions", "seq_length", "model_max_length"]
            .lazy
            .compactMap { integer($0) }
            .first { $0 >= 128 && $0 <= 10_000_000 }
        let maxNew = integer("max_new_tokens").flatMap { LocalInferenceBounds.maximumTokens.contains($0) ? $0 : nil }
        let doSample = gen["do_sample"] as? Bool ?? cfg["do_sample"] as? Bool

        let parsed = ModelGenerationDefaults(
            temperature: temp,
            topP: topP,
            topK: topK,
            minP: minP,
            repetitionPenalty: repPenalty,
            maxPositionEmbeddings: contextLength,
            maxNewTokens: maxNew,
            doSample: doSample
        )
        return parsed.hasAnyValue ? parsed : nil
    }

    nonisolated private static func readJSONObject(at url: URL) -> [String: Any]? {
        guard let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize, size > 0, size <= maxJSONBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              data.count <= maxJSONBytes,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }
}
