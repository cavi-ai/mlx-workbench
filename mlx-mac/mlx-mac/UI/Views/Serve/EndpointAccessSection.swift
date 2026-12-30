import SwiftUI

/// Decides the key commands and the address the selected endpoint's connection examples use.
@MainActor @Observable
final class EndpointAccessModel {
    enum KeyRoute: Equatable {
        case shared(port: Int)
        case separate
    }

    var showsInternalPort = false

    private let supervisor: EndpointSupervisor

    init(supervisor: EndpointSupervisor) { self.supervisor = supervisor }

    /// How a protected endpoint relates to the Workbench API's key; nil without both keys.
    func keyRoute(_ slot: EndpointSlot) -> KeyRoute? {
        guard let hash = slot.apiKeySHA256, let door = supervisor.fleet.frontDoor else { return nil }
        return hash == door.apiKeySHA256 ? .shared(port: door.port) : .separate
    }

    func quickConnectTarget(for row: ServingRow) -> QuickConnectTarget? {
        let server = ServingWorkspacePresentation.server(row)
        if let server, let target = QuickConnectTarget.direct(server: server, baseURL: ServingWorkspacePresentation.baseURL(row)) {
            return target
        }
        if case .endpoint(let slot, _, _) = row {
            return QuickConnectTarget.direct(slot: slot, server: server)
        }
        if let baseURL = ServingWorkspacePresentation.baseURL(row) {
            let modelID = ServingWorkspacePresentation.modelID(row)
            guard !modelID.isEmpty else { return nil }
            return QuickConnectTarget(
                baseURL: baseURL,
                modelID: modelID,
                requiresAPIKey: false,
                isFrontDoor: false,
                supportsChat: true,
                statusLabel: ServingWorkspacePresentation.status(row, states: supervisor.slotStates)
            )
        }
        return nil
    }
}

struct EndpointAccessSection: View {
    let appHost: AppHost
    @Bindable var model: EndpointAccessModel
    @ObservedObject var endpoint: EndpointSupervisor
    let row: ServingRow
    let onRouteSelection: (AppRoute) -> Void
    let actions: EndpointSectionActions

    var body: some View {
        let server = ServingWorkspacePresentation.server(row)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            if case .endpoint(let slot, _, _) = row {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                        if let hash = slot.apiKeySHA256 {
                            HStack {
                                Button("Copy API key") {
                                    actions.copyKey(hash)
                                }.accessibilityIdentifier("serving-copy-api-key")
                                if case .shared = model.keyRoute(slot) {
                                    Button("Reset Workbench key…") { actions.resetWorkbenchKey() }.disabled(endpoint.isChanging)
                                        .accessibilityIdentifier("serving-reset-workbench-key")
                                }
                            }
                        }
                        switch model.keyRoute(slot) {
                        case .shared(let port):
                            Text("Uses the Workbench key · routed at 127.0.0.1:\(String(port)) while the Workbench API runs.")
                                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        case .separate:
                            Button("Use Workbench key…") { actions.authenticate(slot, true) }
                                .disabled(ServeSlotRules.isBlocked(slot, in: endpoint))
                                .accessibilityIdentifier("serving-use-front-door-key")
                        case nil:
                            EmptyView()
                        }
                }
            }
            if let server, server.jit == true, UseChatClient.supports(server) {
                ServeTailnetAddressField(tailnet: appHost.tailnetSharing, port: server.port)
                Button("Share via Tailscale…") { actions.present(.tailnet(server)) }
                    .accessibilityIdentifier("serving-share-tailnet")
            }
            if let server, WireEndpoint(server: server) != nil {
                ServingClientSetup(appHost: appHost, server: server, onRouteSelection: onRouteSelection)
                    .id("clients-\(server.id)")
            } else {
                Text(server?.runtime == "tasks" ? "This model uses the typed task API. Copy its API address and run a task from Tasks." : "Start this endpoint to connect an app.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            if let quickTarget = model.quickConnectTarget(for: row) {
                ServeQuickConnectDisclosure(
                    frontDoor: appHost.frontDoor,
                    target: quickTarget,
                    server: ServingWorkspacePresentation.server(row)
                )
            }
            if case .endpoint(let slot, _, _) = row {
                DisclosureGroup("Internal backend port", isExpanded: $model.showsInternalPort) {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        ServingPortControl(
                            slot: slot,
                            isDisabled: ServeSlotRules.isBlocked(slot, in: endpoint) || slot.splashPresetName != nil
                        ) { portText in
                            actions.changePort(slot, portText)
                        }
                        .id(slot.id)
                        Text("Internal loopback port: http://127.0.0.1:\(slot.port)/v1")
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                    .padding(.top, WorkbenchSpacing.xxs)
                }
                .font(WorkbenchTypography.secondary)
            }
        }
    }
}
