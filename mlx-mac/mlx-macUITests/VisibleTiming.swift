import SwiftUI

#if DEBUG || COMPARISON_TIMING
/// Opt-in isolated timing probe. Uses the first draw of the matching view, never
/// query strings, model names, paths, or the time taken by the UI test driver.
@MainActor
enum VisibleTiming {
    static let enabled = ProcessInfo.processInfo.environment["MLX_WORKBENCH_VISIBLE_TIMING"] == "1"
    private static var generation = 0
    private struct Event {
        let kind: String
        let start: Double
        let startCPU: Double
        var published: Double?
        var publishedCPU: Double?
        var target: String?
    }

    private static var pending: Event?
    // Main thread time excludes descheduling, worker work and waits for presentation.
    private static var cpu: Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000 }
    private static var now: Double { ProcessInfo.processInfo.systemUptime * 1000 }

    private static var started = false

    /// The isolated runner uses the real text editor and the Go menu. No input
    /// is posted to the desktop or to another process.
    static func startIfRequested(_ host: AppHost) {
        guard enabled, !started, ProcessInfo.processInfo.environment["MLX_WORKBENCH_TIMING_DRIVE"] == "1" else { return }
        var count = 256
        var machine = [CChar](repeating: 0, count: count)
        guard sysctlbyname("hw.model", &machine, &count, nil, 0) == 0,
              String(cString: machine).hasPrefix("VirtualMac") else { return }
        started = true
        Task {
            for _ in 0..<300 {
                if let models = host.library.snapshot?.models, models.count >= 2, !host.library.isScanning { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            print("WB_MODELS \(host.library.snapshot?.models.count ?? 0)")
            fflush(stdout)
            guard let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
                  let content = window.contentView else { return }
            try? await Task.sleep(for: .seconds(2))
            // Alternate the leading result so every input needs a matching row draw.
            for index in 0..<34 {
                guard let field = searchField(content), window.makeFirstResponder(field),
                      let editor = field.currentEditor() as? NSTextView else {
                    print("WB_ERROR Search field unavailable"); fflush(stdout); return
                }
                editor.selectAll(nil)
                editor.insertText(index.isMultiple(of: 2) ? "canarybeta" : "canaryalpha",
                                  replacementRange: editor.selectedRange())
                await settle()
            }
            guard let field = searchField(content), let selection = host.selectedModelPath else {
                print("WB_ERROR Library selection unavailable"); fflush(stdout); return
            }
            for _ in 0..<34 {
                guard go("2", in: window) else { print("WB_ERROR Serving unavailable"); fflush(stdout); return }
                await settle()
                guard field.currentEditor() == nil else {
                    print("WB_ERROR Inactive search still editing"); fflush(stdout); return
                }
                guard go("1", in: window) else { print("WB_ERROR Library unavailable"); fflush(stdout); return }
                try? await Task.sleep(for: .milliseconds(500))
                guard searchField(content)?.stringValue == "canaryalpha", host.selectedModelPath == selection else {
                    print("WB_ERROR Library lost search or selection"); fflush(stdout); return
                }
            }
            print("WB_FINISHED"); fflush(stdout)
        }
    }

    private static func searchField(_ view: NSView) -> NSTextField? {
        // Keep a placeholder fallback for fields without the identifier.
        if let field = view as? NSTextField, field.isEditable, !field.isHiddenOrHasHiddenAncestor,
           field.accessibilityIdentifier() == "library-search" ||
           field.placeholderString == "Search or paste a link" ||
           field.placeholderString?.hasPrefix("Search name") == true { return field }
        for child in view.subviews {
            if let found = searchField(child) { return found }
        }
        return nil
    }

    private static func go(_ key: String, in window: NSWindow) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: false, keyCode: key == "1" ? 18 : 19) else { return false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
    }

    private static func settle() async {
        try? await Task.sleep(for: .milliseconds(250))
        for _ in 0..<75 where pending != nil { try? await Task.sleep(for: .milliseconds(20)) }
        if pending != nil { finish(cancelled: true) }
    }

    static func begin(_ kind: String) {
        guard enabled else { return }
        if pending != nil { finish(cancelled: true) }
        generation += 1
        pending = Event(kind: kind, start: now, startCPU: cpu)
    }

    static func published(_ kind: String, target: String) {
        guard pending?.kind == kind, pending?.published == nil else { return }
        pending?.published = now
        pending?.publishedCPU = cpu
        pending?.target = target
    }

    static func drawn(_ kind: String, target: String) {
        guard pending?.kind == kind, pending?.target == target else { return }
        finish(cancelled: false)
    }

    private static func finish(cancelled: Bool) {
        guard let event = pending else { return }
        let end = now
        let endCPU = cpu
        pending = nil
        if !cancelled, let publishedCPU = event.publishedCPU {
            print("WB_CPU \(generation) \(event.kind) \(event.startCPU) \(publishedCPU) \(endCPU)")
        }
        print("WB_TIMING \(generation) \(event.kind) \(event.start) \(event.published ?? -1) \(end) \(cancelled ? "cancelled" : "drawn")")
        fflush(stdout)
    }
}

#endif

/// Opt in to phase boundaries without recording paths, search text or model identities.
/// A timestamp identifies each attempt, even if a root change supersedes it.
struct LibraryRefreshTiming: Sendable {
    enum Phase: String {
        case start, resolvingRoots, resolvedRoots, discovery, received, snapshot, indexed, published, projecting, rows, drawn, cancelled
    }

#if DEBUG || LIBRARY_REFRESH_TIMING
    static let enabled = ProcessInfo.processInfo.environment["MLX_WORKBENCH_REFRESH_TIMING"] == "1"
#else
    static let enabled = false
#endif

    private let id: UInt64

    static func begin() -> Self? {
        guard enabled else { return nil }
        let timing = Self(id: DispatchTime.now().uptimeNanoseconds)
        timing.mark(.start)
        return timing
    }

    static func testing() -> Self { Self(id: 0) }

    func mark(_ phase: Phase) {
        print("WB_REFRESH \(id) \(phase.rawValue) \(DispatchTime.now().uptimeNanoseconds)")
        fflush(stdout)
    }

    /// The worker and fallback CLI both return raw output before the bridge decodes it.
    static func commandFinished(since start: UInt64?) {
        guard let start else { return }
        print("WB_DISCOVERY \(start) \(DispatchTime.now().uptimeNanoseconds)")
        fflush(stdout)
    }
}

#if DEBUG || LIBRARY_REFRESH_TIMING || COMPARISON_TIMING
private struct VisibleDraw: NSViewRepresentable {
    let onDraw: () -> Void

    final class Surface: NSView {
        var report: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard window?.isVisible == true, !visibleRect.isEmpty, !isHiddenOrHasHiddenAncestor else { return }
            report?()
        }
    }

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ surface: Surface, context: Context) {
        surface.report = onDraw
        surface.needsDisplay = true
    }
}
#endif

extension View {
    @ViewBuilder func timingSurface(_ kind: String, target: String?) -> some View {
#if DEBUG || COMPARISON_TIMING
        if VisibleTiming.enabled {
            // Changing the observed row or route must preserve the content's identity.
            background {
                if let target { VisibleDraw { VisibleTiming.drawn(kind, target: target) }.allowsHitTesting(false) }
            }
        } else { self }
#else
        self
#endif
    }
}

extension View {
    @ViewBuilder func refreshTimingSurface(_ host: AppHost, version: UInt64?) -> some View {
#if DEBUG || LIBRARY_REFRESH_TIMING
        if LibraryRefreshTiming.enabled {
            background {
                if let version {
                    VisibleDraw { host.library.recordDraw(version: version) }.allowsHitTesting(false)
                }
            }
        } else { self }
#else
        self
#endif
    }
}
