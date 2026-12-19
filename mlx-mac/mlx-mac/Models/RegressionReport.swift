import Foundation

/// Deliberately excludes model paths, IDs, file names, prompts, replies and user ratings.
struct RegressionReport: Codable, Equatable, Sendable {
    enum Verdict: String, Codable, Sendable { case pass, fail, unknown }
    struct Row: Identifiable, Codable, Equatable, Sendable {
        let id: Int
        let baseline: Verdict
        let candidate: Verdict
        let deltaPercent: Double?
        let verdict: Verdict
        let detail: String
    }
    let schema: Int
    let task: String
    let allowsRevision: Bool
    let maximumSlowdown: Int?
    let verdict: Verdict
    let reasons: [String]
    let rows: [Row]

    static func compare(_ baseline: ComparisonRun, to candidate: ComparisonRun, from oldID: String,
                        to newID: String, allowRevision: Bool = false, maximumSlowdown: Int? = nil) -> Self {
        let mode = baseline.effectiveMode
        var reasons: [String] = []
        let before = ComparisonMediaIndex(baseline)
        let after = ComparisonMediaIndex(candidate)
        let old = before.results[oldID], new = after.results[newID]
        if baseline.id == candidate.id || mode != candidate.effectiveMode || ![.chat, .classification].contains(mode) {
            reasons.append("Choose two distinct runs of the same supported task.")
        }
        if let maximumSlowdown, !(0...100).contains(maximumSlowdown) {
            reasons.append("Choose a slowdown tolerance between 0% and 100%.")
        }
        for (run, lane) in [(baseline, oldID), (candidate, newID)] {
            if run.state != .completed || !run.hasValidLaneIdentities || run.historyDetailsOmitted == true || run.promptEntries?.isEmpty != false ||
                run.results.filter({ $0.id == lane }).count != 1 || !run.variantIdentities.contains(lane) {
                reasons.append("A completed run with full recorded prompts and a single matching lane is required.")
                break
            }
        }
        if let old, let new {
            if old.error != nil || new.error != nil { reasons.append("A lane failed.") }
            if old.modelPath.isEmpty || old.modelPath != new.modelPath ||
                old.modelSignature?.isEmpty != false || new.modelSignature?.isEmpty != false ||
                (!allowRevision && old.modelSignature != new.modelSignature) {
                reasons.append("Use the same model path and recorded signatures. Review a weight revision explicitly.")
            }
            if old.environmentFingerprint?.isEmpty != false || old.environmentFingerprint != new.environmentFingerprint {
                reasons.append("The recorded environments differ or are missing.")
            }
            if mode == .chat && !compatible(old.servingEvidence, new.servingEvidence, allowRevision: allowRevision) {
                reasons.append("The chat runtime or serving settings differ or were not recorded.")
            }
        }
        let oldConfiguration = baseline.laneConfigurations?.first { $0.id == oldID }
        let newConfiguration = candidate.laneConfigurations?.first { $0.id == newID }
        if oldConfiguration?.runtime != newConfiguration?.runtime ||
            oldConfiguration?.strataOptions != newConfiguration?.strataOptions ||
            oldConfiguration?.servingProfileID != newConfiguration?.servingProfileID {
            reasons.append("The selected serving profiles differ.")
        }
        if baseline.settingsSearchGoal != candidate.settingsSearchGoal || baseline.strataOptions != candidate.strataOptions {
            reasons.append("Search or acceleration settings differ.")
        }
        var ids: [String] = []
        var seen = Set<String>()
        for id in before.prompts.map(\.id) + after.prompts.map(\.id) where seen.insert(id).inserted { ids.append(id) }
        for (index, result) in [(before, old), (after, new)] {
            if index.entries.count != index.prompts.count ||
                result?.samples.contains(where: { index.entries[$0.promptID] == nil }) == true {
                reasons.append("Duplicate prompts or unbound samples prevent a decision.")
                break
            }
        }
        let rows = ids.enumerated().map { offset, id -> Row in
            let a = before.matching(lane: oldID, prompt: id), b = after.matching(lane: newID, prompt: id)
            guard let prompt = before.entries[id], let next = after.entries[id] else {
                return unknown(offset, "Prompt added or missing")
            }
            guard prompt == next, !id.isEmpty else { return unknown(offset, "Input, settings or rubric changed") }
            guard a.count == 1, b.count == 1 else { return unknown(offset, "Missing or repeated output") }
            let left = grade(a[0], prompt: prompt, mode: mode)
            let right = grade(b[0], prompt: next, mode: mode)
            let delta = reasons.isEmpty ? slowdown(a[0], b[0], mode: mode) : nil
            func row(_ verdict: Verdict, _ detail: String) -> Row {
                Row(id: offset + 1, baseline: left, candidate: right, deltaPercent: delta, verdict: verdict, detail: detail)
            }
            guard reasons.isEmpty else { return row(.unknown, "Runs are not comparable") }
            guard left != .unknown, right != .unknown else { return row(.unknown, "Incomplete output or unsupported criterion") }
            if right == .fail { return row(.fail, left == .pass ? "New failure" : "Still failing") }
            if let maximumSlowdown {
                guard let delta else { return row(.unknown, "Missing comparable duration") }
                if delta > Double(maximumSlowdown) + 1e-8 { return row(.fail, "Slower than allowed") }
            }
            return row(.pass, left == .fail ? "Fixed" : "Still passing")
        }
        let verdict: Verdict
        if !reasons.isEmpty || rows.isEmpty { verdict = .unknown }
        else if rows.contains(where: { $0.verdict == .fail }) { verdict = .fail }
        else if rows.contains(where: { $0.verdict == .unknown }) { verdict = .unknown }
        else { verdict = .pass }
        return Self(schema: 1, task: mode.rawValue, allowsRevision: allowRevision, maximumSlowdown: maximumSlowdown,
                    verdict: verdict, reasons: reasons, rows: rows)
    }

    private static func compatible(_ a: ProbeServingEvidence?, _ b: ProbeServingEvidence?, allowRevision: Bool) -> Bool {
        guard let a, let b, !a.runtime.isEmpty, a.runtime == b.runtime,
              a.runtimeFingerprint == b.runtimeFingerprint, a.contextTokens == b.contextTokens,
              a.speculation == b.speculation, a.decoding == b.decoding, a.expertMemoryGB == b.expertMemoryGB,
              a.weightFormat == b.weightFormat, a.weightQuantization == b.weightQuantization,
              a.weightsPreserved == b.weightsPreserved else { return false }
        return allowRevision || a.modelFingerprint == b.modelFingerprint
    }

    private static func unknown(_ offset: Int, _ detail: String) -> Row {
        Row(id: offset + 1, baseline: .unknown, candidate: .unknown, deltaPercent: nil, verdict: .unknown, detail: detail)
    }

    private static func slowdown(_ a: ComparisonSample, _ b: ComparisonSample, mode: ComparisonMode) -> Double? {
        guard let x = mode == .chat ? a.durationSeconds : a.seconds,
              let y = mode == .chat ? b.durationSeconds : b.seconds,
              x > 0, y > 0, x.isFinite, y.isFinite else { return nil }
        let delta = (y / x - 1) * 100
        return delta.isFinite ? delta : nil
    }

    static func grade(_ sample: ComparisonSample, prompt: PromptEntry, mode: ComparisonMode) -> Verdict {
        guard sample.error == nil, prompt.tool == nil, prompt.inputKind == nil,
              prompt.inputPath == nil, prompt.builtinInput == nil else { return .unknown }
        switch mode {
        case .chat:
            guard prompt.decisionQuestions == nil, sample.finishReason == "stop", let full = sample.fullOutput,
                  let keywords = prompt.expectedKeywords, !keywords.isEmpty,
                  keywords.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return .unknown }
            let answer = ChatRecordedText(full).answer
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let matched = ComparisonMediaScoring.keywordsMatched(output: answer, expected: keywords) else { return .unknown }
            return matched ? .pass : .fail
        case .classification:
            guard prompt.expectedKeywords?.isEmpty != false, let questions = prompt.decisionQuestions, !questions.isEmpty,
                  Set(questions.map(\.name)).count == questions.count,
                  let grades = sample.decision?.grades, grades.count == questions.count else { return .unknown }
            var correct = true
            for (question, grade) in zip(questions, grades) {
                guard question.validationError == nil, grade.question == question.name, grade.kind == question.kind,
                      let expected = question.expected, grade.expected == expected, let answer = grade.answer,
                      grade.correct == (answer == expected) else { return .unknown }
                if answer != expected { correct = false }
            }
            return correct ? .pass : .fail
        default: return .unknown
        }
    }
}
