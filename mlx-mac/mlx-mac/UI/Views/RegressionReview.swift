import SwiftUI

/// Compare saved records without starting a run or updating recommendations.
struct RegressionReview: View {
    @ObservedObject var comparison: ComparisonCoordinator
    let candidateID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var baselineID: UUID?
    @State private var pair: Pair?
    @State private var oldLane = ""
    @State private var newLane = ""
    @State private var allowRevision = false
    @State private var checkLatency = false
    @State private var tolerance = 20
    @State private var message: String?
    @State private var report: RegressionReport?
    @State private var reviewed: Request?

    private struct Pair: Equatable {
        let baseline: ComparisonRun
        let candidate: ComparisonRun
    }

    private struct Request: Equatable {
        let pair: Pair?
        let baseline: String
        let candidate: String
        let revision: Bool
        let tolerance: Int?
    }

    private var request: Request {
        Request(pair: pair, baseline: oldLane, candidate: newLane, revision: allowRevision,
                tolerance: checkLatency ? tolerance : nil)
    }

    private var choices: [ComparisonRun] {
        guard let current = comparison.runs.first(where: { $0.id == candidateID }) else { return [] }
        return comparison.runs.filter {
            $0.id != candidateID && $0.effectiveMode == current.effectiveMode &&
            $0.state == .completed && $0.startedAt <= current.startedAt
        }.sorted { $0.startedAt > $1.startedAt }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text("Check for regressions").font(WorkbenchTypography.title)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if choices.isEmpty {
                Text("Choose a later completed run after saving two runs of the same task.")
            } else {
                Picker("Baseline", selection: $baselineID) {
                    ForEach(choices) { run in
                        Text("\(run.promptSetName) · \(run.startedAt.formatted())").tag(Optional(run.id))
                    }
                }
                if let pair, pair.baseline.id == baselineID {
                    Text("Candidate · \(pair.candidate.promptSetName) · \(pair.candidate.startedAt.formatted())")
                    HStack {
                        lanePicker("From", run: pair.baseline, selection: $oldLane)
                        lanePicker("To", run: pair.candidate, selection: $newLane)
                    }
                    Toggle("Allow a weight revision at the same model path", isOn: $allowRevision)
                    HStack {
                        Toggle("Limit slowdown", isOn: $checkLatency)
                        if checkLatency {
                            Stepper("Up to \(tolerance)%", value: $tolerance, in: 0...100, step: 5)
                        }
                    }
                    Divider()
                    if let report, request == reviewed {
                        results(report, prompts: pair.baseline.promptEntries ?? [])
                    } else { ProgressView("Checking saved replies…") }
                } else if message == nil { ProgressView("Opening saved runs…") }
            }
            if let message { Text(message).foregroundStyle(WorkbenchColor.warning).textSelection(.enabled) }
            Spacer(minLength: 0)
        }
        .padding(WorkbenchSpacing.pageInset)
        .frame(width: 670, height: 520)
        .onAppear { baselineID = choices.first?.id }
        .task(id: baselineID) {
            pair = nil; report = nil; message = nil
            guard let baselineID else { return }
            do {
                let loaded = try await read(baselineID)
                try Task.checkCancellation()
                oldLane = loaded.baseline.results.first?.id ?? ""
                newLane = loaded.candidate.results.first?.id ?? ""
                allowRevision = false
                pair = loaded
            } catch { if !Task.isCancelled { message = AppHost.render(error) } }
        }
        .task(id: request) {
            report = nil
            let choice = request
            guard let pair = choice.pair else { return }
            let next = await WorkbenchIO.perform {
                RegressionReport.compare(pair.baseline, to: pair.candidate, from: choice.baseline,
                    to: choice.candidate, allowRevision: choice.revision, maximumSlowdown: choice.tolerance)
            }
            if !Task.isCancelled { reviewed = choice; report = next }
        }
    }

    private func read(_ id: UUID) async throws -> Pair {
        guard let before = try await comparison.recordedRun(id: id),
              let after = try await comparison.recordedRun(id: candidateID) else {
            throw WorkflowEvidenceError.invalid("A saved run is missing. Reopen Compare.")
        }
        return Pair(baseline: before, candidate: after)
    }

    private func lanePicker(_ title: String, run: ComparisonRun, selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            ForEach(Array(run.results.enumerated()), id: \.offset) { index, lane in
                Text("\(ComparePresentation.letter(index)) · \((lane.modelPath as NSString).lastPathComponent)")
                    .tag(lane.id).help(lane.modelPath)
            }
        }
    }

    @ViewBuilder private func results(_ report: RegressionReport, prompts: [PromptEntry]) -> some View {
        HStack {
            Text(report.verdict.rawValue.capitalized).font(WorkbenchTypography.section)
            Spacer()
            Button("Copy redacted JSON") { copy(report) }
        }
        Text("Checks all expected words or graded decisions. Human ratings remain separate. Copied results use row numbers and omit prompts, replies and model details.")
            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
        List {
            ForEach(report.reasons, id: \.self) { reason in Text(reason).foregroundStyle(WorkbenchColor.warning) }
            ForEach(report.rows) { row in
                HStack(alignment: .firstTextBaseline) {
                    Text("\(row.id)").monospacedDigit().frame(width: 28, alignment: .trailing)
                    VStack(alignment: .leading) {
                        Text(row.detail).font(WorkbenchTypography.emphasis)
                        if prompts.indices.contains(row.id - 1) {
                            Text(prompts[row.id - 1].text).lineLimit(2).textSelection(.enabled)
                        }
                    }
                    Spacer()
                    Text("\(row.baseline.rawValue) → \(row.candidate.rawValue)")
                    Text(row.deltaPercent.map { String(format: "%+.1f%%", $0) } ?? "—")
                        .monospacedDigit().frame(width: 76, alignment: .trailing)
                }.font(WorkbenchTypography.secondary)
            }
        }
    }

    private func copy(_ value: RegressionReport) {
        let selected = request
        guard selected == reviewed, let pair = selected.pair else { return }
        Task {
            do {
                guard try await read(pair.baseline.id) == pair, request == selected, report == value else {
                    throw WorkflowEvidenceError.invalid("The selected evidence changed. Reopen this check.")
                }
                let data = try JSONEncoder().encode(value)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
                message = "Copied redacted results."
            } catch { message = AppHost.render(error) }
        }
    }
}
