import Foundation

/// Verification reports saved in per-record transactions.
final class VerificationStore: Sendable {
    private let archive: RecordArchive<VerificationReport>
    var databaseURL: URL { archive.url }

    init(fileURL: URL) { archive = RecordArchive(baseURL: fileURL) }
    func load() throws -> [VerificationReport] { try archive.load() }
    func upsert(_ record: VerificationReport) throws { try archive.upsert(record) }

    static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        WorkbenchStatePaths.applicationSupport(fileManager: fileManager)
            .appendingPathComponent("verification-reports.json", isDirectory: false)
    }
}
