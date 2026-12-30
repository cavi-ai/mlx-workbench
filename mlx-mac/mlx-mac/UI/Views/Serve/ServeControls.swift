import SwiftUI

/// What a section asks the Serving page to do.
struct EndpointSectionActions {
    let present: (ServeView.Panel.Destination) -> Void
    /// Shows an action's error, or clears the last one when nil.
    let report: (String?) -> Void
    let route: (AppRoute) -> Void
    let scroll: (ServingInspectorPresentation.Section) -> Void
    let select: (String?) -> Void
    let authenticate: (_ slot: EndpointSlot, _ required: Bool) -> Void
    let copyKey: (String) -> Void
    let resetWorkbenchKey: () -> Void
    let changePort: (_ slot: EndpointSlot, _ portText: String) -> Void
    let changeModel: (EndpointSlot, LibraryModel) -> Void
    let start: (EndpointSlot) -> Void
    let restart: (EndpointSlot) -> Void
    let remove: (EndpointSlot) -> Void
}

/// Slot decisions several sections share.
@MainActor
enum ServeSlotRules {
    static func isBlocked(_ slot: EndpointSlot, in endpoint: EndpointSupervisor) -> Bool {
        endpoint.isChanging || endpoint.pendingStops[slot.id] != nil
    }

    static func usesSplash(_ slot: EndpointSlot, server: ServerInfo?) -> Bool {
        slot.runtime == "splash" || server?.runtime == "splash" || slot.splashPresetName != nil
    }
}

struct ServeStateLabel: View {
    let symbol: String
    let text: String

    var body: some View {
        Label {
            Text(text)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
        } icon: {
            Image(systemName: symbol).foregroundStyle(WorkbenchColor.muted)
        }
    }
}

struct ServeReturnToUseButton: View {
    @ObservedObject var useWorkspace: UseWorkspaceCoordinator
    let action: () async -> Void

    var body: some View {
        Button("Return to Use") { Task { await action() } }
            .disabled(!useWorkspace.canChange)
    }
}

struct ServeViewLifecycleTaskModifier: ViewModifier {
    let isRouteActive: Bool
    let onTask: () async -> Void
    let onRouteTask: () async -> Void
    let onRouteActiveChanged: (Bool) -> Void
    let onAppear: () -> Void
    let onDisappear: () -> Void

    func body(content: Content) -> some View {
        content
            .task { await onTask() }
            .task(id: isRouteActive) {
                guard isRouteActive else { return }
                await onRouteTask()
            }
            .onChange(of: isRouteActive) { _, active in onRouteActiveChanged(active) }
            .onAppear(perform: onAppear)
            .onDisappear(perform: onDisappear)
    }
}

struct ServeViewServerSyncModifier: ViewModifier {
    let selectedModelPath: String?
    let servers: [ServerInfo]
    let serversError: String?
    let onSelectedModelChanged: () -> Void
    let onServersChanged: ([ServerInfo]) -> Void
    let onServersErrorChanged: (String?) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: selectedModelPath) { _, _ in onSelectedModelChanged() }
            .onChange(of: servers) { _, value in onServersChanged(value) }
            .onChange(of: serversError) { _, value in onServersErrorChanged(value) }
    }
}

struct ServeViewFormSyncModifier<Runtime: Equatable, Mode: Equatable>: ViewModifier {
    let selectedSplashPresetName: String
    let newSlotLoadOnRequest: Bool
    let requireAPIKey: Bool
    let inferenceOptions: LocalInferenceOptions
    let runtime: Runtime
    let mode: Mode
    let servingProfile: ServingProfile?
    let portText: String

    let onSplashPresetChanged: (String) -> Void
    let onLoadOnRequestChanged: (Bool) -> Void
    let onRequireAPIKeyChanged: (Bool) -> Void
    let onInferenceOptionsChanged: () -> Void
    let onRuntimeChanged: () -> Void
    let onModeChanged: (Mode) -> Void
    let onServingProfileChanged: () -> Void
    let onPortChanged: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: selectedSplashPresetName) { _, name in onSplashPresetChanged(name) }
            .onChange(of: newSlotLoadOnRequest) { _, enabled in onLoadOnRequestChanged(enabled) }
            .onChange(of: requireAPIKey) { _, required in onRequireAPIKeyChanged(required) }
            .onChange(of: inferenceOptions) { _, _ in onInferenceOptionsChanged() }
            .onChange(of: runtime) { _, _ in onRuntimeChanged() }
            .onChange(of: mode) { _, value in onModeChanged(value) }
            .onChange(of: servingProfile) { _, _ in onServingProfileChanged() }
            .onChange(of: portText) { _, _ in onPortChanged() }
    }
}

struct ServingPortControl: View {
    let slot: EndpointSlot
    let isDisabled: Bool
    let onReview: (String) -> Void
    @State private var portText: String

    init(slot: EndpointSlot, isDisabled: Bool, onReview: @escaping (String) -> Void) {
        self.slot = slot
        self.isDisabled = isDisabled
        self.onReview = onReview
        _portText = State(initialValue: String(slot.port))
    }

    var body: some View {
        HStack(spacing: WorkbenchSpacing.xxs) {
            TextField("Port", text: $portText).labelsHidden().textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing).monospacedDigit().frame(width: 64)
                .accessibilityLabel("Port").accessibilityIdentifier("serving-endpoint-port")
            Button("Change…") { onReview(portText) }
                .disabled(isDisabled || Int(portText) == slot.port)
        }
        .help(slot.splashPresetName != nil ? "Review the Splash preset before changing this port." : ServingInspectorPresentation.caption(.port))
        .onChange(of: slot.port) { _, port in
            portText = String(port)
        }
    }
}

struct ServeEndpointToggleButton: View {
    let slot: EndpointSlot
    @ObservedObject var endpoint: EndpointSupervisor
    @ObservedObject var comparison: ComparisonCoordinator
    let mayStop: Bool
    let onStop: () -> Void
    let onStart: () -> Void

    var body: some View {
        Button(slot.enabled ? "Stop server" : "Start server…") {
            if slot.enabled { onStop() }
            else { onStart() }
        }
        .buttonStyle(.workbenchPrimary)
        .disabled(slot.enabled ? !mayStop : (endpoint.isChanging || !comparison.hasLoadedHistory))
        .accessibilityIdentifier("serving-toggle-server")
    }
}

struct ServeAddEndpointButton: View {
    let title: String
    let helpText: String
    @ObservedObject var comparison: ComparisonCoordinator
    let baseDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.workbenchPrimary)
            .disabled(baseDisabled || !comparison.hasLoadedHistory)
            .help(helpText)
    }
}

struct ServeProfileActivityGate: ViewModifier {
    @ObservedObject var profiles: ServingProfileCoordinator
    let serveInFlight: Bool

    func body(content: Content) -> some View {
        content.disabled(serveInFlight || profiles.activeID != nil)
    }
}

struct ServeTryPromptButton: View {
    @ObservedObject var endpointTest: EndpointTestCoordinator
    let server: ServerInfo
    let name: String
    let blocked: Bool
    let onOpen: (EndpointTestPresentation?) -> Void

    var body: some View {
        Button("Try a prompt…") { onOpen(endpointTest.open(server)) }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(!EndpointTestCoordinator.supports(server) || blocked || endpointTest.isSending || endpointTest.presentationID != nil)
            .accessibilityIdentifier("run-try-prompt-\(server.port ?? 0)")
            .accessibilityLabel("Try a prompt with \(name) on port \(String(server.port ?? 0))")
            .help("Send one prompt to this endpoint. Load-on-request endpoints may load the model.")
    }
}

struct ServeTailnetAddressField: View {
    @ObservedObject var tailnet: TailnetSharingCoordinator
    let port: Int?

    var body: some View {
        if let address = tailnet.sharedAddress(port: port) {
            ServingConnectionField(title: "Tailscale URL", value: address, identifier: "serving-copy-tailnet-url", compact: true)
        }
    }
}

struct ServeQuickConnectDisclosure: View {
    @ObservedObject var frontDoor: FrontDoorCoordinator
    let target: QuickConnectTarget
    let server: ServerInfo?
    @State private var isExpanded = false

    private var frontDoorTarget: QuickConnectTarget? {
        guard let server,
              let listener = frontDoor.listening,
              let target = QuickConnectTarget.frontDoor(listener, server: server),
              !frontDoor.collisions.contains(where: { $0.modelName == target.modelID }) else { return nil }
        return target
    }

    var body: some View {
        DisclosureGroup("Connection examples", isExpanded: $isExpanded) {
            if isExpanded {
                QuickConnectStrip(target: target, frontDoorTarget: frontDoorTarget)
                    .padding(.top, WorkbenchSpacing.sm)
            }
        }
        .accessibilityIdentifier("serving-connection-examples")
    }
}
