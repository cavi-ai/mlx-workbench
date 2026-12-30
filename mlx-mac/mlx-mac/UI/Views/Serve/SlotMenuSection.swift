import SwiftUI

/// Decides which commands the endpoint menu offers and what they copy.
@MainActor @Observable
final class SlotMenuModel {
    private let supervisor: EndpointSupervisor

    init(supervisor: EndpointSupervisor) { self.supervisor = supervisor }

    /// The model name clients send; a protected endpoint without a connection names the server's model.
    func modelID(_ slot: EndpointSlot, server: ServerInfo?) -> String? {
        if let connection = ServedModelsSelection.connection(slot: slot, state: supervisor.slotStates[slot.id], server: server) {
            return connection.modelName
        }
        return slot.apiKeySHA256 != nil ? server?.modelIdentity : nil
    }

    func usesWorkbenchKey(_ slot: EndpointSlot) -> Bool {
        slot.apiKeySHA256 != nil && slot.apiKeySHA256 == supervisor.fleet.frontDoor?.apiKeySHA256
    }

    func authenticationTitle(_ slot: EndpointSlot) -> String {
        slot.apiKeySHA256 == nil ? "Protect with Workbench key…" : "Disable authentication…"
    }
}

/// The endpoint's commands in the overflow menu.
struct SlotMenuSection: View {
    let model: SlotMenuModel
    @ObservedObject var endpoint: EndpointSupervisor
    let inventory: ServingInventoryCoordinator
    let slot: EndpointSlot
    let server: ServerInfo?
    let service: ServingServiceObservation?
    let name: String
    let includeCopyURL: Bool
    /// Nil when the endpoint's model is not in Library.
    let onShowInLibrary: (() -> Void)?
    let actions: EndpointSectionActions

    var body: some View {
        Menu {
            items
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: WorkbenchSize.Run.overflow)
        .help("Endpoint actions")
        .disabled(endpoint.isChanging)
        .accessibilityLabel("Actions for \(name)")
    }

    @ViewBuilder
    private var items: some View {
        let structural = inventory.structural
        Group {
            if includeCopyURL {
                Button("Copy base URL") { ServedModelsSelection.copy("http://127.0.0.1:\(slot.port)/v1") }
                Divider()
            }
            Toggle("Load on request", isOn: Binding(
                get: { slot.usesJIT },
                set: { value in Task { await endpoint.setSlotLoadOnRequest(id: slot.id, value) } }))
                .help("Keep the endpoint reachable without resident weights. Changing load mode restarts this endpoint.")
                .disabled(endpoint.isUnloading)
            if slot.usesJIT {
                Button("Memory management…") { actions.scroll(.load) }
            }
            if ServeSlotRules.usesSplash(slot, server: server) {
                Button("Splash presets…") { actions.present(.splashPreset(slot)) }
                    .disabled(endpoint.pendingStops[slot.id] != nil)
            }
            Button("Inference settings…") { actions.scroll(.inference) }
                .disabled(endpoint.pendingStops[slot.id] != nil)
                .help("Review and edit inference settings (restarts running endpoints).")
            if let modelID = model.modelID(slot, server: server) {
                Button("Copy model ID") { ServedModelsSelection.copy(modelID) }
            }
            if let hash = slot.apiKeySHA256 {
                Button("Copy API key") {
                    actions.copyKey(hash)
                }
                if model.usesWorkbenchKey(slot) {
                    Button("Reset Workbench key…") { actions.resetWorkbenchKey() }
                        .disabled(endpoint.isChanging)
                }
            }
            Button(model.authenticationTitle(slot)) {
                actions.authenticate(slot, slot.apiKeySHA256 == nil)
            }.disabled(ServeSlotRules.isBlocked(slot, in: endpoint))
                .help("Changes to authentication on a running endpoint trigger a restart.")
            if server?.runtime == "tasks" {
                Button("Copy jobs URL") { ServedModelsSelection.copy("http://127.0.0.1:\(slot.port)/v1/tasks") }
            }
            if let service, service.canUnload {
                Button("Unload model…") { Task { await inventory.prepare(.unload, service: service) } }
                    .disabled(structural.isChanging || !inventory.mayChange(service))
            }
            Button("Restart server") { actions.restart(slot) }
                .disabled(ServeSlotRules.isBlocked(slot, in: endpoint))
            if let logPath = server?.logPath ?? endpoint.lastLogPath(for: slot.id) {
                Button("Reveal server log") {
                    let url = URL(fileURLWithPath: logPath)
                    if FileManager.default.fileExists(atPath: logPath) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        NSWorkspace.shared.open(url.deletingLastPathComponent())
                    }
                }
            }
            if let onShowInLibrary {
                Button("Show in Library", action: onShowInLibrary)
            }
            Divider()
            Button("Remove server…", role: .destructive) { actions.remove(slot) }
                .disabled(endpoint.isChanging)
                .help("Remove this endpoint. Model files stay in Library.")
        }
    }
}
