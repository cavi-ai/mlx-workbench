import SwiftUI

/// Settings > Serving: the Workbench API port. Start, stop and copy live on the Serving row.
struct FrontDoorEditor: View {
    nonisolated static let defaultPort = ServingRole.workbenchAPIDefaultPort
    @ObservedObject var coordinator: FrontDoorCoordinator
    @ObservedObject var endpoint: EndpointSupervisor
    @State private var portText = ""
    @State private var saveError: String?
    @State private var saveConfirmation: String?

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack {
                TextField("Port", text: $portText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 84)
                    .disabled(coordinator.isRunning || coordinator.busy || endpoint.isChanging)
                    .onChange(of: portText) { _, _ in
                        saveError = nil
                        saveConfirmation = nil
                    }
                    .onSubmit { Task { await save() } }
                    .accessibilityIdentifier("front-door-port")
                Button("Save") { Task { await save() } }
                    .disabled(coordinator.isRunning || coordinator.busy || endpoint.isChanging || port == nil || port == endpoint.fleet.frontDoor?.port)
                if coordinator.isRunning {
                    Button("Stop API") { Task { await coordinator.stop() } }
                        .disabled(coordinator.busy)
                }
            }
            if !portText.isEmpty && port == nil {
                Text("Enter a port from 1 to 65,535.")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.failure)
            }
            if coordinator.isRunning {
                Text("Stop the Workbench API above before changing its port.")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
            }
            if let saveError { InlineMessage(kind: .error, text: saveError) }
            else if let saveConfirmation {
                Text(saveConfirmation).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.success)
            }
        }
        .onAppear { if portText.isEmpty { portText = String(endpoint.fleet.frontDoor?.port ?? Self.defaultPort) } }
        .onChange(of: endpoint.fleet.frontDoor?.port) { _, updated in
            if let updated { portText = String(updated) }
        }
    }

    private var port: Int? { Int(portText).flatMap { (1...65535).contains($0) ? $0 : nil } }

    private func save() async {
        guard let port, endpoint.fleet.frontDoor?.port != port else { return }
        saveError = nil
        saveConfirmation = nil
        let saved = await endpoint.configureFrontDoor(port: port)
        if saved {
            saveConfirmation = "Port :\(port) saved."
        } else {
            saveError = endpoint.lastError ?? "Port could not be saved."
        }
    }
}

/// The first Serving row: the Workbench API address, state, routed model count and its controls.
struct WorkbenchAPIRowView: View {
    let appHost: AppHost
    @ObservedObject var coordinator: FrontDoorCoordinator
    @ObservedObject var endpoint: EndpointSupervisor
    @State private var message: String?
    @State private var showsSetup = false
    @State private var showsKeyWizard = false

    var body: some View {
        let settings = endpoint.fleet.frontDoor
        let row = ServingRolesPresentation.workbenchAPIRow(settings: settings, isRunning: coordinator.isRunning, slots: endpoint.fleet.slots)
        let collisions = FrontDoorCoordinator.detectCollisions(slots: endpoint.fleet.slots, frontDoorKeySHA256: settings?.apiKeySHA256)
        let unroutedSlots = endpoint.fleet.slots.filter { $0.enabled && $0.apiKeySHA256 != settings?.apiKeySHA256 }
        let routedCount = coordinator.listening?.allModelIDs.count
            ?? (settings == nil
                ? endpoint.fleet.slots.filter { $0.enabled && $0.apiKeySHA256 == nil }.count
                : row.routedCount)
        let routedText = routedCount == 1 ? "1 model" : "\(routedCount) models"
        let stateText = coordinator.isRunning
            ? (settings != nil ? "Protected · Running" : "Running")
            : (settings != nil ? "Protected · Stopped" : "Not set up")
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack {
                Label(row.title, systemImage: "point.3.connected.trianglepath.dotted").font(WorkbenchTypography.emphasis)
                Spacer(minLength: WorkbenchSpacing.xs)
                if coordinator.busy { ProgressView().controlSize(.small) }
                Text(stateText).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            }
            Text(row.address).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .accessibilityIdentifier("front-door-base-url")
            HStack(spacing: WorkbenchSpacing.sm) {
                if row.isRunning {
                    Button(row.stopTitle) { Task { await coordinator.stop() } }.disabled(coordinator.busy)
                        .accessibilityIdentifier("front-door-stop")
                } else {
                    Button("Start") {
                        Task {
                            message = nil
                            await coordinator.startProtected(using: endpoint)
                        }
                    }
                        .disabled(coordinator.busy || endpoint.isChanging)
                        .accessibilityIdentifier("front-door-start")
                        .help("Start the single shared loopback address for all models and roles.")
                }
                Text(routedText).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    .fixedSize().accessibilityIdentifier("front-door-models")
                    .help("All enabled models matching Workbench API access are reachable through this one port.")
                Spacer(minLength: 0)
                Button { ServedModelsSelection.copy(row.address) } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy address")
                .accessibilityLabel("Copy Workbench API address")
                Menu {
                    Button(row.copyAddressTitle) { ServedModelsSelection.copy(row.address) }
                    Button("Copy agent env export") {
                        ServedModelsSelection.copy(EndpointCredentialStore.activeAgentKeyShellExportCommand)
                    }
                    Button("Copy active key path") {
                        ServedModelsSelection.copy(EndpointCredentialStore.activeAgentKeyFileURL.path)
                    }
                    Divider()
                    Button(settings == nil ? "Create Workbench key…" : row.keyTitle) { showsKeyWizard = true }
                        .accessibilityIdentifier("front-door-workbench-key")
                    Button(row.setupTitle) { showsSetup = true }
                        .disabled(coordinator.endpoint == nil)
                        .accessibilityIdentifier("front-door-setup-opencode")
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Workbench API actions")
            }.controlSize(.small)
            if let settings, !unroutedSlots.isEmpty {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Label(
                        "\(unroutedSlots.count) \(unroutedSlots.count == 1 ? "endpoint needs" : "endpoints need") routing.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.warning)
                    Spacer(minLength: 0)
                    Button("Route \(unroutedSlots.count) through :\(settings.port)") {
                        Task {
                            guard await endpoint.routeAllEndpointsThroughWorkbenchAPI() else {
                                message = endpoint.lastError
                                return
                            }
                            message = nil
                            await coordinator.startProtected(using: endpoint)
                            await coordinator.refresh()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(coordinator.busy || endpoint.isChanging)
                    .accessibilityIdentifier("front-door-route-all")
                }
            }
            ForEach(collisions) { collision in
                InlineMessage(kind: .warning, text: collision.warningMessage)
                    .accessibilityIdentifier("front-door-collision-\(collision.modelName)")
            }
            if let problem = coordinator.keyFileProblem {
                InlineMessage(kind: .error, text: problem)
                    .accessibilityIdentifier("front-door-key-file-problem")
            }
            if let error = message ?? coordinator.error { InlineMessage(kind: .error, text: error) }
        }
        .padding(.vertical, WorkbenchSpacing.xs)
        .sheet(isPresented: $showsSetup) { ClientSetupWizard(appHost: appHost, client: .opencode, prefersFrontDoor: true) }
        .sheet(isPresented: $showsKeyWizard) { WorkbenchKeyWizard(appHost: appHost) }
    }
}
