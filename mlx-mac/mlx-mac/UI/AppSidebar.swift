import SwiftUI

/// Model types grouped the way people ask for them.
enum ModelCategory: String, CaseIterable, Identifiable {
    case chat, vision, speech, image, creative, other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: return "Chat"
        case .vision: return "Vision"
        case .speech: return "Speech"
        case .image: return "Image and video"
        case .creative: return "Music and 3D"
        case .other: return "Embedding and other"
        }
    }

    var symbolName: String {
        switch self {
        case .chat: return "text.bubble"
        case .vision: return "eye"
        case .speech: return "waveform"
        case .image: return "photo"
        case .creative: return "music.note"
        case .other: return "tag"
        }
    }

    var types: Set<ModelTaskType> {
        switch self {
        case .chat: return [.textLLM, .speculativeDraft]
        case .vision: return [.visionLanguage]
        case .speech: return [.speechToText, .textToSpeech]
        case .image: return [.imageGeneration, .videoGeneration]
        case .creative: return [.musicGeneration, .meshGeneration]
        case .other: return [.embedding, .classification, .other]
        }
    }

    func contains(_ model: LibraryModel) -> Bool {
        types.contains(model.item.task?.type ?? .other)
    }

    /// The category's tone for type icons, tags and keys.
    var color: Color {
        switch self {
        case .chat: return WorkbenchColor.chatTone
        case .vision: return WorkbenchColor.visionTone
        case .speech: return WorkbenchColor.speechTone
        case .image: return WorkbenchColor.imageTone
        case .creative: return WorkbenchColor.creativeTone
        case .other: return WorkbenchColor.muted
        }
    }

    private static let categoriesByType = Dictionary(
        allCases.flatMap { category in category.types.map { ($0, category) } },
        uniquingKeysWith: { first, _ in first }
    )

    /// The category listing a type; a type no category lists belongs to Other.
    static func of(_ type: ModelTaskType) -> ModelCategory {
        categoriesByType[type] ?? .other
    }
}

/// The Library filter chosen in the sidebar, shared with the Library table.
enum LibrarySidebarFilter: Hashable {
    case all
    case category(ModelCategory)
    case needsConversion

    static let storageKey = "library.sidebarFilter"
    private static let needsConversionID = "needs-conversion"

    init(rawValue: String) {
        if rawValue == Self.needsConversionID {
            self = .needsConversion
        } else if let category = ModelCategory(rawValue: rawValue) {
            self = .category(category)
        } else {
            self = .all
        }
    }

    var rawValue: String {
        switch self {
        case .all: return ""
        case .category(let category): return category.rawValue
        case .needsConversion: return Self.needsConversionID
        }
    }

    func contains(_ model: LibraryModel) -> Bool {
        switch self {
        case .all: return true
        case .category(let category): return category.contains(model)
        case .needsConversion: return model.readiness == .needsConversion
        }
    }
}

/// One selectable sidebar row: a Library filter or a page.
enum SidebarItem: Hashable {
    case models(LibrarySidebarFilter)
    case route(AppRoute)
}

// MARK: - AppSidebar

/// The sidebar leads with the model library: filters by kind, then sources,
/// then what needs attention. The remaining pages follow in collapsible
/// groups. The system paints selection and handles arrow keys.
struct AppSidebar: View {
    @Binding var selectedRoute: AppRoute

    var badges: [AppRoute: String] = [:]
    let counts: LibrarySidebarCounts
    @AppStorage(LibrarySidebarFilter.storageKey) private var filterRaw = ""
    @AppStorage("sidebar.workspacesExpanded") private var workspacesExpanded = true
    @AppStorage("sidebar.systemExpanded") private var systemExpanded = true

    /// A collapsed section totals its pages' counts, so a count on a hidden row stays visible.
    static func headerBadge(for group: AppRoute.Group, expanded: Bool, badges: [AppRoute: String]) -> String? {
        guard !expanded else { return nil }
        let total = AppRoute.routes(in: group).compactMap { badges[$0].flatMap { Int($0) } }.reduce(0, +)
        return total > 0 ? "\(total)" : nil
    }

    private var selection: Binding<SidebarItem> {
        Binding(
            get: {
                return selectedRoute == .library
                    ? .models(LibrarySidebarFilter(rawValue: filterRaw))
                    : .route(selectedRoute)
            },
            set: { item in
                switch item {
                case .models(let filter):
                    filterRaw = filter.rawValue
                    selectedRoute = .library
                case .route(let route):
                    selectedRoute = route
                }
            }
        )
    }

    var body: some View {
        List(selection: selection) {
            Section(AppRoute.Group.workspaces.rawValue) {
                filterRow(.all, title: AppRoute.library.label, symbol: AppRoute.library.symbolName, total: counts.all)
                routeRows(AppRoute.routes(in: .workspaces).filter { $0 != .library })
            }
            Section {
                routeRows(AppRoute.routes(in: .home))
            }
            Section(AppRoute.Group.models.rawValue) {
                ForEach(ModelCategory.allCases.filter { (counts.categories[$0] ?? 0) > 0 }) { category in
                    filterRow(.category(category), title: category.title, symbol: category.symbolName,
                              total: counts.categories[category, default: 0])
                }
                filterRow(.needsConversion, title: "To convert", symbol: "arrow.triangle.2.circlepath",
                          total: counts.needsConversion)
                routeRows(AppRoute.routes(in: .models))
            }
            Section(AppRoute.Group.serving.rawValue) {
                routeRows(AppRoute.routes(in: .serving))
            }
            Section(isExpanded: $workspacesExpanded) {
                routeRows(AppRoute.routes(in: .studio))
            } header: {
                sectionHeader(.studio, expanded: workspacesExpanded)
            }
            Section(isExpanded: $systemExpanded) {
                routeRows(AppRoute.routes(in: .system).filter { $0 != .settings })
            } header: {
                sectionHeader(.system, expanded: systemExpanded)
            }
            Section {
                routeRows([.settings])
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Workbench navigation")
    }

    private func sectionHeader(_ group: AppRoute.Group, expanded: Bool) -> some View {
        HStack {
            Text(group.rawValue)
            if let total = Self.headerBadge(for: group, expanded: expanded, badges: badges) {
                Spacer()
                Text(verbatim: total)
                    .monospacedDigit()
                    .padding(.horizontal, WorkbenchSpacing.xs)
                    .background(Capsule().fill(.quaternary))
                    .accessibilityLabel("\(total) in \(group.rawValue)")
            }
        }
    }

    private func filterRow(_ filter: LibrarySidebarFilter, title: String, symbol: String, total: Int) -> some View {
        return Button {
            selection.wrappedValue = .models(filter)
        } label: {
            rowLabel(title: title, symbol: symbol)
        }
        .buttonStyle(.plain)
        .padding(.vertical, WorkbenchSpacing.xxs)
        .badge(total > 0 ? Text(verbatim: "\(total)") : nil)
        .tag(SidebarItem.models(filter))
    }

    @ViewBuilder
    private func routeRows(_ routes: [AppRoute]) -> some View {
        ForEach(routes) { route in
            routeRow(route)
                .tag(SidebarItem.route(route))
        }
    }

    private func routeRow(_ route: AppRoute) -> some View {
        Button {
            selectedRoute = route
        } label: {
            rowLabel(title: route.label, symbol: route.symbolName)
        }
        .buttonStyle(.plain)
        .padding(.vertical, WorkbenchSpacing.xxs)
        .badge(badges[route].map { Text($0) })
        .help(route.pageDescription)
        .accessibilityLabel(route.label)
        .accessibilityValue(selectedRoute == route ? "Selected" : "")
    }

    private func rowLabel(title: String, symbol: String) -> some View {
        SidebarRowLabel(title: title, symbol: symbol)
            .font(WorkbenchTypography.body)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }
}

struct LibrarySidebarCounts: Equatable {
    var all = 0
    var needsConversion = 0
    var categories: [ModelCategory: Int] = [:]

    init(models: [LibraryModel]) {
        all = models.count
        for model in models {
            if model.readiness == .needsConversion {
                needsConversion += 1
            }
            let category = ModelCategory.of(model.item.task?.type ?? .other)
            categories[category, default: 0] += 1
        }
    }
}

private struct SidebarRowLabel: View {
    let title: String
    let symbol: String

    @Environment(\.backgroundProminence) private var prominence

    /// The emphasized selection fill is the accent, so the selected row takes the contrast-checked selection color.
    var body: some View {
        if prominence == .increased {
            Label(title, systemImage: symbol)
                .foregroundStyle(WorkbenchColor.onSelection)
        } else {
            Label(title, systemImage: symbol)
        }
    }
}
