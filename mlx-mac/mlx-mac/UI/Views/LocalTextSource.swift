import CryptoKit
import Darwin
import Foundation
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

enum LocalTextError: LocalizedError {
    case invalid, oversized, range, changed, destination, pdf, pdfLimit
    var errorDescription: String? {
        switch self {
        case .invalid: "Choose a readable text, Markdown or PDF file."
        case .pdf: "Choose an unlocked PDF with selectable text. Image-only pages need text recognition first."
        case .pdfLimit: "Choose a PDF up to 16 MiB and 100 pages with at most 256 KiB of extracted text."
        case .oversized: "Choose a file up to 256 KiB."
        case .range: "Choose a nonempty range up to 8 KiB."
        case .changed: "The source changed or is unavailable. Detach it or select the text again."
        case .destination: "The selected conversation or server changed. Review the text for the new destination."
        }
    }
}

struct LocalTextDocument: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let digest: String
    let bytes: Data
    let starts: [Int]
    static let limit = 256 * 1024
    private static let pdfLimit = 16 * 1024 * 1024
    private var pages: [(offset: Int, number: Int)] = []

    static func open(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        let result = await WorkbenchIO.perform { Result { try read(url) } }
        try Task.checkCancellation()
        return try result.get()
    }

    private static func read(_ url: URL) throws -> Self {
        guard url.isFileURL, ["txt", "md", "markdown", "pdf"].contains(url.pathExtension.lowercased()),
              !url.lastPathComponent.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw LocalTextError.invalid }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw LocalTextError.invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw LocalTextError.invalid }
        let pdf = url.pathExtension.lowercased() == "pdf"
        let maximum = pdf ? pdfLimit : limit
        guard info.st_size <= maximum else { throw pdf ? LocalTextError.pdfLimit : .oversized }
        let input = try file.read(upToCount: maximum + 1) ?? Data()
        guard input.count <= maximum, input.count == info.st_size else { throw LocalTextError.changed }
        var pages: [(offset: Int, number: Int)] = []
        let data: Data
        if pdf {
            guard let document = PDFDocument(data: input), !document.isLocked, document.allowsCopying,
                  document.pageCount > 0 else { throw LocalTextError.pdf }
            guard document.pageCount <= 100 else { throw LocalTextError.pdfLimit }
            var text = Data()
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index) else { throw LocalTextError.pdf }
                let content = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !content.isEmpty else { continue }
                let lines = content.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                guard lines.utf8.count < limit - text.count else { throw LocalTextError.pdfLimit }
                pages.append((text.count, index + 1))
                text.append(contentsOf: lines.utf8)
                text.append(10)
            }
            guard !text.isEmpty else { throw LocalTextError.pdf }
            data = text
        } else {
            data = input
        }
        guard !data.isEmpty, !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw LocalTextError.invalid }
        var starts = [0]
        for i in data.indices where data[i] == 10 && i + 1 < data.endIndex { starts.append(i + 1) }
        return Self(url: url, digest: LocalTextSource.hash(input), bytes: data, starts: starts, pages: pages)
    }

    func select(first: Int, last: Int, server: ServerInfo) throws -> LocalTextSource {
        guard first >= 1, last >= first, last <= starts.count else { throw LocalTextError.range }
        let lower = starts[first - 1], upper = last == starts.count ? bytes.count : starts[last]
        guard (1...8192).contains(upper - lower) else { throw LocalTextError.range }
        let text = String(decoding: bytes[lower..<upper], as: UTF8.self)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LocalTextError.range }
        return LocalTextSource(path: url.path, name: url.lastPathComponent, sha256: digest,
                               first: first, last: last, startByte: lower, endByte: upper, text: text,
                               destination: LocalTextSource.identity(server),
                               firstPage: pages.last { $0.offset <= lower }?.number,
                               lastPage: pages.last { $0.offset < upper }?.number)
    }
}

struct LocalTextSource: Codable, Equatable, Sendable {
    var path: String?
    let name: String
    let sha256: String
    let first: Int
    let last: Int
    let startByte: Int
    let endByte: Int
    let text: String
    let destination: String
    var firstPage: Int?
    var lastPage: Int?

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func identity(_ server: ServerInfo) -> String {
        let parts = [server.modelIdentity, server.path ?? "", server.runtime ?? "", server.serviceID ?? "", String(server.port ?? 0), String(server.pid ?? 0),
                     server.processStartedAt ?? "", server.startedAt ?? "", server.apiKeySHA256 ?? "", server.receipt ?? ""]
        return hash(Data(parts.joined(separator: "\0").utf8))
    }

    var valid: Bool {
        first > 0 && last >= first && startByte >= 0 && endByte <= LocalTextDocument.limit && endByte > startByte &&
            text.utf8.count == endByte - startByte && text.utf8.count <= 8192 &&
            !name.contains("/") && !name.isEmpty && name.utf8.count <= 1024 && (path?.utf8.count ?? 0) <= 4096 &&
            sha256.utf8.count == 64 && destination.utf8.count == 64
    }

    var location: String {
        guard let firstPage, let lastPage else { return "\(name) · lines \(first)–\(last)" }
        let pages = firstPage == lastPage ? "page \(firstPage)" : "pages \(firstPage)–\(lastPage)"
        return "\(name) · \(pages) · extracted lines \(first)–\(last)"
    }
    var context: String { "[Source · \(location)]\n\(text)\n[End source]" }

    func check(server: ServerInfo) async throws {
        guard destination == Self.identity(server) else { throw LocalTextError.destination }
        guard valid, let path, path.hasPrefix("/") else { throw LocalTextError.changed }
        do {
            let document = try await LocalTextDocument.open(URL(fileURLWithPath: path))
            guard try document.select(first: first, last: last, server: server) == self else { throw LocalTextError.changed }
        } catch is CancellationError { throw CancellationError() }
        catch { throw LocalTextError.changed }
    }
}

struct SourceReview: View {
    let document: LocalTextDocument
    let sessionID: UUID
    let server: ServerInfo
    @ObservedObject var coordinator: UseWorkspaceCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var first = "1"
    @State private var last: String
    @State private var issue: String?

    init(document: LocalTextDocument, sessionID: UUID, server: ServerInfo, coordinator: UseWorkspaceCoordinator) {
        self.document = document
        self.sessionID = sessionID
        self.server = server
        self.coordinator = coordinator
        _last = State(initialValue: String(min(20, document.starts.count)))
    }

    var body: some View {
        let selection = try? document.select(first: Int(first) ?? 0, last: Int(last) ?? 0, server: server)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Review source text").font(WorkbenchTypography.section)
            if document.url.pathExtension.lowercased() == "pdf" {
                Text("Only selectable text is included. Check the reading order. Images and pages without text are omitted.")
                    .font(WorkbenchTypography.secondary)
            }
            Text("\(document.url.lastPathComponent) · \(document.starts.count) lines").lineLimit(2)
            Text("Send to \(server.modelIdentity) · port \(server.port.map(String.init) ?? "unknown")")
                .font(WorkbenchTypography.emphasis).textSelection(.enabled)
            HStack {
                LabeledContent("First line") { TextField("First line", text: $first).labelsHidden() }
                LabeledContent("Last line") { TextField("Last line", text: $last).labelsHidden() }
            }
            if let selection {
                Text("\(selection.text.utf8.count) bytes selected · \(selection.sha256.prefix(12))")
                    .font(WorkbenchTypography.metadata)
                ScrollView {
                    Text(verbatim: selection.context).textSelection(.enabled).font(WorkbenchTypography.value)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { Text(LocalTextError.range.localizedDescription).foregroundStyle(WorkbenchColor.warning) }
            Spacer(minLength: 0)
            Text("Attach saves this excerpt and source location locally. Send includes the preview with this message. Later turns omit the excerpt. A retry checks the file again.")
                .font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
            if let issue { Text(issue).foregroundStyle(WorkbenchColor.warning) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(!coordinator.canChange)
                Spacer()
                Button("Attach excerpt") {
                    guard let selection else { return }
                    Task {
                        do { try await coordinator.setSource(selection, sessionID: sessionID); dismiss() }
                        catch { issue = error.localizedDescription }
                    }
                }.buttonStyle(.workbenchPrimary).disabled(selection == nil || !coordinator.canChange)
            }
        }.padding(WorkbenchSpacing.pageInset).frame(width: WorkbenchSize.Use.reviewWidth, height: WorkbenchSize.Use.reviewHeight)
            .interactiveDismissDisabled(!coordinator.canChange)
    }
}

struct SourceReferenceView: View {
    let source: LocalTextSource
    let server: ServerInfo?
    var detach: (() -> Void)?
    @Environment(\.scenePhase) private var scenePhase
    @State private var status = "Checking source…"
    @State private var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                ScrollView {
                    Text(verbatim: source.context).textSelection(.enabled).font(WorkbenchTypography.value)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: WorkbenchSize.Use.previewHeight)
                Text("\(source.firstPage == nil ? "Bytes" : "Extracted bytes") \(source.startByte)..<\(source.endByte) · SHA-256 \(source.sha256)")
                    .textSelection(.enabled).font(WorkbenchTypography.metadata)
                Button("Reveal source") {
                    guard let path = source.path else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }.disabled(source.path == nil)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Label(source.location, systemImage: "doc.plaintext").lineLimit(1)
                Text(detach == nil && !expanded ? "Saved excerpt" : status).foregroundStyle(WorkbenchColor.muted)
                if let detach { Button("Detach", action: detach).buttonStyle(.borderless) }
            }.font(WorkbenchTypography.secondary)
        }
        .task(id: Check(source: source, server: server, phase: scenePhase, expanded: expanded)) {
            guard scenePhase == .active, expanded || detach != nil else { return }
            guard let server else { status = "Select the reviewed server"; return }
            status = "Checking source…"
            do { try await source.check(server: server); try Task.checkCancellation(); status = "Source verified" }
            catch { if !Task.isCancelled { status = "Review source or endpoint" } }
        }
    }
    private struct Check: Equatable { let source: LocalTextSource; let server: ServerInfo?; let phase: ScenePhase; let expanded: Bool }
}
