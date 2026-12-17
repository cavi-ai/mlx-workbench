import AppKit
import SwiftUI

enum ServedModelsWindow {
    static let mainID = "workbench"
}

enum ServedModelsSelection {
    static func candidates(models: [LibraryModel], slots: [EndpointSlot], query: String) -> [LibraryModel] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return models.filter { model in
            model.readiness == .ready && ModelTaskPresentation.supportsEndpoint(model)
                && !slots.contains { matches($0, model: model) }
                && (query.isEmpty || model.displayName.localizedCaseInsensitiveContains(query))
        }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    static func matches(_ slot: EndpointSlot, model: LibraryModel) -> Bool {
        slot.modelPath == model.item.path || model.outputPaths.contains(slot.modelPath)
    }

    static func canConfirm(model: LibraryModel?, models: [LibraryModel]) -> Bool {
        guard let model, model.item.signature?.isEmpty == false else { return false }
        return models.contains { $0.item.path == model.item.path && $0.item.signature == model.item.signature && $0.readiness == .ready && ModelTaskPresentation.supportsEndpoint($0) }
    }

    static func nextPort(slots: [EndpointSlot], servers: [ServerInfo]) -> Int? {
        let used = Set(slots.map(\.port) + servers.compactMap(\.port))
        return (EndpointConfig.defaultPort...65535).first { !used.contains($0) }
    }

    static func connection(slot: EndpointSlot, state: EndpointState?, server: ServerInfo?) -> WireEndpoint? {
        guard slot.enabled, case .running(let path, let port) = state,
              path == slot.modelPath, port == slot.port, let server, server.port == slot.port,
              server.matchesModel(of: slot) else { return nil }
        return WireEndpoint(server: server)
    }

    static func copyCredential(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(value, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        guard pasteboard.writeObjects([item]) else { return }
        let revision = pasteboard.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(60))
            if pasteboard.changeCount == revision { pasteboard.clearContents() }
        }
    }

    static func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

/// Cached observations only; path matching never resolves files during rendering.
enum ServingInventoryPresentation {
    /// "18.2 GB in use · 6.4 GB cache · 25.0 GB peak", leaving out counters the worker could not read.
    static func allocatorSummary(_ reading: WorkerMemoryReading) -> String {
        let parts = [reading.activeBytes.map { ReclaimFormat.byteCount($0) + " in use" },
                     reading.cacheBytes.map { ReclaimFormat.byteCount($0) + " cache" },
                     reading.peakBytes.map { ReclaimFormat.byteCount($0) + " peak" }].compactMap { $0 }
        return parts.isEmpty ? "Not reported" : parts.joined(separator: " · ")
    }

    static func actionNote(_ action: ServingActionKind) -> String {
        switch action {
        case .unload: "Release model weights and keep the endpoint reachable. Its next request loads the same local files."
        case .stop: "Stop this server. Model files stay in place."
        case .releaseCache: "Return the free buffers MLX keeps for reuse to the system. The model stays loaded; the next request may run slightly slower while buffers are reallocated."
        }
    }

    static func localServices(_ snapshot: ServingInventorySnapshot) -> [ServingServiceObservation] {
        snapshot.services.filter(\.isLocal)
    }

    static func service(for slot: EndpointSlot, in snapshot: ServingInventorySnapshot) -> ServingServiceObservation? {
        let candidates = snapshot.services.filter {
            $0.isLocal && $0.server?.port == slot.port && $0.server?.state?.lowercased() != "stopped"
        }
        let active = candidates.filter { !$0.stale }
        let observed = active.isEmpty ? candidates : active
        guard observed.count == 1, let service = observed.first, service.isWorkbenchManaged,
              let server = service.server, server.state == "running", server.matchesModel(of: slot) else { return nil }
        return service
    }

    static func liveServer(for slot: EndpointSlot, in snapshot: ServingInventorySnapshot) -> ServerInfo? {
        guard let service = service(for: slot, in: snapshot), !service.stale else { return nil }
        return service.server
    }

    static func additionalServices(_ snapshot: ServingInventorySnapshot, slots: [EndpointSlot]) -> [ServingServiceObservation] {
        let configured = Set(slots.compactMap { service(for: $0, in: snapshot)?.id })
        return localServices(snapshot).filter { !configured.contains($0.id) }
    }

    static func linkedServices(for model: LibraryModel, in snapshot: ServingInventorySnapshot) -> [ServingServiceObservation] {
        let paths = Set(([model.item.path] + model.sourcePaths + model.outputPaths).map(normalizedPath))
        return localServices(snapshot).filter { service in
            guard service.isActivelyServing, let path = service.modelPath else { return false }
            return paths.contains(normalizedPath(path))
        }
    }

    static func resourceSelection(for service: ServingServiceObservation) -> HostResourceSelection? {
        guard let host = service.host, let model = service.hostedModel, !model.isCloudModel else { return nil }
        switch host.provider.adapter.releaseScope {
        case .host: return HostResourceSelection()
        case .model: return HostResourceSelection(modelID: model.modelID)
        case .instance:
            guard let instances = model.loadedInstanceIDs, instances.count == 1 else { return nil }
            return HostResourceSelection(modelID: model.modelID, instanceID: instances[0])
        case nil: return nil
        }
    }

    static func unloadTitle(for service: ServingServiceObservation) -> String {
        switch service.host?.provider.adapter.releaseScope {
        case .host: "Free host memory…"
        case .instance: "Unload instance…"
        default: "Unload model…"
        }
    }

    static func summary(_ snapshot: ServingInventorySnapshot) -> String {
        let local = localServices(snapshot).filter { $0.server != nil || $0.hostedModel != nil }
        guard snapshot.capturedAt != nil else { return "Reading local serving models…" }
        guard !local.isEmpty else { return "No local serving models reported" }
        let unknown = snapshot.unknownCount > 0 ? " · \(snapshot.unknownCount) unknown" : ""
        return "\(snapshot.loadedCount) loaded · \(local.count) local models\(unknown)"
    }

    static func icon(_ snapshot: ServingInventorySnapshot, slots: [EndpointSlot], states: [UUID: EndpointState]) -> String {
        if !snapshot.sourceErrors.isEmpty || snapshot.unknownCount > 0 { return "exclamationmark.triangle" }
        if snapshot.loadedCount > 0 { return "bolt.fill" }
        return MenuBarPresentation.fleetIcon(slots: slots, states: states)
    }

    private static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

struct ServingInventoryErrors: View {
    @ObservedObject var inventory: ServingInventoryCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            if !inventory.supportsEngineDiscovery {
                Text("This engine reports Workbench endpoints only. Update the engine to discover other MLX Agent servers.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
            }
            let sources = inventory.snapshot.sourceErrors.keys.sorted()
            if !sources.isEmpty {
                DisclosureGroup(isExpanded: $showsSourceErrors) {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        ForEach(sources, id: \.self) { source in
                            Text(sourceTitle(source) + ": " + (inventory.snapshot.sourceErrors[source] ?? "Unavailable"))
                                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, WorkbenchSpacing.xxs)
                } label: {
                    Label(sources.count == 1 ? "1 source did not answer" : "\(sources.count) sources did not answer",
                          systemImage: "exclamationmark.triangle")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                }
                .accessibilityIdentifier("serving-source-errors")
            }
        }
    }

    @State private var showsSourceErrors = false

    private func sourceTitle(_ source: String) -> String {
        if let service = inventory.snapshot.services.first(where: { $0.sourceID == source }) {
            return service.providerName + (service.host.map { " · " + $0.baseURL } ?? "")
        }
        if source == "engine" { return "MLX Agent discovery" }
        if source.hasPrefix("engine:") { return "MLX Agent receipts · " + String(source.dropFirst(7)) }
        return source.hasPrefix("host:") ? "Model host" : source
    }
}

struct ServingSystemHeadroom: View {
    @ObservedObject var resources: SystemResourceMonitor

    var body: some View {
        if let memory = resources.memory {
            Text(String(format: "System headroom: %.1f GB available", Double(memory.availableBytes) / 1e9))
                .font(WorkbenchTypography.label.monospacedDigit())
                .foregroundStyle(memory.availableBytes < FitAdvisor.reserveBytes ? WorkbenchColor.warning : WorkbenchColor.ink)
        } else {
            Text("System headroom unavailable").font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
        }
    }
}

struct ServingServiceRow: View {
    let service: ServingServiceObservation
    @ObservedObject var inventory: ServingInventoryCoordinator
    /// Compact rows keep the reviewed actions inline, move copy actions into a menu and fold the details away.
    var compact = false
    let onPrepare: (ServingActionKind) -> Void
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
                Text(service.name).font(WorkbenchTypography.emphasis).textSelection(.enabled)
                    .lineLimit(compact ? 1 : nil).truncationMode(.middle)
                Spacer(minLength: WorkbenchSpacing.xs)
                if compact { copyMenu }
            }
            Text(service.providerName + " · " + service.statusText)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(service.stale || service.residency == .unknown ? WorkbenchColor.warning : WorkbenchColor.muted)
            if compact {
                DisclosureGroup("Details", isExpanded: $showsDetails) {
                    ServingServiceDetails(service: service, inventory: inventory).padding(.top, WorkbenchSpacing.xxs)
                }
                .font(WorkbenchTypography.secondary)
                .accessibilityLabel("Details for \(service.name)")
            } else {
                ServingServiceDetails(service: service, inventory: inventory)
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack(alignment: .leading) { actions }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("serving-service-\(service.id)")
    }

    private var copyMenu: some View {
        Menu {
            copyActions
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: WorkbenchSize.Run.overflow)
        .accessibilityLabel("Actions for \(service.name)")
    }

    @ViewBuilder private var copyActions: some View {
        if let endpoint = service.baseURL {
            Button("Copy base URL") { ServedModelsSelection.copy(endpoint) }
        }
        if service.server != nil || service.hostedModel != nil {
            Button("Copy model ID") { ServedModelsSelection.copy(service.modelID) }
        }
    }

    @ViewBuilder private var actions: some View {
        if service.canUnload {
            Button(ServingInventoryPresentation.unloadTitle(for: service)) { onPrepare(.unload) }
                .disabled(inventory.isChanging || !inventory.mayChange(service))
        }
        if service.canStop {
            Button("Stop server…") { onPrepare(.stop) }
                .disabled(inventory.isChanging || !inventory.mayChange(service))
        }
        if !compact { copyActions }
    }
}

struct ServingServiceDetails: View {
    enum Section: Hashable { case source, memory }
    let service: ServingServiceObservation
    @ObservedObject var inventory: ServingInventoryCoordinator
    var sections: Set<Section> = [.source, .memory]

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            if sections.contains(.source) {
                MonitorField(label: "Model", value: service.hostedModel == nil && service.server == nil ? "Not reported" : service.modelID)
                MonitorField(label: "Endpoint", value: service.baseURL ?? "Not reported", monospaced: true)
                MonitorField(label: "Model path", value: service.modelPath ?? "Not reported", monospaced: true)
                if let receipts = service.server?.receiptsDirectory {
                    MonitorField(label: "Receipts", value: receipts, monospaced: true)
                }
                if let runtime = service.runtime {
                    MonitorField(label: "Runtime", value: ServingWorkspacePresentation.runtimeTitle(runtime) ?? runtime)
                }
                if let active = service.server?.activeRequests { MonitorField(label: "Active requests", value: active.formatted()) }
            }
            if sections.contains(.memory) {
                MonitorField(label: "Model process", value: service.modelProcessID.map { memory(for: $0) + " · PID \($0)" } ?? "Unknown")
                if let pid = service.server?.pid, pid != service.modelProcessID {
                    MonitorField(label: "Server process", value: memory(for: pid) + " · PID \(pid)")
                }
                if let pid = service.hostProcessID {
                    MonitorField(label: "Shared host", value: memory(for: pid) + " · PID \(pid)")
                }
                if let reading = service.server?.workerMemory {
                    MonitorField(label: "MLX allocator", value: ServingInventoryPresentation.allocatorSummary(reading))
                }
                if let bytes = service.reportedMemoryBytes {
                    MonitorField(label: "Provider allocation", value: byteCount(bytes))
                }
                if let allocation = service.server?.memoryAllocation {
                    if let bytes = allocation.estimatedResidentBytes { MonitorField(label: "Source estimate", value: byteCount(bytes)) }
                    if let bytes = allocation.budgetBytes { MonitorField(label: "Memory budget", value: byteCount(bytes)) }
                    if let mode = allocation.mode { MonitorField(label: "Allocation mode", value: mode) }
                }
                if let date = inventory.processMemoryCapturedAt, service.modelProcessID != nil || service.server?.pid != nil {
                    MonitorField(label: "Process memory read", value: date.formatted(date: .omitted, time: .standard))
                }
            }
            MonitorField(label: "Last observed", value: service.capturedAt.formatted(date: .abbreviated, time: .standard))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func memory(for pid: Int) -> String {
        guard !service.stale, let bytes = inventory.processMemory[pid] else { return "Unknown" }
        return byteCount(Int64(clamping: bytes))
    }

    private func byteCount(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .memory)
    }
}

struct ServingInventoryReviewSheet: View {
    @ObservedObject var inventory: ServingInventoryCoordinator
    @ObservedObject var hosts: ModelHostsCoordinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let review = inventory.actionReview {
            if let host = review.service.host, let selection = ServingInventoryPresentation.resourceSelection(for: review.service) {
                HostResourceSheet(coordinator: hosts, hostID: host.id, selection: selection)
            } else {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    Text(review.action.title + "?").font(WorkbenchTypography.title)
                    Text(review.service.name).font(WorkbenchTypography.emphasis)
                    Text(review.service.providerName + " · " + review.service.statusText)
                        .font(WorkbenchTypography.secondary)
                    ServingServiceDetails(service: review.service, inventory: inventory)
                    Text(ServingInventoryPresentation.actionNote(review.action))
                        .font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
                    ErrorBanner(text: inventory.actionError(for: .window))
                    HStack {
                        Button("Cancel") { inventory.cancelReview(surface: .window); dismiss() }.keyboardShortcut(.cancelAction)
                            .disabled(inventory.isChanging)
                        Spacer()
                        if inventory.isChanging { ProgressView().controlSize(.small) }
                        Button(review.action.title, role: .destructive) { Task { await inventory.confirm(surface: .window) } }
                            .disabled(inventory.isChanging || !inventory.mayChange(review.service))
                            .accessibilityIdentifier("serving-action-confirm")
                    }
                }
                .padding(WorkbenchSpacing.lg).frame(width: 520)
                .interactiveDismissDisabled(inventory.isChanging)
            }
        }
    }
}
