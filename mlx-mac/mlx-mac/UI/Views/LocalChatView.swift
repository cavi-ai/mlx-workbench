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
    @State private var presented = false
    var body: some View {
        Button { presented = true } label: {
            if compact {
                Image(systemName: "bubble.left.and.text.bubble.right").accessibilityLabel("Quick chat")
            } else {
                Text("Quick chat…")
            }
        }
            .help("Send a message to an existing local server without installing a runtime")
            .accessibilityIdentifier("local-chat")
            .sheet(isPresented: $presented) { LocalChatView() }
    }
}

private struct LocalChatView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var models = [String]()
    @State private var selected = ""
    @State private var prompt = ""
    @State private var reply = ""
    @State private var issue: String?
    @State private var structured = false
    @State private var definition = ""
    @State private var task: Task<Void, Never>?
    @State private var generation = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Quick chat").font(WorkbenchTypography.title)
            Text("Use a running OpenAI-compatible server on this Mac. No Python setup or API key. Closing this window clears the exchange.")
                .font(WorkbenchTypography.body).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    HStack {
                        TextField("Local server URL", text: $address)
                            .textFieldStyle(.roundedBorder).accessibilityIdentifier("local-chat-address")
                            .onSubmit { submit(checkOnly: true) }
                            .onChange(of: address) { _, _ in clearModels() }
                        Button("Check models") { submit(checkOnly: true) }
                            .disabled(address.isEmpty).accessibilityIdentifier("local-chat-check")
                    }
                    Text("Enter a loopback URL with the server’s port, optionally ending in /v1. Send only to a server you trust. It may load a model or forward requests.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    if !models.isEmpty {
                        Picker("Model", selection: $selected) {
                            Text("Choose a model").tag("")
                            ForEach(models, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                        .onChange(of: selected) { _, _ in reply = ""; issue = nil }
                        if !selected.isEmpty {
                            Text(verbatim: selected).font(WorkbenchTypography.value).textSelection(.enabled)
                        }
                    }
                    TextField("Message", text: $prompt, axis: .vertical)
                        .textFieldStyle(.roundedBorder).lineLimit(3...7).accessibilityIdentifier("local-chat-prompt")
                    ReplySchemaEditor(enabled: $structured, definition: $definition)
                }
                .disabled(task != nil)
                .frame(maxWidth: .infinity, alignment: .leading)
                if !reply.isEmpty {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                        HStack {
                            Text("Reply").font(WorkbenchTypography.section)
                            Spacer()
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(reply, forType: .string)
                            }
                        }
                        Text(verbatim: reply).textSelection(.enabled).accessibilityIdentifier("local-chat-reply")
                    }.padding(.top, WorkbenchSpacing.md)
                }
            }
            if let issue {
                Text(issue).foregroundStyle(WorkbenchColor.warning)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("local-chat-error")
            }
            HStack {
                Button("Close") { stop(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if task != nil {
                    ProgressView().controlSize(.small)
                    Button("Stop waiting") { stop(); issue = "Stopped waiting. The server may continue processing." }
                } else {
                    Button("Send") { submit(checkOnly: false) }
                        .buttonStyle(.workbenchPrimary).keyboardShortcut(.return, modifiers: .command)
                        .disabled(selected.isEmpty || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("local-chat-send")
                }
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(width: WorkbenchSize.Use.settingsWidth, height: 510)
        .onDisappear { stop() }
    }

    private func clearModels() {
        models = []
        selected = ""
        reply = ""
        issue = nil
    }

    private func stop() {
        generation = UUID()
        task?.cancel()
        task = nil
    }

    private func submit(checkOnly: Bool) {
        guard task == nil else { return }
        let attempt = UUID()
        generation = attempt
        issue = nil
        reply = ""
        if checkOnly { clearModels() }
        task = Task { @MainActor in
            defer { if generation == attempt { task = nil } }
            do {
                let client = try LocalChat(address: address)
                if checkOnly {
                    let ids = try await client.models()
                    guard generation == attempt else { return }
                    models = ids
                    if ids.count == 1 { selected = ids[0] }
                } else {
                    let schema = structured ? try ReplySchema(definition) : nil
                    let answer = try await client.reply(model: selected, prompt: prompt, schema: schema)
                    guard generation == attempt else { return }
                    reply = answer
                }
            } catch {
                guard generation == attempt else { return }
                if case LocalChat.Issue.changed = error { clearModels() }
                issue = error.localizedDescription
            }
        }
    }
}
