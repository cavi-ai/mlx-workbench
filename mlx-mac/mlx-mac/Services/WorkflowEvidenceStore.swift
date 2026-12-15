import Foundation
import os

struct WorkflowImportPreview: Equatable, Sendable {
    let report: WorkflowReport
    let newRecords: [WorkflowEvidence]
    let duplicateCount: Int
    fileprivate let savedRecords: [WorkflowEvidence]
}

@MainActor
final class WorkflowEvidenceStore: ObservableObject {
    nonisolated static let maxBytes = 4 * 1024 * 1024
    nonisolated static let maxRecords = 2000
    @Published private(set) var records: [WorkflowEvidence] = []
    @Published private(set) var lastError: String?
    private let queue = DispatchQueue(label: "mlx-workbench.workflow-evidence", qos: .utility)
    private let fileURL: URL
    private var loaded = false
    private var loading: Task<Void, Never>?

    init(store: JSONStore<WorkflowEvidence>) {
        let url = store.url
        fileURL = url
        loading = Task { [weak self, queue] in
            let result = await WorkbenchIO.perform(on: queue) { Result {
                let saved = try JSONStore<WorkflowEvidence>(fileURL: url).load()
                try Self.validate(saved)
                return saved
            } }
            guard let self else { return }
            do {
                records = try result.get()
                loaded = true
            } catch { lastError = AppHost.render(error) }
        }
    }

    func waitUntilLoaded() async { await loading?.value }

    private func perform<Value: Sendable>(
        _ work: @escaping @Sendable (JSONStore<WorkflowEvidence>, CLIInvocationCancellation) throws -> Value
    ) async throws -> Value {
        await waitUntilLoaded()
        try Task.checkCancellation()
        guard loaded else { throw WorkflowEvidenceError.invalid("Saved evidence is unavailable. Repair it before importing.") }
        let url = fileURL
        let stop = CLIInvocationCancellation()
        return try await withTaskCancellationHandler {
            try await WorkbenchIO.perform(on: queue) { Result {
                guard !stop.isRequested else { throw CancellationError() }
                return try work(JSONStore(fileURL: url), stop)
            } }.get()
        } onCancel: { stop.cancel() }
    }

    // Check for a capture draft in the same pass as the report. These keys can coexist.
    private struct ImportDocument: Decodable {
        private enum Keys: String, CodingKey { case reportDraft }
        let report: WorkflowReport

        init(from decoder: Decoder) throws {
            guard try !decoder.container(keyedBy: Keys.self).contains(.reportDraft) else {
                throw WorkflowEvidenceError.invalid("this is a capture request, not measured evidence; fill and save its reportDraft object")
            }
            report = try WorkflowReport(from: decoder)
        }
    }

    nonisolated static func decode(_ data: Data) throws -> WorkflowReport {
        guard data.count <= maxBytes else { throw WorkflowEvidenceError.invalid("maximum file size is 4 MiB") }
        let decoder = JSONDecoder()
        // Keep the original millisecond rounding so reimported IDs compare exactly.
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let formats = OSAllocatedUnfairLock(uncheckedState: (fractional, ISO8601DateFormatter()))
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = formats.withLock({ $0.0.date(from: text) ?? $0.1.date(from: text) }) else {
                throw WorkflowEvidenceError.invalid("ISO8601 measuredAt")
            }
            return date
        }
        let report = try decoder.decode(ImportDocument.self, from: data).report
        try validate(report)
        return report
    }

    nonisolated static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let format = OSAllocatedUnfairLock(uncheckedState: fractional)
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(format.withLock { $0.string(from: date) })
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    nonisolated private static func validate(_ report: WorkflowReport) throws {
        guard report.schemaVersion == 1 else { throw WorkflowEvidenceError.invalid("unsupported schemaVersion") }
        try validate(report.records)
    }

    nonisolated private static func validate(_ records: [WorkflowEvidence]) throws {
        guard records.count <= maxRecords else { throw WorkflowEvidenceError.invalid("maximum 2000 records") }
        var ids = Set<UUID>()
        for record in records {
            try record.validate()
            guard ids.insert(record.id).inserted else { throw WorkflowEvidenceError.invalid("duplicate record id") }
        }
    }

    func importReport(_ data: Data) async throws -> Int {
        let preview = try await previewReport(data)
        return try await confirmImport(preview)
    }

    func previewReport(_ data: Data) async throws -> WorkflowImportPreview {
        try await preview { try Self.decode(data) }
    }

    func previewReport(_ report: WorkflowReport) async throws -> WorkflowImportPreview {
        try await preview {
            try Self.validate(report)
            return report
        }
    }

    func previewFile(_ url: URL) async throws -> WorkflowImportPreview {
        try await preview { try Self.readReport(url) }
    }

    private func preview(_ read: @escaping @Sendable () throws -> WorkflowReport) async throws -> WorkflowImportPreview {
        await waitUntilLoaded()
        let expected = records
        let preview = try await perform { store, stop in
            let report = try read()
            guard try store.load() == expected else {
                throw WorkflowEvidenceError.invalid("Saved evidence changed. Reopen Workbench before importing.")
            }
            let byID = Dictionary(uniqueKeysWithValues: expected.map { ($0.id, $0) })
            var added: [WorkflowEvidence] = []
            for record in report.records {
                guard !stop.isRequested else { throw CancellationError() }
                if let existing = byID[record.id] {
                    guard existing == record else { throw WorkflowEvidenceError.invalid("conflicting record id \(record.id)") }
                } else { added.append(record) }
            }
            guard expected.count + added.count <= Self.maxRecords else {
                throw WorkflowEvidenceError.invalid("maximum 2000 records")
            }
            return WorkflowImportPreview(report: report, newRecords: added,
                duplicateCount: report.records.count - added.count, savedRecords: expected)
        }
        try Task.checkCancellation()
        return preview
    }

    func confirmImport(_ preview: WorkflowImportPreview) async throws -> Int {
        let merged = try await perform { store, stop in
            let drift = WorkflowEvidenceError.invalid("Saved evidence changed after preview. Review the report again.")
            if preview.newRecords.isEmpty {
                guard try store.load() == preview.savedRecords else { throw drift }
                return preview.savedRecords
            }
            return try store.mutate { saved in
                guard saved == preview.savedRecords else { throw drift }
                saved.append(contentsOf: preview.newRecords)
                try Self.validate(saved)
                guard !stop.isRequested else { throw CancellationError() }
                return saved
            }
        }
        // Once the replace commits, publish the result even if cancellation races completion.
        if !preview.newRecords.isEmpty { records = merged }
        lastError = nil
        return preview.newRecords.count
    }

    nonisolated static func readReport(_ url: URL) throws -> WorkflowReport {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maxBytes + 1) ?? Data()
        return try decode(data)
    }
}
