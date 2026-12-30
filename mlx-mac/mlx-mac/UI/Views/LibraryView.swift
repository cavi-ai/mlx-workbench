import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

enum LibraryLoadState: Equatable {
    case snapshot
    case scanning
    case failed(String)
    case empty

    static func derive(hasSnapshot: Bool, isScanning: Bool, error: String?) -> Self {
        if hasSnapshot { return .snapshot }
        if isScanning { return .scanning }
        if let error, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .failed(error) }
        return .empty
    }
}

struct LibraryEmptyPresentation: Equatable {
    let showsAcquisition: Bool
    let hasSearch: Bool
    let hasFilters: Bool
    let title: String
    let description: String
    let symbol: String

    init(modelCount: Int, search: String, readiness: ModelReadiness?, quantization: String?, hasOtherFilters: Bool = false) {
        showsAcquisition = modelCount == 0
        hasSearch = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        hasFilters = readiness != nil || quantization != nil || hasOtherFilters
        if showsAcquisition {
            title = "No models found"
            description = "Add a model from Hugging Face, or choose model folders in Sources or Settings and scan again."
            symbol = "books.vertical"
        } else if hasSearch {
            title = "No models matched that search"
            description = "Clear the search to reveal local models, or try a broader family, path, or variant term."
            symbol = "magnifyingglass"
        } else if hasFilters {
            title = "No models matched the current filters"
            description = "Clear the active filters to reveal models already in this library."
            symbol = "line.3.horizontal.decrease.circle"
        } else {
            title = "No visible models"
            description = "Scan again to refresh the local inventory."
            symbol = "books.vertical"
        }
    }
}

/// Intake progress is observed only while the empty state is displayed.
private struct LibraryEmptyView: View {
    let presentation: LibraryEmptyPresentation
    @ObservedObject var intake: IntakeCoordinator
    let isScanning: Bool
    let onSettings: () -> Void
    let onRescan: () -> Void
    let onClearSearch: () -> Void
    let onClearFilters: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ContentUnavailableView {
            Label(presentation.title, systemImage: presentation.symbol)
        } description: {
            Text(presentation.description)
        } actions: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: WorkbenchSpacing.sm) { actions }
                VStack(spacing: WorkbenchSpacing.xs) { actions }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var actions: some View {
        if presentation.showsAcquisition {
            Button("Add from Hugging Face…") {
                guard !intake.isBusy else { return }
                intake.open(with: "")
                openWindow(id: IntakeWindow.id)
            }
            .buttonStyle(.workbenchPrimary)
            .disabled(intake.isBusy)
            .help(intake.isBusy ? "An intake is in progress" : "Choose a model and review it before downloading")
            Button("Open Settings", action: onSettings).buttonStyle(.bordered)
        }
        if presentation.hasSearch { Button("Clear search", action: onClearSearch).buttonStyle(.bordered) }
        if presentation.hasFilters { Button("Clear filters", action: onClearFilters).buttonStyle(.bordered) }
        Button("Scan again", action: onRescan).buttonStyle(.bordered).disabled(isScanning)
    }
}

enum LibraryInspectorPresentation {
    private static let navigatorAndSidebarAllowance: CGFloat = 790

    static func usesColumn(in viewport: CGSize) -> Bool {
        viewport.width >= WorkbenchSize.Library.inspectorWindowMinimum
    }

    static func idealWidth(in viewport: CGSize) -> CGFloat {
        min(WorkbenchSize.Library.inspectorMaximum,
            max(WorkbenchSize.Library.inspectorMinimum, viewport.width - navigatorAndSidebarAllowance))
    }

    static func sheetSize(in viewport: CGSize) -> CGSize {
        CGSize(width: min(WorkbenchSize.Library.inspectorSheetWidth, viewport.width - WorkbenchSpacing.pageInset * 2),
               height: min(WorkbenchSize.Library.inspectorSheetHeight, viewport.height - WorkbenchSpacing.pageInset * 4))
    }
}

struct LibraryGroupViewModel: Identifiable, Equatable, Hashable {
    let sourceGroup: ModelGroup
    let variants: [LibraryModel]

    var id: String {
        let anchor = variants.first?.item.path ?? sourceGroup.primaryDisplayName
        return "\(sourceGroup.normalizedModelKey)::\(anchor)"
    }

    var primaryDisplayName: String { sourceGroup.primaryDisplayName }
    var totalBytes: Int64 { variants.reduce(into: Int64(0)) { $0 += $1.item.bytes } }
    var duplicateBytes: Int64 { sourceGroup.duplicateBytes }
}

struct LibraryReadinessCount: Equatable, Hashable {
    let readiness: ModelReadiness
    let count: Int
}

/// One-line footer describing the snapshot the table was built from.
struct LibrarySummary: Equatable {
    let families: Int
    let models: Int
    let storage: String
    let reclaimable: String
    let scanned: String
}

enum LibraryPresentation {
    static let unknownQuantizationLabel = "Unknown"

    static func summary(for snapshot: LibrarySnapshot, familyCount: Int? = nil) -> LibrarySummary {
        LibrarySummary(
            families: familyCount ?? snapshot.groups.count,
            models: snapshot.models.count,
            storage: LibraryTablePresentation.byteCount(snapshot.totalBytes),
            reclaimable: LibraryTablePresentation.byteCount(snapshot.reclaimableBytes),
            scanned: snapshot.generatedAt.formatted(date: .abbreviated, time: .shortened)
        )
    }

    static func filteredGroups(
        in snapshot: LibrarySnapshot,
        search: String,
        readiness: ModelReadiness?,
        quantization: String?
    ) -> [LibraryGroupViewModel] {
        SearchIndex(snapshot).groupsMatching(search: search, readiness: readiness, quantization: quantization)
    }

    struct SearchIndex {
        private struct Variant {
            let model: LibraryModel
            let text: String
        }

        private let groups: [(source: ModelGroup, variants: [Variant])]
        let summary: LibrarySummary

        init(_ snapshot: LibrarySnapshot) {
            let familyCount = Set(snapshot.models.lazy.map(ComparePresentation.familyLabel)).count
            summary = LibraryPresentation.summary(for: snapshot, familyCount: familyCount)
            groups = orderedGroups(snapshot.groups).map { group in
                (group, orderedVariants(in: group).map {
                    Variant(model: $0, text: searchTerms($0).joined(separator: "\n"))
                })
            }
        }

        /// Share the worker's normalized strings only when a text edit can
        /// inspect a bounded amount of data. A path must identify a single row.
        func smallSearchTerms() -> [String: String]? {
            let limit = LibraryRecentProjections.modelLimit
            guard groups.count <= limit else { return nil }
            var terms: [String: String] = [:]
            var bytes = 0
            for group in groups {
                for variant in group.variants {
                    bytes += variant.text.utf8.count
                    let path = variant.model.item.path
                    guard terms.count < limit, bytes <= 64 * 1024, terms[path] == nil else { return nil }
                    terms[path] = variant.text
                }
            }
            return terms
        }

        func groupsMatching(search: String, readiness: ModelReadiness?, quantization: String?) -> [LibraryGroupViewModel] {
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
            // Search once per model. A multiline paste may contain the separator,
            // so check individual fields for that case to avoid joining two matches.
            let multiline = query.utf8.contains(10)
            return groups.compactMap { group in
                let variants = group.variants.compactMap { variant -> LibraryModel? in
                    guard matchesReadiness(variant.model, readiness: readiness),
                          matchesQuantization(variant.model, quantization: quantization),
                          query.isEmpty || (multiline ? matchesSearch(variant.model, query: query)
                                                     : variant.text.contains(query)) else { return nil }
                    return variant.model
                }
                guard !variants.isEmpty else { return nil }
                return LibraryGroupViewModel(sourceGroup: group.source, variants: variants)
            }
        }
    }

    static func orderedGroups(_ groups: [ModelGroup]) -> [ModelGroup] {
        let keyed = groups.map { group in
            (
                group: group,
                name: group.primaryDisplayName.localizedLowercase,
                key: group.normalizedModelKey,
                firstPath: group.variants.lazy.map(\.item.path).min() ?? ""
            )
        }
        return keyed.sorted { lhs, rhs in
            if lhs.name != rhs.name {
                return lhs.name < rhs.name
            }
            if lhs.key != rhs.key {
                return lhs.key < rhs.key
            }
            return lhs.firstPath < rhs.firstPath
        }.map(\.group)
    }

    static func orderedVariants(in group: ModelGroup) -> [LibraryModel] {
        let keyed = group.variants.map { (model: $0, name: $0.displayName.localizedLowercase) }
        return keyed.sorted { lhs, rhs in
            if lhs.name != rhs.name {
                return lhs.name < rhs.name
            }
            if lhs.model.item.path != rhs.model.item.path {
                return lhs.model.item.path < rhs.model.item.path
            }
            return lhs.model.item.bytes > rhs.model.item.bytes
        }.map(\.model)
    }

    static func quantizationOptions(in snapshot: LibrarySnapshot) -> [String] {
        var values = Set<String>()
        var hasUnknown = false

        for model in snapshot.models {
            if let quantization = normalizedQuantization(for: model) {
                values.insert(quantization)
            } else {
                hasUnknown = true
            }
        }

        var ordered = values.sorted()
        if hasUnknown {
            ordered.append(unknownQuantizationLabel)
        }
        return ordered
    }

    static func readinessCounts(in group: LibraryGroupViewModel) -> [LibraryReadinessCount] {
        let counts = group.variants.reduce(into: [ModelReadiness: Int]()) { partialResult, model in
            partialResult[model.readiness, default: 0] += 1
        }

        return ModelReadiness.allCases.compactMap { readiness in
            guard let count = counts[readiness] else { return nil }
            return LibraryReadinessCount(readiness: readiness, count: count)
        }
    }

    static func selectionCandidate(in visiblePaths: [String], currentPath: String?) -> String? {
        if let currentPath, visiblePaths.contains(currentPath) {
            return currentPath
        }
        return visiblePaths.first
    }

    static func userFacingEvidence(_ evidence: [String]) -> [String] {
        evidence.filter { entry in
            let key = entry
                .split(separator: "=", maxSplits: 1)
                .first
                .map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return key != "capabilities"
        }
    }

    static func matchesSearch(_ model: LibraryModel, query: String) -> Bool {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
        return normalizedQuery.isEmpty || searchTerms(model).contains { $0.contains(normalizedQuery) }
    }

    private static func searchTerms(_ model: LibraryModel) -> [String] {
        let searchFields = [
            model.displayName,
            model.normalizedFamilyKey,
            model.item.name,
            model.item.path,
            model.item.modelKey,
            model.item.architecture,
            model.item.parameters,
            model.item.quantization,
            model.item.signature,
        ]
        + model.sourcePaths
        + model.outputPaths
        + userFacingEvidence(model.evidence)
        + typeTerms(model)

        return searchFields.compactMap { $0?.localizedLowercase }
    }

    /// The model's type, its sidebar category and its use cases, so a search for "tts" or "Image and video" finds it.
    private static func typeTerms(_ model: LibraryModel) -> [String] {
        let type = model.item.task?.type ?? .other
        return type.searchTerms
            + ModelCategory.allCases.filter { $0.types.contains(type) }.map(\.title)
            + (model.item.task?.useCases ?? [])
    }

    private static func matchesReadiness(_ model: LibraryModel, readiness: ModelReadiness?) -> Bool {
        guard let readiness else { return true }
        return model.readiness == readiness
    }

    private static func matchesQuantization(_ model: LibraryModel, quantization: String?) -> Bool {
        guard let quantization else { return true }
        if quantization == unknownQuantizationLabel {
            return normalizedQuantization(for: model) == nil
        }
        return normalizedQuantization(for: model) == quantization
    }

    private static func normalizedQuantization(for model: LibraryModel) -> String? {
        let trimmed = model.item.quantization?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == true ? nil : trimmed
    }
}

struct LibraryBrowseProjection {
    private let groups: [LibraryGroupViewModel]
    private var positionByPath: [String: (group: Int, variant: Int)]
    private var searchTerms: [String: String]?
    private(set) var rows: [LibraryRow]
    private(set) var visiblePaths: [String]
    let summary: LibrarySummary?
    let hasDisclosureRows: Bool
    static let empty = Self(snapshot: nil, search: "", readiness: nil, quantization: nil, sidebarFilter: .all,
                            groupMode: .family, sortOrder: [], contextTokens: 0)

    init(
        snapshot: LibrarySnapshot?,
        search: String,
        readiness: ModelReadiness?,
        quantization: String?,
        sidebarFilter: LibrarySidebarFilter,
        groupMode: LibraryGroupMode,
        sortOrder: [KeyPathComparator<LibraryRow>],
        contextTokens: Int,
        verificationFilter: LibraryVerificationFilter = .all,
        updatesOnly: Bool = false,
        metadata: LibraryRowMetadata = .empty,
        searchIndex: LibraryPresentation.SearchIndex? = nil
    ) {
        let index = searchIndex ?? snapshot.map(LibraryPresentation.SearchIndex.init)
        summary = index?.summary
        let filtered = index?.groupsMatching(search: search, readiness: readiness, quantization: quantization) ?? []
        if sidebarFilter == .all && verificationFilter == .all && !updatesOnly {
            groups = filtered
        } else {
            groups = filtered.compactMap { group in
                let variants = group.variants.filter { model in
                    guard sidebarFilter.contains(model) else { return false }
                    switch verificationFilter {
                    case .all: break
                    case .unverified:
                        guard model.readiness == .ready, metadata.verification(for: model).sortKey == 6 else { return false }
                    case .verified:
                        guard metadata.verification(for: model).sortKey == 0 else { return false }
                    case .failed:
                        guard metadata.verification(for: model).sortKey == 4 else { return false }
                    case .stale:
                        guard metadata.verification(for: model).sortKey == 3 else { return false }
                    }
                    if updatesOnly, metadata.update(for: model).sortKey != 0 { return false }
                    return true
                }
                return variants.isEmpty ? nil : LibraryGroupViewModel(sourceGroup: group.sourceGroup, variants: variants)
            }
        }
        switch groupMode {
        case .list:
            rows = LibraryTablePresentation.listRows(groups: groups, sortOrder: sortOrder, contextTokens: contextTokens, metadata: metadata)
        case .type:
            rows = LibraryTablePresentation.typeRows(groups: groups, sortOrder: sortOrder, contextTokens: contextTokens, metadata: metadata)
        case .family:
            rows = LibraryTablePresentation.rows(groups: groups, sortOrder: sortOrder, contextTokens: contextTokens, metadata: metadata)
        }
        var paths: [String] = []
        var positions: [String: (Int, Int)] = [:]
        for (groupIndex, group) in groups.enumerated() {
            for (variantIndex, model) in group.variants.enumerated() {
                let path = model.item.path
                paths.append(path)
                if positions[path] == nil { positions[path] = (groupIndex, variantIndex) }
            }
        }
        visiblePaths = paths
        positionByPath = positions
        hasDisclosureRows = rows.contains(where: \.isFamily)
        if search.isEmpty && !hasDisclosureRows && !rows.isEmpty {
            searchTerms = index?.smallSearchTerms()
        }
    }

    var canFilterRows: Bool { searchTerms != nil }

    /// Subsetting the unsearched result preserves its display order and its
    /// separate selection order. Never build a row or resolve a path here.
    func filteringRows(for search: String) -> Self? {
        guard let searchTerms, search.utf8.count <= 128, !search.utf8.contains(10) else { return nil }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
        guard !query.isEmpty else { return self }
        var result = self
        result.searchTerms = nil
        result.positionByPath = positionByPath.filter { searchTerms[$0.key]?.contains(query) == true }
        result.rows = rows.filter { result.contains(path: $0.id) }
        result.visiblePaths = visiblePaths.filter { result.contains(path: $0) }
        return result
    }

    func contains(path: String) -> Bool { positionByPath[path] != nil }

    /// A single-model heading has the same actions as its only child. A
    /// multi-model family never silently chooses a variant for deletion.
    func contextModel(for id: String?) -> LibraryModel? {
        guard let id else { return nil }
        if let path = LibraryTablePresentation.modelPath(forSelection: id) {
            guard let position = positionByPath[path] else { return nil }
            return groups[position.group].variants[position.variant]
        }
        guard let row = LibraryTablePresentation.row(withID: id, in: rows) else { return nil }
        let models = row.fitModels
        return models.count == 1 ? models.first : nil
    }

    func family(for id: String?) -> LibraryRow? {
        guard let id, id.hasPrefix(LibraryRow.familyIDPrefix) else { return nil }
        return LibraryTablePresentation.row(withID: id, in: rows)
    }
}

// MARK: - LibraryView

struct LibraryRevealRequest: Equatable {
    let id = UUID()
    let modelPath: String

    func resolvedPath(in snapshot: LibrarySnapshot?) -> String? {
        snapshot?.models.first { $0.item.path == modelPath }?.item.path
    }
}

enum LibrarySource: Hashable, Identifiable {
    case allModels, lmStudio, hosted
    case host(UUID)
    var id: Self { self }

    static let workspaces: [Self] = [.allModels, .lmStudio, .hosted]

    static func available(in hosts: [ModelHost]) -> [Self] {
        [.allModels] + hosts.map { .host($0.id) } + [.hosted, .lmStudio]
    }

    var workspace: Self {
        if case .host = self { return .hosted }
        return self
    }

    func resolved(in hosts: [ModelHost]) -> Self {
        guard case .host(let id) = self else { return self }
        return hosts.contains(where: { $0.id == id }) ? self : .hosted
    }

    func title(in hosts: [ModelHost]) -> String {
        switch self {
        case .allModels: return "All local models"
        case .lmStudio: return "LM Studio files"
        case .hosted: return "Hosted models"
        case .host(let id):
            guard let host = hosts.first(where: { $0.id == id }) else { return "Hosted models" }
            func name(_ host: ModelHost) -> String {
                host.name == host.provider.title ? host.name : "\(host.name) · \(host.provider.title)"
            }
            let peers = hosts.filter { name($0) == name(host) }
            guard peers.count > 1 else { return name(host) }
            let address = "\(name(host)) · \(host.baseURL)"
            return peers.filter { $0.baseURL == host.baseURL }.count > 1
                ? "\(address) · \(host.id.uuidString.prefix(8))" : address
        }
    }
}

/// Source-specific views share Library's inventory and preserve the main table's state.
struct LibraryWorkspace: View {
    let appHost: AppHost
    @ObservedObject private var hosts: ModelHostsCoordinator
    let lmStudioRequested: Bool
    let sourceHome: URL
    let onRouteSelection: (AppRoute) -> Void
    @Environment(\.isRouteActive) private var isRouteActive
    @State private var source: LibrarySource
    @State private var selectedHostedID: UUID?
    @State private var visitedSources: Set<LibrarySource>
    @State private var revealRequest: LibraryRevealRequest?
    @State private var sourceError: String?

    init(appHost: AppHost, initialSource: LibrarySource = .allModels, lmStudioRequested: Bool = false,
         sourceHome: URL = WorkbenchStatePaths.userHome(), onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost
        _hosts = ObservedObject(wrappedValue: appHost.modelHosts)
        self.lmStudioRequested = lmStudioRequested
        self.sourceHome = sourceHome
        self.onRouteSelection = onRouteSelection
        let initial = (lmStudioRequested ? LibrarySource.lmStudio : initialSource).resolved(in: appHost.modelHosts.hosts)
        _source = State(initialValue: initial.workspace)
        _selectedHostedID = State(initialValue: { if case .host(let id) = initial { return id }; return nil }())
        _visitedSources = State(initialValue: [initial.workspace])
    }

    var body: some View {
        ZStack {
            ForEach(LibrarySource.workspaces.filter { visitedSources.contains($0) }) { destination in
                // The destination viewport already hides the entire Library on route changes.
                let active = source.workspace == destination
                sourceView(destination)
                    .environment(\.isRouteActive, isRouteActive && active)
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
                    .zIndex(active ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: appHost.setupScanVersion, initial: true) { _, version in
            if version != nil { source = .allModels; visitedSources.insert(.allModels) }
        }
        .onChange(of: source) { _, selected in visitedSources.insert(selected.workspace) }
        .onChange(of: lmStudioRequested) { _, requested in
            guard isRouteActive else { return }
            if requested { source = .lmStudio; visitedSources.insert(.lmStudio) }
            else if source == .lmStudio { source = .allModels; visitedSources.insert(.allModels) }
        }
        .onChange(of: appHost.handoffs[.revealModel], initial: true) { receiveRevealRequest() }
        .onChange(of: isRouteActive, initial: true) { receiveRevealRequest(); receiveHostedRequest() }
        .onChange(of: appHost.handoffs[.openHostedModels], initial: true) { receiveHostedRequest() }
        .onChange(of: hosts.hosts) { _, saved in
            if let id = selectedHostedID, !saved.contains(where: { $0.id == id }) {
                selectedHostedID = nil
                if source == .hosted { sourceError = "The selected host was removed. Choose a saved host or add a connection." }
            }
        }
    }

    @ViewBuilder private func sourceView(_ source: LibrarySource) -> some View {
        switch source {
        case .allModels:
            LibraryView(appHost: appHost, revealRequest: revealRequest, sourceSelection: sourceSelection,
                        onRouteSelection: onRouteSelection)
        case .lmStudio:
            VStack(spacing: 0) {
                LibrarySourcePicker(selection: sourceSelection, hosts: hosts)
                LMStudioView(appHost: appHost, home: sourceHome, onRouteSelection: navigateFromSource)
            }
        case .hosted, .host:
            VStack(spacing: 0) {
                LibrarySourcePicker(selection: sourceSelection, hosts: hosts)
                ErrorBanner(text: sourceError).padding(.horizontal, WorkbenchSpacing.pageInset)
                HostedModelsView(appHost: appHost, selectedHostID: hostSelection, onRouteSelection: onRouteSelection)
            }
        }
    }

    private var sourceSelection: Binding<LibrarySource> {
        Binding(get: {
            if source == .hosted, let id = selectedHostedID { return .host(id) }
            return source
        }, set: { selected in
            let resolved = selected.resolved(in: hosts.hosts)
            if case .host(let id) = resolved { selectedHostedID = id }
            else if resolved == .hosted { selectedHostedID = nil }
            sourceError = nil
            source = resolved.workspace
        })
    }

    private var hostSelection: Binding<UUID?> {
        Binding(get: { selectedHostedID }, set: { id in
            selectedHostedID = id
            if id != nil { sourceError = nil }
        })
    }

    private func receiveHostedRequest() {
        guard isRouteActive, appHost.handoffs[.openHostedModels] != nil else { return }
        source = .hosted; selectedHostedID = nil; visitedSources.insert(.hosted); sourceError = nil
        do {
            if let host = try appHost.takeHostedModelsHost() { selectedHostedID = host.id }
        } catch { sourceError = AppHost.render(error) }
    }

    private func navigateFromSource(_ route: AppRoute) {
        if route == .library {
            source = .allModels
            visitedSources.insert(.allModels)
            receiveRevealRequest()
        }
        onRouteSelection(route)
    }

    private func receiveRevealRequest() {
        guard isRouteActive, let request = appHost.handoffs[.revealModel] else { return }
        source = .allModels
        visitedSources.insert(.allModels)
        revealRequest = request
    }
}

private struct LibrarySourcePicker: View {
    @Binding var selection: LibrarySource
    @ObservedObject var hosts: ModelHostsCoordinator
    var embedded = false

    var body: some View {
        HStack(spacing: WorkbenchSpacing.xs) {
            if embedded {
                Text("Source").accessibilityHidden(true)
                sourceMenu.labelsHidden().accessibilityLabel("Source")
                    .frame(maxWidth: 260, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                sourceMenu.frame(maxWidth: 420, alignment: .leading)
            }
        }
        .padding(.horizontal, embedded ? 0 : WorkbenchSpacing.pageInset)
        .padding(.top, embedded ? 0 : WorkbenchSpacing.pageInset)
        .frame(maxWidth: embedded ? nil : .infinity, alignment: .leading)
    }

    private var sourceMenu: some View {
        Picker("Source", selection: $selection) {
            Text(LibrarySource.allModels.title(in: hosts.hosts)).tag(LibrarySource.allModels)
            Section("Model hosts") {
                ForEach(LibrarySource.available(in: hosts.hosts).filter { if case .host = $0 { return true }; return false }) { source in
                    Text(source.title(in: hosts.hosts)).tag(source)
                }
                Text(LibrarySource.hosted.title(in: hosts.hosts)).tag(LibrarySource.hosted)
            }
            Section("Local files") {
                Text(LibrarySource.lmStudio.title(in: hosts.hosts)).tag(LibrarySource.lmStudio)
            }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("library-source")
    }
}

/// Each Library owns its index. A cancelled query waiting on the worker
/// can leave without filtering, and another window never waits behind it.
actor LibraryProjectionWorker {
    struct ProjectionKey: Equatable {
        let snapshotVersion: UInt64
        var search: String
        let readiness: ModelReadiness?
        let quantization: String?
        let sidebarFilter: LibrarySidebarFilter
        let groupMode: LibraryGroupMode
        let sortOrder: [KeyPathComparator<LibraryRow>]
        let contextTokens: Int
        var verificationFilter: LibraryVerificationFilter = .all
        var updatesOnly: Bool = false
        var metadata: LibraryRowMetadata = .empty
    }

    private var searchIndex: (version: UInt64, index: LibraryPresentation.SearchIndex)?

    func projection(for key: ProjectionKey, snapshot: LibrarySnapshot) -> LibraryBrowseProjection? {
        guard !Task.isCancelled else { return nil }
        if searchIndex?.version != key.snapshotVersion {
            searchIndex = (key.snapshotVersion, LibraryPresentation.SearchIndex(snapshot))
        }
        guard !Task.isCancelled else { return nil }
        return LibraryBrowseProjection(snapshot: snapshot, search: key.search, readiness: key.readiness,
            quantization: key.quantization, sidebarFilter: key.sidebarFilter, groupMode: key.groupMode,
            sortOrder: key.sortOrder, contextTokens: key.contextTokens,
            verificationFilter: key.verificationFilter, updatesOnly: key.updatesOnly,
            metadata: key.metadata, searchIndex: searchIndex?.index)
    }
}

/// A short per-window history lets a backspace restore a completed result in
/// the same edit. Bound both the query count and the number of retained models.
struct LibraryRecentProjections {
    static let modelLimit = 256
    typealias Key = LibraryProjectionWorker.ProjectionKey
    private var entries: [(key: Key, result: LibraryBrowseProjection)] = []
    // Reserve one entry for the source rows, even through a long edit.
    private var unsearched: (key: Key, result: LibraryBrowseProjection)?

    func result(for key: Key) -> LibraryBrowseProjection? {
        if let exact = entries.first(where: { $0.key == key }) { return exact.result }
        var base = key
        base.search = ""
        guard let unsearched, unsearched.key == base else { return nil }
        return unsearched.result.filteringRows(for: key.search)
    }

    mutating func remember(_ result: LibraryBrowseProjection, for key: Key) {
        if unsearched?.key.snapshotVersion != key.snapshotVersion { unsearched = nil }
        if entries.first?.key.snapshotVersion != key.snapshotVersion { entries.removeAll() }
        guard result.visiblePaths.count <= Self.modelLimit, key.search.utf8.count <= 512 else { return }
        entries.removeAll { $0.key == key }
        if key.search.isEmpty && result.canFilterRows {
            unsearched = (key, result)
        } else {
            entries.append((key, result))
        }
        if entries.count > (unsearched == nil ? 6 : 5) { entries.removeFirst() }
    }
}

private final class LibraryViewCache {
    private var cachedQuantizations: (version: UInt64, options: [String])?
    let worker = LibraryProjectionWorker()
    var recent = LibraryRecentProjections()

    func quantizationOptions(for snapshot: LibrarySnapshot, version: UInt64) -> [String] {
        if let cachedQuantizations, cachedQuantizations.version == version { return cachedQuantizations.options }
        let built = LibraryPresentation.quantizationOptions(in: snapshot)
        cachedQuantizations = (version, built)
        return built
    }
}

/// One editor keeps focus as its placeholder changes to the typed query.
/// Only the picker and the available width determine when the row wraps.
private struct LibrarySearchLayout: Layout {
    private let row = AnyLayout(HStackLayout(spacing: WorkbenchSpacing.sm))
    private let column = AnyLayout(VStackLayout(alignment: .leading, spacing: WorkbenchSpacing.xs))

    struct Cache {
        let minimumRowWidth: CGFloat
        var row: AnyLayout.Cache
        var column: AnyLayout.Cache

        func wraps(at width: CGFloat?) -> Bool {
            guard let width else { return false }
            return width < minimumRowWidth
        }
    }

    // Layout refreshes this cache when the subviews change. A layout pass can
    // propose several widths before placing the same picker and search field.
    func makeCache(subviews: Subviews) -> Cache {
        let minimumWidth = subviews.count == 2
            ? subviews[0].sizeThatFits(.unspecified).width + WorkbenchSpacing.sm + 250 : 0
        return Cache(minimumRowWidth: minimumWidth, row: row.makeCache(subviews: subviews),
                     column: column.makeCache(subviews: subviews))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        if cache.wraps(at: proposal.width) {
            return column.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache.column)
        }
        return row.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache.row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if cache.wraps(at: bounds.width) {
            column.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache.column)
        } else {
            row.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache.row)
        }
    }
}

enum LibraryRoleAssignmentPlan: Equatable {
    case alreadyAssigned
    case updateSlot(slotID: UUID, clearRoleFromSlotID: UUID?)
    case reviewSwap(slot: EndpointSlot)
    case reviewAdd(port: Int)
}

struct LibraryView: View {
    let appHost: AppHost
    @ObservedObject private var reclaim: ReclaimCoordinator
    @ObservedObject private var verification: VerificationCoordinator
    @ObservedObject private var watch: WatchCoordinator
    @ObservedObject private var endpoint: EndpointSupervisor
    private let onRouteSelection: (AppRoute) -> Void
    let revealRequest: LibraryRevealRequest?
    private let sourceSelection: Binding<LibrarySource>?

    @State private var search = ""
    @State private var readinessFilter: ModelReadiness?
    @State private var quantizationFilter: String?
    @State private var verificationFilter: LibraryVerificationFilter = .all
    @State private var updatesOnlyFilter = false
    @State private var selection: String?
    @State private var sortOrder = LibraryTablePresentation.defaultSortOrder
    @State private var showInspector = false
    @State private var showRecentTasks = false
    @State private var showBatchVerifySheet = false
    @State private var batchVerifySelection: Set<String> = []
    @State private var pendingRoleReview: EndpointChangeReview?
    @State private var roleReviewAllowUnverified = false
    @State private var roleReviewMemoryHold: String?
    @State private var roleReviewBusy = false
    @State private var roleAssignError: String?
    @State private var revealError: String?
    @State private var trashError: String?
    @State private var handledRevealID: UUID?
    @State private var columnCustomization = TableColumnCustomization<LibraryRow>()
    @State private var isSyncingColumns = false
    @State private var columnSyncGeneration = 0
    @State private var tier = LibraryColumnTier.resolve(width: WorkbenchSize.assumedContentWidth)
    /// The fit context the rows sort by. Follows the monitor's context
    /// picker only; memory readings never reach the Library body.
    @State private var contextTokens = FitAdvisor.defaultContextTokens
    @State private var servingModelPaths: Set<String>
    @State private var viewCache = LibraryViewCache()
    @State private var visibleProjection: (key: LibraryProjectionWorker.ProjectionKey, value: LibraryBrowseProjection)?
    @AppStorage("library.groupMode") private var groupModeRaw = LibraryGroupMode.family.rawValue
    @AppStorage("library.viewAsTable") private var viewAsTable = true
    @AppStorage("library.visibleColumns") private var visibleColumnsRaw = LibraryColumnID.serialize(LibraryColumnID.defaultVisible)
    @AppStorage("library.sortColumn") private var sortColumnRaw = LibrarySortColumn.name.rawValue
    @AppStorage("library.sortAscending") private var sortAscending = true
    @AppStorage("library.showDetails") private var showDetails = true
    @FocusState private var searchFocused: Bool
    @AppStorage(LibrarySidebarFilter.storageKey) private var sidebarFilterRaw = ""
    @Environment(\.isRouteActive) private var isRouteActive
    @Environment(\.openWindow) private var openWindow
    @Environment(\.workbenchViewport) private var viewport

    init(appHost: AppHost, revealRequest: LibraryRevealRequest? = nil, sourceSelection: Binding<LibrarySource>? = nil, onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost
        self.revealRequest = revealRequest
        self.sourceSelection = sourceSelection
        _reclaim = ObservedObject(wrappedValue: appHost.reclaim)
        _verification = ObservedObject(wrappedValue: appHost.verification)
        _watch = ObservedObject(wrappedValue: appHost.watch)
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        _servingModelPaths = State(initialValue: Self.servingPaths(in: appHost.servingInventory.snapshot))
        self.onRouteSelection = onRouteSelection
    }

    static func servingPaths(in snapshot: ServingInventorySnapshot) -> Set<String> {
        Set(ServingInventoryPresentation.localServices(snapshot).filter(\.isActivelyServing).compactMap { service in
            service.modelPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        })
    }

    private func isServing(_ row: LibraryRow) -> Bool {
        !servingModelPaths.isEmpty && !row.servingLookupPaths.isDisjoint(with: servingModelPaths)
    }

    private var library: LibraryCoordinator { appHost.library }

    private var snapshot: LibrarySnapshot? {
        library.snapshot
    }

    private var loadState: LibraryLoadState {
        .derive(hasSnapshot: snapshot != nil, isScanning: library.isScanning, error: appHost.lastError)
    }

    /// A pasted Hugging Face link is an intake request, not a filter.
    private var searchIsLink: Bool { IntakeCoordinator.looksLikeHFLink(search) }

    private var groupMode: LibraryGroupMode { LibraryGroupMode(rawValue: groupModeRaw) ?? .family }

    private var quantizationOptions: [String] {
        guard let snapshot else { return [] }
        return viewCache.quantizationOptions(for: snapshot, version: library.snapshotVersion)
    }

    private var usesInspectorColumn: Bool { LibraryInspectorPresentation.usesColumn(in: viewport) }

    private var inspectorIdealWidth: CGFloat { LibraryInspectorPresentation.idealWidth(in: viewport) }

    private var inspectorSheetBinding: Binding<Bool> {
        Binding(get: { showInspector && isRouteActive && !usesInspectorColumn && reclaim.libraryTrashPlan == nil },
                set: { showInspector = $0 })
    }

    private var visibleColumns: Set<LibraryColumnID> {
        LibraryColumnID.parse(visibleColumnsRaw)
    }

    private var currentRowMetadata: LibraryRowMetadata {
        LibraryRowMetadata.build(
            models: snapshot?.models ?? [],
            verification: verification,
            slots: endpoint.fleet.slots,
            alerts: watch.activeAlerts,
            managedInstalls: appHost.managedModelRecords
        )
    }

    static func compatibleRoles(for model: LibraryModel) -> [ServingRole] {
        guard model.readiness == .ready, ModelTaskPresentation.supportsEndpoint(model) else { return [] }
        return ServingRole.allCases.filter { ServingRolesPresentation.accepts($0, model) }
    }

    static func planRoleAssignment(
        model: LibraryModel,
        role: ServingRole,
        slots: [EndpointSlot],
        liveServers: [ServerInfo],
        reservedPorts: Set<Int>
    ) -> LibraryRoleAssignmentPlan? {
        if let existingSlot = slots.first(where: { ServedModelsSelection.matches($0, model: model) }) {
            if existingSlot.role == role { return .alreadyAssigned }
            let conflictingSlot = slots.first(where: { $0.role == role && $0.id != existingSlot.id })
            return .updateSlot(slotID: existingSlot.id, clearRoleFromSlotID: conflictingSlot?.id)
        }
        if let roleSlot = slots.first(where: { $0.role == role }) {
            return .reviewSwap(slot: roleSlot)
        }
        let preferred = EndpointFleetConfig(slots: slots, installedAtLogin: false).port(for: role)
        guard let port = ServeView.nextUsablePort(preferred: preferred, slots: slots, servers: liveServers, reservedPorts: reservedPorts) else {
            return nil
        }
        return .reviewAdd(port: port)
    }

    private var currentProjectionKey: LibraryProjectionWorker.ProjectionKey { projectionKey(for: search) }

    private func projectionKey(for query: String) -> LibraryProjectionWorker.ProjectionKey {
        LibraryProjectionWorker.ProjectionKey(
            snapshotVersion: library.snapshotVersion,
            search: IntakeCoordinator.looksLikeHFLink(query) ? "" : query,
            readiness: readinessFilter,
            quantization: quantizationFilter,
            sidebarFilter: LibrarySidebarFilter(rawValue: sidebarFilterRaw),
            groupMode: groupMode,
            sortOrder: sortOrder,
            contextTokens: contextTokens,
            verificationFilter: verificationFilter,
            updatesOnly: updatesOnlyFilter,
            metadata: currentRowMetadata
        )
    }

    var body: some View {
        let projectionKey = currentProjectionKey
        // Keep the existing table and inspector mounted but disabled while
        // the worker prepares the replacement rows and their footer together.
        let projection = snapshot == nil ? .empty : visibleProjection?.value ?? .empty
        let refreshing = snapshot != nil && visibleProjection?.key != projectionKey
        let selectedModel = projection.contextModel(for: selection)

        VStack(spacing: 0) {
            searchBar
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if let version = appHost.setupScanVersion, isRouteActive {
                        SetupNextStepView(appHost: appHost, workflow: appHost.modelWorkflow, endpoint: appHost.endpoint,
                                          verification: appHost.verification, startVersion: version, navigate: onRouteSelection)
                    }
                    if let errors = library.scanResult?.rootErrors, !errors.isEmpty {
                        DisclosureGroup(errors.count == 1 ? "1 model folder could not be scanned" : "\(errors.count) model folders could not be scanned") {
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                                ForEach(errors, id: \.path) { error in
                                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                        Text(error.path).font(WorkbenchTypography.compactValue)
                                        Text(error.message).font(WorkbenchTypography.secondary)
                                    }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                Button("Review model folders in Settings") { onRouteSelection(.settings) }
                                    .buttonStyle(.borderless)
                            }.padding(.top, WorkbenchSpacing.xs)
                        }
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                        .padding(.horizontal, WorkbenchSpacing.pageInset)
                        .padding(.top, sourceSelection == nil ? WorkbenchSpacing.pageInset : 0)
                        .padding(.bottom, WorkbenchSpacing.xs)
                        .accessibilityIdentifier("library-root-errors")
                    }
                    if let revealError {
                        InlineMessage(kind: .warning, text: revealError,
                            action: (title: "Dismiss", perform: { self.revealError = nil }))
                            .padding([.horizontal, .top], WorkbenchSpacing.pageInset)
                            .accessibilityIdentifier("library-reveal-error")
                    }
                    if snapshot != nil, visibleProjection == nil {
                        ProgressView("Preparing Library…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        content(projection, selectedModel: selectedModel)
                            .refreshTimingSurface(appHost, version: refreshing ? nil : projectionKey.snapshotVersion)
                            .disabled(refreshing)
                            .overlay(alignment: .topTrailing) {
                                if refreshing { ProgressView().controlSize(.small).padding(WorkbenchSpacing.sm) }
                            }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showInspector && selection != nil && usesInspectorColumn {
                    Divider()
                    inspector(projection, selectedModel: selectedModel)
                        .disabled(refreshing)
                        .frame(width: inspectorIdealWidth).frame(maxHeight: .infinity)
                }
            }
        }
            .sheet(isPresented: Binding(get: { reclaim.libraryTrashPlan != nil && isRouteActive }, set: { if !$0 { reclaim.cancelLibraryTrash() } })) {
                if let plan = reclaim.libraryTrashPlan {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                        Text("Delete model?").font(WorkbenchTypography.title)
                        Text(URL(fileURLWithPath: plan.modelPath).lastPathComponent).font(WorkbenchTypography.emphasis)
                        Text(plan.includesCacheRepository
                             ? "This moves the entire cached repository, including all its downloaded revisions and blobs, to macOS Trash."
                             : "This moves the selected model to macOS Trash. You can put it back using Finder.")
                        Text(plan.snapshot.path).font(WorkbenchTypography.secondary).textSelection(.enabled)
                        Text("\(LibraryTablePresentation.byteCount(plan.snapshot.bytes)) on disk. Empty Trash in Finder to free the space.")
                            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                        HStack {
                            Button("Cancel") { reclaim.cancelLibraryTrash() }.keyboardShortcut(.cancelAction)
                            Spacer()
                            if reclaim.isApplying { ProgressView().controlSize(.small) }
                            Button("Move to Trash", role: .destructive) {
                                Task {
                                    await reclaim.confirmLibraryTrash()
                                    if let error = reclaim.libraryTrashError { trashError = error }
                                    else { library.requestRescan() }
                                }
                            }.buttonStyle(.workbenchPrimary)
                        }.disabled(reclaim.isApplying)
                    }.padding(WorkbenchSpacing.lg).frame(minWidth: 460, idealWidth: 480)
                        .interactiveDismissDisabled(reclaim.isApplying)
                }
            }
            .sheet(isPresented: Binding(get: { trashError != nil && isRouteActive }, set: { if !$0 { trashError = nil } })) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    Text("Model removal unavailable").font(WorkbenchTypography.title)
                    Text("The model could not be moved to Trash. Check whether it is in use, then try again.")
                    DisclosureGroup("Details") {
                        ScrollView { Text(trashError ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(minHeight: 100, maxHeight: 240)
                    }
                    HStack {
                        Button("Open Serving") {
                            trashError = nil
                            appHost.handoffs.send(ServingFocusRequest(showDoctor: true), as: .openServing)
                            onRouteSelection(.run)
                        }
                        Spacer()
                        Button("Done") { trashError = nil }.keyboardShortcut(.cancelAction)
                    }
                }.padding(WorkbenchSpacing.lg).frame(minWidth: 460, idealWidth: 500)
            }
            .sheet(isPresented: inspectorSheetBinding) {
                let size = LibraryInspectorPresentation.sheetSize(in: viewport)
                VStack(spacing: 0) {
                    HStack {
                        Text("Model details").font(WorkbenchTypography.cardTitle)
                        Spacer()
                        Button("Done") { showInspector = false }
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(WorkbenchSpacing.md)
                    Divider()
                    inspector(projection, selectedModel: selectedModel)
                    .disabled(refreshing)
                }
                .frame(minWidth: min(460, size.width), idealWidth: size.width, minHeight: min(460, size.height), idealHeight: size.height)
            }
            .sheet(isPresented: $showRecentTasks) {
                LibraryRecentTasks(appHost: appHost, model: selectedModel)
            }
            .sheet(isPresented: $showBatchVerifySheet) {
                batchVerifySheet
            }
            .sheet(isPresented: Binding(get: { pendingRoleReview != nil && isRouteActive }, set: {
                if !$0 && !roleReviewBusy {
                    pendingRoleReview = nil
                    roleReviewMemoryHold = nil
                }
            })) {
                if let pendingRoleReview {
                    roleAssignmentSheet(pendingRoleReview)
                }
            }
            .onChange(of: sortOrder) { _, nextOrder in
                let resolved = LibrarySortColumn.resolve(from: nextOrder)
                if sortColumnRaw != resolved.column.rawValue { sortColumnRaw = resolved.column.rawValue }
                if sortAscending != resolved.ascending { sortAscending = resolved.ascending }
            }
            .onChange(of: columnCustomization) { _, updated in
                guard !isSyncingColumns else { return }
                var next = Set<LibraryColumnID>([.model, .fits])
                for column in LibraryColumnID.allCases where !column.isRequired {
                    let vis = updated[visibility: column.rawValue]
                    if vis == .visible || (vis == .automatic && LibraryColumnID.defaultVisible.contains(column)) {
                        next.insert(column)
                    }
                }
                let serialized = LibraryColumnID.serialize(next)
                if serialized != visibleColumnsRaw { visibleColumnsRaw = serialized }
            }
            .onChange(of: usesInspectorColumn) { _, isWide in
                showInspector = isWide && showDetails
            }
            .onChange(of: isRouteActive) { _, isActive in
                if !isActive {
                    searchFocused = false
                    if !usesInspectorColumn { showInspector = false }
                }
            }
            .onReceive(appHost.resources.$contextTokens.removeDuplicates()) { contextTokens = $0 }
            .onReceive(appHost.servingInventory.$snapshot.map(Self.servingPaths(in:)).removeDuplicates()) { servingModelPaths = $0 }
            .task(id: isRouteActive ? projectionKey : nil) {
                guard isRouteActive, let snapshot, visibleProjection?.key != projectionKey else { return }
                library.refreshTiming?.mark(.projecting)
                guard let projected = await viewCache.worker.projection(for: projectionKey, snapshot: snapshot),
                      !Task.isCancelled, projectionKey == currentProjectionKey else { return }
                publish(projected, for: projectionKey)
            }
            .onAppear {
                let col = LibrarySortColumn(rawValue: sortColumnRaw) ?? .name
                let savedOrder = col.comparators(ascending: sortAscending)
                if sortOrder != savedOrder { sortOrder = savedOrder }
                syncColumnCustomizationFromVisibleColumns()
                showInspector = usesInspectorColumn && showDetails
                library.loadIfNeeded()
                if !refreshing, visibleProjection != nil { syncSelection(in: projection.visiblePaths) }
            }
            .onChange(of: selection) { _, newValue in
                if let path = LibraryTablePresentation.modelPath(forSelection: newValue) {
                    appHost.selectedModelPath = path
                }
            }
            .onChange(of: appHost.selectedModelPath) { _, path in
                // Follow explicit model changes without dropping the Library query.
                if let path, projection.contains(path: path), selection != path {
                    selection = path
                }
            }
            .onChange(of: revealRequest, initial: true) { _, request in
                guard let request else { return }
                handledRevealID = request.id
                defer {
                    if appHost.handoffs[.revealModel] == request { appHost.handoffs.finish(request, as: .revealModel) }
                }
                guard let path = request.resolvedPath(in: snapshot) else {
                    showInspector = false
                    revealError = "The requested model is not in the current Library scan. Scan again, then retry the action."
                    return
                }
                revealError = nil
                search = ""
                readinessFilter = nil
                quantizationFilter = nil
                sidebarFilterRaw = ""
                verificationFilter = .all
                updatesOnlyFilter = false
                selection = path
                appHost.selectedModelPath = path
                showInspector = true
                if usesInspectorColumn { showDetails = true }
            }
    }

    @ViewBuilder
    private func content(_ projection: LibraryBrowseProjection, selectedModel: LibraryModel?) -> some View {
        let updateCount = (snapshot?.models ?? []).filter { currentRowMetadata.update(for: $0).sortKey == 0 }.count
        if let snapshot {
            VStack(spacing: 0) {
                Divider()
                ErrorBanner(text: appHost.lastError)
                    .padding([.horizontal, .top], WorkbenchSpacing.sm)
                if let issue = verification.persistenceError {
                    InlineMessage(kind: .warning, text: issue)
                        .padding([.horizontal, .top], WorkbenchSpacing.sm)
                }
                if let activePath = verification.activeModelPath {
                    let activeName = snapshot.models.first { HFRepoID.matches($0.item.path, activePath) }?.displayName
                        ?? URL(fileURLWithPath: activePath).lastPathComponent
                    HStack(spacing: WorkbenchSpacing.sm) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.hairline) {
                            Text("Verifying \(activeName)" + (verification.queuedModelPaths.isEmpty ? "" : " (1/\(verification.queuedModelPaths.count + 1))"))
                                .font(WorkbenchTypography.emphasis)
                            if let msg = verification.progressMessage {
                                Text(msg).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                            }
                        }
                        Spacer()
                        Button("Cancel") { verification.cancelVerification() }
                            .controlSize(.small)
                    }
                    .padding(.horizontal, WorkbenchSpacing.pageInset)
                    .padding(.vertical, WorkbenchSpacing.xs)
                    .background(WorkbenchColor.accent.opacity(WorkbenchTint.wash))
                } else if let verifyError = verification.lastError {
                    let failedName = verification.lastErrorModelPath.flatMap { errPath in
                        snapshot.models.first { HFRepoID.matches($0.item.path, errPath) }?.displayName
                            ?? URL(fileURLWithPath: errPath).lastPathComponent
                    }
                    let openServingAction: (title: String, perform: () -> Void)? = (
                        verifyError.localizedCaseInsensitiveContains("serving")
                            || verifyError.localizedCaseInsensitiveContains("duplicate")
                            || verifyError.localizedCaseInsensitiveContains("port")
                    ) ? (title: "Open Serving", perform: { onRouteSelection(.run) }) : nil
                    InlineMessage(
                        kind: .error,
                        text: (failedName.map { "\($0): " } ?? "") + verifyError,
                        action: openServingAction,
                        onDismiss: { verification.dismissError() }
                    )
                    .padding([.horizontal, .top], WorkbenchSpacing.sm)
                }
                if let roleError = roleAssignError {
                    InlineMessage(
                        kind: .error,
                        text: roleError,
                        action: (title: "Open Serving", perform: { onRouteSelection(.run) }),
                        onDismiss: { roleAssignError = nil }
                    )
                    .padding([.horizontal, .top], WorkbenchSpacing.sm)
                }
                if let issue = watch.upstreamIssue {
                    InlineMessage(kind: .warning, text: issue)
                        .padding([.horizontal, .top], WorkbenchSpacing.sm)
                }
                if updateCount > 0 {
                    HStack(spacing: WorkbenchSpacing.sm) {
                        Label("\(updateCount) model\(updateCount == 1 ? "" : "s") \(updateCount == 1 ? "has" : "have") a newer release on Hugging Face.", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.warning)
                        Spacer()
                        Toggle("Show updates only", isOn: $updatesOnlyFilter)
                            .toggleStyle(.checkbox)
                            .font(WorkbenchTypography.secondary)
                        Button("Check again") { Task { await watch.checkNow() } }
                            .controlSize(.small)
                            .disabled(watch.isChecking)
                    }
                    .padding(.horizontal, WorkbenchSpacing.pageInset)
                    .padding(.vertical, WorkbenchSpacing.xs)
                    .background(WorkbenchColor.warning.opacity(WorkbenchTint.wash))
                }
                if let note = reclaim.libraryTrashNote {
                    Text(note).font(WorkbenchTypography.secondary).textSelection(.enabled)
                        .padding(.horizontal, WorkbenchSpacing.sm)
                }
                activeFilterChips
                if projection.rows.isEmpty {
                    LibraryEmptyView(
                        presentation: LibraryEmptyPresentation(
                            modelCount: projection.summary?.models ?? snapshot.models.count,
                            search: search,
                            readiness: readinessFilter,
                            quantization: quantizationFilter,
                            hasOtherFilters: verificationFilter != .all || updatesOnlyFilter || !sidebarFilterRaw.isEmpty
                        ),
                        intake: appHost.intake,
                        isScanning: library.isScanning,
                        onSettings: { onRouteSelection(.settings) },
                        onRescan: { library.requestRescan() },
                        onClearSearch: { search = "" },
                        onClearFilters: {
                            readinessFilter = nil
                            quantizationFilter = nil
                            verificationFilter = .all
                            updatesOnlyFilter = false
                            sidebarFilterRaw = ""
                        }
                    )
                } else {
                    if viewAsTable {
                        table(projection, selectedModel: selectedModel)
                    } else {
                        modelList(projection, selectedModel: selectedModel)
                    }
                }
                Divider()
                if let summary = projection.summary { footer(summary) }
            }
        } else if loadState == .scanning {
            ProgressView("Scanning local library…")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        } else if case .failed(let error) = loadState {
            ContentUnavailableView {
                Label("Library scan failed", systemImage: "exclamationmark.triangle")
            } description: {
                FailureNotice(error: error, details: .whenDifferent)
            } actions: {
                Button("Retry scan") { library.requestRescan() }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(library.isScanning)
                Button("Open Settings") { onRouteSelection(.settings) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("No local library snapshot yet", systemImage: "books.vertical")
            } description: {
                Text("Run a local scan to populate the native Library inventory.")
            } actions: {
                Button("Scan library") { library.requestRescan() }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(library.isScanning)
                Button("Open Settings") { onRouteSelection(.settings) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Search and add

    /// Filters the table, or takes a pasted Hugging Face link to intake.
    private var searchBar: some View {
        HStack(spacing: WorkbenchSpacing.md) {
            LibrarySearchLayout {
                sourcePicker
                searchControls
            }
            Divider().frame(height: 18)
            libraryActions.fixedSize()
        }
        .padding(.horizontal, WorkbenchSpacing.pageInset)
        .padding(.vertical, WorkbenchSpacing.sm)
        .background {
            if isRouteActive {
                Button("") { searchFocused = true }
                    .keyboardShortcut("f", modifiers: .command)
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var sourcePicker: some View {
        if let sourceSelection {
            LibrarySourcePicker(selection: sourceSelection, hosts: appHost.modelHosts, embedded: true)
        }
    }

    private var searchControls: some View {
        HStack(spacing: WorkbenchSpacing.xs) {
            TextField("Search or paste a link", text: Binding(get: { search }, set: { value in
#if DEBUG
                if !value.isEmpty, value != search { VisibleTiming.begin("search") }
#endif
                search = value
                let key = projectionKey(for: value)
                if isRouteActive, snapshot != nil, visibleProjection?.key != key,
                   let cached = viewCache.recent.result(for: key) {
                    publish(cached, for: key)
                }
            }))
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit { if searchIsLink { addModel() } }
                .accessibilityLabel("Search by name, type or category, or paste a Hugging Face link")
                .help("Search by name, type or category, or paste a Hugging Face link")
                .accessibilityIdentifier("library-search")
            Button { addModel() } label: { Label("Add", systemImage: "plus") }
                .help(searchIsLink ? "Add this Hugging Face model" : "Add a model from Hugging Face")
                .accessibilityIdentifier("library-add")
        }
    }

    private func addModel() {
        appHost.intake.open(with: searchIsLink ? search : nil)
        openWindow(id: IntakeWindow.id)
        if searchIsLink { search = "" }
    }

    // MARK: - Table

    private func modelList(_ projection: LibraryBrowseProjection, selectedModel: LibraryModel?) -> some View {
        let selected = Binding<String?>(get: { selection }, set: {
            selection = $0
            if !usesInspectorColumn { showInspector = $0 != nil }
        })
        let firstID = projection.rows.first?.id
        return Table(of: LibraryRow.self, selection: selected) {
            TableColumn("Model") { row in
                modelLine(row, firstID: firstID)
            }
        } rows: {
            if projection.hasDisclosureRows {
                tableRows(projection.rows)
            } else {
                // Flat inventories need no disclosure sizing or child updates.
                ForEach(projection.rows) { TableRow($0) }
            }
        }
        .tableColumnHeaders(.hidden)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: LibraryRow.ID.self) { ids in
            if let model = projection.contextModel(for: ids.first) {
                contextMenuItems(for: ModelActions(appHost: appHost, model: model, onRouteSelection: onRouteSelection))
            } else if let family = projection.family(for: ids.first) {
                familyContextMenuItems(for: family)
            }
        } primaryAction: { ids in
            if projection.contextModel(for: ids.first) != nil {
                showInspector = true
                if usesInspectorColumn { showDetails = true }
            }
        }
        .onPasteCommand(of: [.plainText, .url]) { _ in pasteIntake() }
        .copyable(selectedModel.map { [$0.item.path] } ?? [])
        .onKeyPress(.return) {
            guard projection.contextModel(for: selection) != nil else { return .ignored }
            showInspector = true
            if usesInspectorColumn { showDetails = true }
            return .handled
        }
    }

    private func modelLine(_ row: LibraryRow, firstID: String?) -> some View {
        HStack {
            LibraryNameCell(row: row, isSelected: selection == row.id, plain: groupMode == .list)
                .timingSurface("search", target: row.id == firstID ? row.id : nil)
            Spacer(minLength: WorkbenchSpacing.xs)
            if row.isLeaf {
                LibraryTypeCell(row: row)
                LibraryReadinessCell(row: row, verification: appHost.verification, isServing: isServing(row))
            }
        }
        .tag(row.id)
    }

    private func inlineStatus(_ row: LibraryRow) -> LibraryRowStatus? {
        guard let model = row.model else { return nil }
        return LibraryRowStatus.resolve(
            readiness: model.readiness,
            verification: appHost.verification.status(for: model.item.path, signature: model.item.signature),
            isServing: isServing(row)
        )
    }

    private func table(_ projection: LibraryBrowseProjection, selectedModel: LibraryModel?) -> some View {
        let isList = groupMode == .list
        return Table(of: LibraryRow.self, selection: Binding(get: { selection }, set: {
            selection = $0
            if !usesInspectorColumn { showInspector = $0 != nil }
        }), sortOrder: $sortOrder, columnCustomization: $columnCustomization) {
            TableColumn("Name", value: \.name) { row in
                LibraryNameCell(row: row, isSelected: selection == row.id, inlineStatus: tier.showsStatus ? nil : inlineStatus(row), plain: isList)
                    .timingSurface("search", target: row.id == projection.rows.first?.id ? row.id : nil)
            }
            .width(min: WorkbenchSize.Library.modelMinimum, ideal: WorkbenchSize.Library.modelIdeal)
            .customizationID(LibraryColumnID.model.rawValue)
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Type", value: \.kindTitle) { row in
                LibraryTypeCell(row: row, experimental: row.model.map {
                    ModelInferencePresentation.options(for: $0, chip: appHost.hardwareProfile.chip).filter(\.experimental)
                } ?? [])
            }
            .width(min: WorkbenchSize.Library.typeMinimum, ideal: WorkbenchSize.Library.typeIdeal, max: WorkbenchSize.Library.typeMaximum)
            .customizationID(LibraryColumnID.type.rawValue)

            TableColumn("Size", value: \.bytes) { row in
                LibrarySizeCell(row: row)
            }
            .width(min: WorkbenchSize.Library.sizeMinimum, ideal: WorkbenchSize.Library.sizeIdeal, max: WorkbenchSize.Library.sizeMaximum)
            .customizationID(LibraryColumnID.size.rawValue)

            TableColumn("Fits", value: \.fitSortKey) { row in
                LibraryFitCell(
                    row: row,
                    resources: appHost.resources,
                    reserveGB: appHost.config.fitReserveGB,
                    hardware: appHost.hardwareProfile,
                    showsGauge: tier.showsGauge,
                    gaugeOnly: false
                )
            }
            .width(min: WorkbenchSize.Library.fitsMinimum, ideal: WorkbenchSize.Library.fitsIdeal, max: WorkbenchSize.Library.fitsMaximum)
            .customizationID(LibraryColumnID.fits.rawValue)
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Status", value: \.verificationSortKey) { row in
                LibraryReadinessCell(row: row, verification: verification, isServing: isServing(row))
            }
            .width(min: WorkbenchSize.Library.statusMinimum, ideal: WorkbenchSize.Library.statusIdeal, max: WorkbenchSize.Library.statusMaximum)
            .customizationID(LibraryColumnID.verified.rawValue)

            TableColumn("Role", value: \.assignedRoleSortKey) { row in
                LibraryRoleCell(row: row)
            }
            .width(min: WorkbenchSize.Library.roleMinimum, ideal: WorkbenchSize.Library.roleIdeal, max: WorkbenchSize.Library.roleMaximum)
            .customizationID(LibraryColumnID.role.rawValue)

            TableColumn("Update", value: \.updateSortKey) { row in
                LibraryUpdateCell(row: row, hasCheckedUpstream: watch.lastUpstreamSuccessAt != nil) { repo, alertID, preferredPath in
                    Task { await appHost.modelUpdates.begin(repo: repo, alertID: alertID, preferredPath: preferredPath) }
                }
            }
            .width(min: WorkbenchSize.Library.updateMinimum, ideal: WorkbenchSize.Library.updateIdeal, max: WorkbenchSize.Library.updateMaximum)
            .customizationID(LibraryColumnID.update.rawValue)

            TableColumn("Quant", value: \.quantization) { row in
                LibraryQuantCell(row: row)
            }
            .width(min: WorkbenchSize.Library.quantMinimum, ideal: WorkbenchSize.Library.quantIdeal, max: WorkbenchSize.Library.quantMaximum)
            .customizationID(LibraryColumnID.quant.rawValue)
            .defaultVisibility(.hidden)

            TableColumn("Source", value: \.sourceTitle) { row in
                LibrarySourceCell(row: row)
            }
            .width(min: WorkbenchSize.Library.sourceMinimum, ideal: WorkbenchSize.Library.sourceIdeal, max: WorkbenchSize.Library.sourceMaximum)
            .customizationID(LibraryColumnID.source.rawValue)
            .defaultVisibility(.hidden)

            TableColumn("Modified", value: \.modifiedSortKey) { row in
                LibraryModifiedCell(row: row)
            }
            .width(min: WorkbenchSize.Library.modifiedMinimum, ideal: WorkbenchSize.Library.modifiedIdeal, max: WorkbenchSize.Library.modifiedMaximum)
            .customizationID(LibraryColumnID.modified.rawValue)
            .defaultVisibility(.hidden)
        } rows: {
            tableRows(projection.rows)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .accessibilityIdentifier("library-table")
        .scrollContentBackground(.hidden)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            tier = LibraryColumnTier.resolve(width: width, previous: tier)
        }
        .onChange(of: tier, initial: true) { _, newTier in
            applyTier(newTier)
        }
        .contextMenu(forSelectionType: LibraryRow.ID.self) { ids in
            if let model = projection.contextModel(for: ids.first) {
                contextMenuItems(for: ModelActions(appHost: appHost, model: model, onRouteSelection: onRouteSelection))
            } else if let family = projection.family(for: ids.first) {
                familyContextMenuItems(for: family)
            }
        } primaryAction: { ids in
            if projection.contextModel(for: ids.first) != nil {
                showInspector = true
                if usesInspectorColumn { showDetails = true }
            }
        }
        .onPasteCommand(of: [.plainText, .url]) { _ in pasteIntake() }
        .copyable(selectedModel.map { [$0.item.path] } ?? [])
        .onKeyPress(.return) {
            guard projection.contextModel(for: selection) != nil else { return .ignored }
            showInspector = true
            if usesInspectorColumn { showDetails = true }
            return .handled
        }
    }

    /// Syncs persisted user column visibility without letting narrow viewport tiers clobber chosen columns.
    private func syncColumnCustomizationFromVisibleColumns() {
        performProgrammaticColumnSync {
            let chosen = visibleColumns
            for column in LibraryColumnID.allCases where !column.isRequired {
                columnCustomization[visibility: column.rawValue] = chosen.contains(column) ? .visible : .hidden
            }
        }
    }

    private func applyTier(_ tier: LibraryColumnTier) {
        performProgrammaticColumnSync {
            let chosen = visibleColumns
            columnCustomization[visibility: LibraryColumnID.size.rawValue] = (chosen.contains(.size) && tier.showsSize) ? .visible : .hidden
            columnCustomization[visibility: LibraryColumnID.verified.rawValue] = (chosen.contains(.verified) && tier.showsStatus) ? .visible : .hidden
        }
    }

    private func performProgrammaticColumnSync(_ updates: () -> Void) {
        columnSyncGeneration &+= 1
        let generation = columnSyncGeneration
        isSyncingColumns = true
        updates()
        // SwiftUI fires onChange(of: columnCustomization) asynchronously on the next tick.
        DispatchQueue.main.async {
            if columnSyncGeneration == generation {
                isSyncingColumns = false
            }
        }
    }

    @TableRowBuilder<LibraryRow>
    private func tableRows(_ rows: [LibraryRow]) -> some TableRowContent<LibraryRow> {
        ForEach(rows) { row in
            if let children = row.children {
                DisclosureTableRow(row) { nestedRows(children) }
            } else {
                TableRow(row)
            }
        }
    }

    @TableRowBuilder<LibraryRow>
    private func nestedRows(_ rows: [LibraryRow]) -> some TableRowContent<LibraryRow> {
        ForEach(rows) { row in
            if let children = row.children {
                DisclosureTableRow(row) { leafRows(children) }
            } else {
                TableRow(row)
            }
        }
    }

    @TableRowBuilder<LibraryRow>
    private func leafRows(_ rows: [LibraryRow]) -> some TableRowContent<LibraryRow> {
        ForEach(rows) { row in
            if let children = row.children {
                DisclosureTableRow(row) { ForEach(children) { TableRow($0) } }
            } else {
                TableRow(row)
            }
        }
    }

    private func pasteIntake() {
        let text = NSPasteboard.general.string(forType: .string)
        guard IntakeCoordinator.looksLikeHFLink(text) else { return }
        appHost.intake.open(with: text)
        openWindow(id: IntakeWindow.id)
    }

    @ViewBuilder
    private func familyContextMenuItems(for family: LibraryRow) -> some View {
        let targets = family.fitModels.filter { model in
            guard model.readiness == .ready, VerificationCoordinator.supportsVerification(for: model.item.task?.type) else { return false }
            let status = verification.status(for: model.item.path, signature: model.item.signature)
            switch status {
            case .unverified, .stale: return true
            default: return false
            }
        }
        if !targets.isEmpty {
            Button("Verify unverified in \(family.name) (\(targets.count))") {
                verification.verifyBatch(targets.map { (path: $0.item.path, signature: $0.item.signature) })
            }
        }
    }

    @ViewBuilder
    private func contextMenuItems(for actions: ModelActions) -> some View {
        if actions.canUse { Button("Use") { actions.use() } }
        if actions.canServe, actions.model.readiness == .ready {
            Button("Serve…") { actions.run() }
        }
        if actions.model.readiness == .ready {
            if !VerificationCoordinator.supportsVerification(for: actions.model.item.task?.type) {
                Button("Verify (Not supported)") {}
                    .disabled(true)
            } else {
                let status = verification.status(for: actions.model.item.path, signature: actions.model.item.signature)
                if case .inProgress = status {
                    Button("Cancel verification") { verification.cancelVerification() }
                } else if verification.isQueued(actions.model.item.path) {
                    Button("Remove from verify queue") { verification.removeFromQueue(modelPath: actions.model.item.path) }
                } else {
                    let title = {
                        if case .verified = status { return "Re-verify" }
                        return verification.activeModelPath == nil ? "Verify" : "Queue verification"
                    }()
                    Button(title) {
                        verification.enqueue(modelPath: actions.model.item.path, signature: actions.model.item.signature)
                    }
                }
            }
        }
        let compatibleRoles = Self.compatibleRoles(for: actions.model)
        if !compatibleRoles.isEmpty {
            let currentSlot = endpoint.fleet.slots.first { ServedModelsSelection.matches($0, model: actions.model) }
            Menu("Assign to role") {
                ForEach(compatibleRoles) { role in
                    let isAssignedHere = currentSlot?.role == role
                    let holder = endpoint.fleet.slot(for: role)
                    let holderName = holder.flatMap { slot in
                        isAssignedHere || slot.id == currentSlot?.id ? nil :
                            (snapshot?.models.first { ServedModelsSelection.matches(slot, model: $0) }?.displayName
                                ?? URL(fileURLWithPath: slot.modelPath).lastPathComponent)
                    }
                    Button {
                        assignModel(actions.model, to: role)
                    } label: {
                        let label = holderName.map { "\(role.title) (Replaces \($0))" } ?? role.title
                        if isAssignedHere {
                            Label(label, systemImage: "checkmark")
                        } else {
                            Text(label)
                        }
                    }
                }
                if let currentSlot, let activeRole = currentSlot.role {
                    Divider()
                    Button("Remove role (\(activeRole.title))") {
                        removeRole(from: currentSlot)
                    }
                }
            }
            .disabled(endpoint.isChanging)
        }
        if !actions.linkedServices.isEmpty {
            Button("Manage serving") { actions.manageServing() }
        }
        if actions.linkedServices.count == 1, let service = actions.linkedServices.first, service.canUnload {
            Button("Unload model…") {
                actions.manageServing(service: service)
                Task { await appHost.servingInventory.prepare(.unload, service: service) }
            }
        }
        if ModelRuntimeRecoveryRequest(model: actions.model) != nil {
            Button("Repair runtime…") { actions.repairRuntime() }
        }
        if actions.canPrepare {
            Button(actions.prepareTitle) { actions.prepare() }
        }
        if actions.canCompare {
            Button("Select for Compare") { actions.compare() }
        }
        let meta = currentRowMetadata.update(for: actions.model)
        if let repo = meta.repo ?? HFCacheFindingInspector.ownedRepo(for: actions.model, managedInstalls: appHost.managedModelRecords) {
            Button(meta.sortKey == 0 ? "Review update…" : "Check for newer release…") {
                Task { await appHost.modelUpdates.begin(repo: repo, alertID: meta.alertID, preferredPath: actions.model.item.path) }
            }
        }
        Divider()
        Button("Copy Path") { actions.copyPath() }
        Button("Reveal in Finder") { actions.revealInFinder() }
        Button("Move to Trash…", role: .destructive) {
            Task {
                await reclaim.previewLibraryTrash(actions.model.item.path)
                if let error = reclaim.libraryTrashError { trashError = error }
            }
        }.disabled(reclaim.isApplying)
    }

    private func assignModel(_ model: LibraryModel, to role: ServingRole) {
        roleAssignError = nil
        let reserved = endpoint.fleet.frontDoor.map { Set([$0.port]) } ?? []
        let liveServers = appHost.servingInventory.snapshot.liveServers
        guard let plan = Self.planRoleAssignment(
            model: model,
            role: role,
            slots: endpoint.fleet.slots,
            liveServers: liveServers,
            reservedPorts: reserved
        ) else {
            roleAssignError = "No free ports remain in 1024–65535. Stop an unused endpoint first."
            return
        }
        switch plan {
        case .alreadyAssigned:
            return
        case .updateSlot(let slotID, let clearRoleFromSlotID):
            Task {
                if let clearID = clearRoleFromSlotID,
                   let occupied = endpoint.fleet.slots.first(where: { $0.id == clearID }) {
                    await endpoint.updateSlot(id: occupied.id, modelPath: occupied.modelPath, port: occupied.port, role: nil)
                    if let error = endpoint.lastError {
                        roleAssignError = error
                        return
                    }
                }
                guard let existing = endpoint.fleet.slots.first(where: { $0.id == slotID }) else { return }
                await endpoint.updateSlot(id: existing.id, modelPath: existing.modelPath, port: existing.port, role: role)
                if let error = endpoint.lastError { roleAssignError = error }
            }
        case .reviewSwap(let slot):
            roleReviewAllowUnverified = false
            roleReviewMemoryHold = nil
            pendingRoleReview = EndpointChanges(appHost: appHost).reviewSwap(slot: slot, to: model)
        case .reviewAdd(let port):
            roleReviewAllowUnverified = false
            roleReviewMemoryHold = nil
            switch EndpointChanges(appHost: appHost).reviewAdd(
                model: model, portText: "", suggestedPort: port, role: role,
                loadOnRequest: true, keepLoaded: false, requireKey: true
            ) {
            case .noModel, .chooseRole:
                return
            case .portRejected(let message):
                roleAssignError = message
            case .review(let review):
                pendingRoleReview = review
            }
        }
    }

    private func removeRole(from slot: EndpointSlot) {
        roleAssignError = nil
        Task {
            await endpoint.updateSlot(id: slot.id, modelPath: slot.modelPath, port: slot.port, role: nil)
            if let error = endpoint.lastError { roleAssignError = error }
        }
    }

    private func roleAssignmentSheet(_ review: EndpointChangeReview) -> some View {
        let modelName = review.swapTo?.displayName ?? review.model?.displayName ?? "Model"
        let roleName = review.role?.title ?? "Role"
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text(review.swapTo != nil ? "Assign \(roleName) to \(modelName)?" : "Serve \(modelName) for \(roleName)?")
                .font(WorkbenchTypography.cardTitle)
            Text(review.swapTo != nil
                ? "Replaces \(review.slot.map { URL(fileURLWithPath: $0.modelPath).lastPathComponent } ?? "the current model") on 127.0.0.1:\(review.port) with \(modelName)."
                : "Starts a load-on-request endpoint on 127.0.0.1:\(review.port) assigned to \(roleName).")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            if review.unverified {
                InlineMessage(kind: .warning, text: "This model has not passed verification yet.")
                Toggle("Allow assigning this unverified model", isOn: $roleReviewAllowUnverified)
                    .toggleStyle(.checkbox)
                    .disabled(roleReviewBusy)
            }
            if let memoryWarning = review.memoryWarning {
                InlineMessage(kind: .warning, text: memoryWarning)
            }
            if let hold = roleReviewMemoryHold {
                InlineMessage(kind: .warning, text: "Fleet memory: \(hold). Start anyway?")
            }
            HStack {
                Button("Cancel") {
                    pendingRoleReview = nil
                    roleReviewMemoryHold = nil
                }
                .keyboardShortcut(.cancelAction)
                .disabled(roleReviewBusy)
                Spacer()
                if roleReviewBusy {
                    ProgressView().controlSize(.small)
                }
                Button(roleReviewMemoryHold != nil ? "Start anyway" : (review.swapTo != nil ? "Assign & replace" : "Assign & start")) {
                    Task {
                        roleReviewBusy = true
                        defer { roleReviewBusy = false }
                        let result = await EndpointChanges(appHost: appHost).confirm(review, overrideMemory: roleReviewMemoryHold != nil)
                        switch result {
                        case .completed:
                            pendingRoleReview = nil
                            roleReviewMemoryHold = nil
                        case .memoryHold(let summary):
                            roleReviewMemoryHold = summary
                        case .refused(let message):
                            roleAssignError = message
                            pendingRoleReview = nil
                            roleReviewMemoryHold = nil
                        }
                    }
                }
                .buttonStyle(.workbenchPrimary)
                .disabled(roleReviewBusy || (review.unverified && !roleReviewAllowUnverified))
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 440, idealWidth: 480)
        .interactiveDismissDisabled(roleReviewBusy)
    }

    @ViewBuilder
    private var activeFilterChips: some View {
        let hasChips = readinessFilter != nil || quantizationFilter != nil || verificationFilter != .all || updatesOnlyFilter || !sidebarFilterRaw.isEmpty
        if hasChips {
            ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xs) {
                if !sidebarFilterRaw.isEmpty {
                    filterChip("Group: \(sidebarFilterRaw)") { sidebarFilterRaw = "" }
                }
                if let readinessFilter {
                    filterChip("Readiness: \(readinessFilter.title)") { self.readinessFilter = nil }
                }
                if verificationFilter != .all {
                    filterChip("Verification: \(verificationFilter.title)") { verificationFilter = .all }
                }
                if updatesOnlyFilter {
                    filterChip("Updates available") { updatesOnlyFilter = false }
                }
                if let quantizationFilter {
                    filterChip("Quant: \(quantizationFilter)") { self.quantizationFilter = nil }
                }
                Button("Clear filters") {
                    readinessFilter = nil
                    quantizationFilter = nil
                    verificationFilter = .all
                    updatesOnlyFilter = false
                    sidebarFilterRaw = ""
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .font(WorkbenchTypography.metadata)
            }
            .padding(.horizontal, WorkbenchSpacing.pageInset)
            .padding(.vertical, WorkbenchSpacing.xs)
        }
    }

    private func filterChip(_ title: String, clear: @escaping () -> Void) -> some View {
        Button(action: clear) {
            HStack(spacing: WorkbenchSpacing.xxs) {
                Text(title)
                Image(systemName: "xmark")
            }
            .font(WorkbenchTypography.metadata)
            .foregroundStyle(WorkbenchColor.ink)
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxxs)
            .background(WorkbenchColor.well, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Remove filter")
    }

    // MARK: - Inspector

    @ViewBuilder
    private func inspector(_ projection: LibraryBrowseProjection, selectedModel: LibraryModel?) -> some View {
        if let selectedModel {
            VStack(spacing: 0) {
                LibraryServingLinks(model: selectedModel, inventory: appHost.servingInventory) {
                    ModelActions(appHost: appHost, model: selectedModel, onRouteSelection: onRouteSelection).manageServing()
                }
                ModelDetailsView(
                    appHost: appHost,
                    model: selectedModel,
                    prominentTitle: usesInspectorColumn,
                    snapshotModels: snapshot?.models ?? [],
                    onTrash: {
                        Task {
                            await reclaim.previewLibraryTrash(selectedModel.item.path)
                            if let error = reclaim.libraryTrashError { trashError = error }
                        }
                    },
                    onAssignRole: { role in assignModel(selectedModel, to: role) },
                    onRemoveRole: { slot in removeRole(from: slot) },
                    onRouteSelection: onRouteSelection
                )
            }
            .accessibilityIdentifier("library-model-inspector")
        } else if let family = projection.family(for: selection) {
            ContentUnavailableView(family.name, systemImage: "square.stack.3d.up", description: Text("\(family.detail) · \(LibraryTablePresentation.byteCount(family.bytes)). Select a variant to inspect it."))
        } else {
            ContentUnavailableView("No model selected", systemImage: "square.and.pencil", description: Text("Choose a row to inspect its evidence and open it in Convert, Compare, or Serving."))
        }
    }

    // Keep local controls mounted beside the query. Switching between Library
    // and Serving no longer inserts and removes window toolbar items.
    private var libraryActions: some View {
        let readyUnverified = (snapshot?.models ?? []).filter {
            $0.readiness == .ready
                && VerificationCoordinator.supportsVerification(for: $0.item.task?.type)
                && verification.status(for: $0.item.path, signature: $0.item.signature) == .unverified
        }
        let readyStale = (snapshot?.models ?? []).filter {
            guard $0.readiness == .ready, VerificationCoordinator.supportsVerification(for: $0.item.task?.type) else { return false }
            if case .stale = verification.status(for: $0.item.path, signature: $0.item.signature) { return true }
            return false
        }
        let verifyBatchCount = readyUnverified.count + readyStale.count
        let selectedModel = visibleProjection?.value.contextModel(for: selection)

        return HStack(spacing: WorkbenchSpacing.md) {
            if library.isScanning { ProgressView().controlSize(.small) }
            if verification.activeModelPath != nil {
                Button {
                    verification.cancelVerification()
                } label: {
                    HStack(spacing: WorkbenchSpacing.xxs) {
                        ProgressView().controlSize(.mini)
                        Text(verification.queuedModelPaths.isEmpty ? "Verifying… Cancel" : "Verifying (1/\(verification.queuedModelPaths.count + 1))… Cancel")
                            .font(WorkbenchTypography.metadata)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Cancel active and queued verifications")
                .accessibilityIdentifier("library-verify-cancel")
            } else {
                Menu {
                    if let selectedModel, selectedModel.readiness == .ready {
                        if VerificationCoordinator.supportsVerification(for: selectedModel.item.task?.type) {
                            Button("Verify selected (\(selectedModel.displayName))") {
                                verification.enqueue(modelPath: selectedModel.item.path, signature: selectedModel.item.signature)
                            }
                        } else {
                            Button("Verify selected (\(selectedModel.displayName) — not supported)") {}
                                .disabled(true)
                        }
                    }
                    Button("Verify unverified models… (\(verifyBatchCount))") {
                        batchVerifySelection = Set((readyUnverified + readyStale).map(\.item.path))
                        showBatchVerifySheet = true
                    }
                    .disabled(verifyBatchCount == 0)
                } label: {
                    Label("Verify", systemImage: "checkmark.seal")
                }
                .menuStyle(.borderlessButton)
                .help(verifyBatchCount > 0 ? "Verify selected or \(verifyBatchCount) unchecked model(s)" : "Verify models")
                .accessibilityIdentifier("library-verify-menu")
            }
            Button {
                Task { await watch.checkNow() }
            } label: {
                if watch.isChecking {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Check updates", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .disabled(watch.isChecking)
            .help("Check Hugging Face for newer releases of your Library models")
            .accessibilityIdentifier("library-check-updates")
            Menu {
                Toggle("View as table", isOn: $viewAsTable)
                Divider()
                Menu("Sort by") {
                    ForEach(LibrarySortColumn.allCases) { col in
                        let current = LibrarySortColumn(rawValue: sortColumnRaw) ?? .name
                        Toggle(col.title, isOn: Binding(
                            get: { current == col },
                            set: { enabled in
                                guard enabled else { return }
                                sortColumnRaw = col.rawValue
                                sortOrder = col.comparators(ascending: sortAscending)
                            }
                        ))
                    }
                    Divider()
                    Toggle("Ascending", isOn: Binding(
                        get: { sortAscending },
                        set: { asc in
                            sortAscending = asc
                            let col = LibrarySortColumn(rawValue: sortColumnRaw) ?? .name
                            sortOrder = col.comparators(ascending: asc)
                        }
                    ))
                }
                if viewAsTable {
                    Menu("Columns") {
                        ForEach(LibraryColumnID.allCases.filter { !$0.isRequired }) { col in
                            Toggle(col.title, isOn: Binding(
                                get: { visibleColumns.contains(col) },
                                set: { shown in
                                    var next = visibleColumns
                                    if shown { next.insert(col) } else { next.remove(col) }
                                    visibleColumnsRaw = LibraryColumnID.serialize(next)
                                    syncColumnCustomizationFromVisibleColumns()
                                }
                            ))
                        }
                        Divider()
                        Button("Reset default columns") {
                            visibleColumnsRaw = LibraryColumnID.serialize(LibraryColumnID.defaultVisible)
                            syncColumnCustomizationFromVisibleColumns()
                        }
                    }
                }
                Divider()
                Picker("Group by", selection: $groupModeRaw) {
                    ForEach(LibraryGroupMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                Picker("Readiness", selection: $readinessFilter) {
                    Text("All readiness").tag(ModelReadiness?.none)
                    ForEach(ModelReadiness.allCases) { readiness in
                        Text(readiness.title).tag(Optional(readiness))
                    }
                }
                Picker("Verification", selection: $verificationFilter) {
                    ForEach(LibraryVerificationFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                Toggle("Updates available only", isOn: $updatesOnlyFilter)
                Picker("Quantization", selection: $quantizationFilter) {
                    Text("All quantization").tag(String?.none)
                    ForEach(quantizationOptions, id: \.self) { option in
                        Text(option).tag(Optional(option))
                    }
                }
            } label: {
                let hasFilters = readinessFilter != nil || quantizationFilter != nil || verificationFilter != .all || updatesOnlyFilter
                Label("View options", systemImage: hasFilters
                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
            .menuStyle(.borderlessButton)
            .accessibilityIdentifier("library-view-options")
            .help("Customize columns, sort order, grouping, and filters")
            Button { showRecentTasks = true } label: {
                Label("Recent tasks", systemImage: "clock.arrow.circlepath")
            }
            .accessibilityIdentifier("task-history-open")
            .help("Review recent inference tasks")
            Button {
                library.requestRescan()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(library.isScanning)
            .accessibilityIdentifier("library-refresh")
            .help("Refresh library scan")
            Button {
                showInspector.toggle()
                if usesInspectorColumn { showDetails = showInspector }
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .keyboardShortcut(isRouteActive ? KeyboardShortcut("i", modifiers: [.command, .option]) : nil)
            .accessibilityIdentifier("library-inspector")
            .help(showInspector ? "Hide the model inspector (⌥⌘I)" : "Show the model inspector (⌥⌘I)")
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
    }

    // MARK: - Footer

    private func footer(_ summary: LibrarySummary) -> some View {
        HStack(spacing: WorkbenchSpacing.md) {
            Text("\(summary.models) models · \(summary.storage) · \(summary.reclaimable) reclaimable")
                .help("\(summary.families) families. Scanned \(summary.scanned).")
            Spacer()
        }
        .font(WorkbenchTypography.secondary)
        .foregroundStyle(WorkbenchColor.muted)
        .padding(.horizontal, WorkbenchSpacing.pageInset)
        .padding(.vertical, WorkbenchSpacing.xs)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    // MARK: - Helpers

    private func publish(_ projected: LibraryBrowseProjection, for projectionKey: LibraryProjectionWorker.ProjectionKey) {
        viewCache.recent.remember(projected, for: projectionKey)
        // Publish the selection and rows together so the inspector never
        // has to render an intermediate result with the old selection.
        if visibleProjection?.value.visiblePaths != projected.visiblePaths {
            syncSelection(in: projected.visiblePaths)
        }
        visibleProjection = (projectionKey, projected)
        library.refreshTiming?.mark(.rows)
#if DEBUG
        if !projectionKey.search.isEmpty, let first = projected.rows.first {
            VisibleTiming.published("search", target: first.id)
        }
#endif
    }

    private func syncSelection(in visiblePaths: [String]) {
        // Apply explicit navigation before normal table reconciliation.
        if revealError != nil { return }
        if let request = appHost.handoffs[.revealModel] ?? revealRequest, request.id != handledRevealID { return }
        let hadSelection = selection != nil
        let candidate = LibraryPresentation.selectionCandidate(
            in: visiblePaths,
            currentPath: appHost.selectedModelPath
        )
        appHost.selectedModelPath = candidate
        if !hadSelection, candidate != nil, usesInspectorColumn, showDetails { showInspector = true }
        if selection == nil || LibraryTablePresentation.modelPath(forSelection: selection) != candidate {
            selection = candidate
        }
    }

    private var batchVerifySheet: some View {
        let candidates = (snapshot?.models ?? []).filter { model in
            guard model.readiness == .ready,
                  VerificationCoordinator.supportsVerification(for: model.item.task?.type) else { return false }
            switch verification.status(for: model.item.path, signature: model.item.signature) {
            case .unverified, .stale: return true
            default: return false
            }
        }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Verify unverified models").font(WorkbenchTypography.cardTitle)
            Text("Runs each model's quick canary check one at a time. Models that do not fit current memory can be deselected.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: WorkbenchSpacing.sm) {
                Button("Select all") { batchVerifySelection = Set(candidates.map(\.item.path)) }.controlSize(.small)
                Button("Select none") { batchVerifySelection.removeAll() }.controlSize(.small)
                Spacer()
                Text("\(batchVerifySelection.count) selected")
                    .font(WorkbenchTypography.secondaryTabular).foregroundStyle(WorkbenchColor.muted)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    ForEach(candidates, id: \.item.path) { model in
                        let verdict = FitAdvisor.verdict(
                            modelBytes: model.item.bytes,
                            contextTokens: FitAdvisor.defaultContextTokens,
                            parameters: model.item.parameters,
                            hardware: appHost.hardwareProfile,
                            memory: appHost.resources.memory,
                            reserveBytes: Int64(appHost.config.fitReserveGB * 1_000_000_000)
                        )
                        HStack {
                            Toggle(model.displayName, isOn: Binding(
                                get: { batchVerifySelection.contains(model.item.path) },
                                set: { on in if on { batchVerifySelection.insert(model.item.path) } else { batchVerifySelection.remove(model.item.path) } }
                            ))
                            .toggleStyle(.checkbox)
                            Spacer()
                            Text(LibraryTablePresentation.byteCount(model.item.bytes))
                                .font(WorkbenchTypography.secondaryTabular).foregroundStyle(WorkbenchColor.muted)
                            Text(verdict.summary)
                                .font(WorkbenchTypography.metadata)
                                .foregroundStyle(WorkbenchColor.muted)
                                .lineLimit(1)
                        }
                        .padding(WorkbenchSpacing.xs)
                        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                    }
                }
            }
            .frame(maxHeight: 320)
            HStack {
                Button("Cancel") { showBatchVerifySheet = false }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Start verification (\(batchVerifySelection.count))") {
                    let targets = candidates
                        .filter { batchVerifySelection.contains($0.item.path) }
                        .map { (path: $0.item.path, signature: $0.item.signature) }
                    showBatchVerifySheet = false
                    verification.verifyBatch(targets)
                }
                .buttonStyle(.workbenchPrimary)
                .disabled(batchVerifySelection.isEmpty)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 500, idealWidth: 580)
    }
}

struct LibraryServingLinks: View {
    let model: LibraryModel
    @ObservedObject var inventory: ServingInventoryCoordinator
    let onManage: () -> Void

    var body: some View {
        let services = ServingInventoryPresentation.linkedServices(for: model, in: inventory.snapshot)
        if !services.isEmpty {
            Button(action: onManage) {
                Label("Serving · \(services.count)", systemImage: "play.circle")
            }
            .buttonStyle(.borderless)
            .font(WorkbenchTypography.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(WorkbenchSpacing.md)
            .help("Open Serving")
            .accessibilityIdentifier("library-serving-connections")
            Divider()
        }
    }
}

private struct SetupNextStepView: View {
    let appHost: AppHost
    @ObservedObject var workflow: ModelWorkflowCoordinator
    @ObservedObject var endpoint: EndpointSupervisor
    @ObservedObject var verification: VerificationCoordinator
    let startVersion: UInt64
    let navigate: (AppRoute) -> Void

    private var library: LibraryCoordinator { appHost.library }

    private var step: SetupNextStep {
        SetupNextStep.select(scanning: library.isScanning, failed: library.scanError != nil,
            partial: !(library.scanResult?.rootErrors ?? []).isEmpty,
            models: startVersion == library.snapshotVersion ? nil : library.snapshot?.models,
            slots: endpoint.fleet.slots, servers: workflow.serversError == nil ? workflow.servers : []) {
                verification.status(for: $0.item.path, signature: $0.item.signature)
            }
    }

    var body: some View {
        let current = step
        let model = library.snapshot?.models.first { $0.item.path == current.path }
        let name = model?.displayName ?? "this model"
        let copy: (String, String) = switch current.action {
        case .pending: ("Checking your model folders…", "")
        case .retry: ("The scan failed. Your folders are still saved.", "Try again")
        case .partial: ("Some folders were unavailable. Review the scan errors below.", "Scan again")
        case .sources: ("No models found. Add a folder or review connected sources.", "Model sources")
        case .use: (current.server == nil ? "\(name) passed its checks." : "\(name) is running on a saved endpoint.", "Open in Use")
        case .check: ("\(name) needs a quality check. Select Verify now in its details.", "Review model")
        case .repair: ("\(name) needs a runtime before you can use it.", "Review runtime")
        case .inspect: ("Review the requirements for \(name).", "Show details")
        }
        ViewThatFits(in: .horizontal) {
            HStack { Text(copy.0).fixedSize(); Spacer(); controls(current, model, copy.1) }
            VStack(alignment: .leading) {
                Text(copy.0).fixedSize(horizontal: false, vertical: true)
                HStack { controls(current, model, copy.1) }
            }
        }
        .font(WorkbenchTypography.secondary)
        .padding(WorkbenchSpacing.sm)
        .background(WorkbenchColor.surface, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
        .padding(.horizontal, WorkbenchSpacing.md)
        .accessibilityIdentifier("setup-next-step")
    }

    @ViewBuilder
    private func controls(_ current: SetupNextStep, _ model: LibraryModel?, _ title: String) -> some View {
        if current.action == .pending {
            ProgressView().controlSize(.small)
        } else {
            Button(title) {
                guard current == step else { return }
                switch current.action {
                case .pending: return
                case .retry, .partial: appHost.scanAfterSetup(); return
                case .sources: navigate(.sources)
                case .use:
                    guard let path = current.path else { return }
                    appHost.handoffs.send(UseModelRequest(modelPath: path, server: current.server), as: .useModel)
                    navigate(.use)
                case .repair:
                    if let model, ModelRuntimeRecoveryRequest(model: model) != nil {
                        ModelActions(appHost: appHost, model: model, onRouteSelection: navigate).repairRuntime()
                    } else { navigate(.health) }
                case .check, .inspect:
                    guard let path = current.path else { return }
                    appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
                }
                appHost.setupScanVersion = nil
            }.buttonStyle(.workbenchPrimary).controlSize(.small)
        }
        Button("Dismiss suggestion", systemImage: "xmark") { appHost.setupScanVersion = nil }
            .labelStyle(.iconOnly).buttonStyle(.plain).help("Dismiss suggestion")
    }
}
