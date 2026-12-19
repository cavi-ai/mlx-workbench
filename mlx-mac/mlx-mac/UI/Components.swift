import SwiftUI
import AppKit

// MARK: - Shared UI helpers for the workbench views

/// Parsed, structured representation of an inline notice, warning, or error.
struct UserNotice: Equatable {
    let kind: InlineMessage.Kind
    let title: String
    var detail: String? = nil
    var remediation: String? = nil
    var path: String? = nil
    var code: String? = nil

    static func from(_ error: Error, kind: InlineMessage.Kind = .error) -> UserNotice {
        if let bridge = error as? BridgeError {
            return fromParts(
                kind: kind,
                primary: bridge.message,
                secondary: bridge.remediation,
                code: bridge.code
            )
        }
        return fromMessage(error.localizedDescription, kind: kind)
    }

    static func fromMessage(_ raw: String, kind: InlineMessage.Kind = .error, code: String? = nil) -> UserNotice {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return UserNotice(kind: kind, title: "Operation failed.")
        }
        let lines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let primary = lines.first ?? trimmed
        let secondary = lines.dropFirst().joined(separator: " ")
        return fromParts(kind: kind, primary: primary, secondary: secondary.isEmpty ? nil : secondary, code: code)
    }

    private static func fromParts(kind: InlineMessage.Kind, primary: String, secondary: String?, code: String?) -> UserNotice {
        let extractedPath = extractPath(from: primary) ?? secondary.flatMap(extractPath(from:))
        return UserNotice(
            kind: kind,
            title: primary,
            detail: nil,
            remediation: secondary,
            path: extractedPath,
            code: code
        )
    }

    static func extractPath(from text: String) -> String? {
        let pattern = #"/(?:Users|Volumes|private|tmp|opt|Library)/[^\s,;)"']+"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        var candidate = String(text[range])
        while candidate.hasSuffix(".") || candidate.hasSuffix(":") {
            candidate.removeLast()
        }
        return candidate.isEmpty ? nil : candidate
    }
}

/// One inline message surface for errors, warnings, and confirmations.
struct InlineMessage: View {
    enum Kind: Equatable {
        case error, warning, success, info

        var color: Color {
            switch self {
            case .error: return WorkbenchColor.failure
            case .warning: return WorkbenchColor.warning
            case .success: return WorkbenchColor.success
            case .info: return WorkbenchColor.accent
            }
        }

        var symbol: String {
            switch self {
            case .error: return "xmark.octagon.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .success: return "checkmark.circle.fill"
            case .info: return "info.circle.fill"
            }
        }
    }

    let notice: UserNotice
    var action: (title: String, perform: () -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    init(kind: Kind, text: String, action: (title: String, perform: () -> Void)? = nil, onDismiss: (() -> Void)? = nil) {
        self.notice = UserNotice.fromMessage(text, kind: kind)
        self.action = action
        self.onDismiss = onDismiss
    }

    init(notice: UserNotice, action: (title: String, perform: () -> Void)? = nil, onDismiss: (() -> Void)? = nil) {
        self.notice = notice
        self.action = action
        self.onDismiss = onDismiss
    }

    var body: some View {
        HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
            Image(systemName: notice.kind.symbol)
                .font(WorkbenchTypography.label)
                .foregroundStyle(notice.kind.color)
                .frame(width: WorkbenchSize.MenuBar.smallIconChip, height: WorkbenchSize.MenuBar.smallIconChip)
                .background(notice.kind.color.opacity(.fill), in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                Text(notice.title)
                    .font(WorkbenchTypography.emphasis)
                    .foregroundStyle(WorkbenchColor.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = notice.detail, !detail.isEmpty {
                    Text(detail)
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let remediation = notice.remediation, !remediation.isEmpty {
                    Text(remediation)
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let path = notice.path {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Text(path)
                            .font(WorkbenchTypography.compactValue)
                            .foregroundStyle(WorkbenchColor.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: WorkbenchSpacing.xxs)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(path, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(WorkbenchTypography.metadata)
                        }
                        .buttonStyle(.borderless)
                        .help("Copy path")
                        .accessibilityLabel("Copy path")
                        Button {
                            let url = URL(fileURLWithPath: path)
                            if FileManager.default.fileExists(atPath: path) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            } else {
                                NSWorkspace.shared.open(url.deletingLastPathComponent())
                            }
                        } label: {
                            Image(systemName: "folder")
                                .font(WorkbenchTypography.metadata)
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")
                        .accessibilityLabel("Reveal in Finder")
                    }
                    .padding(.horizontal, WorkbenchSpacing.xs)
                    .padding(.vertical, WorkbenchSpacing.xxs)
                    .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let action {
                Button(action.title, action: action.perform)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if let onDismiss {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                .buttonStyle(.borderless)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(WorkbenchSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(notice.kind.color.opacity(.wash), in: RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous)
                .strokeBorder(notice.kind.color.opacity(.stroke), lineWidth: WorkbenchSpacing.hairline)
        }
    }
}

struct ErrorBanner: View {
    let text: String?
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        if let text, !text.isEmpty {
            InlineMessage(kind: .error, text: text, onDismiss: onDismiss)
        }
    }
}

struct WorkbenchStatus: Equatable {
    enum Tone: Equatable {
        case neutral
        case information
        case success
        case warning
        case failure
    }

    let label: String
    let tone: Tone
    /// Work is in flight right now; badges pulse while it is.
    let isLive: Bool

    static let idle = WorkbenchStatus(label: "Idle", tone: .neutral)
    static let pending = WorkbenchStatus(label: "Pending", tone: .warning)
    static let running = WorkbenchStatus(label: "Running", tone: .information, isLive: true)
    static let ready = WorkbenchStatus(label: "Ready", tone: .information)
    static let completed = WorkbenchStatus(label: "Completed", tone: .information)
    static let succeeded = WorkbenchStatus(label: "Completed", tone: .success)
    static let converted = WorkbenchStatus(label: "Converted", tone: .information)
    static let verified = WorkbenchStatus(label: "Verified", tone: .success)
    static let enabled = WorkbenchStatus(label: "Enabled", tone: .success)
    static let disabled = WorkbenchStatus(label: "Disabled", tone: .neutral)
    static let warning = WorkbenchStatus(label: "Warning", tone: .warning)
    static let failure = WorkbenchStatus(label: "Failed", tone: .failure)
    static let queued = WorkbenchStatus(label: "Queued", tone: .information)
    static let stopped = WorkbenchStatus(label: "Stopped", tone: .neutral)
    static let unknown = WorkbenchStatus(label: "Unknown", tone: .neutral)

    init(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonical = trimmed
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .lowercased()

        switch canonical {
        case "": self = .unknown
        case "pending": self = .pending
        case "running", "started", "active": self = .running
        case "converted": self = .converted
        case "ready", "ok": self = .ready
        case "completed", "done": self = .completed
        case "verified": self = .verified
        case "enabled": self = .enabled
        case "disabled": self = .disabled
        case "waiting", "gone", "warning", "unreadable", "issue":
            self = WorkbenchStatus(label: Self.displayLabel(for: trimmed), tone: .warning)
        case "failed", "failure", "error": self = .failure
        case "queued": self = .queued
        case "stopped": self = .stopped
        case "unknown": self = .unknown
        case "inspectingsource":
            self = WorkbenchStatus(label: "Inspecting Source", tone: .information, isLive: true)
        case "existingmodelfound":
            self = WorkbenchStatus(label: "Existing Model Found", tone: .success)
        case "previewing", "previewingconversion":
            self = WorkbenchStatus(label: canonical == "previewing" ? "Previewing" : "Previewing Conversion", tone: .information, isLive: true)
        case "readytoconfirm":
            self = WorkbenchStatus(label: "Ready to Confirm", tone: .warning)
        case "verifying":
            self = WorkbenchStatus(label: "Verifying", tone: .information, isLive: true)
        case "verificationfailed":
            self = WorkbenchStatus(label: "Verification Failed", tone: .failure)
        case "needsconversion":
            self = WorkbenchStatus(label: "Needs Conversion", tone: .warning)
        case "companion":
            self = WorkbenchStatus(label: "Companion", tone: .information)
        case "needsruntime":
            self = WorkbenchStatus(label: "Needs Runtime", tone: .warning)
        case "incompletecache":
            self = WorkbenchStatus(label: "Incomplete Cache", tone: .warning)
        case "unsupported":
            self = WorkbenchStatus(label: "Unsupported", tone: .warning)
        case "duplicate":
            self = WorkbenchStatus(label: "Duplicate", tone: .warning)
        case "quarantined":
            self = WorkbenchStatus(label: "Quarantined", tone: .neutral)
        case "available":
            self = WorkbenchStatus(label: "Available", tone: .success)
        case "low":
            self = WorkbenchStatus(label: "Low", tone: .warning)
        case "medium":
            self = WorkbenchStatus(label: "Medium", tone: .information)
        case "high":
            self = WorkbenchStatus(label: "High", tone: .information)
        default:
            // External tools can add states independently. Preserve their
            // actual value instead of laundering it into a false "Unknown".
            self = WorkbenchStatus(label: Self.displayLabel(for: trimmed), tone: .neutral)
        }
    }

    /// A state from outside the app, shown exactly as reported.
    static func verbatim(_ raw: String) -> WorkbenchStatus {
        WorkbenchStatus(label: raw, tone: .neutral)
    }

    init(label: String, tone: Tone, isLive: Bool = false) {
        self.label = label
        self.tone = tone
        self.isLive = isLive
    }

    private static func displayLabel(for rawValue: String) -> String {
        let separated = rawValue
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        var result = ""
        for character in separated {
            if character.isUppercase,
               let previous = result.last,
               previous.isLowercase || previous.isNumber {
                result.append(" ")
            }
            result.append(character)
        }
        return result
            .split(whereSeparator: \.isWhitespace)
            .map { word in word.prefix(1).uppercased() + word.dropFirst() }
            .joined(separator: " ")
    }

    var color: Color {
        switch tone {
        case .neutral: return WorkbenchColor.muted
        case .information: return WorkbenchColor.accent
        case .success: return WorkbenchColor.success
        case .warning: return WorkbenchColor.warning
        case .failure: return WorkbenchColor.failure
        }
    }
}

/// Capsule with a tone dot and a sentence-case label. The dot pulses while
/// the status is live; relabels cross-fade.
struct StatusBadge: View {
    let status: WorkbenchStatus
    /// False while the owning route is hidden, so live badges hold still.
    let pulses: Bool

    init(status: WorkbenchStatus, pulses: Bool = true) {
        self.status = status
        self.pulses = pulses
    }

    init(state: String) {
        self.status = WorkbenchStatus(rawValue: state)
        self.pulses = true
    }

    var body: some View {
        HStack(spacing: WorkbenchSpacing.xxs) {
            Circle()
                .fill(status.color)
                .frame(width: 6, height: 6)
                .livePulse(status.isLive && pulses)
            Text(status.label)
                .font(WorkbenchTypography.label)
                .lineLimit(1)
                .contentTransition(.interpolate)
        }
        .padding(.horizontal, WorkbenchSpacing.xs)
        .padding(.vertical, WorkbenchSpacing.xxxs)
        .foregroundStyle(status.color)
        .background(status.color.opacity(.fill), in: Capsule())
        .workbenchAnimation(value: status)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.label)
    }
}

struct StatusPill: View {
    let state: String

    var body: some View {
        StatusBadge(state: state)
    }
}

/// `plain` lifts a card one step off the canvas; `tinted` marks the one panel
/// on a page that holds the primary setup or recommendation.
enum WorkbenchSurfaceStyle {
    case plain
    case tinted
}

struct WorkbenchSurface<Content: View>: View {
    private let style: WorkbenchSurfaceStyle
    private let padding: CGFloat
    private let content: Content

    init(_ style: WorkbenchSurfaceStyle = .plain, padding: CGFloat = WorkbenchSpacing.surfaceInset, @ViewBuilder content: () -> Content) {
        self.style = style
        self.padding = padding
        self.content = content()
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous)
    }

    private var stroke: Color {
        style == .tinted ? WorkbenchColor.accent.opacity(.stroke) : WorkbenchColor.hairline
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(style == .tinted ? WorkbenchColor.accent.opacity(.wash) : WorkbenchColor.surface, in: shape)
            .overlay {
                RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous)
                    .strokeBorder(style == .tinted ? stroke : Color.clear, lineWidth: WorkbenchSpacing.hairline)
            }
    }
}

/// The header row every card uses: accent symbol, title, trailing accessory.
struct CardHeader<Accessory: View>: View {
    let title: String
    let systemImage: String
    private let accessory: Accessory

    init(_ title: String, systemImage: String, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.systemImage = systemImage
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
            Label {
                Text(title)
                    .font(WorkbenchTypography.cardTitle)
                    .foregroundStyle(WorkbenchColor.ink)
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(WorkbenchColor.accent)
            }
            Spacer(minLength: WorkbenchSpacing.xs)
            accessory
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isHeader)
    }
}

extension CardHeader where Accessory == EmptyView {
    init(_ title: String, systemImage: String) {
        self.init(title, systemImage: systemImage) { EmptyView() }
    }
}

/// A surface with a standard header above its content.
struct WorkbenchCard<Accessory: View, Content: View>: View {
    private let title: String
    private let systemImage: String
    private let style: WorkbenchSurfaceStyle
    private let accessory: Accessory
    private let content: Content

    init(
        _ title: String,
        systemImage: String,
        style: WorkbenchSurfaceStyle = .plain,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.style = style
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        WorkbenchSurface(style) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                CardHeader(title, systemImage: systemImage) { accessory }
                content
            }
        }
    }
}

extension WorkbenchCard where Accessory == EmptyView {
    init(
        _ title: String,
        systemImage: String,
        style: WorkbenchSurfaceStyle = .plain,
        @ViewBuilder content: () -> Content
    ) {
        self.init(title, systemImage: systemImage, style: style, accessory: { EmptyView() }, content: content)
    }
}

struct PreviewDictView: View {
    let value: [String: Any]
    var maxDepth: Int = 3

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            Text(text(for: value, depth: 0))
                .font(WorkbenchTypography.value)
                .foregroundStyle(WorkbenchColor.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 320)
    }

    private func text(for object: Any, depth: Int) -> String {
        if depth > maxDepth {
            return "<…>\n"
        }
        guard let dict = object as? [String: Any] else {
            return "\(nullSafe(object))\n"
        }
        var lines = ""
        let indent = String(repeating: "  ", count: depth)
        for key in dict.keys.sorted() {
            let value = dict[key]
            if let nested = value as? [String: Any] {
                lines += "\(indent)\(key):\n"
                lines += text(for: nested, depth: depth + 1)
            } else if let array = value as? [Any] {
                lines += "\(indent)\(key): [\(array.count) items]\n"
            } else {
                lines += "\(indent)\(key): \(nullSafe(value))\n"
            }
        }
        return lines
    }

    private func nullSafe(_ value: Any?) -> String {
        guard let value else { return "null" }
        if value is NSNull { return "null" }
        return "\(value)"
    }
}

/// Raw agent payloads stay inspectable but collapsed by default, so primary
/// surfaces show structured summaries instead of JSON dumps.
struct RawJSONDisclosure: View {
    let title: String
    let value: [String: Any]

    init(_ title: String = "Raw data", value: [String: Any]) {
        self.title = title
        self.value = value
    }

    var body: some View {
        DisclosureGroup {
            PreviewDictView(value: value)
                .padding(.top, WorkbenchSpacing.xxs)
        } label: {
            Text(title)
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.muted)
        }
    }
}

/// Guided runtime setup: one button that runs `make install` with a live
/// log tail, then re-probes. Hidden entirely when the app isn't running
/// from a checkout (no repo root to install into).
struct RuntimeCheckStatusView: View {
    var body: some View {
        HStack(spacing: WorkbenchSpacing.sm) {
            ProgressView().controlSize(.small)
            Text("Checking runtime…").font(WorkbenchTypography.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("runtime-check-status")
    }
}

struct RuntimeInstallView: View {
    @ObservedObject var installer: RuntimeInstaller
    let onFinished: () -> Void

    @State private var showConfirm = false

    var body: some View {
        if installer.repoRoot != nil {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.sm) {
                    Button("Install Runtime…") { showConfirm = true }
                        .buttonStyle(.workbenchPrimary)
                        .disabled(!installer.canInstallBaseRuntime)
                        .accessibilityIdentifier("runtime-install-start")
                }
                RuntimePrerequisitesView(installer: installer)
                RuntimeInstallStatusView(installer: installer)
            }
            .task(id: installer.repoRoot?.path) { await installer.refreshPrerequisites() }
            .confirmationDialog(
                "Install the convert/serve runtime?",
                isPresented: $showConfirm,
                titleVisibility: .visible
            ) {
                Button("Run make install") {
                    Task {
                        await installer.install()
                        if installer.runtimeReport != nil { onFinished() }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Runs `make install` in the selected engine's Workbench folder: prepares the Python 3.12 environment and downloads runtime packages. uv may also download Python 3.12. No models are downloaded. This can take several minutes.")
            }
        }
    }
}

private struct RuntimePrerequisitesView: View {
    @ObservedObject var installer: RuntimeInstaller

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            if installer.isCheckingPrerequisites {
                ProgressView("Checking installation prerequisites…").controlSize(.small)
            } else if let report = installer.prerequisites, report.root == installer.repoRoot?.path {
                Text(report.canInstall ? "Prerequisites found" : "Before installation")
                    .font(WorkbenchTypography.label)
                    .accessibilityIdentifier("runtime-prerequisites-status")
                Text(report.pythonSummary).font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if !report.canInstall {
                    Text("Complete the steps below, then recheck. Copy commands to run in Terminal; copying a command or opening a guide does not install anything.")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(report.issues, id: \.detail) { issue in
                    RuntimePrerequisiteIssueView(issue: issue)
                }
            }
            if installer.hasPrerequisiteCheck {
                Button("Recheck prerequisites") { Task { await installer.refreshPrerequisites() } }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(installer.isBusy)
                    .accessibilityIdentifier("runtime-prerequisites-recheck")
            }
        }
    }
}

private struct RuntimePrerequisiteIssueView: View {
    let issue: RuntimeInstallPrerequisites.Issue
    @State private var copiedCommand: String?

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            Text(issue.detail).font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.warning)
                .fixedSize(horizontal: false, vertical: true)
            if let command = issue.command {
                Text(command).font(WorkbenchTypography.compactValue).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button(copiedCommand == command ? "Copied" : "Copy command") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    if pasteboard.setString(command, forType: .string) { copiedCommand = command }
                }
                .buttonStyle(.bordered).controlSize(.small)
                .accessibilityIdentifier("runtime-prerequisite-copy-\(command)")
                .help("Copy this command to the clipboard to run yourself in Terminal")
            }
            if let guide = issue.guide {
                Link(destination: guide.url) {
                    Label(guide.title, systemImage: "arrow.up.right.square")
                }
                .font(WorkbenchTypography.secondary)
                .accessibilityIdentifier("runtime-prerequisite-guide-\(guide.rawValue)")
                .help("Open the official setup instructions in your browser")
            }
        }
    }
}

/// Shared by base-runtime and study installers so cancellation remains available
/// in the surface that started the installation.
struct RuntimeInstallStatusView: View {
    @ObservedObject var installer: RuntimeInstaller

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            if installer.state != .idle {
                ReclaimFlowLayout {
                    if installer.isBusy { ProgressView().controlSize(.small) }
                    Text(installer.summary)
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                        .accessibilityIdentifier("runtime-install-status")
                    if installer.canCancel {
                        Button("Cancel installation") { installer.cancel() }
                            .buttonStyle(.bordered).controlSize(.small)
                            .help("Stop this installer's processes. Installed files are kept; base tools are checked before retrying.")
                            .accessibilityIdentifier("runtime-install-cancel")
                    }
                }
                if let message = installer.recoveryMessage {
                    Text(message).font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let summary = installer.readinessSummary, let report = installer.runtimeReport {
                    Text(summary).font(WorkbenchTypography.secondary)
                        .foregroundStyle(report.ok ? WorkbenchColor.success : WorkbenchColor.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("runtime-install-readiness")
                    if !report.ok {
                        DisclosureGroup("Tool check details") {
                            Text(report.convert.message + "\n" + report.serve.message)
                                .font(WorkbenchTypography.metadata).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if !installer.logTail.isEmpty {
                DisclosureGroup("Install log") {
                    ScrollView {
                        Text(installer.logTail.joined(separator: "\n"))
                            .font(WorkbenchTypography.value)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }.frame(maxHeight: 160)
                }
            }
        }
    }
}

/// One label/value pair for a DetailGrid. Values are monospaced facts
/// (paths, hashes, numbers) unless marked prose.
struct DetailRow: Equatable {
    let label: String
    let value: String
    let prose: Bool

    init(_ label: String, _ value: String, prose: Bool = false) {
        self.label = label
        self.value = value
        self.prose = prose
    }
}

/// Right-aligned labels, left-aligned values, one grid so every row's label
/// column lines up.
struct DetailGrid: View {
    let rows: [DetailRow]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: WorkbenchSpacing.sm, verticalSpacing: WorkbenchSpacing.xs) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.label)
                        .font(WorkbenchTypography.label)
                        .foregroundStyle(WorkbenchColor.muted)
                        .gridColumnAlignment(.trailing)
                    Text(row.value)
                        .font(row.prose ? WorkbenchTypography.body : WorkbenchTypography.value)
                        .foregroundStyle(WorkbenchColor.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

struct SectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(WorkbenchTypography.section)
            .foregroundStyle(WorkbenchColor.ink)
    }
}

extension View {
    func formSection<SupplementalContent: View>(@ViewBuilder content: () -> SupplementalContent) -> some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                self
                content()
            }
        }
    }

    /// `.searchable` that only attaches while the route is active, so a
    /// mounted-but-hidden route never claims the toolbar's search field.
    @ViewBuilder
    func routeSearchable(text: Binding<String>, prompt: String, isActive: Bool) -> some View {
        if isActive {
            searchable(text: text, placement: .toolbar, prompt: prompt)
        } else {
            self
        }
    }
}
