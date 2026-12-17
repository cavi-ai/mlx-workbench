import AppKit
import SwiftUI

struct ClientSetupWizard: View {
    let appHost: AppHost
    let onRouteSelection: (AppRoute) -> Void
    @StateObject private var session: ClientSetupSession
    @ObservedObject private var wiring: WiringCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var operation: Task<Void, Never>?
    @State private var isDiffExpanded = true

    init(appHost: AppHost, client: ServingClient = .opencode, server: ServerInfo? = nil, prefersFrontDoor: Bool = true,
         onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost; self.onRouteSelection = onRouteSelection
        _wiring = ObservedObject(wrappedValue: appHost.wiring)
        _session = StateObject(wrappedValue: ClientSetupSession(wiring: appHost.wiring, client: client, server: server,
            prefersFrontDoor: prefersFrontDoor, servers: {
                if let directory = server?.receiptsDirectory {
                    return try await appHost.api.serveStatus(receiptsDirectory: directory)
                }
                return try await appHost.api.serveStatus()
            },
            frontDoor: {
                if !appHost.frontDoor.isRunning {
                    let port = appHost.endpoint.fleet.frontDoor?.port ?? ServingRole.workbenchAPIDefaultPort
                    let digest = appHost.endpoint.fleet.frontDoor?.apiKeySHA256
                    await appHost.frontDoor.start(port: port, apiKeySHA256: digest, fleetFileURL: appHost.endpoint.fleetFileURL)
                } else {
                    await appHost.frontDoor.refresh()
                }
                return appHost.frontDoor.endpoint
            },
            fleet: { appHost.endpoint.fleet }))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack(alignment: .firstTextBaseline) {
                Text("Connect app").font(WorkbenchTypography.title)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(session.busy)
            }
            Text(stageTitle).font(WorkbenchTypography.emphasis)
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    if session.stage == .choose { selection }
                    else { identity }
                    if let error = session.error { ErrorBanner(text: error).accessibilityIdentifier("connect-app-error") }
                    switch session.stage {
                    case .choose: EmptyView()
                    case .review: review
                    case .saved: saved
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            actions
        }
        .padding(WorkbenchSpacing.pageInset)
        .frame(minWidth: 580, idealWidth: 700, minHeight: 540, idealHeight: 620)
        .interactiveDismissDisabled(session.busy)
        .task { await session.load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, session.stage == .saved { run { await session.revalidate() } }
        }
        .onDisappear { operation?.cancel() }
    }
    private var stageTitle: String {
        switch session.stage {
        case .choose: "Choose your app and model"
        case .review: "Review setup"
        case .saved: session.outdated ? "Review connection" : "Connection checks"
        }
    }
    private var selection: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Picker("App", selection: Binding(get: { session.client }, set: { session.choose(client: $0) })) {
                ForEach(ServingClient.allCases) { Text($0.title).tag($0) }
            }.accessibilityIdentifier("connect-app-client").disabled(session.busy)
            if let found = session.appFound {
                HStack {
                    Label(found ? "App found" : "App not found in standard locations", systemImage: found ? "checkmark.circle" : "app.dashed")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    if !found { Link("Install \(session.client.title)", destination: session.client.documentation) }
                }
                if !found { Text("You can save the connection now and install the app later.").font(WorkbenchTypography.secondary) }
            }
            if session.servers.isEmpty && (session.frontDoor == nil || !session.client.supportsFrontDoor) {
                Text("Start a chat or vision-language endpoint in Serving, then return to connect your app.")
                    .font(WorkbenchTypography.secondary)
                Button("Open Serving") { dismiss(); onRouteSelection(.run) }
            } else {
                Picker("Model endpoint", selection: Binding(get: { session.selectedID }, set: { session.choose(serverID: $0) })) {
                    Text("Choose a running endpoint").tag(String?.none)
                    if session.client.supportsFrontDoor, let door = session.frontDoor {
                        let portSuffix = ClientEndpointURL.port(of: door.baseURL).map { " · :\($0)" } ?? ""
                        Text("Workbench API · \(door.models.count) models\(portSuffix)")
                            .tag(Optional(ClientSetupSession.frontDoorID))
                    }
                    ForEach(session.servers) { server in
                        let portSuffix = server.port.map { " · :\($0)" } ?? ""
                        Text(server.modelIdentity + portSuffix).tag(Optional(server.id))
                    }
                }.accessibilityIdentifier("connect-app-endpoint").disabled(session.busy)
                identity
                if !session.supported {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        Text("\(session.client.title) needs a saved endpoint with Load weights on request enabled. Choose a compatible endpoint or change its Memory settings in Serving.")
                            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                        Button("Open Serving") { dismiss(); onRouteSelection(.run) }
                            .controlSize(.small)
                    }
                }
            }
            if let path = session.configPath {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    Text("Configuration file").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    Text(path).font(WorkbenchTypography.compactValue).textSelection(.enabled)
                        .accessibilityIdentifier("connect-app-config-path")
                    HStack {
                        Button("Choose Folder…") { chooseConfigFolder() }
                            .accessibilityIdentifier("connect-app-config-folder")
                        if session.choseConfigFolder {
                            Button("Use Standard Folder") { session.chooseConfigFolder(nil) }
                        }
                    }.disabled(session.busy)
                }
            }
            Text("Setup updates this app’s user configuration at its real location, following symbolic links. Existing settings are retained; a backup supports rollback.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            Button("Refresh apps and endpoints") { run { await session.load() } }.disabled(session.busy)
        }
    }
    @ViewBuilder private var identity: some View {
        if let door = session.selectedFrontDoor {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                if session.stage != .choose { Text(session.client.title).font(WorkbenchTypography.emphasis) }
                Text(door.baseURL).font(WorkbenchTypography.compactValue).textSelection(.enabled)
                    .accessibilityIdentifier("connect-app-reviewed-url")
                Text("Every model the Workbench API routes, default \(door.modelName)").font(WorkbenchTypography.secondary)
                Text(door.models.joined(separator: " · ")).font(WorkbenchTypography.secondary).textSelection(.enabled)
                    .foregroundStyle(WorkbenchColor.muted).accessibilityIdentifier("connect-app-reviewed-model")
                Label("Workbench API key · supplied automatically to this app", systemImage: "lock.shield")
                    .font(WorkbenchTypography.secondary)
            }.padding(WorkbenchSpacing.md).frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
        } else if let server = session.selected, let endpoint = WireEndpoint(server: server) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                if session.stage != .choose { Text(session.client.title).font(WorkbenchTypography.emphasis) }
                Text(endpoint.baseURL).font(WorkbenchTypography.compactValue).textSelection(.enabled)
                    .accessibilityIdentifier("connect-app-reviewed-url")
                Text(endpoint.modelName).font(WorkbenchTypography.secondary).textSelection(.enabled)
                    .accessibilityIdentifier("connect-app-reviewed-model")
                Label(server.apiKeySHA256 == nil ? "Loopback · no API key required" : "API key required · supplied automatically to this app",
                      systemImage: server.apiKeySHA256 == nil ? "network" : "lock.shield")
                    .font(WorkbenchTypography.secondary)
            }.padding(WorkbenchSpacing.md).frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
        }
    }
    @ViewBuilder private var review: some View {
        if let plan = session.plan {
            Text(plan.configPath).font(WorkbenchTypography.compactValue).textSelection(.enabled)
            Text(plan.before == nil ? "Create this configuration file." : "Update this configuration and keep a backup.")
                .font(WorkbenchTypography.secondary)
            if plan.rewritesFile {
                Text("The file will be reformatted. Comments may be removed; unrelated setting values are retained.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
            }
            if session.selected?.apiKeySHA256 != nil || session.selectedFrontDoor != nil {
                Text("The inference key is written to this app’s configuration, readable only by your macOS user. The review masks key values.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            DisclosureGroup("Configuration changes", isExpanded: $isDiffExpanded) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    ForEach(Array(plan.redactedDiff.enumerated()), id: \.offset) { _, line in
                        Text((line.kind == .added ? "+ " : line.kind == .removed ? "− " : "  ") + line.text)
                            .font(WorkbenchTypography.compactValue).textSelection(.enabled)
                            .foregroundStyle(line.kind == .added ? WorkbenchColor.success : line.kind == .removed ? WorkbenchColor.failure : WorkbenchColor.muted)
                    }
                }
            }.font(WorkbenchTypography.secondary)
        }
    }
    private var saved: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            if let receipt = session.receipt {
                Label(session.outdated ? "Saved setup needs review" : "\(session.client.title) configuration saved",
                      systemImage: session.outdated ? "exclamationmark.triangle" : "checkmark.circle.fill")
                    .foregroundStyle(session.outdated ? WorkbenchColor.warning : WorkbenchColor.success).accessibilityIdentifier("connect-app-saved")
                if let date = session.savedAt {
                    Text("Saved \(date.formatted(date: .abbreviated, time: .standard))")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                Text(receipt.configPath).font(WorkbenchTypography.compactValue).textSelection(.enabled)
            }
            if let endpoint = session.checkedEndpoint {
                Text("\(endpoint.modelName) · \(endpoint.baseURL)")
                    .font(WorkbenchTypography.compactValue).textSelection(.enabled)
            }
            if let result = session.result {
                Label("Server responded over \(result.protocolName)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(WorkbenchColor.success).accessibilityIdentifier("connect-app-tested")
                if let date = session.checkedAt {
                    Text("Tested \(date.formatted(date: .abbreviated, time: .standard))")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                if let toolCall = result.toolCall {
                    let title: String = switch toolCall {
                    case .passed: "Tool call verified"
                    case .notVerified: "Tool call not verified"
                    case .timedOut: "Tool check timed out"
                    }
                    Label(title,
                          systemImage: toolCall == .passed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(toolCall == .passed ? WorkbenchColor.success : WorkbenchColor.warning)
                        .accessibilityIdentifier("connect-app-tool-tested")
                }
                Text(result.answer).font(WorkbenchTypography.secondary).textSelection(.enabled)
                Text("Open a new \(session.client.title) session to use this model. Project settings or launch options can override user settings.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            } else {
                Label("Endpoint response unconfirmed", systemImage: "circle.dashed")
                Text(session.client == .opencode ? "Test checks for a text reply and a tool call. It may load the model." : "Test sends one short prompt using this client’s API protocol and the endpoint’s inference key. It may load the selected model.")
                    .font(WorkbenchTypography.secondary)
            }
            Label(session.taskStatus, systemImage: "app.dashed")
                .font(WorkbenchTypography.secondary).accessibilityIdentifier("connect-app-task-status")
            if let target = session.exampleTarget {
                DisclosureGroup("Copy an API example") { QuickConnectStrip(target: target) }
            }
            if session.client == .openclaw {
                Text("Restart an existing OpenClaw gateway to reload its configuration.").font(WorkbenchTypography.secondary)
            }
            if session.canUndo {
                Button("Undo setup") { session.undo() }
                    .disabled(session.busy).accessibilityIdentifier("connect-app-undo")
            }
            if session.appFound == false { Link("Install \(session.client.title)", destination: session.client.documentation) }
        }
    }
    private var actions: some View {
        HStack {
            if session.busy { ProgressView().controlSize(.small) }
            if session.stage != .choose {
                Button(session.stage == .saved ? "Connect another app" : "Back") { session.back() }.disabled(session.busy)
            }
            Spacer()
            switch session.stage {
            case .choose:
                Button("Review setup") { run { await session.preview() } }
                    .disabled(session.busy || !session.supported).buttonStyle(.workbenchPrimary)
                    .accessibilityIdentifier("connect-app-review")
            case .review:
                Button("Apply setup") { run { await session.apply() } }.disabled(session.busy)
                    .buttonStyle(.workbenchPrimary).accessibilityIdentifier("connect-app-apply")
            case .saved:
                if session.busy {
                    Button("Stop test") { operation?.cancel() }
                } else if session.outdated {
                    Button("Done") { dismiss() }
                    Button("Choose endpoint") { session.back() }
                        .buttonStyle(.workbenchPrimary)
                } else if session.result != nil {
                    Button("Test again") { run { await session.test() } }.accessibilityIdentifier("connect-app-test")
                    Button("Done") { dismiss() }.buttonStyle(.workbenchPrimary).keyboardShortcut(.defaultAction)
                } else {
                    Button("Done") { dismiss() }
                    Button(session.error == nil ? "Test connection" : "Retry connection") { run { await session.test() } }
                        .buttonStyle(.workbenchPrimary).accessibilityIdentifier("connect-app-test")
                }
            }
        }
    }
    private func chooseConfigFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        panel.message = "Choose the folder that holds \(session.client.title)’s configuration."
        if let path = session.configPath { panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent() }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            session.chooseConfigFolder(url.path)
        }
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        guard !session.busy else { return }
        operation = Task { await action() }
    }
}
