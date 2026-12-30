import SwiftUI
import AppKit

// MARK: - IntakeWindow

/// The single Add from Hugging Face window; every entry point opens it by id.
enum IntakeWindow {
    static let id = "hf-intake"
}

// MARK: - IntakeMenuCommand

/// ⇧⌘V menu item: loads the pasteboard into the shared coordinator and opens
/// the one intake window.
struct IntakeMenuCommand: View {
    @ObservedObject var intake: IntakeCoordinator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Add from Hugging Face…") {
            intake.open(with: NSPasteboard.general.string(forType: .string))
            openWindow(id: IntakeWindow.id)
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])
    }
}

// MARK: - IntakeField (Prepare tab)

struct IntakeField: View {
    @ObservedObject var intake: IntakeCoordinator
    @Environment(\.openWindow) private var openWindow
    @State private var text = ""

    /// A slim row on the page canvas; the explanation lives in the help tag.
    var body: some View {
        HStack(spacing: WorkbenchSpacing.sm) {
            Text("Add from Hugging Face")
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.muted)
                .lineLimit(1)
            TextField("Paste a model link or org/name", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(open)
            Button("Check", action: open)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .help("Shows what the model is and how it converts before anything downloads. ⇧⌘V opens this from anywhere.")
    }

    private func open() {
        intake.open(with: text)
        openWindow(id: IntakeWindow.id)
    }
}

// MARK: - IntakeSheet

struct IntakeSheet: View {
    @ObservedObject var intake: IntakeCoordinator
    let appHost: AppHost
    let resources: SystemResourceMonitor
    let onRouteSelection: (AppRoute) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var readyPaths: Set<String> = []
    @State private var logOverride: Bool?
    @State private var selectedQBits: Int?

    /// `resources` lets a render hold the window at a fixed memory budget.
    init(
        intake: IntakeCoordinator,
        appHost: AppHost,
        resources: SystemResourceMonitor? = nil,
        onRouteSelection: @escaping (AppRoute) -> Void
    ) {
        self.intake = intake
        self.appHost = appHost
        self.resources = resources ?? appHost.resources
        self.onRouteSelection = onRouteSelection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack(spacing: WorkbenchSpacing.sm) {
                TextField("https://huggingface.co/org/name", text: $intake.sourceText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { intake.runTask { await intake.resolve() } }
                Button("Check") { intake.runTask { await intake.resolve() } }
                    .disabled(intake.isBusy || intake.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    activityLine
                    if let resolution = intake.resolution {
                        summary(resolution)
                        actions(resolution)
                        if let analysis = intake.analysis {
                            PortAnalysisPanel(intake: intake, analysis: analysis) {
                                dismiss()
                                onRouteSelection(.run)
                            }
                        }
                    } else if intake.activity == .idle {
                        Text(IntakeActivityPresentation.idleSentence)
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if IntakeLogPresentation.isVisible(activity: intake.activity, lines: intake.logTail) {
                        IntakeLogDisclosure(
                            title: IntakeLogPresentation.title(intake.activity),
                            lines: intake.logTail,
                            isExpanded: logBinding
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if intake.isBusy {
                    Button("Cancel", role: .destructive) { intake.cancel() }
                        .accessibilityIdentifier("intake-cancel")
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(
            minWidth: WorkbenchSize.Intake.minWidth, idealWidth: WorkbenchSize.Intake.idealWidth,
            minHeight: WorkbenchSize.Intake.minHeight, idealHeight: WorkbenchSize.Intake.idealHeight
        )
        .onChange(of: intake.resolution?.source.reference) { _, _ in
            selectedQBits = nil
        }
        .onChange(of: appHost.library.snapshot?.generatedAt, initial: true) {
            readyPaths = IntakeLibraryMatch.sourcePaths(in: appHost.library.snapshot)
        }
        .onChange(of: intake.activity) {
            logOverride = IntakeLogPresentation.override(logOverride, after: intake.activity)
        }
    }

    private func availableBitWidths(for resolution: IntakeResolution) -> [Int] {
        if let supported = resolution.qBits, !supported.isEmpty { return supported }
        if resolution.verdict == .gguf { return [2, 3, 4, 5, 6, 8, 16, 32] }
        if resolution.verdict == .convertible || resolution.verdict == .convertibleAfterInstall { return [4, 8] }
        return []
    }

    private func selectedGGUFPrecision(for resolution: IntakeResolution) -> SourcePrecision? {
        guard resolution.verdict == .gguf else { return nil }
        return SourcePrecision.parse(quantization: nil, filename: intake.selectedGGUF ?? resolution.source.file)
    }

    private func effectiveQBits(for resolution: IntakeResolution) -> Int {
        let choices = availableBitWidths(for: resolution)
        let preferred: Int
        if let selectedQBits, choices.contains(selectedQBits) {
            preferred = selectedQBits
        } else if choices.contains(appHost.config.qBits) {
            preferred = appHost.config.qBits
        } else {
            preferred = choices.first ?? appHost.config.qBits
        }
        if let precision = selectedGGUFPrecision(for: resolution),
           let allowed = precision.bestAllowedBits(preferred: preferred, among: choices) {
            return allowed
        }
        return preferred
    }

    private func isInLibrary(_ resolution: IntakeResolution) -> Bool {
        if IntakeLibraryMatch.path(for: resolution, readyPaths: readyPaths, selectedFile: intake.selectedGGUF) != nil {
            return true
        }
        return IntakeCoordinator.existingConversion(
            resolution,
            qBits: effectiveQBits(for: resolution),
            history: appHost.modelWorkflow.history,
            readyPaths: readyPaths
        ) != nil
    }

    private var logBinding: Binding<Bool> {
        Binding(
            get: {
                IntakeLogPresentation.isExpanded(override: logOverride, activity: intake.activity, lines: intake.logTail)
            },
            set: { logOverride = $0 }
        )
    }

    @State private var cleanupError: String?

    @ViewBuilder
    private var activityLine: some View {
        if let sentence = IntakeActivityPresentation.sentence(intake.activity) {
            HStack(spacing: WorkbenchSpacing.xs) {
                ProgressView().controlSize(.small)
                Text(sentence)
            }
        } else if case .failed(let message) = intake.activity {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                InlineMessage(kind: .error, text: message)
                if let incomplete = intake.incompleteDestinationPath, let resolution = intake.resolution {
                    Button("Move incomplete folder to Trash & retry") {
                        intake.runTask {
                            do {
                                cleanupError = nil
                                try await intake.trashIncompleteDestination(incomplete, outputDir: appHost.config.outputDir)
                                await finish(resolution)
                            } catch {
                                cleanupError = AppHost.render(error)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                if let cleanupError {
                    InlineMessage(kind: .error, text: cleanupError)
                }
            }
        }
    }

    private func summary(_ resolution: IntakeResolution) -> some View {
        let inLibrary = isInLibrary(resolution)
        let verdict = IntakeVerdictLine.make(resolution, inLibrary: inLibrary)
        let components = IntakePresentation.componentRows(resolution)
        return WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                    Text(resolution.source.reference)
                        .font(WorkbenchTypography.section)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: WorkbenchSpacing.sm)
                    if inLibrary {
                        Label("In Library", systemImage: "checkmark.circle.fill")
                            .font(WorkbenchTypography.emphasis)
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(WorkbenchColor.success)
                            .fixedSize()
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
                    Image(systemName: verdict.symbol)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(verdict.tone.color)
                        .accessibilityHidden(true)
                    Text(verdict.sentence)
                        .font(WorkbenchTypography.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                let bits = effectiveQBits(for: resolution)
                let bitChoices = availableBitWidths(for: resolution)
                let ggufPrecision = selectedGGUFPrecision(for: resolution)
                if !bitChoices.isEmpty {
                    if resolution.verdict == .gguf {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                            Text("Conversion precision")
                                .font(WorkbenchTypography.label)
                                .foregroundStyle(WorkbenchColor.muted)
                            ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xs) {
                                ForEach(bitChoices, id: \.self) { width in
                                    let isAllowed = ggufPrecision?.isAllowed(targetBits: width) ?? true
                                    let isSelected = bits == width
                                    let unavailable = ggufPrecision?.shortUnavailableTag(for: width)
                                    let disabledHelp = ggufPrecision?.disabledReason(for: width)
                                    let widthTitle = width >= 16 ? "FP\(width)" : "\(width)-bit"
                                    Button {
                                        selectedQBits = width
                                    } label: {
                                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                            Text(widthTitle)
                                                .font(WorkbenchTypography.emphasis)
                                                .foregroundStyle(isSelected ? WorkbenchColor.onAccentFill : (isAllowed ? WorkbenchColor.ink : WorkbenchColor.muted))
                                            if let unavailable {
                                                Text(unavailable)
                                                    .font(WorkbenchTypography.metadata)
                                                    .foregroundStyle(WorkbenchColor.muted)
                                            }
                                        }
                                        .padding(.horizontal, WorkbenchSpacing.sm)
                                        .padding(.vertical, WorkbenchSpacing.xs)
                                        .background(
                                            isSelected ? WorkbenchColor.accent : (isAllowed ? WorkbenchColor.surface : WorkbenchColor.well),
                                            in: RoundedRectangle(cornerRadius: WorkbenchRadius.control)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: WorkbenchRadius.control)
                                                .stroke(isSelected ? WorkbenchColor.accent : WorkbenchColor.hairline)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(intake.isBusy || !isAllowed)
                                    .help(disabledHelp ?? "Convert to MLX \(widthTitle)")
                                }
                            }
                        }
                    } else {
                        Picker("Conversion precision", selection: Binding(
                            get: { bits },
                            set: { selectedQBits = $0 }
                        )) {
                            ForEach(bitChoices, id: \.self) { width in
                                Text(width >= 16 ? "FP\(width)" : "\(width)-bit").tag(width)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 260, alignment: .leading)
                        .disabled(intake.isBusy)
                    }
                }
                if resolution.verdict == .gguf, let ggufPrecision, ggufPrecision.isQuantized {
                    let targetLabel = bits >= 16 ? "FP\(bits)" : "\(bits)-bit"
                    let betterFiles = ConversionQuantizationAdvisor.higherPrecisionGGUFFiles(
                        selected: intake.selectedGGUF,
                        files: resolution.files.gguf
                    )
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        InlineMessage(
                            kind: .warning,
                            text: "\(intake.selectedGGUF ?? "This GGUF") is already quantized (\(ggufPrecision.label)). Converting it to MLX \(targetLabel) re-quantizes weights and compounds quality loss. Prefer full-precision (FP16/BF16) weights or a published MLX build."
                        )
                        if let preferred = betterFiles.first {
                            let preferredLabel = SourcePrecision.parse(quantization: nil, filename: preferred.name)?.badgeText ?? "higher precision"
                            Button("Switch to \(preferred.name) (\(preferredLabel))") {
                                intake.selectedGGUF = preferred.name
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(intake.isBusy)
                        }
                    }
                }
                ReclaimFlowLayout(spacing: WorkbenchSpacing.lg, lineSpacing: WorkbenchSpacing.sm) {
                    ForEach(IntakePresentation.items(resolution, qBits: bits)) { item in
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                            Text(item.figure)
                                .font(item.isNumeric ? WorkbenchTypography.tabular : WorkbenchTypography.body)
                                .foregroundStyle(WorkbenchColor.ink)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(item.label)
                                .font(WorkbenchTypography.metadata)
                                .foregroundStyle(WorkbenchColor.muted)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                IntakeFitView(
                    resources: resources, resolution: resolution, qBits: bits,
                    selectedGGUF: intake.selectedGGUF,
                    reserveGB: appHost.config.fitReserveGB, hardware: appHost.hardwareProfile
                )
                ForEach(IntakePresentation.reasonTexts(resolution), id: \.self) { text in
                    InlineMessage(kind: .warning, text: text)
                }
                if resolution.verdict != .alreadyMLX,
                   let mlxBuilds = resolution.mlxConversions, !mlxBuilds.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        SectionTitle(text: "Published MLX builds available")
                        ForEach(Array(mlxBuilds.prefix(3))) { build in
                            HStack(alignment: .center, spacing: WorkbenchSpacing.sm) {
                                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                    Text(build.repo)
                                        .font(WorkbenchTypography.emphasis)
                                        .foregroundStyle(WorkbenchColor.ink)
                                    Text("\(build.downloads.formatted()) downloads · ready to run without conversion")
                                        .font(WorkbenchTypography.secondary)
                                        .foregroundStyle(WorkbenchColor.muted)
                                }
                                Spacer(minLength: WorkbenchSpacing.sm)
                                Button("Check") {
                                    intake.open(with: build.repo)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(intake.isBusy)
                            }
                        }
                    }
                }
                if !components.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        SectionTitle(text: "Components")
                        ForEach(components) { row in
                            IntakeComponentLine(
                                role: row.role, type: row.type, detail: row.detail,
                                detailColor: row.isMatched ? WorkbenchColor.muted : WorkbenchColor.warning
                            )
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func actions(_ resolution: IntakeResolution) -> some View {
        ReclaimFlowLayout(spacing: WorkbenchSpacing.sm, lineSpacing: WorkbenchSpacing.xs) {
            switch resolution.verdict {
            case .convertibleAfterInstall:
                Button("Install \(resolution.backend ?? "backend")") { intake.runTask { await intake.installBackend() } }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(intake.isBusy)
            case .convertible:
                Button(isInLibrary(resolution) ? "Open in Convert" : "Download and convert") { intake.runTask { await finish(resolution) } }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(intake.isBusy)
            case .alreadyMLX:
                if let backend = resolution.backend, !resolution.backendInstalled {
                    Button("Install \(backend)") { intake.runTask { await intake.installBackend() } }
                        .buttonStyle(.workbenchPrimary)
                        .disabled(intake.isBusy)
                } else {
                    Button(isInLibrary(resolution) ? "Show in Library" : "Download") { intake.runTask { await finish(resolution) } }
                        .buttonStyle(.workbenchPrimary)
                        .disabled(intake.isBusy)
                }
            case .gguf:
                Picker("File", selection: $intake.selectedGGUF) {
                    ForEach(resolution.files.gguf) { file in
                        let precisionNote = SourcePrecision.parse(quantization: nil, filename: file.name).map { " · \($0.badgeText)" } ?? ""
                        Text("\(file.name) · \(LibraryTablePresentation.byteCount(file.bytes))\(precisionNote)").tag(Optional(file.name))
                    }
                }
                .frame(maxWidth: 460)
                Button(isInLibrary(resolution) ? "Open in Convert" : "Download and convert") { intake.runTask { await finish(resolution) } }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(intake.isBusy || intake.selectedGGUF == nil)
            case .unknown:
                Button("Retry") { intake.runTask { await intake.resolve() } }
                    .disabled(intake.isBusy)
            case .blocked, .unsupported:
                EmptyView()
            }
            Link("Open on Hugging Face", destination: URL(string: resolution.source.url) ?? URL(string: "https://huggingface.co")!)
        }
    }

    private func finish(_ resolution: IntakeResolution) async {
        let bits = effectiveQBits(for: resolution)
        if let route = await appHost.reuseIntake(resolution, qBits: bits) {
            dismiss()
            onRouteSelection(route)
            return
        }
        let directory = appHost.intakeDownloadDirectory(for: resolution)
        guard let path = await intake.download(localDir: directory) else { return }
        if let route = await appHost.finishIntake(resolution, downloadedPath: path, selectedFile: intake.selectedGGUF, qBits: bits) {
            dismiss()
            onRouteSelection(route)
        }
    }
}

// MARK: - Fit

/// The estimated output's fit now. The only intake view that observes the memory monitor.
struct IntakeFitView: View {
    @ObservedObject var resources: SystemResourceMonitor
    let resolution: IntakeResolution
    let qBits: Int
    let selectedGGUF: String?
    let reserveGB: Double
    let hardware: HardwareProfile

    var body: some View {
        if let fit = IntakeFit.make(
            resolution, qBits: qBits, selectedGGUF: selectedGGUF, memory: resources.memory, hasProbed: resources.hasProbed,
            contextTokens: resources.contextTokens, reserveGB: reserveGB, hardware: hardware
        ) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                Text("Fit on this Mac")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                HStack(spacing: WorkbenchSpacing.xs) {
                    Image(systemName: fit.symbol)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(fit.tone.color)
                        .accessibilityHidden(true)
                    Text(fit.word)
                        .font(WorkbenchTypography.emphasis)
                        .foregroundStyle(fit.tone == .fits ? WorkbenchColor.ink : (fit.tone == .neutral ? WorkbenchColor.muted : fit.tone.color))
                        .redacted(reason: fit.state == .redacted ? .placeholder : [])
                }
                if fit.showsTrack {
                    DiscoverFitBar(fill: fit.fill, tone: fit.tone)
                        .frame(maxWidth: WorkbenchSize.Discover.barWidth)
                }
                Text(fit.detail)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(fit.accessibilityLabel)
        }
    }
}

// MARK: - Components

/// A component's role and type with what implements it; the detail wraps beneath when the row is narrow.
struct IntakeComponentLine: View {
    let role: String
    let type: String
    let detail: String
    let detailColor: Color

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                identity
                Spacer(minLength: WorkbenchSpacing.sm)
                detailText
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                identity
                detailText
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var identity: some View {
        HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
            Text(role)
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.ink)
            Text(type)
                .font(WorkbenchTypography.body)
                .foregroundStyle(WorkbenchColor.ink)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var detailText: some View {
        Text(detail)
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(detailColor)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Log

struct IntakeLogDisclosure: View {
    let title: String
    let lines: [String]
    @Binding var isExpanded: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ScrollView {
                Text(lines.isEmpty ? "No log output yet." : lines.joined(separator: "\n"))
                    .font(WorkbenchTypography.value)
                    .foregroundStyle(WorkbenchColor.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: WorkbenchSize.Prepare.logMaximumHeight)
        } label: {
            Text(title)
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.ink)
        }
    }
}

// MARK: - Tone

extension IntakeVerdictLine.Tone {
    var color: Color {
        switch self {
        case .positive: return WorkbenchColor.success
        case .neutral: return WorkbenchColor.accent
        case .warning: return WorkbenchColor.warning
        case .failure: return WorkbenchColor.failure
        }
    }
}
