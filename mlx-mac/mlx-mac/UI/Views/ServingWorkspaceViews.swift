import AppKit
import SwiftUI

struct ServingDoctorSheet: View {
    struct Finding: Identifiable {
        let id: String
        let title: String
        let detail: String
        var openEndpoint: (() -> Void)?
        var fixTitle: String? = nil
        var fixAction: (() -> Void)? = nil
    }

    let issues: [Finding]
    let detectedServers: [Finding]
    let isRefreshing: Bool
    let recheck: () -> Void
    let openSources: () -> Void
    let openHealth: () -> Void
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text("Serving Doctor").font(WorkbenchTypography.cardTitle)
                Spacer()
                Button("Done", action: done).keyboardShortcut(.cancelAction)
            }
            ViewThatFits(in: .vertical) {
                report
                ScrollView { report }
            }
            .frame(maxHeight: 300, alignment: .topLeading)
            Divider()
            HStack {
                if !detectedServers.isEmpty || !issues.isEmpty {
                    Button("Model Sources", action: openSources)
                }
                if !issues.isEmpty {
                    Button("Health", action: openHealth)
                }
                Spacer()
                if isRefreshing { ProgressView().controlSize(.small).accessibilityLabel("Checking connections") }
                Button("Recheck connections", action: recheck).disabled(isRefreshing)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(width: 480)
    }

    private var report: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            if issues.isEmpty {
                Label("No connection failures reported", systemImage: "checkmark.circle")
                    .font(WorkbenchTypography.label)
            } else {
                ForEach(issues) { finding in findingRow(finding) }
            }
            if !detectedServers.isEmpty {
                Divider()
                Label("Detected servers that require a key", systemImage: "lock")
                    .font(WorkbenchTypography.label)
                ForEach(detectedServers) { finding in findingRow(finding) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func findingRow(_ finding: Finding) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            Text(finding.title).font(WorkbenchTypography.emphasis)
            Text(finding.detail).font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted).textSelection(.enabled)
            HStack(spacing: WorkbenchSpacing.sm) {
                if let open = finding.openEndpoint {
                    Button("Open endpoint", action: open)
                }
                if let fixTitle = finding.fixTitle, let fixAction = finding.fixAction {
                    Button(fixTitle, action: fixAction)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

enum ServingWorkspacePresentation {
    /// The count covers sources with a reported connection issue.
    static func sourceIssueTitle(_ count: Int) -> String {
        count == 1
            ? "1 source needs attention."
            : "\(count) sources need attention."
    }
    enum Section: String, CaseIterable {
        case live = "Live endpoints", saved = "Saved configurations", available = "Available from other apps"
    }
    static func section(_ row: ServingRow) -> Section {
        if isRunning(row) { return .live }
        if case .endpoint = row { return .saved }
        return .available
    }
    static func rows(_ rows: [ServingRow], includeAvailable: Bool) -> [ServingRow] {
        rows.filter { row in
            guard case .service(let service) = row else { return true }
            guard service.modelID != "__inventory__" else { return false }
            if service.stale { return includeAvailable }
            if let server = service.server { return server.state == "running" }
            return includeAvailable || [.loaded, .loading, .unloading].contains(service.residency)
        }
    }
    static func name(_ row: ServingRow, models: [LibraryModel]) -> String {
        switch row {
        case .endpoint(let slot, _, _): return MenuBarPresentation.modelName(slot.modelPath, models: models)
        case .server(let server, _): return MenuBarPresentation.modelName(server.modelIdentity, models: models) + (server.adapterSummary.map { " · " + $0 } ?? "")
        case .service(let service):
            if let name = service.hostedModel?.name { return name }
            if let server = service.server {
                return MenuBarPresentation.modelName(server.path ?? server.modelIdentity, models: models) + (server.adapterSummary.map { " · " + $0 } ?? "")
            }
            return service.modelPath.map { MenuBarPresentation.modelName($0, models: models) } ?? service.modelID
        }
    }
    static func server(_ row: ServingRow) -> ServerInfo? {
        if let observation = service(row) { return observation.stale ? nil : observation.server }
        switch row {
        case .endpoint(_, let server, _): return server
        case .server(let server, _): return server
        case .service: return nil
        }
    }
    static func service(_ row: ServingRow) -> ServingServiceObservation? {
        switch row {
        case .endpoint(_, _, let service), .server(_, let service): service
        case .service(let service): service
        }
    }
    static func removalPending(_ row: ServingRow) -> Bool {
        guard case .endpoint(let slot, _, _) = row else { return false }
        return slot.removalStopPending == true
    }

    static func status(_ row: ServingRow, states: [UUID: EndpointState] = [:]) -> String {
        if removalPending(row) { return "Removal pending" }
        if case .endpoint(let slot, _, _) = row {
            let state = states[slot.id]
            switch state {
            case .modelMismatch, .degraded, .statusUnavailable:
                return state?.summary ?? "Needs attention"
            case .starting, .waitingForServer, .disabled:
                return MenuBarPresentation.availability(slot, state: state, residency: nil)
            case .running, nil:
                if !slot.enabled { return "Stopped" }
                if let service = service(row), service.stale { return service.statusText }
                if server(row) == nil { return "Checking status…" }
            }
        }
        if let server = server(row) {
            if (server.activeRequests ?? 0) > 0 { return "Busy" }
            switch server.modelState {
            case "loaded": return "Loaded"
            case "unloaded": return "Ready on request"
            case "loading": return "Loading"
            case "unloading": return "Unloading"
            case "failed": return "Needs attention"
            default: return server.state == "running" ? "Running · residency unknown" : "Stopped"
            }
        }
        return service(row)?.statusText ?? "Unavailable"
    }

    static func compactStatus(_ row: ServingRow, states: [UUID: EndpointState] = [:]) -> String {
        if removalPending(row) { return "Removal pending" }
        if case .endpoint(let slot, _, _) = row {
            let state = states[slot.id]
            switch state {
            case .degraded: return "Degraded"
            case .modelMismatch: return "Model mismatch"
            case .statusUnavailable: return "Status unavailable"
            case .starting, .waitingForServer, .disabled:
                return MenuBarPresentation.availability(slot, state: state, residency: nil)
            case .running, nil:
                break
            }
        }
        let full = status(row, states: states)
        return full == "Running · residency unknown" ? "Running" : full
    }
    static func provider(_ row: ServingRow) -> String {
        if let service = service(row), !service.isWorkbenchManaged { return service.providerName }
        return runtimeTitle(server(row)?.runtime) ?? "Workbench"
    }
    /// Display name of a known runtime; nil for `auto` or an unknown one.
    static func runtimeTitle(_ runtime: String?) -> String? {
        switch runtime {
        case "strata": return "Strata"
        case "splash": return "Splash"
        case "mlx_lm": return "MLX-LM"
        case "mlx-vlm": return "MLX-VLM"
        case "tasks": return "Task server"
        default: return nil
        }
    }
    /// Red when the row needs attention, green while running, muted otherwise.
    static func dotColor(_ row: ServingRow, states: [UUID: EndpointState] = [:]) -> Color {
        if case .endpoint(let slot, _, _) = row {
            switch states[slot.id] {
            case .modelMismatch, .degraded: return WorkbenchColor.failure
            case .statusUnavailable: return WorkbenchColor.warning
            case .starting, .waitingForServer, .disabled: return WorkbenchColor.muted
            case .running, nil:
                if !slot.enabled { return WorkbenchColor.muted }
            }
        }
        if attentionReason(row, states: states) != nil { return WorkbenchColor.failure }
        return isRunning(row) ? WorkbenchColor.success : WorkbenchColor.muted
    }
    static func baseURL(_ row: ServingRow) -> String? {
        baseURL(row, frontDoorPort: nil, frontDoorKeySHA256: nil)
    }

    static func baseURL(_ row: ServingRow, frontDoor: FrontDoorSettings?) -> String? {
        baseURL(row, frontDoorPort: frontDoor?.port, frontDoorKeySHA256: frontDoor?.apiKeySHA256)
    }

    static func baseURL(_ row: ServingRow, frontDoorPort: Int?, frontDoorKeySHA256: String?) -> String? {
        if case .endpoint(let slot, _, _) = row,
           let frontDoorPort,
           slot.apiKeySHA256 == frontDoorKeySHA256 {
            return "http://127.0.0.1:\(frontDoorPort)/v1"
        }
        if case .endpoint(let slot, _, _) = row { return "http://127.0.0.1:\(slot.port)/v1" }
        if let server = server(row), let port = server.port { return "http://127.0.0.1:\(port)/v1" }
        return service(row)?.baseURL
    }
    static func modelID(_ row: ServingRow) -> String {
        if let server = server(row) {
            if let repo = server.repo, !repo.isEmpty { return repo }
            if let path = server.path, !path.isEmpty {
                return HFRepoID.forPath(path) ?? FrontDoorCoordinator.publicModelName(for: path)
            }
            return server.modelIdentity
        }
        if case .endpoint(let slot, _, _) = row {
            return HFRepoID.forPath(slot.modelPath) ?? FrontDoorCoordinator.publicModelName(for: slot.modelPath)
        }
        return service(row)?.modelID ?? ""
    }

    static func modelPath(_ row: ServingRow) -> String? {
        if service(row)?.isLocal == false { return nil }
        if let server = server(row), let path = server.path, !path.isEmpty { return path }
        if case .endpoint(let slot, _, _) = row, !slot.modelPath.isEmpty { return slot.modelPath }
        return service(row)?.modelPath
    }
    /// Related endpoints require a concrete local model path and existing model identity evidence.
    static func siblingEndpoints(of row: ServingRow, in rows: [ServingRow]) -> [ServingRow] {
        let path: String
        if let current = server(row) {
            guard let value = current.path, current.adapterPath == nil, current.adapterIdentity == nil,
                  current.adapterStatus == nil, current.trainingBinding == nil else { return [] }
            path = value
        } else if case .endpoint(let slot, _, _) = row { path = slot.modelPath }
        else { return [] }
        guard path.hasPrefix("/") else { return [] }
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        return rows.filter { candidate in
            guard candidate.id != row.id, isRunning(candidate), let other = server(candidate),
                  let otherPath = other.path, otherPath.hasPrefix("/"), other.adapterPath == nil,
                  other.adapterIdentity == nil, other.adapterStatus == nil, other.trainingBinding == nil else { return false }
            return URL(fileURLWithPath: otherPath).standardizedFileURL.path == normalized
        }
    }
    static func isRunning(_ row: ServingRow) -> Bool {
        if service(row)?.stale == true { return false }
        if let server = server(row) { return server.state == "running" }
        return service(row).map { !$0.stale && [.loaded, .loading, .unloading].contains($0.residency) && $0.modelID != "__inventory__" } ?? false
    }

    /// Why a row needs attention, in the engine's or supervisor's words; nil when it does not.
    static func attentionReason(_ row: ServingRow, states: [UUID: EndpointState] = [:]) -> String? {
        if case .endpoint(let slot, _, _) = row {
            switch states[slot.id] {
            case .degraded(let reason):
                return reason
            case .modelMismatch(let served, let port):
                return "Port \(port) is serving \(served) instead of the configured model."
            case .statusUnavailable(let reason):
                return reason
            default:
                break
            }
        }
        guard isRunning(row), let server = server(row), server.modelState == "failed" else { return nil }
        return server.lastError.flatMap { $0.isEmpty ? nil : $0 } ?? "The model failed to load. The server log has the details."
    }

    static let attentionNextStep = "The next request loads the model again. Stop the server to release it."
    static let degradedNextStep = "Restart the server after checking the error or server log, or switch to another model."

    /// Running rows that need attention first, the rest in their order.
    static func attentionFirst(_ rows: [ServingRow], states: [UUID: EndpointState] = [:]) -> [ServingRow] {
        rows.filter { attentionReason($0, states: states) != nil } + rows.filter { attentionReason($0, states: states) == nil }
    }

    /// Running rows counted the way their status reads: attention, in memory, loading, or loaded on request.
    static func tally(_ rows: [ServingRow], states: [UUID: EndpointState] = [:]) -> ServingTally {
        rows.filter(isRunning).reduce(into: ServingTally()) { tally, row in
            if attentionReason(row, states: states) != nil { tally.attention += 1; return }
            switch server(row)?.modelState ?? service(row)?.residency.rawValue {
            case "loaded": tally.loaded += 1
            case "unloaded": tally.onRequest += 1
            case "loading": tally.loading += 1
            case "unloading": tally.unloading += 1
            default: tally.unknown += 1
            }
        }
    }
}

struct ServingSiblingEndpoints: View {
    let row: ServingRow
    let rows: [ServingRow]
    let onSelect: (String) -> Void
    var body: some View {
        let siblings = ServingWorkspacePresentation.siblingEndpoints(of: row, in: rows)
        if !siblings.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text("Same model at other endpoints").font(WorkbenchTypography.label)
                ForEach(siblings) { sibling in
                    Button("\(ServingWorkspacePresentation.baseURL(sibling) ?? "Address unavailable") · \(ServingWorkspacePresentation.status(sibling))") {
                        onSelect(sibling.id)
                    }.buttonStyle(.link).fixedSize(horizontal: false, vertical: true)
                }
                Text("Each endpoint can be managed separately.").foregroundStyle(WorkbenchColor.muted)
            }.font(WorkbenchTypography.secondary)
        }
    }
}

struct ServingTally: Equatable {
    var attention = 0
    var loaded = 0
    var loading = 0
    var unloading = 0
    var onRequest = 0
    var unknown = 0
}

/// A row's status; one that needs attention is a link that explains itself in place.
struct ServingStatusLabel: View {
    let row: ServingRow
    let states: [UUID: EndpointState]
    var text: String? = nil
    var compact: Bool = false
    @State private var explaining = false

    var body: some View {
        let status = text ?? (compact ? ServingWorkspacePresentation.compactStatus(row, states: states) : ServingWorkspacePresentation.status(row, states: states))
        if let reason = ServingWorkspacePresentation.attentionReason(row, states: states) {
            let isDegraded: Bool = {
                if case .endpoint(let slot, _, _) = row, case .degraded = states[slot.id] { return true }
                return false
            }()
            Button { explaining = true } label: {
                Label {
                    Text(status).lineLimit(1).truncationMode(.tail)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
            }
            .buttonStyle(.link)
            .foregroundStyle(WorkbenchColor.failure)
            .help(reason)
            .accessibilityHint("Shows why this model needs attention")
            .popover(isPresented: $explaining, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text(ServingWorkspacePresentation.compactStatus(row, states: states)).font(WorkbenchTypography.emphasis)
                    Text(reason).textSelection(.enabled)
                    Text(isDegraded ? ServingWorkspacePresentation.degradedNextStep : ServingWorkspacePresentation.attentionNextStep)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                .font(WorkbenchTypography.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 320, alignment: .leading)
                .padding(WorkbenchSpacing.md)
            }
        } else {
            Text(status).lineLimit(1).truncationMode(.tail)
        }
    }
}

private struct ServingModelRow: View {
    let row: ServingRow
    let models: [LibraryModel]
    let states: [UUID: EndpointState]
    var frontDoorPort: Int? = nil
    var frontDoorKeySHA256: String? = nil
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let secondaryColor = prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.muted
        let roleTitle: String? = {
            if case .endpoint(let slot, _, _) = row { return slot.role?.title }
            return nil
        }()
        let isUnified: Bool = {
            if case .endpoint(let slot, _, _) = row, frontDoorPort != nil {
                return slot.apiKeySHA256 == frontDoorKeySHA256
            }
            return false
        }()
        let subtitle = [roleTitle, ServingWorkspacePresentation.provider(row)].compactMap { $0 }.joined(separator: " · ")
        let helpText = ServingWorkspacePresentation.attentionReason(row, states: states)
            ?? ServingWorkspacePresentation.baseURL(row, frontDoorPort: frontDoorPort, frontDoorKeySHA256: frontDoorKeySHA256)
            ?? ""
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack {
                Text(ServingWorkspacePresentation.name(row, models: models)).font(WorkbenchTypography.emphasis).lineLimit(2)
                Spacer(minLength: WorkbenchSpacing.xs)
                if isUnified, let frontDoorPort {
                    Text(verbatim: ":\(frontDoorPort)").font(WorkbenchTypography.compactValue).foregroundStyle(secondaryColor)
                } else if let port = ServingWorkspacePresentation.server(row)?.port {
                    Text(verbatim: ":\(port)").font(WorkbenchTypography.compactValue).foregroundStyle(secondaryColor)
                } else if case .endpoint(let slot, _, _) = row {
                    Text(verbatim: ":\(slot.port)").font(WorkbenchTypography.compactValue).foregroundStyle(secondaryColor)
                }
            }
            HStack(spacing: WorkbenchSpacing.xs) {
                Circle().fill(ServingWorkspacePresentation.dotColor(row, states: states)).frame(width: 7, height: 7).accessibilityHidden(true)
                ServingStatusLabel(row: row, states: states, compact: true)
            }
            .font(WorkbenchTypography.metadata)
            .foregroundStyle(secondaryColor)
            .lineLimit(1)
            Text(subtitle)
                .font(WorkbenchTypography.metadata)
                .foregroundStyle(secondaryColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.ink)
        .help(helpText)
    }
}

/// Keep the standard pop-up for short menus. Reuse the scan for larger lists.
struct ReadyModelPicker: View {
    private static let menuLimit = 16
    let catalog: ReadyModelCatalog
    let version: UInt64
    let selectedPath: String?
    let choose: (String) -> Void
    @StateObject private var presenter = ReadyModelPopover()
    @FocusState private var pickerFocused: Bool
    @Environment(\.isRouteActive) private var isRouteActive

    var body: some View {
        if catalog.choices.count <= Self.menuLimit {
            ServingModelPicker(catalog: catalog, version: version, selectedPath: selectedPath, choose: choose)
        } else {
            let selected = selectedPath.flatMap(catalog.choice)
            let title = selected?.name ?? "Choose a ready model"
            Button {
                presenter.open(catalog: catalog, selectedPath: selectedPath, choose: choose) { [focus = $pickerFocused] in
                    focus.wrappedValue = true
                }
            } label: {
                HStack(spacing: WorkbenchSpacing.sm) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Image(systemName: "magnifyingglass")
                    Text("⌘K").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }
                .contentShape(Rectangle())
            }
            .keyboardShortcut(isRouteActive ? KeyboardShortcut("k", modifiers: .command) : nil)
            .focused($pickerFocused)
            .accessibilityIdentifier("serving-model-picker")
            .accessibilityLabel("Search ready models")
            .accessibilityValue(title)
            .help(selected?.id ?? "Search ready models")
            .background { ReadyModelAnchor(presenter: presenter) }
            .onChange(of: version) { presenter.close() }
            .onChange(of: isRouteActive) { if !isRouteActive { presenter.close(restoreFocus: false) } }
            .onDisappear { presenter.close(restoreFocus: false) }
        }
    }
}

private struct ReadyModelAnchor: NSViewRepresentable {
    let presenter: ReadyModelPopover

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        presenter.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// Present during the button action so the field can take the next keystroke
/// without waiting for a second SwiftUI update or a window animation.
@MainActor
private final class ReadyModelPopover: NSObject, ObservableObject, NSPopoverDelegate {
    weak var anchor: NSView?
    private var popover: NSPopover?
    private var onClose: (() -> Void)?

    func open(catalog: ReadyModelCatalog, selectedPath: String?,
              choose: @escaping (String) -> Void, onClose: @escaping () -> Void) {
        guard popover == nil, let anchor, anchor.window != nil else { return }
        let panel = NSPopover()
        panel.behavior = .transient
        panel.animates = false
        panel.delegate = self
        let results = ReadyModelResults(search: ReadyModelSearch(catalog: catalog, selectedPath: selectedPath),
                                        selectedPath: selectedPath, dismiss: { [weak panel] in panel?.close() },
                                        choose: { [weak panel] path in
            panel?.close()
            choose(path)
        })
        panel.contentViewController = NSHostingController(rootView: results)
        self.onClose = onClose
        popover = panel
        panel.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    func close(restoreFocus: Bool = true) {
        if !restoreFocus { onClose = nil }
        popover?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        popover = nil
        let restore = onClose
        onClose = nil
        restore?()
    }
}

private struct ReadyModelResults: View {
    @State var search: ReadyModelSearch
    let selectedPath: String?
    let dismiss: () -> Void
    let choose: (String) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack {
                Text("Ready models").font(WorkbenchTypography.cardTitle)
                Spacer()
                Text("\(search.matches.count)").monospacedDigit().foregroundStyle(WorkbenchColor.muted)
            }
            TextField("Search by name, path or quantization", text: Binding(
                get: { search.query }, set: { search.filter($0) }
            ))
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .accessibilityIdentifier("serving-ready-search")
                .onSubmit { if let match = search.highlighted { choose(match.id) } }
                .onKeyPress(.upArrow) { search.move(by: -1); return .handled }
                .onKeyPress(.downArrow) { search.move(by: 1); return .handled }
            if search.matches.isEmpty {
                ContentUnavailableView {
                    Label("No matching models", systemImage: "magnifyingglass")
                } actions: {
                    Button("Clear search") { search.filter(""); focused = true }
                        .accessibilityIdentifier("serving-ready-clear")
                }
                .frame(height: ReadyModelRowsLayout.height)
            } else {
                let matches = search.matches
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches.indices, id: \.self) { index in
                                row(matches[index], highlighted: index == search.index)
                                    .frame(height: ReadyModelRowsLayout.rowHeight)
                            }
                        }
                    }
                    .defaultScrollAnchor(ReadyModelRowsLayout.anchor(index: search.index, count: matches.count))
                    .frame(height: ReadyModelRowsLayout.height)
                    .onChange(of: search.highlighted?.id) { scroll.scrollTo(search.index) }
                }
            }
        }
        .padding(WorkbenchSpacing.md)
        .frame(width: ReadyModelRowsLayout.width)
        .onAppear { focused = true }
        .onExitCommand { dismiss() }
    }

    private func row(_ choice: ReadyModelSearch.Choice, highlighted: Bool) -> some View {
        Button { choose(choice.id) } label: {
            HStack {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    Text(choice.name).font(WorkbenchTypography.emphasis)
                    Text(choice.id).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }.lineLimit(1).truncationMode(.middle)
                Spacer()
                if let quant = choice.quantization {
                    Text(quant).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }
                if selectedPath == choice.id {
                    Image(systemName: "checkmark").foregroundStyle(WorkbenchColor.accent)
                }
            }
            .padding(WorkbenchSpacing.sm)
            .background(highlighted ? WorkbenchColor.accent.opacity(.fill) : Color.clear,
                        in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(choice.id)
        .accessibilityLabel(choice.name)
        .accessibilityValue(choice.id)
        .accessibilityHint(selectedPath == choice.id ? "Current model" : "")
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }
}

private enum ReadyModelRowsLayout {
    static let width: CGFloat = 420
    static let rowHeight: CGFloat = 62
    static let visibleRows = 4
    static let height = rowHeight * CGFloat(visibleRows)

    /// A fixed row height makes the initial offset predictable without scrolling
    /// through the rows before the selection. Keep one row of context above it.
    static func anchor(index: Int, count: Int) -> UnitPoint {
        guard count > visibleRows else { return .top }
        let offset = min(max(index - 1, 0), count - visibleRows)
        return UnitPoint(x: 0.5, y: CGFloat(offset) / CGFloat(count - visibleRows))
    }
}

struct ServingModelChangeButton: View {
    let slot: EndpointSlot
    let models: [LibraryModel]
    let slots: [EndpointSlot]
    let disabled: Bool
    let choose: (LibraryModel) -> Void
    @State private var showsPicker = false
    @State private var query = ""

    var body: some View {
        Button("Change model…") {
            query = ""
            showsPicker = true
        }
        .disabled(disabled)
        .accessibilityIdentifier("serving-change-model")
        .popover(isPresented: $showsPicker, arrowEdge: .bottom) {
            let matches = ServingRolesPresentation.replacements(for: slot, models: models, slots: slots, query: query)
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Change model").font(WorkbenchTypography.cardTitle)
                TextField("Search ready models", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("serving-replacement-search")
                if matches.isEmpty {
                    Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? "No compatible replacement models are ready in Library."
                         : "No models match your search.")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                            ForEach(matches, id: \.item.path) { model in
                                Button {
                                    showsPicker = false
                                    choose(model)
                                } label: {
                                    Text(model.displayName)
                                        .lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.borderless)
                                .help(model.displayName)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            }
            .padding(WorkbenchSpacing.md)
            .frame(width: 340, alignment: .leading)
        }
    }
}

struct ServingModelList: View {
    let appHost: AppHost
    let roleRows: [ServingRolesPresentation.RoleRow]
    let inventory: ServingRolesPresentation.Inventory
    @Binding var query: String
    let slots: [EndpointSlot]
    let models: [LibraryModel]
    let states: [UUID: EndpointState]
    let sourceIssueCount: Int
    @Binding var selectedID: String?
    @Binding var includesAvailable: Bool
    let choose: (ServingRole, LibraryModel) -> Void
    let change: (EndpointSlot, LibraryModel) -> Void
    let toggle: (EndpointSlot) -> Void
    let removalAvailable: Bool
    let remove: (EndpointSlot) -> Void
    let add: () -> Void
    let monitor: () -> Void
    let refresh: () -> Void
    let showSources: () -> Void
    var recommendRoles: (() -> Void)? = nil
    @State private var showsKeyWizard = false
    @State private var othersExpanded = true
    @State private var rolesExpanded = false
    private func roleModelMenu(_ title: String, role: ServingRole, assigned: Bool, candidates: [LibraryModel], pick: @escaping (LibraryModel) -> Void) -> some View {
        Menu(title) {
            ForEach(candidates, id: \.item.path) { model in
                let hasUnassigned = slots.contains { $0.role == nil && ServedModelsSelection.matches($0, model: model) }
                Button(hasUnassigned ? "\(model.displayName) (assign existing)" : model.displayName) { pick(model) }
            }
        }
        .menuStyle(.borderlessButton).fixedSize()
        .disabled(candidates.isEmpty)
        .help(candidates.isEmpty ? "No ready \(role.title) models in Library." : "")
        .accessibilityIdentifier("serving-role-\(role.rawValue)-\(assigned ? "change" : "choose")")
    }

    private func removeServerMenuItem(_ slot: EndpointSlot) -> some View {
        Button(role: .destructive) { remove(slot) } label: {
            Label("Remove server…", systemImage: "trash")
        }
        .disabled(!removalAvailable)
    }

    @ViewBuilder
    private func roleRow(_ entry: ServingRolesPresentation.RoleRow, baseCandidates: [LibraryModel]) -> some View {
        let candidates = baseCandidates.filter { ServingRolesPresentation.accepts(entry.role, $0) }
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack {
                Label(entry.title, systemImage: entry.role.symbolName).font(WorkbenchTypography.emphasis)
                Spacer(minLength: WorkbenchSpacing.xs)
                if entry.isAssigned {
                    Text(verbatim: entry.portText).font(WorkbenchTypography.compactValue).foregroundStyle(WorkbenchColor.muted)
                }
            }
            if let slot = entry.slot, let row = entry.row {
                Text(ServingWorkspacePresentation.name(row, models: models)).font(WorkbenchTypography.secondary).lineLimit(1)
                ServingStatusLabel(row: row, states: states, compact: true).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted).lineLimit(1)
                HStack {
                    Button(slot.enabled ? "Stop" : "Start…") { toggle(slot) }.buttonStyle(.borderless)
                        .accessibilityIdentifier("serving-role-\(entry.role.rawValue)-toggle")
                    roleModelMenu("Change model…", role: entry.role, assigned: true, candidates: candidates) { change(slot, $0) }
                }
            } else {
                Text(entry.unassignedText).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                roleModelMenu("Choose model…", role: entry.role, assigned: false, candidates: candidates) { choose(entry.role, $0) }
            }
        }
        .padding(.vertical, WorkbenchSpacing.xs)
        .tag(entry.row?.id ?? entry.id)
        .accessibilityIdentifier("serving-\(entry.id)")
        .contextMenu {
            if let slot = entry.slot { removeServerMenuItem(slot) }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack {
                Text("Endpoints").font(WorkbenchTypography.cardTitle)
                Spacer()
                Button { showsKeyWizard = true } label: { Image(systemName: "key") }.buttonStyle(.borderless)
                    .accessibilityLabel("Workbench key").help("Workbench key…").accessibilityIdentifier("serving-workbench-key")
                Button(action: refresh) { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).accessibilityLabel("Refresh serving models")
            }.padding(.horizontal, WorkbenchSpacing.md).padding(.top, WorkbenchSpacing.md)
                .sheet(isPresented: $showsKeyWizard) { WorkbenchKeyWizard(appHost: appHost) }
            Button(action: add) {
                Label("Load model…", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(.workbenchPrimary).controlSize(.large).padding(.horizontal, WorkbenchSpacing.md)
            .accessibilityIdentifier("serving-add-model")
            HStack {
                TextField("Filter", text: $query).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("serving-model-filter")
                if !query.isEmpty {
                    Button("Clear filter", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("Clear filter")
                }
            }.padding(.horizontal, WorkbenchSpacing.md)
            List(selection: Binding(get: { selectedID }, set: { id in
                if id != nil || !inventory.filtering { selectedID = id }
            })) {
                Section {
                    if let message = inventory.message {
                        Text(message)
                            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(inventory.endpoints) { row in
                        let fdPort = appHost.frontDoor.listening?.port ?? appHost.endpoint.fleet.frontDoor?.port ?? ServingRole.workbenchAPIDefaultPort
                        let fdKey = appHost.endpoint.fleet.frontDoor?.apiKeySHA256
                        ServingModelRow(row: row, models: models, states: states, frontDoorPort: fdPort, frontDoorKeySHA256: fdKey)
                            .padding(.vertical, WorkbenchSpacing.xs).tag(row.id)
                            .accessibilityIdentifier("serving-model-\(row.id)")
                            .contextMenu {
                                if case .endpoint(let slot, _, _) = row { removeServerMenuItem(slot) }
                            }
                    }
                }
                if !inventory.others.isEmpty {
                    Section {
                        DisclosureGroup(ServingRolesPresentation.othersTitle(count: inventory.others.count), isExpanded: inventory.filtering ? .constant(true) : $othersExpanded) {
                            if othersExpanded || inventory.filtering {
                                ForEach(inventory.others) { row in
                                    ServingModelRow(row: row, models: models, states: states)
                                        .padding(.vertical, WorkbenchSpacing.xs).tag(row.id)
                                        .accessibilityIdentifier("serving-model-\(row.id)")
                                }
                            }
                        }.accessibilityIdentifier("serving-other-servers")
                    }
                }
                Section {
                    DisclosureGroup(ServingRolesPresentation.rolesTitle(roleRows), isExpanded: $rolesExpanded) {
                        if rolesExpanded {
                            if let recommendRoles {
                                Button {
                                    recommendRoles()
                                } label: {
                                    Label("Recommend models for roles…", systemImage: "wand.and.stars")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .padding(.vertical, WorkbenchSpacing.xxs)
                                .accessibilityIdentifier("serving-recommend-roles")
                            }
                            let assignedSlots = slots.filter { $0.role != nil }
                            let baseCandidates = ServedModelsSelection.candidates(models: models, slots: assignedSlots, query: "")
                            ForEach(roleRows) { entry in
                                let rowCandidates = entry.isAssigned
                                    ? ServedModelsSelection.candidates(models: models, slots: slots, query: "")
                                    : baseCandidates
                                roleRow(entry, baseCandidates: rowCandidates)
                            }
                        }
                    }.accessibilityIdentifier("serving-roles")
                }
                Section {
                    WorkbenchAPIRowView(appHost: appHost, coordinator: appHost.frontDoor, endpoint: appHost.endpoint)
                        .accessibilityIdentifier("serving-workbench-api")
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .accessibilityIdentifier("serving-model-list")
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Toggle("Include available models", isOn: $includesAvailable).toggleStyle(.checkbox)
                    .font(WorkbenchTypography.secondary).accessibilityIdentifier("serving-include-available")
                Button("Open live Monitor", action: monitor).buttonStyle(.borderless)
                if let recommendRoles {
                    Button {
                        recommendRoles()
                    } label: {
                        Label("Recommend roles…", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("serving-recommend-roles-footer")
                }
                Button(sourceIssueCount > 0 ? "Serving Doctor (\(sourceIssueCount))" : "Serving Doctor", action: showSources)
                    .buttonStyle(.borderless).foregroundStyle(WorkbenchColor.muted)
                    .help(sourceIssueCount > 0 ? ServingWorkspacePresentation.sourceIssueTitle(sourceIssueCount) : "Check serving connections and endpoints that need attention.")
                    .accessibilityIdentifier("serving-source-issues")
            }.padding(WorkbenchSpacing.md)
        }
        .frame(minWidth: WorkbenchSize.Serving.sidebar, idealWidth: WorkbenchSize.Serving.sidebar, maxWidth: WorkbenchSize.Serving.sidebar)
        .background(WorkbenchColor.sidebar)
    }
}

struct ServingConnectionField: View {
    let title: String
    let value: String
    var identifier: String? = nil
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            Text(title).font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
            HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
                Text(value).font(WorkbenchTypography.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { ServedModelsSelection.copy(value) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).accessibilityLabel("Copy \(title.lowercased())")
                    .accessibilityIdentifier(identifier ?? "serving-copy-\(title.lowercased().replacingOccurrences(of: " ", with: "-"))")
            }
        }.padding(compact ? 0 : WorkbenchSpacing.md)
            .background(compact ? Color.clear : WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
    }
}
