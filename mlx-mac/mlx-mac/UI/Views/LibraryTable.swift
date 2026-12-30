import SwiftUI

// MARK: - LibraryRow

/// One row of the Library table. A family with more than one variant is a
/// disclosure row whose children are the variants; a single-variant family
/// is shown as the variant itself, so the table never repeats a name.
///
/// A row carries nothing derived from live memory: the fit cell reads the
/// monitor itself, so a reading never rebuilds the rows.
struct LibraryRow: Identifiable, Hashable {
    static let familyIDPrefix = "family:"

    let id: String
    let name: String
    let detail: String
    /// Model type for a variant; the count or bucket text otherwise.
    let subline: String
    let readiness: ModelReadiness?
    let quantization: String
    let bytes: Int64
    let modifiedAt: Date?
    let modelPath: String?
    let children: [LibraryRow]?
    let taskType: ModelTaskType
    let model: LibraryModel?
    /// Estimated need in bytes at the table's context; `Int64.max` when no
    /// fit is estimated. Independent of any memory reading.
    let fitSortKey: Int64
    /// Standardized candidate paths for matching against `ServingInventoryCoordinator`.
    let servingLookupPaths: Set<String>
    let verificationTitle: String
    let verificationSortKey: Int
    let assignedRoleTitle: String
    let assignedRoleSortKey: String
    let updateTitle: String
    let updateSortKey: Int
    let updateRepo: String?
    let updateAlertID: UUID?
    let parametersTitle: String
    let parametersSortKey: Double
    let runtimeTitle: String
    let sourceTitle: String

    var isFamily: Bool { children != nil }
    var isLeaf: Bool { model != nil }
    var isBucket: Bool { id.hasPrefix(Self.typeIDPrefix) || id.hasPrefix(Self.useCaseIDPrefix) }
    var readinessTitle: String { readiness?.title ?? "" }
    var readinessSortKey: Int {
        readiness.flatMap { ModelReadiness.allCases.firstIndex(of: $0) } ?? ModelReadiness.allCases.count
    }
    var modifiedSortKey: TimeInterval { modifiedAt?.timeIntervalSince1970 ?? 0 }
    /// The Type column: the model's kind; a family of mixed kinds reads Mixed; headings read nothing.
    var kindTitle: String {
        if isBucket { return "" }
        guard let children else { return taskType.kindTitle }
        let kinds = Set(children.map(\.kindTitle))
        return kinds.count == 1 ? kinds.first! : "Mixed"
    }

    /// The models this row stands for: itself, or every variant below it.
    var fitModels: [LibraryModel] {
        if let model { return [model] }
        return (children ?? []).flatMap(\.fitModels)
    }

    static func variant(
        _ model: LibraryModel,
        contextTokens: Int = FitAdvisor.defaultContextTokens,
        metadata: LibraryRowMetadata = .empty
    ) -> LibraryRow {
        let verification = metadata.verification(for: model)
        let role = metadata.role(for: model)
        let update = metadata.update(for: model)
        let paramsText = model.item.parameters?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let paramsSort = FitAdvisor.parameterBillions(paramsText) ?? 0
        let runtime = ServingWorkspacePresentation.runtimeTitle(model.item.servingRuntime)
            ?? model.item.backend?.id
            ?? (model.item.path.lowercased().hasSuffix(".gguf") ? "GGUF" : "MLX")
        let source = LibraryRowMetadata.sourceLabel(for: model.item.path)

        return LibraryRow(
            id: model.item.path,
            name: model.displayName.split(separator: "/").last.map(String.init) ?? model.displayName,
            detail: LibraryTablePresentation.detail(for: model),
            subline: LibraryTablePresentation.subline(for: model),
            readiness: model.readiness,
            quantization: model.item.quantization?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            bytes: model.item.bytes,
            modifiedAt: model.item.modifiedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            modelPath: model.item.path,
            children: nil,
            taskType: model.item.task?.type ?? .other,
            model: model,
            fitSortKey: LibraryTablePresentation.fitSortKey(for: model, contextTokens: contextTokens),
            servingLookupPaths: Set(Set([model.item.path] + model.sourcePaths + model.outputPaths).map {
                URL(fileURLWithPath: $0).standardizedFileURL.path
            }),
            verificationTitle: verification.title,
            verificationSortKey: verification.sortKey,
            assignedRoleTitle: role ?? "",
            assignedRoleSortKey: role ?? "\u{FFFF}",
            updateTitle: update.title,
            updateSortKey: update.sortKey,
            updateRepo: update.repo,
            updateAlertID: update.alertID,
            parametersTitle: paramsText,
            parametersSortKey: paramsSort,
            runtimeTitle: runtime,
            sourceTitle: source
        )
    }

    static func family(_ group: LibraryGroupViewModel, children: [LibraryRow]) -> LibraryRow {
        let quantizations = Set(children.map(\.quantization).filter { !$0.isEmpty })
        let types = Set(children.map(\.taskType))
        let roles = Set(children.map(\.assignedRoleTitle).filter { !$0.isEmpty })
        let sources = Set(children.map(\.sourceTitle).filter { !$0.isEmpty })
        let runtimes = Set(children.map(\.runtimeTitle).filter { !$0.isEmpty })
        let count = "\(children.count) \(children.count == 1 ? "model" : "variants")"
        let bestVerification = children.min { $0.verificationSortKey < $1.verificationSortKey }
        let bestUpdate = children.min { $0.updateSortKey < $1.updateSortKey }
        return LibraryRow(
            id: familyIDPrefix + group.id,
            name: group.primaryDisplayName,
            detail: count,
            subline: count,
            readiness: nil,
            quantization: quantizations.count == 1 ? quantizations.first! : "",
            bytes: group.totalBytes,
            modifiedAt: children.compactMap(\.modifiedAt).max(),
            modelPath: nil,
            children: children,
            taskType: types.count == 1 ? types.first! : .other,
            model: nil,
            fitSortKey: children.map(\.fitSortKey).min() ?? Int64.max,
            servingLookupPaths: [],
            verificationTitle: bestVerification?.verificationTitle ?? "",
            verificationSortKey: bestVerification?.verificationSortKey ?? 7,
            assignedRoleTitle: roles.count == 1 ? roles.first! : (roles.isEmpty ? "" : "\(roles.count) roles"),
            assignedRoleSortKey: children.map(\.assignedRoleSortKey).min() ?? "\u{FFFF}",
            updateTitle: bestUpdate?.updateTitle ?? "",
            updateSortKey: bestUpdate?.updateSortKey ?? 2,
            updateRepo: bestUpdate?.updateRepo,
            updateAlertID: bestUpdate?.updateAlertID,
            parametersTitle: children.first(where: { !$0.parametersTitle.isEmpty })?.parametersTitle ?? "",
            parametersSortKey: children.map(\.parametersSortKey).max() ?? 0,
            runtimeTitle: runtimes.count == 1 ? runtimes.first! : "",
            sourceTitle: sources.count == 1 ? sources.first! : ""
        )
    }
}

// MARK: - Column & Row Metadata

enum LibraryColumnID: String, CaseIterable, Identifiable {
    case model
    case type
    case size
    case fits
    case verified
    case role
    case update
    case quant
    case source
    case modified

    var id: String { rawValue }

    var title: String {
        switch self {
        case .model: "Name"
        case .type: "Type"
        case .size: "Size"
        case .fits: "Fits"
        case .verified: "Verified"
        case .role: "Role"
        case .update: "Update"
        case .quant: "Quant"
        case .source: "Source"
        case .modified: "Modified"
        }
    }

    var isRequired: Bool { self == .model || self == .fits }

    static let defaultVisible: Set<LibraryColumnID> = [.model, .type, .size, .fits, .verified, .role, .update]

    static func parse(_ raw: String) -> Set<LibraryColumnID> {
        let parsed = Set(raw.split(separator: ",").compactMap { LibraryColumnID(rawValue: String($0)) })
        return parsed.isEmpty ? defaultVisible : parsed.union([.model, .fits])
    }

    static func serialize(_ set: Set<LibraryColumnID>) -> String {
        allCases.filter { set.contains($0) || $0.isRequired }.map(\.rawValue).joined(separator: ",")
    }
}

enum LibrarySortColumn: String, CaseIterable, Identifiable {
    case name
    case type
    case size
    case fits
    case verified
    case role
    case update
    case quant
    case parameters
    case source
    case modified

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: "Name"
        case .type: "Type"
        case .size: "Size"
        case .fits: "Memory fit"
        case .verified: "Verification"
        case .role: "Assigned role"
        case .update: "Update status"
        case .quant: "Quantization"
        case .parameters: "Parameters"
        case .source: "Source"
        case .modified: "Modified"
        }
    }

    func comparators(ascending: Bool) -> [KeyPathComparator<LibraryRow>] {
        let order: SortOrder = ascending ? .forward : .reverse
        let tieBreak = KeyPathComparator(\LibraryRow.name, comparator: .localizedStandard, order: .forward)
        switch self {
        case .name:
            return [KeyPathComparator(\LibraryRow.name, comparator: .localizedStandard, order: order)]
        case .type:
            return [KeyPathComparator(\LibraryRow.kindTitle, comparator: .localizedStandard, order: order), tieBreak]
        case .size:
            return [KeyPathComparator(\LibraryRow.bytes, order: order), tieBreak]
        case .fits:
            return [KeyPathComparator(\LibraryRow.fitSortKey, order: order), tieBreak]
        case .verified:
            return [KeyPathComparator(\LibraryRow.verificationSortKey, order: order), tieBreak]
        case .role:
            return [KeyPathComparator(\LibraryRow.assignedRoleSortKey, comparator: .localizedStandard, order: order), tieBreak]
        case .update:
            return [KeyPathComparator(\LibraryRow.updateSortKey, order: order), tieBreak]
        case .quant:
            return [KeyPathComparator(\LibraryRow.quantization, comparator: .localizedStandard, order: order), tieBreak]
        case .parameters:
            return [KeyPathComparator(\LibraryRow.parametersSortKey, order: order), tieBreak]
        case .source:
            return [KeyPathComparator(\LibraryRow.sourceTitle, comparator: .localizedStandard, order: order), tieBreak]
        case .modified:
            return [KeyPathComparator(\LibraryRow.modifiedSortKey, order: order), tieBreak]
        }
    }

    static func resolve(from sortOrder: [KeyPathComparator<LibraryRow>]) -> (column: LibrarySortColumn, ascending: Bool) {
        guard let first = sortOrder.first else { return (.name, true) }
        let ascending = first.order == .forward
        let keyPath: PartialKeyPath<LibraryRow> = first.keyPath
        switch keyPath {
        case \LibraryRow.kindTitle: return (.type, ascending)
        case \LibraryRow.bytes: return (.size, ascending)
        case \LibraryRow.fitSortKey: return (.fits, ascending)
        case \LibraryRow.verificationSortKey: return (.verified, ascending)
        case \LibraryRow.assignedRoleSortKey: return (.role, ascending)
        case \LibraryRow.updateSortKey: return (.update, ascending)
        case \LibraryRow.quantization: return (.quant, ascending)
        case \LibraryRow.parametersSortKey: return (.parameters, ascending)
        case \LibraryRow.sourceTitle: return (.source, ascending)
        case \LibraryRow.modifiedSortKey: return (.modified, ascending)
        default: return (.name, ascending)
        }
    }
}

enum LibraryVerificationFilter: String, CaseIterable, Identifiable {
    case all, unverified, verified, failed, stale
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All verification"
        case .unverified: "Unverified"
        case .verified: "Verified"
        case .failed: "Failed checks"
        case .stale: "Needs re-verify"
        }
    }
}

struct LibraryRowMetadata: Equatable, Sendable {
    struct VerificationSummary: Equatable, Sendable {
        let title: String
        let sortKey: Int
    }

    struct UpdateSummary: Equatable, Sendable {
        let title: String
        let sortKey: Int
        let repo: String?
        let alertID: UUID?
    }

    let verificationByPath: [String: VerificationSummary]
    let roleByPath: [String: String]
    let updateByPath: [String: UpdateSummary]

    static let empty = LibraryRowMetadata(verificationByPath: [:], roleByPath: [:], updateByPath: [:])

    @MainActor
    static func build(
        models: [LibraryModel],
        verification: VerificationCoordinator,
        slots: [EndpointSlot],
        alerts: [WatchAlert],
        managedInstalls: [ManagedModelInstall]
    ) -> LibraryRowMetadata {
        var verifications: [String: VerificationSummary] = [:]
        var roles: [String: String] = [:]
        var updates: [String: UpdateSummary] = [:]

        var alertByRepo: [String: WatchAlert] = [:]
        for alert in alerts where alert.kind == .upstreamChange {
            let key = alert.modelKey.lowercased()
            if alertByRepo[key] == nil { alertByRepo[key] = alert }
        }

        for model in models {
            let path = model.item.path
            if model.readiness != .ready {
                verifications[path] = VerificationSummary(title: model.readiness.title, sortKey: 7)
            } else if verification.isQueued(path) {
                verifications[path] = VerificationSummary(title: "Queued", sortKey: 2)
            } else {
                let status = verification.status(for: path, signature: model.item.signature)
                switch status {
                case .verified: verifications[path] = VerificationSummary(title: "Verified", sortKey: 0)
                case .inProgress: verifications[path] = VerificationSummary(title: "Verifying…", sortKey: 1)
                case .stale: verifications[path] = VerificationSummary(title: "Verify again", sortKey: 3)
                case .failed: verifications[path] = VerificationSummary(title: "Failed checks", sortKey: 4)
                case .keptAnyway: verifications[path] = VerificationSummary(title: "Kept anyway", sortKey: 5)
                case .unverified: verifications[path] = VerificationSummary(title: "Unchecked", sortKey: 6)
                }
            }

            if let matchedRole = slots.first(where: { $0.role != nil && ServedModelsSelection.matches($0, model: model) })?.role {
                roles[path] = matchedRole.title
            }

            if let repo = HFCacheFindingInspector.ownedRepo(for: model, managedInstalls: managedInstalls) {
                if let alert = alertByRepo[repo.lowercased()], WatchAlertPresentation.isReviewableUpdate(alert) || alert.code == "updated_tracked_repo" {
                    updates[path] = UpdateSummary(title: "Update available", sortKey: 0, repo: repo, alertID: alert.id)
                } else {
                    updates[path] = UpdateSummary(title: "Tracked", sortKey: 1, repo: repo, alertID: nil)
                }
            }
        }

        return LibraryRowMetadata(verificationByPath: verifications, roleByPath: roles, updateByPath: updates)
    }

    func verification(for model: LibraryModel) -> VerificationSummary {
        verificationByPath[model.item.path]
            ?? VerificationSummary(title: model.readiness == .ready ? "Unchecked" : model.readiness.title, sortKey: model.readiness == .ready ? 6 : 7)
    }

    func role(for model: LibraryModel) -> String? {
        roleByPath[model.item.path]
    }

    func update(for model: LibraryModel) -> UpdateSummary {
        updateByPath[model.item.path] ?? UpdateSummary(title: "—", sortKey: 2, repo: nil, alertID: nil)
    }

    static func sourceLabel(for path: String) -> String {
        if HFRepoID.forPath(path) != nil { return "HF Cache" }
        if ManagedModelInstallStore.presentationIdentity(path: path) != nil { return "Managed" }
        let lower = path.lowercased()
        if lower.contains("/.lmstudio/") || lower.contains("/lm-studio/") { return "LM Studio" }
        return "Local"
    }
}

// MARK: - LibraryTablePresentation

enum LibraryTablePresentation {
    static let defaultSortOrder = [KeyPathComparator(\LibraryRow.name, comparator: .localizedStandard)]

    /// Flattens single-variant families and nests multi-variant ones, then
    /// applies the table's sort order at every level.
    static func rows(
        groups: [LibraryGroupViewModel],
        sortOrder: [KeyPathComparator<LibraryRow>],
        contextTokens: Int = FitAdvisor.defaultContextTokens,
        metadata: LibraryRowMetadata = .empty
    ) -> [LibraryRow] {
        let order = sortOrder.isEmpty ? defaultSortOrder : sortOrder
        let top: [LibraryRow] = groups.map { group in
            let variants = group.variants.map { LibraryRow.variant($0, contextTokens: contextTokens, metadata: metadata) }.sorted(using: order)
            if variants.count == 1 {
                return variants[0]
            }
            return LibraryRow.family(group, children: variants)
        }
        return top.sorted(using: order)
    }

    /// One row per model, no family or type headings, in the table's sort order.
    static func listRows(
        groups: [LibraryGroupViewModel],
        sortOrder: [KeyPathComparator<LibraryRow>],
        contextTokens: Int = FitAdvisor.defaultContextTokens,
        metadata: LibraryRowMetadata = .empty
    ) -> [LibraryRow] {
        let order = sortOrder.isEmpty ? defaultSortOrder : sortOrder
        return groups.flatMap(\.variants).map { LibraryRow.variant($0, contextTokens: contextTokens, metadata: metadata) }.sorted(using: order)
    }

    /// The model path a table selection stands for; family rows stand for none.
    static func modelPath(forSelection id: String?) -> String? {
        guard let id else { return nil }
        let bucketPrefixes = [LibraryRow.familyIDPrefix, LibraryRow.typeIDPrefix, LibraryRow.useCaseIDPrefix]
        return bucketPrefixes.contains(where: id.hasPrefix) ? nil : id
    }

    /// A second line that locates the variant: the Hugging Face repo id for
    /// cache entries, otherwise the containing directory.
    static func detail(for model: LibraryModel) -> String {
        if let repoID = HFRepoID.forPath(model.item.path) {
            return repoID
        }
        return URL(fileURLWithPath: model.item.path).deletingLastPathComponent().path
    }

    /// Location stays in the inspector; rows carry only model type.
    static func subline(for model: LibraryModel) -> String {
        model.item.task?.type.title ?? ""
    }

    /// Browsing families are visible series headings, including single-model
    /// families. This projection never changes identity or evidence grouping.
    static func familyRows(groups: [LibraryGroupViewModel], sortOrder: [KeyPathComparator<LibraryRow>], contextTokens: Int = FitAdvisor.defaultContextTokens) -> [LibraryRow] {
        let order = sortOrder.isEmpty ? defaultSortOrder : sortOrder
        return Dictionary(grouping: groups.flatMap(\.variants), by: ComparePresentation.familyLabel).map { name, models in
            let children = models.map { LibraryRow.variant($0, contextTokens: contextTokens) }.sorted(using: order)
            let group = ModelGroup(variants: models, normalizedModelKey: name, primaryDisplayName: name)
            return LibraryRow.family(LibraryGroupViewModel(sourceGroup: group, variants: models), children: children)
        }.sorted(using: order)
    }

    /// Sort key for the Fits now column: the estimated need at `contextTokens`,
    /// or `Int64.max` when the model has no estimate. It reads no memory
    /// snapshot, so the order never moves with a probe.
    static func fitSortKey(for model: LibraryModel, contextTokens: Int) -> Int64 {
        guard ComparisonInsights.supportsFitEstimate(model), model.item.bytes > 0 else { return Int64.max }
        return FitAdvisor.neededBytes(modelBytes: model.item.bytes, contextTokens: contextTokens, parameters: model.item.parameters)
    }

    /// Relative date such as "2d ago"; "—" when the scan reported none.
    static func modifiedText(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        return WorkbenchRelativeTime.text(for: date, style: .abbreviated, now: now)
    }

    static func byteCount(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    /// The largest single model in `rows`; family and bucket totals are not
    /// models and never set the scale.
    static func largestLeafBytes(in rows: [LibraryRow]) -> Int64 {
        rows.reduce(Int64(0)) { largest, row in
            if row.isLeaf { return max(largest, row.bytes) }
            return max(largest, largestLeafBytes(in: row.children ?? []))
        }
    }
}

// MARK: - Grouping

enum LibraryGroupMode: String, CaseIterable, Identifiable {
    case list
    case family
    case type

    var id: String { rawValue }
    var title: String {
        switch self {
        case .list: return "List"
        case .family: return "Family"
        case .type: return "Type"
        }
    }
}

extension LibraryRow {
    static let typeIDPrefix = "type:"
    static let useCaseIDPrefix = "usecase:"

    static func bucket(id: String, name: String, detail: String, taskType: ModelTaskType = .other, children: [LibraryRow]) -> LibraryRow {
        LibraryRow(
            id: id, name: name, detail: detail, subline: detail, readiness: nil, quantization: "",
            bytes: children.reduce(Int64(0)) { $0 + $1.bytes },
            modifiedAt: children.compactMap(\.modifiedAt).max(),
            modelPath: nil, children: children,
            taskType: taskType, model: nil,
            fitSortKey: Int64.max,
            servingLookupPaths: [],
            verificationTitle: "", verificationSortKey: 7,
            assignedRoleTitle: "", assignedRoleSortKey: "\u{FFFF}",
            updateTitle: "", updateSortKey: 2, updateRepo: nil, updateAlertID: nil,
            parametersTitle: "", parametersSortKey: 0,
            runtimeTitle: "", sourceTitle: ""
        )
    }
}

extension LibraryTablePresentation {
    /// Type → primary use case → family/variant rows. Types follow
    /// `ModelTaskType.allCases`; use cases sort by title.
    static func typeRows(
        groups: [LibraryGroupViewModel],
        sortOrder: [KeyPathComparator<LibraryRow>],
        contextTokens: Int = FitAdvisor.defaultContextTokens,
        metadata: LibraryRowMetadata = .empty
    ) -> [LibraryRow] {
        var buckets: [ModelTaskType: [String: [LibraryGroupViewModel]]] = [:]
        for group in groups {
            let split = Dictionary(grouping: group.variants) { model in
                "\((model.item.task?.type ?? .other).rawValue)|\(model.item.task?.primaryUseCase ?? ModelTaskPresentation.unclassifiedUseCase)"
            }
            for (key, variants) in split {
                let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                let type = ModelTaskType(rawValue: parts[0]) ?? .other
                buckets[type, default: [:]][parts[1], default: []].append(
                    LibraryGroupViewModel(sourceGroup: group.sourceGroup, variants: variants)
                )
            }
        }
        return ModelTaskType.allCases.compactMap { type -> LibraryRow? in
            guard let useCases = buckets[type] else { return nil }
            let useCaseRows = useCases.keys
                .sorted { ModelTaskPresentation.useCaseTitle($0) < ModelTaskPresentation.useCaseTitle($1) }
                .map { useCase -> LibraryRow in
                    let children = rows(groups: useCases[useCase] ?? [], sortOrder: sortOrder, contextTokens: contextTokens, metadata: metadata)
                    return .bucket(
                        id: LibraryRow.useCaseIDPrefix + "\(type.rawValue):\(useCase)",
                        name: ModelTaskPresentation.useCaseTitle(useCase),
                        detail: "\(children.count) \(children.count == 1 ? "entry" : "entries")",
                        taskType: type,
                        children: children
                    )
                }
            return .bucket(
                id: LibraryRow.typeIDPrefix + type.rawValue,
                name: type.title,
                detail: "\(useCaseRows.count) use \(useCaseRows.count == 1 ? "case" : "cases")",
                taskType: type,
                children: useCaseRows
            )
        }
    }

    static func row(withID id: String, in rows: [LibraryRow]) -> LibraryRow? {
        for candidate in rows {
            if candidate.id == id { return candidate }
            if let children = candidate.children, let found = Self.row(withID: id, in: children) {
                return found
            }
        }
        return nil
    }
}

// MARK: - Column tiers

/// Which parts of the table survive at a given table width. The width is the
/// table's own (window minus sidebar and inspector), so opening the inspector
/// narrows the table the same way a smaller window does. Each part has a
/// threshold; once hidden it returns only after the width clears the
/// threshold by the hysteresis, so a width hovering at a boundary does not
/// flicker. Model and the Fits now verdict word never hide.
struct LibraryColumnTier: Equatable {
    var showsModified: Bool
    var showsSizeBar: Bool
    var showsStatus: Bool
    var showsGauge: Bool
    var showsQuant: Bool
    var showsSize: Bool

    static func resolve(width: CGFloat, previous: LibraryColumnTier? = nil) -> LibraryColumnTier {
        typealias Size = WorkbenchSize.Library
        return LibraryColumnTier(
            showsModified: visible(previous?.showsModified, width: width, threshold: Size.tierModified),
            showsSizeBar: visible(previous?.showsSizeBar, width: width, threshold: Size.tierSizeBar),
            showsStatus: visible(previous?.showsStatus, width: width, threshold: Size.tierStatus),
            showsGauge: visible(previous?.showsGauge, width: width, threshold: Size.tierGauge),
            showsQuant: visible(previous?.showsQuant, width: width, threshold: Size.tierQuant),
            showsSize: visible(previous?.showsSize, width: width, threshold: Size.tierSize)
        )
    }

    private static func visible(_ wasVisible: Bool?, width: CGFloat, threshold: CGFloat) -> Bool {
        guard let wasVisible else { return width >= threshold }
        return wasVisible ? width >= threshold : width >= threshold + WorkbenchSize.Library.tierHysteresis
    }
}

// MARK: - Fit presentation

/// What the Fits now cell shows for one row. Built from the same
/// `ModelBudgetPresentation` Overview uses, so the verdict, the fill and the
/// tone have one owner.
struct LibraryFitPresentation: Equatable {
    static let title = "Memory fit"
    enum State: String, Equatable {
        case estimated, notEstimated, redacted, unavailable
    }

    let state: State
    let tone: ModelBudgetPresentation.Tone
    /// Share of the model budget this model needs, 0...1; nil without an estimate.
    let fill: Double?
    let word: String
    let help: String
    let accessibilityLabel: String
    let contextTokens: Int
    let needBytes: Int64?

    /// fits < tight < won't fit; anything without an estimate sorts after.
    var rank: Int {
        switch tone {
        case .fits: return 0
        case .tight: return 1
        case .wontFit: return 2
        case .neutral: return 3
        }
    }

    /// Gauge fills move in twelfths of the budget, so the ordinary drift of
    /// available memory between probes leaves every gauge still.
    static let fillSteps = 12.0

    static func quantized(_ fraction: Double) -> Double {
        (fraction * fillSteps).rounded() / fillSteps
    }

    /// Changes when the verdict or the context changes. A gauge step change
    /// from a probe applies without animation.
    var animationKey: String { "\(state.rawValue)|\(rank)|\(contextTokens)" }

    static func make(
        model: LibraryModel,
        memory: MemorySnapshot?,
        hasProbed: Bool,
        contextTokens: Int,
        reserveGB: Double,
        hardware: HardwareProfile
    ) -> LibraryFitPresentation {
        let budget = ModelBudgetPresentation(
            memory: memory, reserveGB: reserveGB, contextTokens: contextTokens,
            model: model, hardware: hardware, hasProbed: hasProbed
        )
        func plain(_ state: State, word: String, help: String, label: String) -> LibraryFitPresentation {
            LibraryFitPresentation(
                state: state, tone: .neutral, fill: nil, word: word, help: help,
                accessibilityLabel: Self.title + ": " + label, contextTokens: contextTokens, needBytes: nil
            )
        }
        guard ComparisonInsights.supportsFitEstimate(model), model.item.bytes > 0 else {
            return plain(.notEstimated, word: "—", help: budget.verdictText, label: budget.verdictText)
        }
        switch budget.reading {
        case .loading:
            return plain(.redacted, word: "Won't fit", help: "Reading memory", label: "reading memory")
        case .unavailable:
            return plain(.unavailable, word: "Unavailable", help: "Memory reading unavailable", label: "memory reading unavailable")
        case .live:
            guard let word = budget.verdictWord, let fill = budget.fitFraction else {
                return plain(.notEstimated, word: "—", help: budget.verdictText, label: budget.verdictText)
            }
            return LibraryFitPresentation(
                state: .estimated, tone: budget.tone, fill: quantized(fill), word: word, help: budget.verdictText,
                accessibilityLabel: Self.title + ": " + budget.verdictText, contextTokens: contextTokens,
                needBytes: budget.neededBytes
            )
        }
    }

    /// A family row shows its best variant: the best verdict, the smaller
    /// need on a tie. Without any estimate it shows the first variant's state.
    static func best(
        of models: [LibraryModel],
        memory: MemorySnapshot?,
        hasProbed: Bool,
        contextTokens: Int,
        reserveGB: Double,
        hardware: HardwareProfile
    ) -> LibraryFitPresentation? {
        let all = models.map {
            make(model: $0, memory: memory, hasProbed: hasProbed, contextTokens: contextTokens, reserveGB: reserveGB, hardware: hardware)
        }
        let estimated = all.filter { $0.state == .estimated }
        if let best = estimated.min(by: { ($0.rank, $0.needBytes ?? Int64.max) < ($1.rank, $1.needBytes ?? Int64.max) }) {
            return best
        }
        return all.first
    }
}

extension ModelReadiness {
    /// Status symbol for the non-ready states the Status column shows.
    var statusSymbol: String {
        switch self {
        case .ready: return "checkmark.circle"
        case .needsConversion: return "arrow.triangle.2.circlepath"
        case .companion: return "link"
        case .needsRuntime: return "wrench.and.screwdriver"
        case .incompleteCache: return "exclamationmark.triangle"
        case .unsupported: return "nosign"
        case .duplicate: return "square.on.square"
        case .quarantined: return "archivebox"
        }
    }
}

// MARK: - Cells

struct LibraryNameCell: View {
    let row: LibraryRow
    var isSelected = false
    /// The Status column is hidden: a non-ready state replaces the subline.
    var inlineStatus: LibraryRowStatus?
    /// A flat list row: the name alone, no type symbol or type line.
    var plain = false
    @Environment(\.backgroundProminence) private var prominence

    private var symbolStyle: Color {
        if prominence == .increased { return WorkbenchColor.onSelection }
        return isSelected ? WorkbenchColor.accent : WorkbenchColor.muted
    }

    var body: some View {
        HStack(spacing: WorkbenchSpacing.xs) {
            if !plain {
                Image(systemName: row.taskType.symbolName)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(symbolStyle)
                    .frame(width: WorkbenchSize.Library.rowSymbol)
                    .accessibilityLabel(row.taskType.title)
                    .accessibilityHidden(row.model?.item.task != nil)
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.hairline) {
                Text(row.name)
                    .font(row.isFamily ? WorkbenchTypography.emphasis : WorkbenchTypography.body)
                    .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                subline
            }
        }
        .padding(.vertical, WorkbenchSpacing.xxs)
    }

    @ViewBuilder
    private var subline: some View {
        if let inlineStatus {
            Text(inlineStatus.summary)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : inlineStatus.color)
                .lineLimit(1)
        } else if !plain, row.isFamily, !row.subline.isEmpty {
            Text(row.subline)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.muted)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// The model's kind, plus a flask when experimental inference applies.
struct LibraryTypeCell: View {
    let row: LibraryRow
    var experimental: [ModelInferenceOption] = []
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let kind = row.kindTitle
        if !kind.isEmpty {
            HStack(spacing: WorkbenchSpacing.xxs) {
                Image(systemName: kind == "Mixed" ? "square.stack" : row.taskType.symbolName)
                    .symbolRenderingMode(.hierarchical)
                    .accessibilityHidden(true)
                Text(kind).lineLimit(1)
                if !experimental.isEmpty {
                    let names = experimental.map(\.title).joined(separator: ", ")
                    Image(systemName: "flask")
                        .help("Experimental inference: \(names)")
                        .accessibilityLabel("Experimental inference: \(names)")
                }
            }
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.muted)
        }
    }
}

/// Symbol plus label for a non-ready state; the symbol keeps the state
/// readable without color.
struct LibraryStatusLabel: View {
    let readiness: ModelReadiness
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let color = prominence == .increased ? WorkbenchColor.onSelection : WorkbenchStatus(rawValue: readiness.rawValue).color
        HStack(spacing: WorkbenchSpacing.xxs) {
            Image(systemName: readiness.statusSymbol)
                .symbolRenderingMode(.hierarchical)
            Text(readiness.title)
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(readiness.title)
    }
}

/// What the Status column shows: the readiness of a model that is not ready,
/// else the canary verdict for its current file, or Ready when it has none.
struct LibraryRowStatus: Equatable {
    let title: String
    let symbol: String
    let tone: WorkbenchStatus.Tone

    var color: Color {
        switch tone {
        case .success: return WorkbenchStatus.verified.color
        case .failure: return WorkbenchStatus.failure.color
        case .warning: return WorkbenchStatus.warning.color
        case .information: return WorkbenchStatus.ready.color
        case .neutral: return WorkbenchStatus.idle.color
        }
    }

    var summary: String { title == "Unchecked" ? "Files ready · Unchecked" : title }

    static func resolve(readiness: ModelReadiness, verification: VerificationStatus, isServing: Bool = false) -> LibraryRowStatus {
        if isServing {
            return LibraryRowStatus(title: "Serving", symbol: "circle.fill", tone: .success)
        }
        guard readiness == .ready else {
            return LibraryRowStatus(title: readiness.title, symbol: readiness.statusSymbol,
                                    tone: WorkbenchStatus(rawValue: readiness.rawValue).tone)
        }
        switch verification {
        case .verified: return LibraryRowStatus(title: "Verified", symbol: "checkmark.seal.fill", tone: .success)
        case .failed: return LibraryRowStatus(title: "Failed checks", symbol: "xmark.seal", tone: .failure)
        case .keptAnyway: return LibraryRowStatus(title: "Kept anyway", symbol: "exclamationmark.triangle", tone: .warning)
        case .stale: return LibraryRowStatus(title: "Verify again", symbol: "clock.arrow.circlepath", tone: .warning)
        case .inProgress: return LibraryRowStatus(title: "Verifying…", symbol: "hourglass", tone: .information)
        case .unverified: return LibraryRowStatus(title: "Unchecked", symbol: "questionmark.circle", tone: .neutral)
        }
    }
}

struct LibraryReadinessCell: View {
    let row: LibraryRow
    @ObservedObject var verification: VerificationCoordinator
    let isServing: Bool
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        if let readiness = row.readiness, let model = row.model {
            let isQueued = verification.isQueued(model.item.path)
            let verificationStatus = verification.status(for: model.item.path, signature: model.item.signature)
            let runError: String? = {
                if isServing || isQueued { return nil }
                if case .inProgress = verificationStatus { return nil }
                return verification.runError(for: model.item.path)
            }()
            let status = LibraryRowStatus.resolve(readiness: readiness, verification: verificationStatus)
            let title = isServing ? "Serving" : (isQueued ? "Queued" : (runError != nil ? "Check error" : status.title))
            let detail = isServing
                ? "Serving · " + status.summary
                : (isQueued ? "Queued for verification" : (runError.map { "Verification error: \($0)" } ?? status.summary))
            let foregroundColor = prominence == .increased
                ? WorkbenchColor.onSelection
                : (isServing ? WorkbenchColor.success : (isQueued ? WorkbenchStatus.ready.color : (runError != nil ? WorkbenchStatus.warning.color : status.color)))
            HStack(spacing: WorkbenchSpacing.xxs) {
                if isServing {
                    Circle()
                        .fill(foregroundColor)
                        .frame(width: WorkbenchSize.Library.servingDot, height: WorkbenchSize.Library.servingDot)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .lineLimit(1)
                    .font(WorkbenchTypography.body)
                    .foregroundStyle(foregroundColor)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(detail)
            .help(detail)
        }
    }
}

struct LibraryRoleCell: View {
    let row: LibraryRow
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Text(row.assignedRoleTitle.isEmpty ? "—" : row.assignedRoleTitle)
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : (row.assignedRoleTitle.isEmpty ? WorkbenchColor.muted : WorkbenchColor.ink))
            .lineLimit(1)
    }
}

struct LibrarySourceCell: View {
    let row: LibraryRow
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Text(row.sourceTitle.isEmpty ? "—" : row.sourceTitle)
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.muted)
            .lineLimit(1)
    }
}

struct LibraryUpdateCell: View {
    let row: LibraryRow
    var hasCheckedUpstream: Bool = true
    let onReviewUpdate: (String, UUID?, String?) -> Void
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        if row.updateSortKey == 0, let repo = row.updateRepo {
            Button("Update…") {
                onReviewUpdate(repo, row.updateAlertID, row.modelPath)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .tint(WorkbenchColor.warning)
            .help("Review newer revision for \(repo)")
        } else if row.updateSortKey == 1 {
            Text(hasCheckedUpstream ? "Up to date" : "Tracked")
                .font(WorkbenchTypography.metadata)
                .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.muted)
                .lineLimit(1)
        } else {
            Text("—")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
        }
    }
}

struct LibraryQuantCell: View {
    let row: LibraryRow
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Text(row.quantization)
            .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.ink)
            .font(WorkbenchTypography.tabular)
            .lineLimit(1)
    }
}

struct LibrarySizeCell: View {
    let row: LibraryRow
    let largestLeafBytes: Int64
    @Environment(\.backgroundProminence) private var prominence

    init(row: LibraryRow, largestLeafBytes: Int64 = 0) {
        self.row = row
        self.largestLeafBytes = largestLeafBytes
    }

    private var number: some View {
        Text(LibraryTablePresentation.byteCount(row.bytes))
            .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.ink)
            .font(WorkbenchTypography.tabular)
            .lineLimit(1)
    }

    private var hasBar: Bool { row.isLeaf && largestLeafBytes > 0 }

    var body: some View {
        if hasBar {
            HStack(spacing: WorkbenchSpacing.xs) {
                bar
                Spacer(minLength: 0)
                number
            }
        } else {
            number.frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var bar: some View {
        let fraction = min(1, max(0, Double(row.bytes) / Double(largestLeafBytes)))
        let increased = prominence == .increased
        return Capsule()
            .fill(increased ? WorkbenchColor.onSelection.opacity(.stroke) : WorkbenchColor.well)
            .frame(width: WorkbenchSize.Library.sizeBarWidth, height: WorkbenchSize.Library.sizeBarHeight)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(increased ? WorkbenchColor.onSelection : WorkbenchColor.muted)
                    .frame(width: WorkbenchSize.Library.sizeBarWidth * fraction)
            }
            .accessibilityHidden(true)
    }
}

struct LibraryModifiedCell: View {
    let row: LibraryRow
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Text(LibraryTablePresentation.modifiedText(row.modifiedAt))
            .font(WorkbenchTypography.secondaryTabular)
            .foregroundStyle(prominence == .increased ? WorkbenchColor.onSelection : WorkbenchColor.muted)
            .lineLimit(1)
    }
}

/// The Fits now cell. The only table view that observes the memory monitor:
/// a probe re-evaluates these cells and nothing else in the Library.
struct LibraryFitCell: View {
    let row: LibraryRow
    @ObservedObject var resources: SystemResourceMonitor
    let reserveGB: Double
    let hardware: HardwareProfile
    let showsGauge: Bool
    /// The bar alone when there is an estimate; the verdict stays in the help and the label.
    var gaugeOnly = false
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        if !row.isBucket,
           let fit = LibraryFitPresentation.best(
               of: row.fitModels,
               memory: resources.memory,
               hasProbed: resources.hasProbed,
               contextTokens: resources.contextTokens,
               reserveGB: reserveGB,
               hardware: hardware
           ) {
            LibraryFitContent(fit: fit, showsGauge: showsGauge, isProminent: prominence == .increased, gaugeOnly: gaugeOnly)
        }
    }
}

struct LibraryFitContent: View {
    let fit: LibraryFitPresentation
    let showsGauge: Bool
    let isProminent: Bool
    var gaugeOnly = false

    private var wordStyle: Color {
        if isProminent { return WorkbenchColor.onSelection }
        switch fit.tone {
        case .tight, .wontFit: return fit.tone.color
        case .fits: return WorkbenchColor.ink
        case .neutral: return WorkbenchColor.muted
        }
    }

    private var word: some View {
        Text(fit.word)
            .font(WorkbenchTypography.body)
            .foregroundStyle(wordStyle)
            .lineLimit(1)
            .redacted(reason: fit.state == .redacted ? .placeholder : [])
    }

    private var hasGauge: Bool { fit.state == .estimated || fit.state == .redacted }

    var body: some View {
        Group {
            if gaugeOnly && hasGauge {
                gauge
            } else if showsGauge && hasGauge {
                HStack(spacing: WorkbenchSpacing.xs) {
                    gauge
                    word
                }
            } else {
                word
            }
        }
        .help(fit.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(fit.accessibilityLabel)
    }

    private var gauge: some View {
        let trackColor = isProminent ? WorkbenchColor.onSelection.opacity(.stroke) : WorkbenchColor.well
        let fillColor = isProminent ? WorkbenchColor.onSelection : fit.tone.color
        let fill = min(1, max(0, fit.fill ?? 0))
        return Canvas { context, size in
            let radius = size.height / 2
            let trackPath = SwiftUI.Path(roundedRect: CGRect(origin: .zero, size: size), cornerSize: CGSize(width: radius, height: radius))
            context.fill(trackPath, with: .color(trackColor))
            if fill > 0 {
                context.clip(to: trackPath)
                let fillWidth = size.width * fill
                let fillPath = SwiftUI.Path(roundedRect: CGRect(x: 0, y: 0, width: fillWidth, height: size.height),
                                            cornerSize: CGSize(width: radius, height: radius))
                context.fill(fillPath, with: .color(fillColor))
            }
        }
        .frame(minWidth: WorkbenchSize.Library.fitGaugeMinimum, maxWidth: WorkbenchSize.Library.fitGaugeMaximum)
        .frame(height: WorkbenchSize.Library.fitGaugeHeight)
        .workbenchAnimation(WorkbenchMotion.standard, value: fit.animationKey)
    }
}
