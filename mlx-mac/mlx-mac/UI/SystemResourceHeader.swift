import AppKit
import SwiftUI

/// One compact toolbar entry; model controls and estimation settings live
/// in its popover so charts keep their space.
struct SystemResourceHeader: View {
    @ObservedObject var resources: SystemResourceMonitor
    @ObservedObject var endpoint: EndpointSupervisor
    var hosts: ModelHostsCoordinator? = nil
    var servingInventory: ServingInventoryCoordinator? = nil
    let appHost: AppHost
    /// Selects Run, scrolling to the row when one is given.
    var onManageServing: (String?) -> Void = { _ in }
    var onRefreshServers: () async -> Void = {}
    var onOpenHost: (ModelHost?) -> Void = { _ in }
    let onUnload: (ServerInfo) async -> Bool
    @State private var expanded = false
    @State private var inspectingProcesses = false
    @State private var unloadError: String?
    @State private var editingCustomContext = false
    @State private var customContextText = ""

    private func gb(_ bytes: Int64) -> String { ResourceHeaderPresentation.gigabytes(bytes) }

    var body: some View {
        // Process-memory samples do not change which services are running.
        let snapshot = servingInventory?.structural.snapshot
        let tally: ServingTally? = snapshot.flatMap { snapshot in
            snapshot.capturedAt == nil ? nil : ServingWorkspacePresentation.tally(
                ServingRows.build(slots: endpoint.fleet.slots, snapshot: snapshot))
        }
        return toggleButton(tally: tally)
            .popover(isPresented: $expanded, arrowEdge: .bottom) {
                if expanded {
                    ResourcePanelContent(appHost: appHost, comparison: appHost.comparison,
                                         workflow: appHost.modelWorkflow, content: panel)
                }
            }
            .sheet(isPresented: $inspectingProcesses) { ProcessMemorySheet(resources: resources) }
    }

    private func toggleButton(tally: ServingTally?) -> some View {
        let attention = ResourceHeaderPresentation.attentionState(slots: endpoint.fleet.slots, state: endpoint.state)
        let modelsNeedAttention = (tally?.attention ?? 0) > 0
        let available = resources.memory?.availableBytes
        return Button { expanded.toggle() } label: {
            ResourceHeaderLabel(
                lines: available.map { ResourceHeaderPresentation.lines(availableBytes: $0, tally: tally) }
                    ?? Array(repeating: ResourceHeaderLine(badge: nil, text: "RAM unavailable"), count: 3),
                symbol: attention.map(EndpointIcon.name(for:)) ?? "memorychip",
                symbolColor: attention.map { ResourceHeaderPresentation.status(for: $0).color } ?? WorkbenchColor.muted,
                textColor: available.map { $0 < FitAdvisor.reserveBytes ? WorkbenchColor.warning : WorkbenchColor.ink } ?? WorkbenchColor.muted)
            .workbenchAnimation(value: available)
        }
        .buttonStyle(.plain)
        .help(modelsNeedAttention ? "A serving model needs attention; open for the reason" : "Memory headroom and serving")
        .accessibilityLabel(ResourceHeaderPresentation.accessibilityLabel(availableBytes: available, tally: tally, attention: attention))
        .accessibilityIdentifier("system-memory-header")
    }

    private func panel(libraryModels: [LibraryModel], occupancy: ModelOccupancy, historyLoaded: Bool) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            CardHeader("Memory & serving", systemImage: "memorychip") {
                Button { Task {
                    await resources.refreshMemory()
                    if let servingInventory { await servingInventory.refresh(refreshHosts: true) }
                    else { await resources.refreshServers() }
                    await onRefreshServers()
                } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh readings and serving status")
                .disabled(resources.refreshingServers || endpoint.isUnloading)
            }
            if let memory = resources.memory {
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.md) {
                    memoryValue("Available headroom", bytes: memory.availableBytes, color: WorkbenchColor.accent)
                    memoryValue("Estimated in use", bytes: memory.unavailableBytes, color: WorkbenchColor.ink)
                }
                ProgressView(value: Double(memory.unavailableBytes), total: Double(memory.totalBytes))
                    .tint(memory.availableBytes < FitAdvisor.reserveBytes ? WorkbenchColor.warning : WorkbenchColor.accent)
                Text("\(gb(memory.totalBytes)) GB unified memory · system-wide estimates including reclaimable pages. Per-model GPU allocation is unavailable.")
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                if let date = resources.capturedAt {
                    Text("Read \(date.formatted(date: .omitted, time: .standard))")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }
            } else {
                Text("Memory readings unavailable").foregroundStyle(WorkbenchColor.muted)
            }
            Divider()
            if let servingInventory {
                ServingInventoryResourceSection(
                     inventory: servingInventory, endpoint: endpoint, models: libraryModels,
                    occupancy: occupancy, historyLoaded: historyLoaded, hostMemoryBusy: hosts?.resourceBusy == true,
                    onManage: { rowID in
                        expanded = false
                        onManageServing(rowID)
                    },
                    onReview: { action, service in
                        expanded = false
                        Task { await servingInventory.prepare(action, service: service) }
                    })
            } else {
                Text("Serving models").font(WorkbenchTypography.metadata.weight(.semibold))
                    .foregroundStyle(WorkbenchColor.muted)
                if let error = resources.serverError {
                    Text(error).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.warning)
                } else if let servers = resources.servers {
                    if servers.isEmpty { Text("No serving models").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted) }
                    ForEach(servers) { server in
                        HStack(spacing: WorkbenchSpacing.sm) {
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                Text((HFRepoID.forPath(server.modelIdentity) ?? URL(fileURLWithPath: server.modelIdentity).lastPathComponent)
                                    + (server.adapterSummary.map { " · " + $0 } ?? ""))
                                    .font(WorkbenchTypography.label).lineLimit(1)
                                    .help(server.modelIdentity)
                                Text("Port \(server.port.map(String.init) ?? "unknown") · PID \(server.pid.map(String.init) ?? "unknown")")
                                    .font(WorkbenchTypography.compactValue).foregroundStyle(WorkbenchColor.muted)
                                Text(server.residencySummary + ((server.activeRequests ?? 0) > 0 ? " · \(server.activeRequests ?? 0) active" : ""))
                                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                            }
                            Spacer()
                            Button(server.jit == true ? "Unload" : "Stop") {
                                Task {
                                    unloadError = nil
                                    if !(await onUnload(server)) { unloadError = endpoint.lastError ?? "Unload failed." }
                                    await resources.refreshServers()
                                    await resources.refreshMemory()
                                }
                            }
                            .controlSize(.small)
                            .disabled(endpoint.isUnloading || resources.refreshingServers || server.port == nil ||
                                      server.modelState == "unloaded" || server.modelState == "loading" || server.modelState == "unloading" ||
                                      (server.activeRequests ?? 0) > 0 ||
                                      !ServedModelChange(historyLoaded: historyLoaded, blockedByWork: occupancy.blocksStop(server),
                                                         hostMemoryBusy: hosts?.resourceBusy == true, endpointChanging: endpoint.isChanging,
                                                         workbenchManaged: false).allowed)
                            .help(server.jit == true
                                  ? "Release model weights while keeping this endpoint reachable. The next request loads the same local files."
                                  : "Stop this server and disable automatic restart. Enable Load on request in Run for JIT unload.")
                        }
                    }
                } else {
                    Text("Reading serving status…").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }
                if resources.servers?.contains(where: { occupancy.blocksStop($0) }) == true {
                    Text("Models in use by active operations cannot be unloaded here. Finish or cancel the operation first.")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }
                if endpoint.isUnloading { ProgressView("Unloading…").controlSize(.small) }
                if let unloadError { Text(unloadError).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.warning) }
            }
            Divider()
            ProcessMemoryButton {
                expanded = false
                inspectingProcesses = true
            }
            let contextChoices = Array(Set(SystemResourceMonitor.contextOptions + [resources.contextTokens])).sorted()
            HStack(spacing: WorkbenchSpacing.xs) {
                Picker("Context for model fit", selection: $resources.contextTokens) {
                    ForEach(contextChoices, id: \.self) { tokens in
                        Text(RunContext.title(tokens)).tag(tokens)
                    }
                }
                .font(WorkbenchTypography.metadata)
                Button(editingCustomContext ? "Done" : "Custom…") {
                    if editingCustomContext {
                        if let parsed = Int(customContextText.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)),
                           parsed >= 256 {
                            resources.contextTokens = parsed
                        }
                        editingCustomContext = false
                    } else {
                        customContextText = String(resources.contextTokens)
                        editingCustomContext = true
                    }
                }
                .buttonStyle(.borderless)
                .font(WorkbenchTypography.metadata)
            }
            if editingCustomContext {
                HStack(spacing: WorkbenchSpacing.xs) {
                    TextField("Tokens (256+)", text: $customContextText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            if let parsed = Int(customContextText.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)),
                               parsed >= 256 {
                                resources.contextTokens = parsed
                            }
                            editingCustomContext = false
                        }
                    Button("Apply") {
                        if let parsed = Int(customContextText.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)),
                           parsed >= 256 {
                            resources.contextTokens = parsed
                        }
                        editingCustomContext = false
                    }
                    .controlSize(.small)
                }
            }
            Text("Used for model-fit reviews; does not change a running server’s context limit.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            if servingInventory != nil, hosts != nil {
                Button("Manage host connections…") { expanded = false; onOpenHost(nil) }
                    .buttonStyle(.borderless).font(WorkbenchTypography.secondary)
            }
            if let hosts, servingInventory == nil {
                Divider()
                SavedModelHostsSection(hosts: hosts) { host in
                    expanded = false
                    onOpenHost(host)
                }
            }
        }
        .padding(WorkbenchSpacing.md)
        .task {
            guard servingInventory == nil else { return }
            await resources.refreshServers()
        }
    }

    private func memoryValue(_ label: String, bytes: Int64, color: Color) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
            Text(label).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            Text("\(gb(bytes)) GB").font(WorkbenchTypography.display)
                .foregroundStyle(color)
                .contentTransition(.numericText())
                .workbenchAnimation(value: bytes)
        }
    }
}

/// Strings and states the toolbar label draws; pure so each variant can be read without a window.
enum ResourceHeaderPresentation {
    static func gigabytes(_ bytes: Int64) -> String { String(format: "%.1f", Double(bytes) / 1e9) }

    /// The endpoint state worth showing on every route: only a non-empty fleet, and only while it needs attention.
    static func attentionState(slots: [EndpointSlot], state: EndpointState) -> EndpointState? {
        guard !slots.isEmpty else { return nil }
        switch state {
        case .starting, .waitingForServer, .modelMismatch, .degraded, .statusUnavailable: return state
        case .running, .disabled: return nil
        }
    }

    static func status(for state: EndpointState) -> WorkbenchStatus {
        switch state {
        case .disabled: return .disabled
        case .starting, .waitingForServer: return .pending
        case .running: return .running
        case .modelMismatch, .statusUnavailable: return .warning
        case .degraded: return .failure
        }
    }

    /// `tally` is nil until the inventory has been read. Models that need attention lead, and a compact label
    /// keeps only them; the rest name where running models stand, in the words Serving and Monitor use.
    static func memoryText(availableBytes: Int64, tally: ServingTally?, compact: Bool) -> String {
        let available = "\(gigabytes(availableBytes)) GB available"
        guard let tally else { return available }
        let attention = Self.attentionPhrase(tally.attention)
        if compact { return attention ?? available }
        let parts = [attention,
                     tally.loaded > 0 ? "\(tally.loaded) loaded" : nil,
                     tally.loading > 0 ? "\(tally.loading) loading" : nil,
                     tally.unloading > 0 ? "\(tally.unloading) unloading" : nil,
                     tally.unknown > 0 ? "\(tally.unknown) unknown" : nil,
                     tally.onRequest > 0 ? "\(tally.onRequest) ready on request" : nil].compactMap { $0 }
        return (parts + [available]).joined(separator: " · ")
    }

    /// The toolbar's three renderings, longest first; it shows the first that fits.
    /// Models that need attention ride in a badge; the rest names serving counts and headroom.
    static func lines(availableBytes: Int64, tally: ServingTally?) -> [ResourceHeaderLine] {
        let attention = tally?.attention ?? 0
        let badge = Self.attentionPhrase(attention)
        let free = "\(gigabytes(availableBytes)) GB free"
        let counts = [(tally?.loaded ?? 0) > 0 ? "\(tally?.loaded ?? 0) loaded" : nil,
                      (tally?.loading ?? 0) > 0 ? "\(tally?.loading ?? 0) loading" : nil,
                      (tally?.unloading ?? 0) > 0 ? "\(tally?.unloading ?? 0) unloading" : nil,
                      (tally?.unknown ?? 0) > 0 ? "\(tally?.unknown ?? 0) unknown" : nil,
                      (tally?.onRequest ?? 0) > 0 ? "\(tally?.onRequest ?? 0) on request" : nil].compactMap { $0 }
        let medium = ResourceHeaderLine(badge: badge, text: free)
        return [counts.isEmpty ? medium : ResourceHeaderLine(badge: badge, text: (counts + [free]).joined(separator: " · ")),
                medium,
                ResourceHeaderLine(badge: nil, text: attention > 0 ? "Load failed" : "\(gigabytes(availableBytes)) GB")]
    }

    /// Wide toolbar copy names the failure. The narrow rung keeps a short sentence that still fits.
    static func attentionPhrase(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1 ? "A model failed to load" : "\(count) models failed to load"
    }

    static func accessibilityLabel(availableBytes: Int64?, tally: ServingTally?, attention: EndpointState?) -> String {
        let memory = availableBytes.map { memoryText(availableBytes: $0, tally: tally, compact: false) } ?? "RAM unavailable"
        guard let attention else { return memory }
        return memory + ", endpoint: " + attention.summary
    }
}

struct ResourceHeaderLine: Equatable {
    /// Drawn as a red capsule with a warning symbol.
    let badge: String?
    let text: String
}

/// The toolbar entry. It takes the longest line that fits the width the toolbar offers, so it never draws past its item.
struct ResourceHeaderLabel: View {
    /// Exactly three, longest first.
    let lines: [ResourceHeaderLine]
    let symbol: String
    let symbolColor: Color
    let textColor: Color

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(lines[0])
            line(lines[1])
            line(lines[2])
        }
        .font(WorkbenchTypography.label.monospacedDigit())
        .lineLimit(1)
    }

    private func line(_ line: ResourceHeaderLine) -> some View {
        HStack(spacing: WorkbenchSpacing.xs) {
            if let badge = line.badge {
                Label(badge, systemImage: "exclamationmark.triangle.fill")
                    .padding(.horizontal, WorkbenchSpacing.xs)
                    .padding(.vertical, WorkbenchSpacing.xxxs)
                    .foregroundStyle(WorkbenchColor.failure)
                    .background(WorkbenchColor.failure.opacity(.fill), in: Capsule())
            } else {
                Image(systemName: symbol).foregroundStyle(symbolColor)
            }
            Text(line.text).foregroundStyle(textColor).contentTransition(.numericText())
        }
        .fixedSize()
    }
}

/// A reviewed or navigating command on a served row; none stops or unloads without a review.
enum ServingRowAction: Equatable {
    case unload(title: String), stop, openServing

    var title: String {
        switch self {
        case .unload(let title): title
        case .stop: "Stop server…"
        case .openServing: "Open Serving"
        }
    }
}

extension ResourceHeaderPresentation {
    static func reviewActions(for service: ServingServiceObservation) -> [ServingRowAction] {
        (service.canUnload ? [.unload(title: ServingInventoryPresentation.unloadTitle(for: service))] : [])
            + (service.canStop ? [.stop] : [])
    }

    /// A running server's inline commands: the reviewed ones when an inventory service is attached, else Open Serving.
    static func serverActions(service: ServingServiceObservation?) -> [ServingRowAction] {
        let reviewed = service.map(reviewActions(for:)) ?? []
        return reviewed.isEmpty ? [.openServing] : reviewed
    }
}

/// Only an open popover needs model names and current stop/unload eligibility.
/// Observe comparison history and active work here, away from the toolbar label.
private struct ResourcePanelContent<Content: View>: View {
    let appHost: AppHost
    @ObservedObject var comparison: ComparisonCoordinator
    @ObservedObject var workflow: ModelWorkflowCoordinator
    let content: ([LibraryModel], ModelOccupancy, Bool) -> Content
    @State private var height = WorkbenchSize.ResourceHeader.popoverMaxHeight

    var body: some View {
        // A scroll view with only a maximum can give AppKit an empty fitting size.
        // Start with a usable viewport and fit it to the unscrolled content.
        ScrollView {
            content(appHost.librarySnapshot?.models ?? [], appHost.occupancy, comparison.hasLoadedHistory)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    min(proxy.size.height.rounded(.up), WorkbenchSize.ResourceHeader.popoverMaxHeight)
                } action: { measured in
                    if measured > 0 { height = measured }
                }
        }
        .frame(width: WorkbenchSize.ResourceHeader.popoverWidth, height: height)
    }
}

private struct ServingInventoryResourceSection: View {
    @ObservedObject var inventory: ServingInventoryCoordinator
    @ObservedObject var endpoint: EndpointSupervisor
    let models: [LibraryModel]
    let occupancy: ModelOccupancy
    let historyLoaded: Bool
    let hostMemoryBusy: Bool
    let onManage: (String?) -> Void
    let onReview: (ServingActionKind, ServingServiceObservation) -> Void

    var body: some View {
        let rows = ServingWorkspacePresentation.attentionFirst(ServingWorkspacePresentation.rows(
             ServingRows.build(slots: endpoint.fleet.slots, snapshot: inventory.snapshot), includeAvailable: false))
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text("Local serving models").font(WorkbenchTypography.label)
                Spacer()
                Button("Open Serving") { onManage(nil) }.buttonStyle(.borderless)
                    .accessibilityIdentifier("popover-open-serving")
            }
            ServingInventoryErrors(inventory: inventory)
            if rows.isEmpty {
                Text(inventory.isRefreshing ? "Reading local services…" : "No local serving models reported")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            ForEach(rows) { row in
                ServingPopoverRow(row: row, inventory: inventory, endpoint: endpoint, models: models,
                                  occupancy: occupancy, historyLoaded: historyLoaded, hostMemoryBusy: hostMemoryBusy, onManage: onManage, onReview: onReview)
                if row.id != rows.last?.id { Divider() }
            }
            Text("Process RAM is each process's physical footprint and may share pages. Provider readings and source estimates are separate; none are added to system headroom.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            if let date = inventory.processMemoryCapturedAt {
                Text("Process RAM read " + date.formatted(date: .omitted, time: .standard))
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            }
        }
    }
}

/// One served row: name, facts, the actions that stay reachable from any route, and the rest in a menu.
private struct ServingPopoverRow: View {
    let row: ServingRow
    @ObservedObject var inventory: ServingInventoryCoordinator
    @ObservedObject var endpoint: EndpointSupervisor
    let models: [LibraryModel]
    let occupancy: ModelOccupancy
    let historyLoaded: Bool
    let hostMemoryBusy: Bool
    let onManage: (String?) -> Void
    let onReview: (ServingActionKind, ServingServiceObservation) -> Void
    @State private var detailsOpen = false

    private var service: ServingServiceObservation? {
        switch row {
        case .endpoint(_, _, let service), .server(_, let service): service
        case .service(let service): .some(service)
        }
    }

    private var name: String {
        switch row {
        case .endpoint(let slot, _, let service):
            service?.name ?? MenuBarPresentation.modelName(slot.modelPath, models: models)
        case .server(let server, _):
            (HFRepoID.forPath(server.modelIdentity) ?? URL(fileURLWithPath: server.modelIdentity).lastPathComponent)
                + (server.adapterSummary.map { " · " + $0 } ?? "")
        case .service(let service): service.name
        }
    }

    private func mayStop(_ identity: String) -> Bool {
        ServedModelChange(historyLoaded: historyLoaded, blockedByWork: occupancy.blocksStop(modelIdentity: identity),
                          hostMemoryBusy: hostMemoryBusy, endpointChanging: endpoint.isChanging, workbenchManaged: true).allowed
    }

    private var identity: String {
        switch row {
        case .endpoint(let slot, _, _): slot.modelPath
        case .server(let server, _): server.modelIdentity
        case .service(let service): service.modelPath ?? service.modelID
        }
    }

    private var facts: String {
        switch row {
        case .endpoint(let slot, _, _):
            "MLX Workbench · :\(slot.port) · "
                 + ServingWorkspacePresentation.status(row, states: endpoint.slotStates)
        case .server(let server, _):
            [server.port.map { ":\($0)" }, server.residencySummary + ((server.activeRequests ?? 0) > 0 ? " · \(server.activeRequests ?? 0) active" : "")]
                .compactMap { $0 }.joined(separator: " · ")
        case .service(let service): service.providerName + " · " + service.statusText
        }
    }

    private var baseURL: String? {
        switch row {
        case .endpoint(let slot, _, _): "http://127.0.0.1:\(slot.port)/v1"
        case .server(let server, _): server.port.map { "http://127.0.0.1:\($0)/v1" }
        case .service(let service): service.baseURL
        }
    }

    private var modelID: String? {
        switch row {
        case .endpoint(let slot, _, _):
             ServedModelsSelection.connection(slot: slot, state: endpoint.slotStates[slot.id],
                                               server: ServingWorkspacePresentation.server(row))?.modelName
        case .server(let server, _): server.modelIdentity
        case .service(let service): service.server != nil || service.hostedModel != nil ? service.modelID : nil
        }
    }

    private var factsColor: Color {
        if let service, service.stale || service.residency == .unknown { return WorkbenchColor.warning }
        return WorkbenchColor.muted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            Text(name).font(WorkbenchTypography.label).lineLimit(1).truncationMode(.middle).help(identity)
            Text(facts).font(WorkbenchTypography.metadata).foregroundStyle(factsColor).lineLimit(2)
            if let reason = ServingWorkspacePresentation.attentionReason(row) {
                Label {
                    Text(reason + " " + ServingWorkspacePresentation.attentionNextStep).textSelection(.enabled)
                } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WorkbenchColor.failure) }
                .font(WorkbenchTypography.metadata)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("popover-attention-\(row.id)")
            }
            HStack(alignment: .top, spacing: WorkbenchSpacing.xs) {
                ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xxs) { inlineActions }
                Spacer(minLength: WorkbenchSpacing.xs)
                Menu { copyActions } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .frame(width: WorkbenchSize.Run.overflow)
                    .accessibilityLabel("Actions for \(name)")
            }
            .controlSize(.small)
            if let service {
                DisclosureGroup("Details", isExpanded: $detailsOpen) {
                    ServingServiceDetails(service: service, inventory: inventory)
                        .padding(.top, WorkbenchSpacing.xxs)
                }
                .font(WorkbenchTypography.metadata)
                .accessibilityLabel("Details for \(name)")
            }
        }
        .contextMenu { inlineActions; Divider(); copyActions }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("popover-serving-\(row.id)")
    }

    private func actionButtons(_ actions: [ServingRowAction], service: ServingServiceObservation?) -> some View {
        ForEach(actions, id: \.title) { action in
            switch action {
            case .unload:
                Button(action.title) { if let service { onReview(.unload, service) } }
                    .disabled(service.map { inventory.isChanging || !inventory.mayChange($0) } ?? true)
            case .stop:
                Button(action.title) { if let service { onReview(.stop, service) } }
                    .disabled(service.map { inventory.isChanging || !inventory.mayChange($0) } ?? true)
            case .openServing:
                Button(action.title) { onManage(row.id) }
            }
        }
    }

    @ViewBuilder private var inlineActions: some View {
        switch row {
        case .endpoint(let slot, _, let service):
            if slot.enabled {
                Button("Stop") {
                    Task {
                        guard mayStop(slot.modelPath) else { return }
                        await endpoint.setSlotEnabled(id: slot.id, false)
                    }
                }
                .disabled(!mayStop(slot.modelPath))
            } else {
                Button("Start…") { onManage(row.id) }
                    .disabled(endpoint.isChanging || !historyLoaded || occupancy.blocksStop(modelIdentity: slot.modelPath))
            }
            if let service, service.canUnload {
                Button("Unload model…") { onReview(.unload, service) }
                    .disabled(inventory.isChanging || !inventory.mayChange(service))
            }
        case .server(_, let service):
            actionButtons(ResourceHeaderPresentation.serverActions(service: service), service: service)
        case .service(let service):
            actionButtons(ResourceHeaderPresentation.reviewActions(for: service), service: service)
        }
    }

    @ViewBuilder private var copyActions: some View {
        if let baseURL { Button("Copy base URL") { ServedModelsSelection.copy(baseURL) } }
        if let modelID { Button("Copy model ID") { ServedModelsSelection.copy(modelID) } }
    }
}

/// Shared entry point from Run and the toolbar resource popover.
struct ProcessMemoryButton: View {
    let onOpen: () -> Void
    var body: some View {
        Button(action: onOpen) {
            Label("What’s using memory…", systemImage: "list.bullet.rectangle")
        }
        .buttonStyle(.borderless)
        .font(WorkbenchTypography.secondary)
        .accessibilityIdentifier("inspect-process-memory")
        .help("Read the largest processes by memory without stopping anything")
    }
}

struct ProcessMemorySheet: View {
    @ObservedObject var resources: SystemResourceMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var activityMonitorError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text("What’s using memory").font(WorkbenchTypography.title)
                    Text("Largest processes by memory, as Activity Monitor reports it")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await resources.refreshProcesses() }
                }
                .disabled(resources.refreshingProcesses)
            }
            Text("Each value is the process's physical footprint, including GPU buffers it owns. Shared pages count in more than one process, so values do not add up to system memory use or change the model-fit estimate.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            if let error = resources.processError {
                Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                    .accessibilityIdentifier("process-memory-error")
            }
            HStack {
                if resources.refreshingProcesses { ProgressView().controlSize(.small) }
                if let date = resources.processCapturedAt {
                    Text("Read \(date.formatted(date: .omitted, time: .standard)) · Refresh to update")
                        .accessibilityIdentifier("process-memory-timestamp")
                } else { Text(resources.processError == nil ? "Reading processes…" : "No reading available") }
            }
            .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            Table(Array((resources.processMemory?.processes ?? []).prefix(15))) {
                TableColumn("Process") { process in
                    Text(process.name).lineLimit(1).help(process.name)
                }
                TableColumn("PID") { process in Text(String(process.pid)).monospacedDigit() }
                    .width(65)
                TableColumn("Memory") { process in
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: process.memoryBytes), countStyle: .memory))
                        .monospacedDigit()
                }.width(110)
            }
            .accessibilityIdentifier("process-memory-table")
            .frame(minHeight: 160, maxHeight: .infinity)
            Text("Up to 15 readable processes. Exited or unreadable processes are omitted. Process names may be shortened by macOS; they do not identify individual models or clients.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            if let activityMonitorError {
                Text(activityMonitorError).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.warning)
            }
            HStack {
                Button("Open Activity Monitor") {
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else {
                        activityMonitorError = "Activity Monitor could not be found."
                        return
                    }
                    NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, error in
                        Task { @MainActor in
                            activityMonitorError = error == nil ? nil : "Activity Monitor could not be opened."
                        }
                    }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 480, idealWidth: 580, maxWidth: 640, minHeight: 460, idealHeight: 520, maxHeight: 560)
        .task { await resources.refreshProcesses() }
    }
}

/// A cached view of explicit connections. Only its Refresh buttons read a host.
struct SavedModelHostsSection: View {
    @ObservedObject var hosts: ModelHostsCoordinator
    let onOpenHost: (ModelHost?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Saved model hosts").font(WorkbenchTypography.label)
            Text("Snapshots, refreshed individually. Reported model memory is separate from system headroom.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            if let error = hosts.storageError {
                Text(error).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.warning)
            }
            if hosts.hosts.isEmpty {
                Text("No saved connections").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                Button("Manage hosts…") { onOpenHost(nil) }.buttonStyle(.borderless)
            }
            ForEach(hosts.hosts) { host in
                hostRow(host)
            }
        }
        .accessibilityIdentifier("saved-model-hosts")
    }

    private func hostRow(_ host: ModelHost) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(host.name).font(WorkbenchTypography.label).lineLimit(2).help(host.baseURL)
                Spacer(minLength: WorkbenchSpacing.xs)
                Button("Open host") { onOpenHost(host) }
                    .accessibilityLabel("Open \(host.name) in Library")
                    .accessibilityIdentifier("open-resource-host-\(host.id)")
                Button { Task { await hosts.refresh(host.id) } } label: {
                    if hosts.refreshing.contains(host.id) { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .disabled(hosts.refreshing.contains(host.id))
                .help("Refresh this host's inventory and activity")
                .accessibilityLabel("Refresh \(host.name)")
                .accessibilityIdentifier("refresh-resource-host-\(host.id)")
            }
            Text(host.provider.title + " · " + host.baseURL)
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted).lineLimit(2)
            if let error = hosts.errors[host.id] {
                Text(error).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.warning)
            }
            if let inventory = hosts.inventories[host.id] {
                Text("Inventory read " + inventory.capturedAt.formatted(date: .abbreviated, time: .standard))
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                Text(inventory.activity.map { activity in
                    activity.state.title + " · checked " + activity.checkedAt.formatted(date: .abbreviated, time: .standard)
                } ?? "Activity unknown")
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                Text(inventory.loadedStateSummary).font(WorkbenchTypography.secondary)
                if host.provider.adapter.reportsDeviceMemory { HostDeviceMemoryDisclosure(snapshot: inventory.deviceMemory) }
                ForEach(Array(inventory.reportedLoadedModels.prefix(3))) { model in
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text(model.name).font(WorkbenchTypography.secondary).lineLimit(2)
                        Text(model.memoryBytes.map { "Host-reported memory: " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .memory) }
                             ?? "Model memory unknown")
                            .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    }
                }
                if inventory.reportedLoadedModels.count > 3 {
                    Text("\(inventory.reportedLoadedModels.count - 3) more reported loaded · Open host to inspect")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }
                if !inventory.warnings.isEmpty {
                    Text("Inventory has warnings · Open host for details")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.warning)
                }
            } else {
                Text("Not refreshed · loaded state and activity unknown")
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            }
        }
        .buttonStyle(.borderless)
    }
}
