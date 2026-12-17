import SwiftUI

// MARK: - Layout

/// Overview layout modes, derived from the measured content width (detail
/// column width minus the page gutters). Thresholds live in `WorkbenchSize`.
enum OverviewLayoutMode: Equatable {
    case compact
    case regular
    case wide

    init(contentWidth: CGFloat) {
        if contentWidth >= WorkbenchSize.twoColumnMinimum {
            self = .wide
        } else if contentWidth >= WorkbenchSize.heroRowMinimum {
            self = .regular
        } else {
            self = .compact
        }
    }

    /// The instrument and the Next Step panel share a row.
    var heroIsSideBySide: Bool { self != .compact }

    /// Watch alerts and recommendations sit in two columns.
    var usesTwoColumnLowerRow: Bool { self == .wide }

    static func showsTileCaptions(contentWidth: CGFloat) -> Bool {
        contentWidth >= WorkbenchSize.tileCaptionsMinimum
    }

    static func showsStageState(contentWidth: CGFloat) -> Bool {
        contentWidth >= WorkbenchSize.stageStateMinimum
    }

    static func showsBarLabels(instrumentWidth: CGFloat) -> Bool {
        instrumentWidth >= WorkbenchSize.barLabelsMinimum
    }

    static func foldsAlertActions(rowWidth: CGFloat) -> Bool {
        rowWidth < WorkbenchSize.alertRowMinimum
    }
}

struct OverviewContentWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = WorkbenchSize.assumedContentWidth

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Model budget

/// Pure math behind the Model Budget instrument. Budget is the available
/// memory estimate minus the configured reserve, clamped at zero; the fit
/// verdict comes from `ComparisonInsights.fitEstimate` with the same reserve
/// and context the Run tab uses. All sizes are decimal GB.
struct ModelBudgetPresentation: Equatable {
    enum Tone: Equatable {
        case neutral, fits, tight, wontFit
    }

    enum Fit: Equatable {
        case noModel
        case notEstimated(String)
        case estimated(FitVerdict)
    }

    struct Segments: Equatable {
        let inUse: Double
        let reserve: Double
        let budget: Double
    }

    let totalBytes: Int64?
    let availableBytes: Int64?
    let budgetBytes: Int64?
    let reserveGB: Double
    let contextTokens: Int
    let segments: Segments?
    let markerFraction: Double?
    let fit: Fit
    let reading: Reading
    /// Weights, KV cache and runtime overhead at `contextTokens`, set when the
    /// model has an estimated fit. The Library gauge fills from it.
    private(set) var neededBytes: Int64?

    /// What the lead region shows: a placeholder before the first probe,
    /// the unavailable state after a failed probe, or the live budget.
    enum Reading: Equatable {
        case loading, unavailable, live
    }

    /// What a fit verdict is for: a Library model, or a bare size such as a
    /// conversion's estimated output.
    struct Subject: Equatable {
        let bytes: Int64
        let parameters: String?
        let task: ModelTaskType?
        /// A size without a Library model has no task label; true withholds the verdict then.
        var requiresKnownTask = false

        /// Whether the task is one the fit math models at all.
        var supportsEstimate: Bool {
            ComparisonInsights.supportsFitEstimate(task: task) && !(requiresKnownTask && task == nil)
        }
    }

    init(memory: MemorySnapshot?, reserveGB: Double, contextTokens: Int, model: LibraryModel?, hardware: HardwareProfile, hasProbed: Bool = true) {
        self.init(
            memory: memory, reserveGB: reserveGB, contextTokens: contextTokens,
            subject: model.map { Subject(bytes: $0.item.bytes, parameters: $0.item.parameters, task: $0.item.task?.type) },
            hardware: hardware, hasProbed: hasProbed
        )
    }

    init(memory: MemorySnapshot?, reserveGB: Double, contextTokens: Int, subject: Subject?, hardware: HardwareProfile, hasProbed: Bool = true) {
        let reserve = max(0, reserveGB)
        if memory != nil {
            reading = .live
        } else {
            reading = hasProbed ? .unavailable : .loading
        }
        let reserveBytes = Int64(reserve * 1e9)
        self.reserveGB = reserve
        self.contextTokens = contextTokens

        if let memory, memory.totalBytes > 0 {
            let total = Double(memory.totalBytes)
            let budget = max(0, memory.availableBytes - reserveBytes)
            let reserved = min(reserveBytes, memory.availableBytes)
            totalBytes = memory.totalBytes
            availableBytes = memory.availableBytes
            budgetBytes = budget
            segments = Segments(
                inUse: Double(memory.unavailableBytes) / total,
                reserve: Double(reserved) / total,
                budget: Double(budget) / total
            )
        } else {
            totalBytes = hardware.memoryBytes
            availableBytes = nil
            budgetBytes = nil
            segments = nil
        }

        guard let subject else {
            fit = .noModel
            markerFraction = nil
            return
        }
        guard subject.supportsEstimate else {
            let type = subject.task?.title.lowercased() ?? "these"
            fit = .notEstimated("Fit not estimated for \(type) models")
            markerFraction = nil
            return
        }
        guard subject.bytes > 0 else {
            fit = .notEstimated("Fit not estimated: model size unavailable")
            markerFraction = nil
            return
        }
        let verdict = ComparisonInsights.fitEstimate(
            bytes: subject.bytes,
            parameters: subject.parameters,
            task: subject.task,
            hardware: hardware,
            memory: memory,
            contextTokens: contextTokens,
            reserveGB: reserve
        )
        if case .unknown(let reason) = verdict {
            fit = .notEstimated("Fit not estimated: \(reason)")
            markerFraction = nil
            return
        }
        fit = .estimated(verdict)
        let needed = FitAdvisor.neededBytes(modelBytes: subject.bytes, contextTokens: contextTokens, parameters: subject.parameters)
        neededBytes = needed
        if let segments, let budgetBytes, let totalBytes {
            let used = Double(min(needed, budgetBytes)) / Double(totalBytes)
            markerFraction = min(1, max(0, segments.inUse + segments.reserve + used))
        } else {
            markerFraction = nil
        }
    }

    var hasReading: Bool { segments != nil }

    /// "12.4": the lead numeral.
    var leadText: String? {
        budgetBytes.map { Self.gb($0) }
    }

    var unitText: String { "GB" }

    var contextText: String { "\(Self.tokens(contextTokens))-token context" }

    var reserveText: String { String(format: "%g", reserveGB) }

    var caption: String {
        if let totalBytes, hasReading {
            return "of \(Self.gb(totalBytes)) GB unified memory · \(reserveText) GB reserve · \(contextText)"
        }
        if let totalBytes {
            return "\(Self.gb(totalBytes)) GB unified memory · \(reserveText) GB reserve"
        }
        return "Unified memory size unknown · \(reserveText) GB reserve"
    }

    /// Caption when the instrument is narrow: the context clause drops.
    var compactCaption: String {
        if let totalBytes {
            return "of \(Self.gb(totalBytes)) GB · \(reserveText) GB reserve"
        }
        return "\(reserveText) GB reserve"
    }

    var unavailableText: String { "Memory reading unavailable" }

    var inUseLabel: String { availableBytes != nil ? "In use \(Self.gb(inUseBytes)) GB" : "In use" }
    var reserveLabel: String { "Reserve \(reserveText) GB" }
    var budgetLabel: String { budgetBytes.map { "Budget \(Self.gb($0)) GB" } ?? "Budget" }

    struct SegmentLabel: Equatable {
        let text: String
        let leadingFraction: Double
    }

    static let placeholderLead = "00.0"

    static let placeholderLabels: [SegmentLabel] = [
        SegmentLabel(text: "In use 00.0 GB", leadingFraction: 0),
        SegmentLabel(text: "Reserve 0 GB", leadingFraction: 0.4),
        SegmentLabel(text: "Budget 00.0 GB", leadingFraction: 0.5),
    ]

    /// Value labels, each anchored at its own segment's leading edge.
    var segmentLabels: [SegmentLabel] {
        guard let segments else { return [] }
        return [
            SegmentLabel(text: inUseLabel, leadingFraction: 0),
            SegmentLabel(text: reserveLabel, leadingFraction: segments.inUse),
            SegmentLabel(text: budgetLabel, leadingFraction: segments.inUse + segments.reserve),
        ]
    }

    private var inUseBytes: Int64 {
        guard let totalBytes, let availableBytes else { return 0 }
        return max(0, totalBytes - availableBytes)
    }

    var verdictText: String {
        switch fit {
        case .noModel:
            return "Select a model in Library to check fit."
        case .notEstimated(let sentence):
            return sentence
        case .estimated(let verdict):
            switch verdict {
            case .fits(let headroom):
                return "Fits with \(Self.gb(headroom)) GB to spare"
            case .tight(let headroom):
                return "Tight: \(Self.gb(headroom)) GB to spare"
            case .wontFit(let deficit, let suggestion):
                var text = "Won't fit: \(Self.gb(deficit)) GB short"
                if let suggestion { text += "; \(Self.tokens(suggestion)) tokens would fit" }
                return text
            case .unknown(let reason):
                return "Fit not estimated: \(reason)"
            }
        }
    }

    var tone: Tone {
        guard case .estimated(let verdict) = fit else { return .neutral }
        switch verdict {
        case .fits: return .fits
        case .tight: return .tight
        case .wontFit: return .wontFit
        case .unknown: return .neutral
        }
    }

    /// The verdict in one word: "Fits", "Tight" or "Won't fit".
    var verdictWord: String? {
        switch tone {
        case .fits: return "Fits"
        case .tight: return "Tight"
        case .wontFit: return "Won't fit"
        case .neutral: return nil
        }
    }

    /// How much of the model budget the model needs, 0...1. A budget of zero
    /// or less is a full gauge: nothing fits.
    var fitFraction: Double? {
        guard case .estimated = fit, let neededBytes, let budgetBytes else { return nil }
        guard budgetBytes > 0 else { return 1 }
        return min(1, max(0, Double(neededBytes) / Double(budgetBytes)))
    }

    var verdictSymbol: String {
        switch tone {
        case .fits: return "checkmark.circle"
        case .tight: return "exclamationmark.triangle"
        case .wontFit: return "xmark.octagon"
        case .neutral: return "questionmark.circle"
        }
    }

    private var spokenVerdict: String {
        var text = verdictText.lowercased()
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    var accessibilityLabel: String {
        switch reading {
        case .loading:
            return "Model budget: reading memory, \(reserveText) GB reserve"
        case .unavailable:
            return "Model budget: memory reading unavailable, \(reserveText) GB reserve, \(spokenVerdict)"
        case .live:
            guard let budgetBytes, let totalBytes, let availableBytes else { return "Model budget" }
            return "Model budget about \(Self.gb(budgetBytes)) GB: \(Self.gb(availableBytes)) GB available minus \(reserveText) GB reserve of \(Self.gb(totalBytes)) GB unified memory at \(contextText), \(spokenVerdict)."
        }
    }

    static func gb(_ bytes: Int64) -> String { String(format: "%.1f", Double(bytes) / 1e9) }
    static func gb(_ value: Double) -> String { String(format: "%.1f", value) }

    static func tokens(_ count: Int) -> String {
        count > 0 && count % 1024 == 0 ? "\(count / 1024)K" : "\(count)"
    }
}

extension ModelBudgetPresentation.Tone {
    /// The one mapping from a fit tone to a color, shared by Overview and Library.
    var color: Color {
        switch self {
        case .neutral: return WorkbenchColor.muted
        case .fits: return WorkbenchColor.accent
        case .tight: return WorkbenchColor.warning
        case .wontFit: return WorkbenchColor.failure
        }
    }
}

private struct SegmentLeadingKey: LayoutValueKey {
    static let defaultValue: Double = 0
}

private extension View {
    func segmentLeading(_ fraction: Double) -> some View {
        layoutValue(key: SegmentLeadingKey.self, value: fraction)
    }
}

/// Places each label at its segment's leading edge; a label never overlaps
/// the one before it and never leaves the row.
struct SegmentLabelsLayout: Layout {
    /// Left edges for labels wanting `desired` positions, in order.
    static func origins(desired: [CGFloat], widths: [CGFloat], total: CGFloat, gap: CGFloat) -> [CGFloat] {
        var cursor: CGFloat = 0
        var result: [CGFloat] = []
        for (want, width) in zip(desired, widths) {
            let x = min(max(want, cursor), max(0, total - width))
            result.append(x)
            cursor = x + width + gap
        }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let desired = subviews.map { bounds.width * CGFloat($0[SegmentLeadingKey.self]) }
        let xs = Self.origins(desired: desired, widths: sizes.map(\.width), total: bounds.width, gap: WorkbenchSpacing.sm)
        for (subview, x) in zip(subviews, xs) {
            subview.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY), anchor: .topLeading, proposal: .unspecified)
        }
    }
}

/// Capacity bar: in use, reserve and budget on a recessed track, with the
/// selected model's footprint marked from the start of the budget segment.
struct CapacityBar: View {
    let presentation: ModelBudgetPresentation
    var isCompact = false

    private var markerColor: Color { WorkbenchColor.ink }
    private var trackHeight: CGFloat { isCompact ? WorkbenchSize.barHeightCompact : WorkbenchSize.barHeight }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous)
                        .fill(WorkbenchColor.well)
                    if let segments = presentation.segments {
                        let parts: [(fraction: Double, color: Color)] = [
                            (segments.inUse, WorkbenchColor.muted.opacity(.stroke)),
                            (segments.reserve, WorkbenchColor.muted.opacity(.fill)),
                            (segments.budget, WorkbenchColor.accent),
                        ].filter { $0.fraction > 0 }
                        let usable = max(0, width - WorkbenchSize.barGap * CGFloat(max(0, parts.count - 1)))
                        HStack(spacing: WorkbenchSize.barGap) {
                            ForEach(parts.indices, id: \.self) { index in
                                RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous)
                                    .fill(parts[index].color)
                                    .frame(width: usable * parts[index].fraction)
                            }
                        }
                    }
                }
                .frame(height: trackHeight)
                if let marker = presentation.markerFraction {
                    RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous)
                        .fill(markerColor)
                        .frame(width: WorkbenchSize.markerWidth, height: trackHeight + WorkbenchSize.markerOverhang * 2)
                        .offset(x: max(0, min(width - WorkbenchSize.markerWidth, width * marker - WorkbenchSize.markerWidth / 2)))
                }
            }
            .workbenchAnimation(WorkbenchMotion.standard, value: presentation.segments)
            .workbenchAnimation(WorkbenchMotion.standard, value: presentation.markerFraction)
        }
        .frame(height: trackHeight + WorkbenchSize.markerOverhang * 2)
        .accessibilityHidden(true)
    }
}

/// The one view that observes the live memory monitor; the page around it
/// does not re-evaluate on each reading.
struct ModelBudgetInstrument: View {
    @ObservedObject var resources: SystemResourceMonitor
    let reserveGB: Double
    let model: LibraryModel?
    let hardware: HardwareProfile
    let availableWidth: CGFloat

    private var presentation: ModelBudgetPresentation {
        ModelBudgetPresentation(
            memory: resources.memory,
            reserveGB: reserveGB,
            contextTokens: resources.contextTokens,
            model: model,
            hardware: hardware,
            hasProbed: resources.hasProbed
        )
    }

    var body: some View {
        let budget = presentation
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                HStack(spacing: WorkbenchSpacing.sm) {
                    Label("Model budget", systemImage: "memorychip")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                        .symbolRenderingMode(.hierarchical)
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Picker("Context", selection: $resources.contextTokens) {
                        ForEach(Array(Set(SystemResourceMonitor.contextOptions + [resources.contextTokens])).sorted(), id: \.self) { tokens in
                            Text(RunContext.title(tokens)).tag(tokens)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                    .help("Context length used for this memory fit estimate.")
                }
                lead(budget)
                Text(OverviewLayoutMode.showsBarLabels(instrumentWidth: availableWidth) ? budget.caption : budget.compactCaption)
                .fixedSize(horizontal: false, vertical: true)
                .font(WorkbenchTypography.metadata)
                .foregroundStyle(WorkbenchColor.muted)
                CapacityBar(presentation: budget)
                if budget.reading != .unavailable && OverviewLayoutMode.showsBarLabels(instrumentWidth: availableWidth) {
                    segmentValues(budget)
                }
                verdictLine(budget)
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(budget.accessibilityLabel)
    }

    @ViewBuilder
    private func lead(_ budget: ModelBudgetPresentation) -> some View {
        if budget.reading != .unavailable {
            HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
                Text(budget.leadText ?? ModelBudgetPresentation.placeholderLead)
                    .font(WorkbenchTypography.hero)
                    .foregroundStyle(WorkbenchColor.accent)
                    .contentTransition(.numericText())
                    .redacted(reason: budget.reading == .loading ? .placeholder : [])
                Text(budget.unitText)
                    .font(WorkbenchTypography.body)
                    .foregroundStyle(WorkbenchColor.muted)
            }
            .workbenchAnimation(value: budget.budgetBytes)
        } else {
            HStack(spacing: WorkbenchSpacing.sm) {
                Image(systemName: "memorychip")
                    .font(WorkbenchTypography.display)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(WorkbenchColor.muted)
                Text(budget.unavailableText)
                    .font(WorkbenchTypography.section)
                    .foregroundStyle(WorkbenchColor.ink)
            }
        }
    }

    private func segmentValues(_ budget: ModelBudgetPresentation) -> some View {
        SegmentLabelsLayout {
            ForEach(budget.reading == .loading ? ModelBudgetPresentation.placeholderLabels : budget.segmentLabels, id: \.text) { label in
                Text(label.text)
                    .lineLimit(1)
                    .segmentLeading(label.leadingFraction)
            }
        }
        .redacted(reason: budget.reading == .loading ? .placeholder : [])
        .font(WorkbenchTypography.metadata)
        .foregroundStyle(WorkbenchColor.muted)
    }

    private func verdictLine(_ budget: ModelBudgetPresentation) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
            Image(systemName: budget.verdictSymbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(budget.tone.color)
            Text(budget.verdictText)
                .font(WorkbenchTypography.body)
                .foregroundStyle(budget.tone == .neutral ? WorkbenchColor.muted : WorkbenchColor.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Next step

struct NextStepPanel: View {
    let action: HomeNextAction
    let perform: () -> Void

    var body: some View {
        WorkbenchSurface(.tinted) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Label("Next step", systemImage: "arrow.forward.circle")
                    .font(WorkbenchTypography.label)
                    .foregroundStyle(WorkbenchColor.accent)
                    .symbolRenderingMode(.hierarchical)
                Text(action.title)
                    .font(WorkbenchTypography.section)
                    .foregroundStyle(WorkbenchColor.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(action.reason)
                    .font(WorkbenchTypography.body)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: WorkbenchSpacing.xs)
                Button(action.buttonTitle, action: perform)
                    .buttonStyle(.workbenchPrimary)
                    .accessibilityIdentifier("overview-next-action")
                    .accessibilityHint(action.title)
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }
}

// MARK: - Flight path

enum ModelFlightStageTone: Equatable {
    case neutral, accent, warning, failure
}

extension ModelFlightStageState {
    var tone: ModelFlightStageTone {
        switch self {
        case .pending: return .neutral
        case .active, .complete: return .accent
        case .attention: return .warning
        case .failed: return .failure
        }
    }

    var color: Color {
        switch tone {
        case .neutral: return WorkbenchColor.muted
        case .accent: return WorkbenchColor.accent
        case .warning: return WorkbenchColor.warning
        case .failure: return WorkbenchColor.failure
        }
    }
}

extension ModelFlightPathPresentation {
    /// Index of the last complete stage; the track fills with accent up to it.
    var lastCompleteIndex: Int? {
        stages.lastIndex { $0.state == .complete }
    }
}

struct FlightPathPanel: View {
    let model: LibraryModel?
    var models: [LibraryModel] = []
    let flightPath: ModelFlightPathPresentation
    let showsStateText: Bool
    let chooseModel: () -> Void
    var onSelectModel: ((String) -> Void)? = nil
    var onSelectStage: ((ModelFlightStage) -> Void)? = nil

    var body: some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                header
                if model == nil {
                    emptyState
                } else {
                    stepper
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack(spacing: WorkbenchSpacing.sm) {
                Text("Flight path")
                    .font(WorkbenchTypography.label)
                    .foregroundStyle(WorkbenchColor.muted)
                Spacer(minLength: WorkbenchSpacing.xs)
                if let onSelectModel, !models.isEmpty {
                    Menu("Switch model…") {
                        ForEach(models, id: \.item.path) { candidate in
                            Button {
                                onSelectModel(candidate.item.path)
                            } label: {
                                if candidate.item.path == model?.item.path {
                                    Label(candidate.displayName, systemImage: "checkmark")
                                } else {
                                    Text(candidate.displayName)
                                }
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.small)
                    .fixedSize()
                }
            }
            if let model {
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.md) {
                    Text(model.displayName)
                        .font(WorkbenchTypography.section)
                        .foregroundStyle(WorkbenchColor.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    if let path = flightPath.modelPath {
                        let cleanPath = HFRepoID.forPath(path) ?? (path as NSString).abbreviatingWithTildeInPath
                        Text(cleanPath)
                            .font(WorkbenchTypography.compactValue)
                            .foregroundStyle(WorkbenchColor.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(path)
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        HStack(spacing: WorkbenchSpacing.md) {
            Image(systemName: "books.vertical")
                .font(WorkbenchTypography.display)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(WorkbenchColor.muted)
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                Text("No model selected")
                    .font(WorkbenchTypography.section)
                    .foregroundStyle(WorkbenchColor.ink)
                Text(models.isEmpty ? "Choose a model in Library to see how far it has come." : "Switch to a model above or open Library to see how far it has come.")
                    .font(WorkbenchTypography.body)
                    .foregroundStyle(WorkbenchColor.muted)
            }
            Spacer(minLength: WorkbenchSpacing.md)
            Button("Choose in Library", action: chooseModel)
                .buttonStyle(.bordered)
        }
    }

    private var stepper: some View {
        FlightTrackView(
            nodes: flightPath.stages.map { stage in
                FlightTrackNode(
                    id: stage.stage.rawValue,
                    title: stage.stage.title,
                    symbol: stage.stage.symbolName,
                    state: stage.state,
                    detail: stage.detail,
                    pulses: stage.state == .active,
                    action: onSelectStage.map { callback in { callback(stage.stage) } }
                )
            },
            showsStateText: showsStateText,
            accessibilityTitle: "Model flight path"
        )
    }
}

/// The one relative-time formatter: Library's modified column and Overview's
/// captions both read it, as do the Activity rows.
enum WorkbenchRelativeTime {
    static func text(for date: Date, style: RelativeDateTimeFormatter.UnitsStyle, now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = style
        // A date within a minute of `now`, either side, reads as the present.
        if abs(date.timeIntervalSince(now)) <= 60 { return "just now" }
        return formatter.localizedString(for: date, relativeTo: now)
    }
}

/// One stop on a flight track: Overview's model stages and Prepare's
/// conversion pipeline both draw through `FlightTrackView`.
struct FlightTrackNode: Equatable, Identifiable {
    let id: String
    let title: String
    let symbol: String
    let state: ModelFlightStageState
    let detail: String
    /// Only an active node can pulse, and only while work is in flight.
    let pulses: Bool
    /// The stage does not apply to this run; drawn dashed, never as pending.
    var isNotApplicable = false
    var action: (() -> Void)? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.symbol == rhs.symbol
            && lhs.state == rhs.state && lhs.detail == rhs.detail
            && lhs.pulses == rhs.pulses && lhs.isNotApplicable == rhs.isNotApplicable
    }
}

/// The one node-and-connector stepper: complete nodes fill with accent, the
/// track fills up to the last complete node.
struct FlightTrackView: View {
    let nodes: [FlightTrackNode]
    let showsStateText: Bool
    let accessibilityTitle: String
    /// Smallest column width; nil lets the columns share the row equally.
    var columnMinimum: CGFloat?
    /// A row-sized track: bare nodes and connectors, one accessibility element named by `accessibilityTitle`.
    var compact = false

    private var lastComplete: Int? {
        nodes.lastIndex { $0.state == .complete }
    }

    var body: some View {
        let lastComplete = lastComplete
        if compact {
            compactTrack(lastComplete: lastComplete)
        } else {
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(nodes.enumerated()), id: \.element.id) { index, item in
                    column(item, index: index, lastComplete: lastComplete)
                }
            }
            .workbenchAnimation(WorkbenchMotion.standard, value: lastComplete)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(accessibilityTitle)
        }
    }

    private func compactTrack(lastComplete: Int?) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(nodes.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    Rectangle()
                        .fill((lastComplete.map { index <= $0 } ?? false) ? WorkbenchColor.accent : WorkbenchColor.hairline)
                        .frame(width: WorkbenchSize.Activity.connector, height: WorkbenchSize.stageTrack)
                }
                compactNode(item)
            }
        }
        .workbenchAnimation(WorkbenchMotion.standard, value: lastComplete)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle)
    }

    @ViewBuilder
    private func compactNode(_ item: FlightTrackNode) -> some View {
        let size = WorkbenchSize.Activity.nodeCompact
        if item.isNotApplicable {
            Circle()
                .strokeBorder(WorkbenchColor.muted, style: StrokeStyle(lineWidth: WorkbenchSize.stageTrack, dash: [WorkbenchSpacing.xxxs, WorkbenchSpacing.xxxs]))
                .frame(width: size, height: size)
        } else if item.state == .complete {
            Circle().fill(WorkbenchColor.accent).frame(width: size, height: size)
        } else {
            Circle()
                .fill(item.state.tone == .neutral ? Color.clear : item.state.color.opacity(.fill))
                .overlay { Circle().strokeBorder(item.state.color, lineWidth: WorkbenchSize.stageTrack) }
                .frame(width: size, height: size)
                .livePulse(item.state == .active && item.pulses)
        }
    }

    private func column(_ item: FlightTrackNode, index: Int, lastComplete: Int?) -> some View {
        let filledLeft = lastComplete.map { index <= $0 } ?? false
        let filledRight = lastComplete.map { index < $0 } ?? false
        let columnContent = VStack(spacing: WorkbenchSpacing.xs) {
            HStack(spacing: 0) {
                track(filled: filledLeft, visible: index > 0)
                node(item)
                track(filled: filledRight, visible: index < nodes.count - 1)
            }
            Text(item.title)
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.ink)
                .lineLimit(1)
            if showsStateText {
                Text(item.isNotApplicable ? Self.notApplicableLabel : item.state.label)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(item.state.tone == .neutral || item.state.tone == .accent ? WorkbenchColor.muted : item.state.color)
                    .lineLimit(1)
            }
        }
        return Group {
            if let action = item.action {
                Button(action: action) { columnContent }
                    .buttonStyle(.plain)
            } else {
                columnContent
            }
        }
        .frame(minWidth: columnMinimum)
        .frame(maxWidth: .infinity)
        .help(item.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(for: item))
    }

    static let notApplicableLabel = "Not applicable"

    static func accessibilityLabel(for item: FlightTrackNode) -> String {
        let base = item.title + ": " + (item.isNotApplicable ? notApplicableLabel : item.state.label)
        return item.detail.isEmpty ? base : base + ". " + item.detail
    }

    private func track(filled: Bool, visible: Bool) -> some View {
        Rectangle()
            .fill(visible ? (filled ? WorkbenchColor.accent : WorkbenchColor.hairline) : Color.clear)
            .frame(height: WorkbenchSize.stageTrack)
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func node(_ item: FlightTrackNode) -> some View {
        let symbol = Image(systemName: item.symbol)
            .font(WorkbenchTypography.emphasis)
            .symbolRenderingMode(.hierarchical)
        switch item.state {
        case .complete:
            symbol
                .foregroundStyle(WorkbenchColor.onAccentFill)
                .frame(width: WorkbenchSize.stageNode, height: WorkbenchSize.stageNode)
                .background(WorkbenchColor.accent, in: Circle())
        case .active:
            symbol
                .foregroundStyle(item.state.color)
                .frame(width: WorkbenchSize.stageNode, height: WorkbenchSize.stageNode)
                .background(item.state.color.opacity(.fill), in: Circle())
                .overlay { Circle().strokeBorder(item.state.color, lineWidth: WorkbenchSize.stageTrack) }
                .livePulse(item.pulses)
        case .pending, .attention, .failed:
            if item.isNotApplicable {
                symbol
                    .foregroundStyle(WorkbenchColor.muted)
                    .frame(width: WorkbenchSize.stageNode, height: WorkbenchSize.stageNode)
                    .overlay {
                        Circle().strokeBorder(WorkbenchColor.muted, style: StrokeStyle(lineWidth: WorkbenchSize.stageTrack, dash: [WorkbenchSpacing.xxxs, WorkbenchSpacing.xxxs]))
                    }
            } else {
                symbol
                    .foregroundStyle(item.state.color)
                    .frame(width: WorkbenchSize.stageNode, height: WorkbenchSize.stageNode)
                    .background(item.state.tone == .neutral ? Color.clear : item.state.color.opacity(.fill), in: Circle())
                    .overlay { Circle().strokeBorder(item.state.color, lineWidth: WorkbenchSize.stageTrack) }
            }
        }
    }
}

// MARK: - Library strip

/// Values and captions for the three Library strip tiles.
struct LibraryStripPresentation: Equatable {
    struct Tile: Equatable {
        let name: String
        let symbol: String
        let value: String
        let caption: String
        let destination: String
    }

    let tiles: [Tile]

    init(snapshot: LibrarySnapshot?, rootCount: Int, reclaimableBytes: Int64, runs: [ComparisonRun], now: Date = Date()) {
        let models = snapshot.map { String($0.models.count) } ?? "None"
        let roots = rootCount == 1 ? "in 1 root" : "in \(rootCount) roots"
        let disk = snapshot.map { Self.gb($0.totalBytes) } ?? "None"
        let completed = runs.filter { $0.state == .completed }
        let last = completed.map { $0.finishedAt ?? $0.startedAt }.max()
        let lastCaption: String
        if let last {
            lastCaption = "Last " + WorkbenchRelativeTime.text(for: last, style: .full, now: now)
        } else {
            lastCaption = "None yet"
        }
        tiles = [
            Tile(name: "Models", symbol: "books.vertical", value: models, caption: snapshot == nil ? "No scan yet" : roots, destination: "Library"),
            Tile(name: "On disk", symbol: "internaldrive", value: disk, caption: reclaimableBytes > 0 ? "\(Self.gb(reclaimableBytes)) reclaimable" : "Nothing to reclaim", destination: "Disk space"),
            Tile(name: "Comparisons", symbol: "chart.bar", value: String(completed.count), caption: lastCaption, destination: "Compare"),
        ]
    }

    static func gb(_ bytes: Int64) -> String { ModelBudgetPresentation.gb(bytes) + " GB" }
}

struct OverviewTile: View {
    let tile: LibraryStripPresentation.Tile
    let showsCaption: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            WorkbenchSurface(padding: WorkbenchSpacing.sm) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    Label(tile.name, systemImage: tile.symbol)
                        .font(WorkbenchTypography.label)
                        .foregroundStyle(WorkbenchColor.muted)
                        .symbolRenderingMode(.hierarchical)
                    Text(tile.value)
                        .font(WorkbenchTypography.display)
                        .foregroundStyle(WorkbenchColor.ink)
                        .lineLimit(1)
                        .contentTransition(.numericText())
                    if showsCaption {
                        Text(tile.caption)
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                            .lineLimit(1)
                    }
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous)
                    .fill(isHovering ? WorkbenchColor.accent.opacity(.fill) : Color.clear)
                    .allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(minWidth: WorkbenchSize.tileMinimum)
        .onHover { isHovering = $0 }
        .workbenchAnimation(value: isHovering)
        .workbenchAnimation(value: tile.value)
        .help(tile.caption)
        .accessibilityLabel("\(tile.name): \(tile.value), opens \(tile.destination)")
        .accessibilityValue(tile.caption)
    }
}

struct LibraryStrip: View {
    let presentation: LibraryStripPresentation
    let showsCaptions: Bool
    let open: (Int) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
            ForEach(Array(presentation.tiles.enumerated()), id: \.offset) { index, tile in
                OverviewTile(tile: tile, showsCaption: showsCaptions) { open(index) }
            }
        }
    }
}

// MARK: - Watch alerts

struct WatchAlertsPanel: View {
    let alerts: [WatchAlert]
    let onAction: (WatchAlertPresentation.ActionKind, WatchAlert) -> Void
    let onSnooze: (WatchAlert) -> Void
    let onMute: (WatchAlert) -> Void
    @State private var showsAll = false

    private var visible: [WatchAlert] { showsAll ? alerts : Array(alerts.prefix(OverviewLimits.visibleAlerts)) }

    var body: some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
                    Label("Watch alerts", systemImage: "bell.badge")
                        .font(WorkbenchTypography.section)
                        .foregroundStyle(WorkbenchColor.ink)
                        .symbolRenderingMode(.hierarchical)
                    Text("\(alerts.count)")
                        .font(WorkbenchTypography.secondary.monospacedDigit())
                        .foregroundStyle(WorkbenchColor.muted)
                }
                ForEach(visible) { alert in
                    row(alert)
                }
                if alerts.count > OverviewLimits.visibleAlerts {
                    Button(showsAll ? "Show fewer" : "Show all \(alerts.count)") { showsAll.toggle() }
                        .buttonStyle(.borderless)
                }
            }
        }
    }

    private func row(_ alert: WatchAlert) -> some View {
        let presentation = WatchAlertPresentation(alert: alert)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: WorkbenchSpacing.sm) {
                title(presentation)
                if let primary = presentation.primary {
                    Button(primary.title) { onAction(primary.kind, alert) }
                        .buttonStyle(.borderless)
                }
                Button("Snooze") { onSnooze(alert) }
                    .buttonStyle(.borderless)
                Button(presentation.muteTitle) { onMute(alert) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(WorkbenchColor.muted)
            }
            .frame(minWidth: WorkbenchSize.alertRowMinimum - WorkbenchSpacing.surfaceInset * 2)
            HStack(spacing: WorkbenchSpacing.sm) {
                title(presentation)
                if let primary = presentation.primary {
                    Button(primary.title) { onAction(primary.kind, alert) }
                        .buttonStyle(.borderless)
                }
                Menu {
                    Button("Snooze 7 days") { onSnooze(alert) }
                    Button(presentation.muteTitle) { onMute(alert) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More actions for \(presentation.title)")
            }
        }
    }

    private func title(_ presentation: WatchAlertPresentation) -> some View {
        Text(presentation.title)
            .font(WorkbenchTypography.body)
            .foregroundStyle(WorkbenchColor.ink)
            .lineLimit(1)
            .frame(idealWidth: WorkbenchSize.alertTitleIdeal, maxWidth: .infinity, alignment: .leading)
            .help(presentation.message)
    }
}

enum OverviewLimits {
    static let visibleAlerts = 5
}

// MARK: - Recommendations

struct OverviewRecommendationRow: Identifiable, Equatable {
    let useCase: String
    let modelName: String
    let confidence: String
    let reason: String
    var modelPath: String? = nil
    var id: String { useCase }
}

struct RecommendationsPanel: View {
    let rows: [OverviewRecommendationRow]
    var onSelectModel: ((String) -> Void)? = nil

    var body: some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                SectionTitle(text: "Recommended models")
                Grid(alignment: .leading, horizontalSpacing: WorkbenchSpacing.md, verticalSpacing: WorkbenchSpacing.xs) {
                    ForEach(rows) { row in
                        GridRow {
                            Text(row.useCase)
                                .font(WorkbenchTypography.label)
                                .foregroundStyle(WorkbenchColor.muted)
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.hairline) {
                                Text(row.modelName)
                                    .font(WorkbenchTypography.body)
                                    .foregroundStyle(WorkbenchColor.ink)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(row.reason)
                                    .font(WorkbenchTypography.metadata)
                                    .foregroundStyle(WorkbenchColor.muted)
                                    .lineLimit(1)
                            }
                            .gridColumnAlignment(.leading)
                            HStack(spacing: WorkbenchSpacing.xs) {
                                StatusBadge(state: row.confidence)
                                if let path = row.modelPath, let onSelectModel {
                                    Button("Open") { onSelectModel(path) }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                }
                            }
                            .gridColumnAlignment(.trailing)
                        }
                        .help(row.reason)
                    }
                }
            }
        }
    }
}
