import SwiftUI

/// Decides the pinned bar's arrangement and which controls it offers.
@MainActor @Observable
final class ConnectionBarModel {
    enum Arrangement { case row, twoRows, stacked }

    private let supervisor: EndpointSupervisor

    init(supervisor: EndpointSupervisor) { self.supervisor = supervisor }

    func arrangement(width: CGFloat) -> Arrangement {
        width >= 920 ? .row : width >= 560 ? .twoRows : .stacked
    }

    func canChangeModel(_ slot: EndpointSlot) -> Bool { !slot.isTrainedAdapter && slot.removalStopPending != true }

    func isDegraded(_ slot: EndpointSlot) -> Bool {
        if case .degraded = supervisor.slotStates[slot.id] { return true }
        return false
    }

    func keyHelp(_ slot: EndpointSlot) -> String {
        (slot.apiKeySHA256 != nil ? "Protected: clients need the API key. " : "Open: any local client can connect. ")
            + ServingInspectorPresentation.caption(.requireKey)
    }

    func keyLabel(_ server: ServerInfo) -> String {
        server.apiKeySHA256 == nil ? "No API key required" : "API key required"
    }
}

/// Pinned above the scrolling inspector: state, address, port, key and Start or Stop.
struct ConnectionBarSection: View {
    let appHost: AppHost
    let model: ConnectionBarModel
    @ObservedObject var endpoint: EndpointSupervisor
    @ObservedObject var frontDoor: FrontDoorCoordinator
    let row: ServingRow
    let models: [LibraryModel]
    let viewportWidth: CGFloat
    let actions: EndpointSectionActions

    private var changes: EndpointChanges { EndpointChanges(appHost: appHost) }

    var body: some View {
        Group {
            switch model.arrangement(width: viewportWidth) {
            case .row:
                HStack(spacing: WorkbenchSpacing.md) {
                    identity.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    address
                    controls
                }
            case .twoRows:
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    identity
                    HStack(spacing: WorkbenchSpacing.sm) {
                        address
                        Spacer(minLength: 0)
                        controls
                    }
                }
            case .stacked:
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    identity
                    address
                    controls
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, WorkbenchSpacing.lg)
        .padding(.vertical, WorkbenchSpacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkbenchColor.surface)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("serving-connection-bar")
    }

    private var identity: some View {
        let name = ServingWorkspacePresentation.name(row, models: models)
        return HStack(spacing: WorkbenchSpacing.xs) {
            Circle().fill(ServingWorkspacePresentation.dotColor(row, states: endpoint.slotStates)).frame(width: 8, height: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                Text(name).font(WorkbenchTypography.emphasis).lineLimit(1).truncationMode(.middle).help(name)
                ServingStatusLabel(row: row, states: endpoint.slotStates, compact: true)
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    .lineLimit(1).truncationMode(.tail)
            }
        }
    }

    @ViewBuilder
    private var address: some View {
        if let url = ServingWorkspacePresentation.baseURL(row, listener: frontDoor.listening) {
            HStack(spacing: WorkbenchSpacing.xs) {
                Text(url).font(WorkbenchTypography.value).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
                    .help("Base URL. Loopback only: reachable from this Mac.")
                Button { ServedModelsSelection.copy(url) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help("Copy base URL")
                    .accessibilityLabel("Copy base URL").accessibilityIdentifier("serving-copy-base-url")
            }
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxs)
            .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip))
        }
    }

    private var controls: some View {
        let structural = appHost.servingInventory.structural
        let server = ServingWorkspacePresentation.server(row)
        return HStack(spacing: WorkbenchSpacing.sm) {
            if case .endpoint(let slot, _, _) = row {
                if model.canChangeModel(slot) {
                    ServingModelChangeButton(slot: slot, models: models, slots: endpoint.fleet.slots,
                                             disabled: ServeSlotRules.isBlocked(slot, in: endpoint)) { target in
                        actions.changeModel(slot, target)
                    }
                }
                let isUnified = ServingWorkspacePresentation.routedPort(row, listener: frontDoor.listening) != nil
                if !isUnified {
                    ServingPortControl(
                        slot: slot,
                        isDisabled: ServeSlotRules.isBlocked(slot, in: endpoint) || slot.splashPresetName != nil
                    ) { portText in
                        actions.changePort(slot, portText)
                    }
                    .id(slot.id)
                }
                Toggle(isOn: Binding(get: { slot.apiKeySHA256 != nil }, set: { value in
                    if value != (slot.apiKeySHA256 != nil) { actions.authenticate(slot, value) }
                })) {
                    Image(systemName: slot.apiKeySHA256 != nil ? "lock.fill" : "lock.open")
                }
                .toggleStyle(.button)
                .disabled(ServeSlotRules.isBlocked(slot, in: endpoint))
                .accessibilityLabel("Protected by Workbench key")
                .accessibilityIdentifier("serving-require-api-key")
                .help(model.keyHelp(slot))
                ServeEndpointToggleButton(
                    slot: slot,
                    endpoint: endpoint,
                    comparison: appHost.comparison,
                    mayStop: changes.mayStop(slot),
                    onStop: { Task { if let error = await changes.stop(slot) { actions.report(error) } } },
                    onStart: { actions.start(slot) }
                )
                if model.isDegraded(slot) {
                    Button("Restart") { actions.restart(slot) }
                        .buttonStyle(.borderedProminent)
                        .disabled(ServeSlotRules.isBlocked(slot, in: endpoint))
                        .accessibilityIdentifier("serving-restart-degraded")
                }
            } else {
                if let server {
                    Image(systemName: server.apiKeySHA256 == nil ? "lock.open" : "lock.fill")
                        .foregroundStyle(WorkbenchColor.muted)
                        .help(model.keyLabel(server))
                        .accessibilityLabel(model.keyLabel(server))
                }
                if let service = ServingWorkspacePresentation.service(row), service.canStop {
                    Button("Stop server…") { Task { await appHost.servingInventory.prepare(.stop, service: service) } }
                        .buttonStyle(.workbenchPrimary)
                        .disabled(!appHost.servingInventory.mayChange(service) || structural.isChanging)
                }
            }
        }
    }
}
