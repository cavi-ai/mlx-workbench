import SwiftUI
import AppKit
import Darwin

@main
struct MlxWorkbenchApp: App {
    @NSApplicationDelegateAdaptor(WorkbenchApplicationDelegate.self) private var appDelegate
    @State private var appHost: AppHost
    @AppStorage(AppRoute.selectionStorageKey) private var selectedRouteID = AppRoute.library.rawValue
    @AppStorage(WorkbenchMenuBarItem.storageKey) private var showsMenuBarItem = true
    private let isHostedUnitTest = WorkbenchStatePaths.isHostedUnitTest()

    init() {
        let host = AppHost()
        _appHost = State(initialValue: host)
        #if WORKBENCH_HOSTED_TEST_BUILD
        NSApplication.shared.setActivationPolicy(.prohibited)
        #else
        if isHostedUnitTest { NSApplication.shared.setActivationPolicy(.prohibited) }
        #endif
        if CommandLine.arguments.contains("--check-installation") {
            NSApplication.shared.setActivationPolicy(.prohibited)
            let result = ["protocol": "workbench-installation/1", "application": Bundle.main.bundleURL.path,
                          "engine": ConfigModule().load().mlxAgentPath,
                          "commit": Bundle.main.object(forInfoDictionaryKey: "MLXWorkbenchCommit") as? String ?? "unknown"]
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
                exit(0)
            }
            exit(1)
        }
        if !isHostedUnitTest {
            appDelegate.startLiveServices = { host.startLiveServices() }
            appDelegate.prepareToQuit = { await host.useWorkspace.prepareForQuit() }
        }
    }

    var body: some Scene {
        #if WORKBENCH_HOSTED_TEST_BUILD
        Settings { EmptyView() }
        #else
        Window("MLX Workbench", id: ServedModelsWindow.mainID) {
            ContentView(appHost: appHost)
                .workbenchTheme()
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: WorkbenchSize.windowDefaultWidth, height: WorkbenchSize.windowDefaultHeight)
        .commands {
            UseWorkspaceCommands(appHost: appHost, selectedRouteID: $selectedRouteID)
            CommandGroup(replacing: .appInfo) {
                Button("About MLX Workbench") {
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = "MLX Workbench"
                    alert.informativeText = "Version \(Self.marketingVersion)\nLocal MLX model management for Apple Silicon."
                    alert.runModal()
                }
            }
            WorkbenchCommands(appHost: appHost, selectedRouteID: $selectedRouteID)
            // Settings is a workbench destination, so one draft state exists;
            // ⌘, selects it instead of opening a second Settings window.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    selectedRouteID = AppRoute.settings.rawValue
                }
                .keyboardShortcut(",", modifiers: [.command])
            }
        }
        Window("Add from Hugging Face", id: IntakeWindow.id) {
            IntakeSheet(intake: appHost.intake, appHost: appHost, onRouteSelection: { selectedRouteID = $0.rawValue })
                .workbenchTheme()
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 720, height: 640)
        WindowGroup("3D mesh", id: ComparisonMeshInspection.windowID, for: ComparisonMeshInspection.self) { $inspection in
            if let inspection { ComparisonMeshInspector(inspection: inspection).workbenchTheme() }
        }
        .defaultSize(width: WorkbenchSize.Compare.meshInspectorWidth, height: WorkbenchSize.Compare.meshInspectorHeight)
        .commandsRemoved()
        MenuBarExtra(WorkbenchMenuBarItem.title, systemImage: WorkbenchMenuBarItem.systemImage,
                     isInserted: menuBarInsertion) {
            MenuBarView(appHost: appHost)
                .workbenchTheme()
        }
        .menuBarExtraStyle(.window)
        #endif
    }

    private var menuBarInsertion: Binding<Bool> {
        Binding(get: { !isHostedUnitTest && showsMenuBarItem }, set: { shown in
            if !isHostedUnitTest { _ = WorkbenchMenuBarItem.store(shown, in: .standard) }
        })
    }

    private static var marketingVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    }
}

/// Applies the stored theme at a window root: tokens, forced appearance and an opaque canvas.
struct WorkbenchThemeRoot: ViewModifier {
    @AppStorage(WorkbenchTheme.storageKey) private var storedTheme = WorkbenchTheme.system.rawValue

    func body(content: Content) -> some View {
        content
            .preferredColorScheme(WorkbenchThemeState.shared.theme.colorScheme)
            .modifier(WindowCanvas())
            .onChange(of: storedTheme, initial: true) { _, id in
                guard !WorkbenchStatePaths.isHostedUnitTest() else { return }
                WorkbenchThemeAppearance.apply(WorkbenchTheme(storedID: id))
            }
    }

    private struct WindowCanvas: ViewModifier {
        func body(content: Content) -> some View {
            if #available(macOS 15.0, *) {
                content.containerBackground(WorkbenchColor.canvas, for: .window)
            } else {
                content
            }
        }
    }
}

/// The AppKit side of a theme: app appearance and opaque titled-window backgrounds, sheets included.
@MainActor
enum WorkbenchThemeAppearance {
    static func apply(_ theme: WorkbenchTheme) {
        WorkbenchThemeState.shared.theme = theme
        NSApp.appearance = theme.colorScheme.flatMap { NSAppearance(named: $0 == .dark ? .darkAqua : .aqua) }
        NSApp.windows.forEach(paint)
    }

    static func paint(_ window: NSWindow) {
        guard window.styleMask.contains(.titled) else { return }
        // AppKit creates a separate toolbar host during a full-screen transition.
        // Keep the titled window in the selected appearance and clear it for System.
        let appearance = WorkbenchThemeState.shared.theme.colorScheme.flatMap {
            NSAppearance(named: $0 == .dark ? .darkAqua : .aqua)
        }
        if window.appearance?.name != appearance?.name { window.appearance = appearance }
        window.backgroundColor = NSColor(WorkbenchColor.canvas)
    }

    static func observeWindows() -> [NSObjectProtocol] {
        [NSWindow.didBecomeKeyNotification, NSWindow.willEnterFullScreenNotification,
         NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let window = note.object as? NSWindow else { return }
                MainActor.assumeIsolated { paint(window) }
            }
        }
    }
}

@MainActor
final class WorkbenchApplicationDelegate: NSObject, NSApplicationDelegate {
    var startLiveServices: (() -> Void)?
    var prepareToQuit: (() async -> Bool)?
    private var windowObservers: [NSObjectProtocol] = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        if !WorkbenchStatePaths.isHostedUnitTest() { windowObservers = WorkbenchThemeAppearance.observeWindows() }
        startLiveServices?()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let prepareToQuit else { return .terminateNow }
        Task {
            if await prepareToQuit() { sender.reply(toApplicationShouldTerminate: true) }
            else { confirmQuitWithoutSaving(sender) }
        }
        return .terminateLater
    }
    private func confirmQuitWithoutSaving(_ sender: NSApplication) {
        let alert = NSAlert()
        alert.messageText = "Conversation could not be saved"
        alert.informativeText = "Keep Workbench open to save again or export the conversation."
        alert.addButton(withTitle: "Keep open")
        alert.addButton(withTitle: "Quit without saving")
        sender.reply(toApplicationShouldTerminate: alert.runModal() == .alertSecondButtonReturn)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
