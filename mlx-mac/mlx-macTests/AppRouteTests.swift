import AppKit
import SwiftUI
import XCTest
@testable import mlx_workbench

final class AppRouteTests: XCTestCase {
    func testRouteRegistryPreservesLegacyIDsAndIncludesStudies() {
        let routes = AppRoute.allCases
        let expectedIDs = [
            "quickstart", "models", "use",
            "convert", "quant", "serve",
            "jobs", "duplicates", "wire", "doctor",
            "scout", "lmstudio", "studies", "training-studio", "adopt",
            "settings", "monitor", "sources", "terminal"
        ]

        XCTAssertEqual(routes.count, 19)
        XCTAssertEqual(routes.map(\.rawValue), expectedIDs)
        XCTAssertEqual(Set(routes.map(\.rawValue)).count, routes.count)
        XCTAssertEqual(routes.map(\.order), Array(0..<routes.count))
    }

    func testCollapsedSidebarSectionShowsItsPagesCount() {
        let badges: [AppRoute: String] = [.activity: "3", .health: "2", .reclaim: "12 GB"]
        XCTAssertEqual(AppSidebar.headerBadge(for: .system, expanded: false, badges: badges), "2")
        XCTAssertNil(AppSidebar.headerBadge(for: .system, expanded: true, badges: badges))
        XCTAssertNil(AppSidebar.headerBadge(for: .studio, expanded: false, badges: badges))
    }

    func testPrimaryWorkspacesLeadTheSidebarAndKeyboardShortcuts() {
        let primary: [AppRoute] = [.library, .run, .compare, .activity]
        XCTAssertEqual(AppRoute.grouped.first?.routes, primary)
        XCTAssertEqual(Array(ContentView.shortcutRoutes.prefix(primary.count)), primary)
        XCTAssertEqual(Set(AppRoute.grouped.flatMap(\.routes)).count, AppRoute.allCases.count - 2)
    }

    func testUnknownOrMissingSelectionOpensLibraryAndValidIDsWin() {
        XCTAssertEqual(AppRoute(rawID: nil), .library)
        XCTAssertEqual(AppRoute(rawID: "not-a-route"), .library)
        XCTAssertEqual(AppRoute(rawID: "quickstart"), .overview)
        XCTAssertEqual(AppRoute(rawID: "models"), .library)
    }

    func testOnlyPrepareAndRunCarryAToolbarSubtitle() {
        let timestamp = Date(timeIntervalSince1970: 1_726_500_000)
        let workflow = ConversionWorkflow(
            id: UUID(), sourcePath: "/models/atlas.gguf", sourceModelKey: "atlas", sourceSignature: "signature",
            outputPath: "/models/atlas-mlx", previewHash: nil, jobReceipt: nil, completedModelPath: nil,
            state: .inspectingSource, serveState: .idle, message: nil, errorMessage: nil,
            createdAt: timestamp, updatedAt: timestamp, lastKnownAgentState: nil
        )
        for route in AppRoute.allCases {
            let subtitle = ContentView.subtitle(route: route, workflow: workflow, servingName: "Other endpoint")
            if route == .prepare || route == .run {
                XCTAssertFalse(subtitle.isEmpty, "\(route.label) names its model")
            } else {
                XCTAssertEqual(subtitle, "", "\(route.label) has no subtitle")
            }
        }
    }

    func testLegacyAdoptUsesTheDiscoverDestinationWithoutADuplicatePage() {
        XCTAssertEqual(AppRoute(rawID: "adopt"), .adopt)
        XCTAssertEqual(AppRoute.adopt.navigationDestination, .discover)
        XCTAssertEqual(AppRoute.discover.navigationDestination, .discover)
        XCTAssertFalse(AppRoute.grouped.flatMap(\.routes).contains(.adopt))
        XCTAssertEqual(ContentView.mountedRoutes(for: [.discover, .library], selecting: .adopt), [.discover])
        for route in AppRoute.allCases where route != .adopt && route != .lmStudio {
            XCTAssertEqual(route.navigationDestination, route)
        }
    }

    func testLegacyLMStudioUsesTheLibraryDestinationWithoutADuplicatePage() {
        XCTAssertEqual(AppRoute(rawID: "lmstudio"), .lmStudio)
        XCTAssertEqual(AppRoute.lmStudio.navigationDestination, .library)
        XCTAssertFalse(AppRoute.grouped.flatMap(\.routes).contains(.lmStudio))
        XCTAssertEqual(ContentView.mountedRoutes(for: [.library, .discover], selecting: .lmStudio), [.library])
    }

    func testLibraryServingRoundTripKeepsVisitedPagesAndReleasesThemOnExit() {
        XCTAssertEqual(ContentView.mountedRoutes(for: [], selecting: .library), [.library])
        XCTAssertEqual(ContentView.mountedRoutes(for: [.terminal], selecting: .run), [.run, .terminal])
        let both = ContentView.mountedRoutes(for: [.library, .terminal], selecting: .run)
        XCTAssertEqual(both, [.library, .run, .terminal])
        XCTAssertEqual(ContentView.mountedRoutes(for: Set(both), selecting: .library), both)
        let away = ContentView.mountedRoutes(for: Set(both), selecting: .compare)
        XCTAssertEqual(away, [.compare, .terminal])
        XCTAssertEqual(ContentView.mountedRoutes(for: Set(away), selecting: .lmStudio), [.library, .terminal])
    }

    @MainActor
    func testRetainedPageReleasesOnlyItsOwnEditor() throws {
        let size = CGSize(width: 360, height: 120)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let field = NSTextField(string: "draft")
        func page(_ active: Bool) -> some View {
            DestinationViewport(isActive: active, size: size, windowSize: size, retained: true) {
                RouteField(field: field)
            }
        }
        let host = NSHostingView(rootView: page(true))
        host.frame = CGRect(origin: .zero, size: size)
        let content = try XCTUnwrap(window.contentView)
        content.addSubview(host)
        let other = NSTextField(string: "outside")
        content.addSubview(other)
        window.layoutIfNeeded()
        XCTAssertTrue(field.window === window)
        XCTAssertFalse(field.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())

        host.rootView = page(false)
        window.layoutIfNeeded()
        XCTAssertTrue(field.window === window)
        XCTAssertTrue(field.isHiddenOrHasHiddenAncestor)
        XCTAssertNil(field.currentEditor())
        XCTAssertTrue(field.isEnabled)
        XCTAssertEqual(field.placeholderString, "inactive")

        XCTAssertTrue(window.makeFirstResponder(other))
        host.rootView = page(true)
        window.layoutIfNeeded()
        XCTAssertFalse(field.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(field.stringValue, "draft")
        XCTAssertEqual(field.placeholderString, "active")
        host.rootView = page(false)
        window.layoutIfNeeded()
        XCTAssertNotNil(other.currentEditor())
    }

    private struct RouteField: NSViewRepresentable {
        let field: NSTextField

        func makeNSView(context: Context) -> NSTextField { field }

        func updateNSView(_ view: NSTextField, context: Context) {
            view.isEnabled = context.environment.isEnabled
            view.placeholderString = context.environment.isRouteActive ? "active" : "inactive"
        }
    }

    func testLegacyIDInitializerFallsBackToLibraryForUnknownValues() {
        XCTAssertEqual(AppRoute(legacyID: "quickstart"), .overview)
        XCTAssertEqual(AppRoute(rawID: "models"), .library)
        XCTAssertEqual(AppRoute(rawID: "studies"), .studies)
        XCTAssertEqual(AppRoute(rawID: "not-a-route"), .library)
        XCTAssertEqual(AppRoute(rawID: nil), .library)
    }
}

final class WorkbenchStatusTests: XCTestCase {
    func testEveryConversionWorkflowStateKeepsATruthfulVisibleLabel() {
        let expected: [ConversionWorkflowState: String] = [
            .idle: "Idle",
            .inspectingSource: "Inspecting Source",
            .existingModelFound: "Existing Model Found",
            .previewingConversion: "Previewing Conversion",
            .readyToConfirm: "Ready to Confirm",
            .queued: "Queued",
            .running: "Running",
            .completed: "Completed",
            .verifying: "Verifying",
            .verified: "Verified",
            .verificationFailed: "Verification Failed",
            .failed: "Failed"
        ]

        for (state, label) in expected {
            XCTAssertEqual(WorkbenchStatus(rawValue: state.rawValue).label, label)
        }
    }

    func testEveryLibraryReadinessAndRecommendationConfidenceKeepsItsDomainLabel() {
        for readiness in ModelReadiness.allCases {
            XCTAssertEqual(
                WorkbenchStatus(rawValue: readiness.rawValue).label,
                readiness.title
            )
        }

        for confidence in [RecommendationConfidence.low, .medium, .high] {
            XCTAssertEqual(
                WorkbenchStatus(rawValue: confidence.title).label,
                confidence.title
            )
        }

        XCTAssertEqual(WorkbenchStatus(rawValue: RecommendationConfidence.low.title).tone, .warning)
        XCTAssertEqual(WorkbenchStatus(rawValue: RecommendationConfidence.medium.title).tone, .information)
        XCTAssertEqual(WorkbenchStatus(rawValue: RecommendationConfidence.high.title).tone, .information)
        XCTAssertEqual(WorkbenchStatus(rawValue: ConversionWorkflowState.running.rawValue).tone, .information)
        XCTAssertEqual(WorkbenchStatus(rawValue: ConversionWorkflowState.queued.rawValue).tone, .information)
        XCTAssertEqual(WorkbenchStatus(rawValue: ConversionWorkflowState.verifying.rawValue).tone, .information)
        XCTAssertEqual(WorkbenchStatus(rawValue: ConversionWorkflowState.verificationFailed.rawValue).tone, .failure)
        // mlx-agent `convert status` reports finished jobs as "done".
        XCTAssertEqual(WorkbenchStatus(rawValue: "done"), .completed)
    }

    func testExternalStateIsHumanizedInsteadOfRelabeledUnknown() {
        let status = WorkbenchStatus(rawValue: "fresh_external_state")

        XCTAssertEqual(status.label, "Fresh External State")
        XCTAssertEqual(status.tone, .neutral)
    }
}
