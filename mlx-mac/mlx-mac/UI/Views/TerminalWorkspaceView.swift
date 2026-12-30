import AppKit
import SwiftTerm
import SwiftUI

/// Runs OpenCode or a shell in a chosen folder inside the Workbench window.
struct TerminalWorkspaceView: View {
    let appHost: AppHost
    var onRouteSelection: (AppRoute) -> Void = { _ in }
    @StateObject private var session = TerminalSession()
    @AppStorage("terminal.harness") private var harnessRaw = TerminalHarness.opencode.rawValue
    @AppStorage("terminal.folder") private var folderPath = FileManager.default.homeDirectoryForCurrentUser.path
    @Environment(\.isRouteActive) private var isRouteActive
    @State private var setupNotice: SetupNotice?
    @State private var isCheckingSetup = false
    @State private var showsSetup = false

    private var harness: TerminalHarness { TerminalHarness(rawValue: harnessRaw) ?? .opencode }

    private var folder: URL {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            return FileManager.default.homeDirectoryForCurrentUser
        }
        return URL(fileURLWithPath: folderPath, isDirectory: true)
    }

    private var folderName: String { (folder.path as NSString).abbreviatingWithTildeInPath }

    var body: some View {
        VStack(spacing: 0) {
            controls
                .padding(.horizontal, WorkbenchSpacing.pageInset)
                .padding(.vertical, WorkbenchSpacing.sm)
            Divider()
            if let setupNotice {
                setupBar(setupNotice)
                Divider()
            }
            if session.state == .notInstalled {
                notInstalledCard
                Divider()
            }
            if let view = session.view {
                TerminalHost(view: view)
                if let notice {
                    Divider()
                    noticeBar(notice)
                }
            } else {
                ContentUnavailableView {
                    Label("No terminal running", systemImage: AppRoute.terminal.symbolName)
                } description: {
                    Text("Launch \(harness.title) in \(folderName). It runs through your login shell, so your PATH and shell settings apply.")
                } actions: {
                    launchButton
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(isRouteActive):\(harness.rawValue):\(session.view == nil)") {
            guard isRouteActive, harness == .opencode, session.view == nil else { return }
            await checkOpenCodeReadiness(launchAfterIfReady: false)
        }
        .onChange(of: isRouteActive) { _, active in
            guard let view = session.view else { return }
            if active {
                setupNotice = nil
                if session.state == .running {
                    DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
                }
            } else if view.window?.firstResponder === view {
                view.window?.makeFirstResponder(nil)
            }
        }
        .onChange(of: harnessRaw) { _, _ in setupNotice = nil }
        .sheet(isPresented: $showsSetup, onDismiss: { setupNotice = nil }) {
            ClientSetupWizard(appHost: appHost, client: .opencode, server: setupNotice?.server,
                              prefersFrontDoor: setupNotice?.frontDoor == true, onRouteSelection: onRouteSelection)
        }
    }

    private var controls: some View {
        HStack(spacing: WorkbenchSpacing.sm) {
            Picker("Harness", selection: $harnessRaw) {
                ForEach(TerminalHarness.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(session.state == .running || isCheckingSetup)
            Button(action: chooseFolder) {
                Label(folderName, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .disabled(session.state == .running || isCheckingSetup)
            .help("Folder the terminal starts in: \(folder.path)")
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .buttonStyle(.borderless)
            .help("Reveal folder in Finder")
            .accessibilityLabel("Reveal \(folderName) in Finder")
            if let sessionBadge {
                StatusBadge(status: sessionBadge.status, pulses: isRouteActive && session.state == .running)
                    .help(sessionBadge.help)
            }
            Spacer(minLength: WorkbenchSpacing.sm)
            if isCheckingSetup {
                ProgressView().controlSize(.small)
            }
            if session.view != nil && session.state != .running {
                Button("Restart") { launch() }
                    .buttonStyle(.bordered)
                Button("Clear") { session.clear() }
                    .buttonStyle(.bordered)
            }
            if session.state == .running {
                Button("Stop", role: .destructive) { session.stop() }
                    .accessibilityIdentifier("terminal-stop")
            }
            launchButton
        }
    }

    private var sessionBadge: (status: WorkbenchStatus, help: String)? {
        let label = session.harness?.title ?? harness.title
        switch session.state {
        case .idle: return nil
        case .running: return (.running, "\(label) is running")
        case .stopped: return (.stopped, "\(label) was stopped")
        case .notInstalled: return (.failure, "\(label) is not installed on your PATH")
        case .failedToStart(let message): return (.failure, message)
        case .exited(let code?) where code != 0: return (.failure, "\(label) exited with code \(code)")
        case .exited: return (.succeeded, "\(label) completed")
        }
    }

    private var launchButton: some View {
        Button("Launch \(harness.title)", action: launch)
            .buttonStyle(.workbenchPrimary)
            .disabled(session.state == .running || isCheckingSetup)
            .help(session.state == .running ? "Stop the running terminal first." : "Open \(harness.title) in \(folderName).")
            .accessibilityIdentifier("terminal-launch")
    }

    /// OpenCode launches directly only when its global config lists a model a running Workbench chat server
    /// or the app's front door serves.
    private func launch() {
        setupNotice = nil
        let target = folder
        guard harness == .opencode else { launchSession(harness, in: target); return }
        Task { await checkOpenCodeReadiness(launchAfterIfReady: true) }
    }

    private func launchSession(_ harness: TerminalHarness, in target: URL) {
        session.launch(harness, in: target, workbenchEnvironment: workbenchEnvironment())
    }

    private func workbenchEnvironment() -> [String: String] {
        let port = appHost.frontDoor.listening?.port ?? appHost.endpoint.fleet.frontDoor?.port ?? ServingRole.workbenchAPIDefaultPort
        let baseURL = "http://127.0.0.1:\(port)/v1"
        var values = [
            "MLX_WORKBENCH_API_BASE": baseURL,
            "OPENAI_BASE_URL": baseURL,
        ]
        let digest = appHost.frontDoor.listening?.apiKeySHA256 ?? appHost.endpoint.fleet.frontDoor?.apiKeySHA256
        if let digest, let key = try? EndpointCredentialStore.token(for: digest) {
            values["MLX_AGENT_API_KEY"] = key
            values["MLX_AGENT_LOCAL_API_KEY"] = key
            values["OPENAI_API_KEY"] = key
        }
        return values
    }

    private func checkOpenCodeReadiness(launchAfterIfReady: Bool) async {
        guard !isCheckingSetup else { return }
        let target = folder
        isCheckingSetup = true
        defer { isCheckingSetup = false }
        let notice: SetupNotice?
        do {
            let servers = try await appHost.api.serveStatus()
            await appHost.frontDoor.refresh()
            let frontDoor = appHost.frontDoor.endpoint
            notice = Self.setupNotice(await appHost.wiring.openCodeSetup(servers: servers, frontDoor: frontDoor),
                                      servers: servers, frontDoor: frontDoor != nil)
        } catch {
            notice = SetupNotice(text: "Server status is unavailable, so OpenCode's Workbench models were not checked.",
                                 server: nil, serverRunning: false, frontDoor: false, statusUnavailable: true)
        }
        setupNotice = notice
        if notice == nil && launchAfterIfReady {
            launchSession(.opencode, in: target)
        }
    }

    private struct SetupNotice {
        let text: String
        /// Preselected in setup: the only running chat server.
        let server: ServerInfo?
        let serverRunning: Bool
        /// Preselected in setup: the running front door, which lists every routed model.
        let frontDoor: Bool
        var statusUnavailable: Bool = false
    }

    private static func setupNotice(_ result: OpenCodeSetupCheck.Result, servers: [ServerInfo], frontDoor: Bool) -> SetupNotice? {
        let chat = servers.filter { WireEndpoint(server: $0) != nil }
        var summary = "OpenCode has no Workbench models."
        let detail: String
        switch result {
        case .ready: return nil
        case .noWorkbenchEntry: detail = "Its config has no Workbench provider."
        case .notServing(let port): detail = "Its Workbench provider points at port \(port), where no running chat server serves its model."
        case .keyChanged(let port):
            summary = "OpenCode can't use its Workbench models."
            detail = "Its Workbench provider holds an API key that port \(port) no longer accepts."
        case .unreadable(let reason): detail = "Its config needs review: \(reason)."
        }
        let stopped = chat.isEmpty && !frontDoor ? " No chat server is running; start one in Serving." : ""
        return SetupNotice(text: "\(summary) \(detail)\(stopped)",
                           server: !frontDoor && chat.count == 1 ? chat[0] : nil, serverRunning: frontDoor || !chat.isEmpty,
                           frontDoor: frontDoor)
    }

    private func setupBar(_ notice: SetupNotice) -> some View {
        HStack(spacing: WorkbenchSpacing.sm) {
            Label(notice.text, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(WorkbenchColor.warning)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if notice.statusUnavailable {
                Button("Retry") {
                    Task { await checkOpenCodeReadiness(launchAfterIfReady: true) }
                }
            } else if notice.serverRunning {
                Button("Set up OpenCode") { showsSetup = true }
                    .accessibilityIdentifier("terminal-setup-opencode")
            } else {
                Button("Open Serving") { onRouteSelection(.run) }
                    .accessibilityIdentifier("terminal-open-run")
            }
            Button("Launch anyway") { setupNotice = nil; launchSession(.opencode, in: folder) }
                .accessibilityIdentifier("terminal-launch-anyway")
        }
        .font(WorkbenchTypography.body)
        .padding(.horizontal, WorkbenchSpacing.pageInset)
        .padding(.vertical, WorkbenchSpacing.xs)
        .accessibilityIdentifier("terminal-opencode-setup")
    }

    private var notInstalledCard: some View {
        let title = session.harness?.title ?? harness.title
        return HStack(alignment: .center, spacing: WorkbenchSpacing.sm) {
            Label("\(title) could not be found on your login shell's PATH. Install it or switch to Shell.",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(WorkbenchColor.failure)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let url = session.harness?.installURL {
                Link("Install \(title)", destination: url)
            }
            Button("Switch to Shell") {
                session.clear()
                harnessRaw = TerminalHarness.shell.rawValue
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button("Retry") { launch() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .font(WorkbenchTypography.body)
        .padding(.horizontal, WorkbenchSpacing.pageInset)
        .padding(.vertical, WorkbenchSpacing.sm)
        .background(WorkbenchColor.failure.opacity(.wash))
    }

    private struct Notice {
        let text: String
        let failure: Bool
        let installURL: URL?
    }

    private var notice: Notice? {
        let title = session.harness?.title ?? harness.title
        switch session.state {
        case .notInstalled:
            return Notice(text: "\(title) is not on your login shell's PATH.", failure: true, installURL: session.harness?.installURL)
        case .failedToStart(let message):
            return Notice(text: "\(title) could not start: \(message)", failure: true, installURL: nil)
        case .exited(let code?) where code != 0:
            return Notice(text: "\(title) exited with code \(code).", failure: true, installURL: nil)
        case .exited(nil):
            return Notice(text: "\(title) ended after a signal.", failure: true, installURL: nil)
        case .exited:
            return Notice(text: "\(title) exited.", failure: false, installURL: nil)
        case .stopped:
            return Notice(text: "\(title) was stopped.", failure: false, installURL: nil)
        case .idle, .running:
            return nil
        }
    }

    private func noticeBar(_ notice: Notice) -> some View {
        HStack(spacing: WorkbenchSpacing.sm) {
            Label(notice.text, systemImage: notice.failure ? "exclamationmark.triangle.fill" : "checkmark.circle")
                .foregroundStyle(notice.failure ? WorkbenchColor.failure : WorkbenchColor.muted)
            if let url = notice.installURL {
                Link("Install \(session.harness?.title ?? harness.title)", destination: url)
            }
            Spacer(minLength: 0)
        }
        .font(WorkbenchTypography.body)
        .padding(.horizontal, WorkbenchSpacing.pageInset)
        .padding(.vertical, WorkbenchSpacing.xs)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        panel.message = "Choose the folder the terminal starts in."
        panel.directoryURL = folder
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            folderPath = url.path
        }
    }
}

/// Hosts the session's terminal view and gives it keyboard focus.
private struct TerminalHost: NSViewRepresentable {
    let view: LocalProcessTerminalView

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        guard view.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
    }
}
