import SwiftUI

struct ReplySchemaEditor: View {
    @Binding var enabled: Bool
    @Binding var definition: String

    var body: some View {
        Toggle("Require a JSON object", isOn: $enabled)
            .accessibilityIdentifier("use-json-required")
        if enabled {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                TextField("Field names and types", text: $definition, axis: .vertical)
                    .textFieldStyle(.roundedBorder).font(WorkbenchTypography.value)
                    .lineLimit(2...5).accessibilityIdentifier("use-json-fields")
                Text("One field per line, such as title: string or count: integer. Use string, number, integer or boolean. All fields are required. The server must support JSON schema.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct LocalChatButton: View {
    var compact = false
    var servers: [ServerInfo] = []
    @State private var presented = false
    var body: some View {
        Button { presented = true } label: {
            if compact {
                Image(systemName: "bubble.left.and.text.bubble.right").accessibilityLabel("Quick chat")
            } else {
                Text("Quick chat…")
            }
        }
            .help("Try Apple’s on-device model or a running local server without setting up Python")
            .accessibilityIdentifier("local-chat")
            .sheet(isPresented: $presented) { LocalChatView(servers: servers) }
    }
}

@MainActor
struct LocalChatView: View {
    var servers: [ServerInfo] = []
    @Environment(\.dismiss) private var dismiss
    @State var session = QuickChatSession()
    private enum Field { case address, prompt }
    @FocusState private var focus: Field?

    private var deviceUnavailable: Bool {
        session.destination == .device && session.availability != .ready
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Quick chat").font(WorkbenchTypography.title)
            if let destination = session.destination {
                Picker("Reply using", selection: Binding(
                    get: { session.destination ?? destination },
                    set: { session.select($0) }
                )) {
                    Text("On device").tag(QuickChatSession.Destination.device)
                    Text("Local server").tag(QuickChatSession.Destination.server)
                }
                .labelsHidden().pickerStyle(.segmented).disabled(session.busy)
                .accessibilityIdentifier("local-chat-destination")
                if deviceUnavailable, let availability = session.availability {
                    unavailable(availability).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    exchange(destination)
                }
                if let issue = session.issue {
                    Text(issue).foregroundStyle(WorkbenchColor.warning)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("local-chat-error")
                }
            } else {
                ProgressView("Checking on-device availability…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !deviceUnavailable {
                Text("One message at a time. Closing clears this chat.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            HStack {
                Button("Close") { session.stop(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if session.busy {
                    ProgressView().controlSize(.small)
                    Button(session.destination == .device ? "Stop" : "Stop waiting") { session.stop() }
                        .accessibilityIdentifier("local-chat-stop")
                } else if deviceUnavailable {
                    Button("Use local server") { session.select(.server) }
                        .buttonStyle(.workbenchPrimary).accessibilityIdentifier("local-chat-use-server")
                } else if session.destination != nil {
                    Button("Send") {
                        focus = nil
                        session.submit()
                    }
                        .buttonStyle(.workbenchPrimary).keyboardShortcut(.return, modifiers: .command)
                        .disabled(!session.canSend).accessibilityIdentifier("local-chat-send")
                }
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: WorkbenchSize.Use.settingsWidth, idealWidth: 520, minHeight: 460, idealHeight: 540)
        .task { session.updateAvailability(await OnDeviceChat.availability()) }
        .onDisappear { session.stop() }
    }

    private func unavailable(_ status: OnDeviceChat.Availability) -> some View {
        ContentUnavailableView {
            Label("On-device chat", systemImage: "bubble.left.and.bubble.right")
        } description: {
            Text(status.explanation).accessibilityIdentifier("local-chat-availability")
            Text("If you already run a server on this Mac, you can use it here.")
        } actions: {
            Button("Check again") {
                Task { session.updateAvailability(await OnDeviceChat.availability()) }
            }.accessibilityIdentifier("local-chat-recheck")
        }
    }

    private func exchange(_ destination: QuickChatSession.Destination) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                switch destination {
                case .device:
                    Text(OnDeviceChat.Availability.ready.explanation)
                        .font(WorkbenchTypography.body).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("local-chat-availability")
                    message
                case .server:
                    serverOptions
                    message
                    ReplySchemaEditor(enabled: $session.structured, definition: $session.definition)
                }
            }
            .disabled(session.busy)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !session.reply.isEmpty { response }
        }
    }

    private func checkModels() {
        focus = nil
        session.submit(checkOnly: true)
    }

    @ViewBuilder private var serverOptions: some View {
        let liveServers = servers.filter { $0.state?.lowercased() == "running" && $0.port != nil && UseChatClient.supports($0) }
        if !liveServers.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text("Running endpoints").font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
                ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xs) {
                    ForEach(liveServers, id: \.modelIdentity) { server in
                        if let port = server.port {
                            let label = URL(fileURLWithPath: server.modelIdentity).lastPathComponent + " :\(port)"
                            Button(label) {
                                session.address = "http://127.0.0.1:\(port)/v1"
                                checkModels()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        HStack {
            TextField("Local server URL", text: $session.address)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("local-chat-address")
                .focused($focus, equals: .address)
                .onSubmit { checkModels() }
            Button("Check models") { checkModels() }
                .disabled(session.address.isEmpty).accessibilityIdentifier("local-chat-check")
        }
        Text("Use a trusted OpenAI-compatible server on this Mac. Enter a loopback URL with the port and optional /v1. The server may load a model or forward requests.")
            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
        if !session.models.isEmpty {
            Picker("Model", selection: $session.selected) {
                Text("Choose a model").tag("")
                ForEach(session.models, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            if !session.selected.isEmpty {
                Text(verbatim: session.selected).font(WorkbenchTypography.value).textSelection(.enabled)
            }
        }
    }

    private var message: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            TextField("Message", text: $session.prompt, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(3...7).accessibilityIdentifier("local-chat-prompt")
                .focused($focus, equals: .prompt)
                .onChange(of: session.destination, initial: true) { _, destination in
                    focus = destination == .device ? .prompt : .address
                }
            if session.destination == .device && session.prompt.isEmpty {
                Button("Use example") {
                    session.prompt = "Explain a Git merge conflict in two sentences."
                    focus = .prompt
                }.accessibilityIdentifier("local-chat-example")
            }
        }
    }

    private var response: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack {
                Text("Reply").font(WorkbenchTypography.section)
                Spacer()
                if !session.busy {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(session.reply, forType: .string)
                    }.accessibilityIdentifier("local-chat-copy")
                }
            }
            Text(verbatim: session.reply).textSelection(.enabled).accessibilityIdentifier("local-chat-reply")
        }.padding(.top, WorkbenchSpacing.md)
    }
}

/// All state belongs to one sheet. A change of destination never transfers a draft.
@MainActor @Observable
final class QuickChatSession {
    enum Destination { case device, server }

    private(set) var availability: OnDeviceChat.Availability?
    private(set) var destination: Destination?
    private var deviceDraft = ""
    private var serverDraft = ""
    var prompt: String {
        get { destination == .device ? deviceDraft : serverDraft }
        set {
            if destination == .device { deviceDraft = newValue }
            if destination == .server { serverDraft = newValue }
        }
    }
    var address = "" {
        didSet { if oldValue != address { clearModels() } }
    }
    private(set) var models = [String]()
    var selected = "" {
        didSet { if oldValue != selected { clearOutput() } }
    }
    var structured = false
    var definition = ""
    private(set) var reply = ""
    private(set) var issue: String?
    private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    var busy: Bool { task != nil }
    var canSend: Bool {
        guard !busy, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch destination {
        case .device: return availability == .ready
        case .server: return models.contains(selected)
        case nil: return false
        }
    }

    func updateAvailability(_ status: OnDeviceChat.Availability) {
        availability = status
        if destination == nil { destination = status == .ready ? .device : .server }
    }

    func select(_ next: Destination) {
        guard !busy, next != destination else { return }
        destination = next
        clearOutput()
    }

    private func clearOutput() {
        reply = ""
        issue = nil
    }

    private func clearModels() {
        models = []
        selected = ""
        clearOutput()
    }

    func stop() {
        guard busy else { return }
        generation = UUID()
        task?.cancel()
        task = nil
        if destination != .device { reply = "" }
        issue = destination == .device ? "Reply stopped." : "Stopped waiting. The server may continue processing."
    }

    @discardableResult
    func submit(checkOnly: Bool = false) -> Task<Void, Never>? {
        guard let destination, !busy,
              checkOnly ? (destination == .server && !address.isEmpty) : canSend else { return nil }
        let attempt = UUID()
        generation = attempt
        if checkOnly { clearModels() } else { clearOutput() }
        task = Task { @MainActor [prompt, address, selected, structured, definition] in
            defer { if generation == attempt { task = nil } }
            do {
                try Task.checkCancellation()
                switch destination {
                case .device:
                    let answer = try await OnDeviceChat.reply(to: prompt) { [weak self] text in
                        guard let self, self.generation == attempt else { return }
                        self.reply = text
                    }
                    guard generation == attempt else { return }
                    reply = answer
                case .server:
                    let client = try LocalChat(address: address)
                    if checkOnly {
                        let ids = try await client.models()
                        guard generation == attempt else { return }
                        models = ids
                        if ids.isEmpty {
                            self.selected = ""
                            issue = "This endpoint returned no loaded models."
                        } else if ids.count == 1 {
                            self.selected = ids[0]
                        }
                    } else {
                        let schema = structured ? try ReplySchema(definition) : nil
                        let answer = try await client.reply(model: selected, prompt: prompt, schema: schema)
                        guard generation == attempt else { return }
                        reply = answer
                    }
                }
            } catch {
                guard generation == attempt else { return }
                reply = ""
                if case LocalChat.Issue.changed = error { clearModels() }
                if case OnDeviceChat.Issue.unavailable(let status) = error {
                    updateAvailability(status)
                } else {
                    issue = error.localizedDescription
                }
            }
        }
        return task
    }
}
