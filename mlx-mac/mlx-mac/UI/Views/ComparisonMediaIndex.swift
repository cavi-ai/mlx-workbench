import Foundation

/// Rebuilt from the value supplied by the coordinator, including progress for
/// the same run. Display order always comes from the snapshot and its lanes.
struct ComparisonMediaIndex: Sendable {
    let prompts: [PromptEntry]
    let entries: [String: PromptEntry]
    let results: [String: VariantResult]
    private let samples: [String: [String: [ComparisonSample]]]

    init(_ run: ComparisonRun) {
        prompts = ComparisonViewLogic.rows(for: run)
        entries = Dictionary(prompts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        results = Dictionary(run.results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        samples = results.mapValues { result in
            Dictionary(grouping: result.samples, by: \.promptID)
        }
    }

    func sample(lane: String, prompt: String) -> ComparisonSample? { samples[lane]?[prompt]?.first }
    func matching(lane: String, prompt: String) -> [ComparisonSample] { samples[lane]?[prompt] ?? [] }
}

/// A bounded serial reader. No filesystem operations take place in a cell body.
/// A changed file stays ineligible until the run is reopened and inspected again.
struct ComparisonFiles: Sendable {
    enum Status: Equatable, Sendable {
        case present(inode: UInt64, size: UInt64, modified: Date)
        case missing, unreadable, changed
        var available: Bool { if case .present = self { return true }; return false }
        var label: String {
            switch self {
            case .present: return "Available"
            case .missing: return "Output missing"
            case .unreadable: return "Output unreadable"
            case .changed: return "Output changed. Reopen to inspect."
            }
        }
    }

    private static let queue = DispatchQueue(label: "mlx-workbench.comparison-files", qos: .userInitiated)
    let runID: UUID
    let root: URL
    private(set) var states: [String: Status] = [:]
    private(set) var inputs: [String: ComparisonViewLogic.InputEvidence] = [:]
    private(set) var clips: [String: [ComparisonViewLogic.OutputClip]] = [:]
    private(set) var audio: [String: [ComparisonViewLogic.ListeningClip]] = [:]
    private(set) var listenable = Set<String>()

    static func inspect(_ run: ComparisonRun, store: ComparisonOutputStore, previous: Self? = nil) async -> Self {
        let stop = CLIInvocationCancellation()
        return await withTaskCancellationHandler {
            await WorkbenchIO.perform(on: queue) {
                collect(run, store: store, previous: previous, stop: stop)
            }
        } onCancel: { stop.cancel() }
    }

    private static func collect(_ run: ComparisonRun, store: ComparisonOutputStore, previous: Self?,
                                stop: CLIInvocationCancellation) -> Self {
        dispatchPrecondition(condition: .onQueue(queue))
        var files = Self(runID: run.id, root: store.root)
        let prior = previous?.runID == run.id && previous?.root == store.root ? previous : nil
        if run.effectiveMode.inputKind != nil {
            for entry in ComparisonViewLogic.rows(for: run) {
                guard !stop.isRequested else { return files }
                if files.inputs[entry.id] == nil {
                    files.inputs[entry.id] = ComparisonViewLogic.inputEvidence(for: run, entry: entry, store: store)
                }
            }
        }
        guard run.effectiveMode.outputKind != .text else { return files }
        let directories = [store.root, store.runDirectory(run.id)]
        let safe = directories.allSatisfy { directory in
            (try? FileManager.default.attributesOfItem(atPath: directory.path)[.type]) as? FileAttributeType == .typeDirectory
        }
        let unavailable: Status = !safe && FileManager.default.fileExists(atPath: store.runDirectory(run.id).path)
            ? .unreadable : .missing
        for result in run.results where result.error == nil {
            var seen = Set<String>()
            for sample in result.samples {
                guard !stop.isRequested else { return files }
                let first = seen.insert(sample.promptID).inserted
                guard sample.error == nil, let artifact = sample.artifact,
                      let url = store.artifactURL(runID: run.id, artifact: artifact) else { continue }
                if files.states[artifact] == nil {
                    var current = safe ? status(url) : unavailable
                    if let old = prior?.states[artifact], current.available, old != current { current = .changed }
                    files.states[artifact] = current
                }
                guard first, files.states[artifact]?.available == true else { continue }
                files.clips[sample.promptID, default: []].append(.init(modelPath: result.id, url: url))
                if run.effectiveMode.outputKind == .audio {
                    files.audio[sample.promptID, default: []].append(.init(modelPath: result.id, promptID: sample.promptID, url: url))
                    files.listenable.insert(result.id)
                }
            }
        }
        return files
    }

    private static func status(_ url: URL) -> Status {
        do {
            let info = try FileManager.default.attributesOfItem(atPath: url.path)
            guard info[.type] as? FileAttributeType == .typeRegular, FileManager.default.isReadableFile(atPath: url.path),
                  let id = info[.systemFileNumber] as? NSNumber, let size = info[.size] as? NSNumber,
                  let date = info[.modificationDate] as? Date else { return .unreadable }
            return .present(inode: id.uint64Value, size: size.uint64Value, modified: date)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return .missing }
        catch { return .unreadable }
    }
}
