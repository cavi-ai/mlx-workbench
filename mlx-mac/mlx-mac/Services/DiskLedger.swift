import Foundation

// MARK: - DiskLedger
//
// Reclaim's model view: one row per model, with every version of it the scan
// found across MLX folders, GGUF files, the Hugging Face cache and Ollama.
// Versions share the engine's architecture family and its model key, so
// fine-tunes of one base model stay apart. Bytes are counted once per file on
// disk, so shared blobs and hard links never inflate a total or a saving.

struct DiskCopy: Identifiable, Hashable {
    let item: StoredModel
    let lastUsed: Date?
    /// Serving, preferred or otherwise claimed: never offered for removal.
    let isProtected: Bool
    /// The scan found identical weights in another copy.
    let isIdentical: Bool
    var id: String { item.path }
    var isEligible: Bool { item.kind != "asset" || isIdentical }
}

/// Every stored version of one model.
struct DiskModel: Identifiable, Hashable {
    enum KeepReason: Hashable {
        case chosen
        case used(Date)
        case protected
        case verified
    }

    let id: String
    let name: String
    /// Kept version first, then the largest.
    let copies: [DiskCopy]
    /// Set only with a reason: chosen, used here, or serving.
    let keep: String?
    let keepReason: KeepReason?
    /// Every file of every version, once.
    let bytes: Int64
    /// Bytes freed by keeping one version (the kept one, else the largest) and removing the others that are not protected.
    let couldFree: Int64
    let lastUsed: Date?
    let stores: [String]

    /// Versions a person may select for removal.
    var removable: [DiskCopy] { copies.filter { $0.id != keep && !$0.isProtected && $0.isEligible } }
    /// Versions `couldFree` counts: all but the kept or largest one.
    var extras: [DiskCopy] {
        guard copies.count > 1 else { return [] }
        let stays = keep ?? copies.first?.id
        return copies.filter { $0.id != stays && !$0.isProtected && $0.isEligible }
    }
}

/// One thing Reclaim recommends, with the evidence behind it and the exact bytes it frees.
struct DiskSuggestion: Identifiable, Hashable {
    enum Kind: Int, Hashable {
        /// The same weights stored more than once.
        case identical
        /// One version is used, serving or chosen; the others are not used.
        case otherVersions
        /// Several versions, none used: a person picks the one to keep.
        case chooseVersion
        /// A model with no recent use here.
        case notUsed
    }

    let kind: Kind
    let modelID: String
    let name: String
    let detail: String
    /// Paths the suggestion removes; empty when a person must choose first.
    let remove: [String]
    /// Freed by `remove`; for `chooseVersion`, freed by keeping the largest version.
    let bytes: Int64

    var reasonTitle: String {
        switch kind {
        case .identical: "Exact duplicate"
        case .otherVersions: "Extra versions"
        case .chooseVersion: "Multiple versions"
        case .notUsed: "Not recently served"
        }
    }

    var id: String { "\(kind.rawValue):\(modelID):\(remove.sorted().joined(separator: "|"))" }
}

enum DiskFilter: String, CaseIterable, Identifiable {
    case all, redundant, unused, identical
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All models"
        case .redundant: "Several versions"
        case .unused: "Not used recently"
        case .identical: "Identical copies"
        }
    }
}

enum DiskLedger {
    /// Smallest model `notUsed` suggests removing.
    static let suggestionFloorBytes: Int64 = 1_000_000_000

    struct HolderIndex {
        let itemsByPath: [String: StoredModel]
        let orderByPath: [String: Int]
        let holdersByFileID: [String: Set<String>]
        let repositoryByPath: [String: String]
        let pathsByRepository: [String: [String]]

        init(items: [StoredModel]) {
            var itemsByPath: [String: StoredModel] = [:]
            itemsByPath.reserveCapacity(items.count)
            var orderByPath: [String: Int] = [:]
            orderByPath.reserveCapacity(items.count)
            var holdersByFileID: [String: Set<String>] = [:]
            var repositoryByPath: [String: String] = [:]
            var pathsByRepository: [String: [String]] = [:]

            for (position, item) in items.enumerated() {
                if itemsByPath[item.path] == nil {
                    itemsByPath[item.path] = item
                    orderByPath[item.path] = position
                }
                for file in item.files {
                    holdersByFileID[file.id, default: []].insert(item.path)
                }
                if let repository = DiskLedger.cacheRepository(item) {
                    repositoryByPath[item.path] = repository
                    pathsByRepository[repository, default: []].append(item.path)
                }
            }

            self.itemsByPath = itemsByPath
            self.orderByPath = orderByPath
            self.holdersByFileID = holdersByFileID
            self.repositoryByPath = repositoryByPath
            self.pathsByRepository = pathsByRepository
        }

        func expanded(_ paths: Set<String>) -> Set<String> {
            guard !paths.isEmpty, !pathsByRepository.isEmpty else { return paths }
            var result = paths
            for path in paths {
                if let repository = repositoryByPath[path], let siblings = pathsByRepository[repository] {
                    result.formUnion(siblings)
                }
            }
            return result
        }

        func freedBytes(removing paths: Set<String>) -> Int64 {
            let removed = expanded(paths)
            guard !removed.isEmpty else { return 0 }
            let orderedRemoved = removed.sorted { (orderByPath[$0] ?? Int.max) < (orderByPath[$1] ?? Int.max) }
            var counted = Set<String>()
            var total: Int64 = 0
            for path in orderedRemoved {
                guard let item = itemsByPath[path] else { continue }
                for file in DiskLedger.removedFiles(of: item) where counted.insert(file.id).inserted {
                    if let holders = holdersByFileID[file.id], holders.isSubset(of: removed) {
                        total += file.bytes
                    }
                }
            }
            return total
        }
    }

    static func models(
        storage: ScanStorage,
        families: [ModelFamily],
        duplicates: [DuplicateGroup] = [],
        lastUsedByPath: [String: Date] = [:],
        protectedPaths: Set<String> = [],
        keep overrides: [String: String] = [:],
        holderIndex: HolderIndex? = nil
    ) -> [DiskModel] {
        let index = holderIndex ?? HolderIndex(items: storage.items)
        let itemsByPath = index.itemsByPath
        var verifiedAssets: [String: DuplicateGroup] = [:]
        for group in duplicates where group.kind == "exact" && group.verification == "full_sha256" {
            guard let identity = group.identity, identity.hasPrefix("asset:sha256:"),
                  let keep = group.keep, group.sources.contains(keep) else { continue }
            let digest = String(identity.dropFirst("asset:sha256:".count))
            let paths = group.sources
            guard digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                  paths.count >= 2, paths.allSatisfy({ path in
                      guard let item = itemsByPath[path] else { return false }
                      return item.kind == "asset" && item.asset?.sha256 == digest && item.asset?.nlink == 1 && item.files.count == 1
                  }), Set(paths.compactMap { itemsByPath[$0]?.files.first?.id }).count == paths.count else { continue }
            for path in paths { verifiedAssets[path] = group }
        }
        var identicalPaths = Set<String>()
        for group in duplicates where group.kind == "exact" && group.verification != "full_sha256" {
            let sources = Set(group.sources)
            if sources.count > 1 { identicalPaths.formUnion(sources) }
        }
        var familyOf: [String: String] = [:]
        for family in families { for path in family.members where familyOf[path] == nil { familyOf[path] = family.familyID } }
        var groups: [String: [StoredModel]] = [:]
        var order: [String] = []
        for item in storage.items {
            let family = familyOf[item.path] ?? "path:" + item.path
            let key = item.kind == "asset" ? (verifiedAssets[item.path]?.identity ?? "asset-path:" + item.path)
                : "model:" + family + "|" + (item.modelKey.flatMap { $0.isEmpty ? nil : $0 } ?? item.path)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(item)
        }
        return order.compactMap { id in
            guard let members = groups[id] else { return nil }
            let paths = Set(members.map(\.path))
            let copies = members.map { item in
                DiskCopy(item: item, lastUsed: lastUsedByPath[item.path],
                         isProtected: isProtected(item.path, by: protectedPaths),
                         isIdentical: item.kind == "asset" ? verifiedAssets[item.path] != nil
                             : identicalPaths.contains(item.path))
            }
            let chosen = overrides[id].flatMap { paths.contains($0) ? $0 : nil }
            let verifiedKeep = members.first.flatMap { verifiedAssets[$0.path]?.keep }.flatMap { paths.contains($0) ? $0 : nil }
            let kept = chosen.map { ($0, DiskModel.KeepReason.chosen) }
                ?? defaultKeep(copies) ?? verifiedKeep.map { ($0, DiskModel.KeepReason.verified) }
            let ordered = copies.sorted { lhs, rhs in
                if (lhs.id == kept?.0) != (rhs.id == kept?.0) { return lhs.id == kept?.0 }
                return lhs.item.bytes == rhs.item.bytes ? lhs.id < rhs.id : lhs.item.bytes > rhs.item.bytes
            }
            let stays = kept?.0 ?? ordered.first?.id
            let extras = ordered.count > 1 ? ordered.filter { $0.id != stays && !$0.isProtected && $0.isEligible }.map(\.id) : []
            return DiskModel(
                id: id, name: displayName(members), copies: ordered, keep: kept?.0, keepReason: kept?.1,
                bytes: uniqueBytes(members.flatMap(\.files)),
                couldFree: index.freedBytes(removing: Set(extras)),
                lastUsed: copies.compactMap(\.lastUsed).max(),
                stores: Array(Set(members.map(\.store))).sorted()
            )
        }
    }

    static func filter(_ models: [DiskModel], by filter: DiskFilter, staleBefore: Date) -> [DiskModel] {
        switch filter {
        case .all: models
        case .redundant: models.filter { $0.copies.count > 1 }
        case .unused: models.filter { model in
            model.copies.allSatisfy { $0.item.kind != "asset" } && !model.copies.contains(where: \.isProtected)
                && (model.lastUsed.map { $0 < staleBefore } ?? true)
        }
        case .identical: models.filter { $0.copies.contains(where: \.isIdentical) }
        }
    }

    // MARK: Suggestions

    /// What to remove and why, largest saving first after identical copies.
    /// `modifiedByPath` dates a model with no recorded use by when its files last changed.
    static func suggestions(
        models: [DiskModel],
        items: [StoredModel],
        duplicates: [DuplicateGroup],
        staleBefore: Date,
        modifiedByPath: [String: Date] = [:],
        now: Date = Date(),
        holderIndex: HolderIndex? = nil
    ) -> [DiskSuggestion] {
        let index = holderIndex ?? HolderIndex(items: items)
        let copies = Dictionary(models.flatMap { model in model.copies.map { ($0.id, (model, $0)) } },
                                uniquingKeysWith: { first, _ in first })
        var claimed = Set<String>()
        var found: [DiskSuggestion] = []

        for group in duplicates where group.kind == "exact" {
            guard let originalKeep = group.keep, let entry = copies[originalKeep] else { continue }
            let model = entry.0
            let isAsset = entry.1.item.kind == "asset"
            if isAsset && (group.verification != "full_sha256" || !entry.1.isIdentical) { continue }
            let keep = isAsset ? (model.keep ?? originalKeep) : originalKeep
            guard let kept = copies[keep]?.1 else { continue }
            let remove = Array(Set(isAsset ? group.sources : (group.redundant ?? group.sources)).subtracting([keep]))
                .filter { copies[$0].map { (!isAsset || $0.0.id == model.id) && !$0.1.isProtected && $0.1.isEligible } ?? false }.sorted()
            claimed.formUnion(group.sources)
            let bytes = index.freedBytes(removing: Set(remove))
            guard !remove.isEmpty, bytes > 0 else { continue }
            let count = isAsset ? model.copies.count : remove.count + 1
            found.append(DiskSuggestion(
                kind: .identical, modelID: model.id, name: model.name,
                detail: "Exact duplicate weights stored \(count) times. Removing extras keeps the copy in \(place(kept.item)).",
                remove: remove, bytes: bytes))
        }

        for model in models where model.copies.count > 1 && model.copies.allSatisfy({ $0.item.kind != "asset" }) {
            let open = model.copies.filter { !claimed.contains($0.id) }
            if (model.keepReason == .chosen || model.keepReason == .protected), let keep = model.keep,
               let kept = model.copies.first(where: { $0.id == keep }) {
                let remove = open.filter { $0.id != keep && !$0.isProtected && $0.isEligible }
                let bytes = index.freedBytes(removing: Set(remove.map(\.id)))
                guard !remove.isEmpty, bytes > 0 else { continue }
                let reasonIntro = model.keepReason == .protected
                    ? "Currently serving or protected: \(versionLabel(kept.item, model: model)) in \(place(kept.item)). These other formats or quantizations can be removed."
                    : "You marked \(versionLabel(kept.item, model: model)) to keep. Review the other formats or quantizations before removing."
                found.append(DiskSuggestion(kind: .otherVersions, modelID: model.id, name: model.name,
                    detail: reasonIntro,
                    remove: remove.map(\.id).sorted(), bytes: bytes))
            } else if open.count > 1, model.couldFree > 0 {
                let labels = model.copies.map { "\(versionLabel($0.item, model: model)) \(ReclaimFormat.byteCount($0.item.bytes))" }
                found.append(DiskSuggestion(kind: .chooseVersion, modelID: model.id, name: model.name,
                    detail: "You have \(model.copies.count) versions in different formats or quantizations (\(labels.joined(separator: " · "))). Keep all if you need different quality or speed trade-offs, or expand below to mark one to keep.",
                    remove: [], bytes: model.couldFree))
            }
        }

        return found.sorted { lhs, rhs in
            if (lhs.kind == .identical) != (rhs.kind == .identical) { return lhs.kind == .identical }
            return lhs.bytes == rhs.bytes ? lhs.id < rhs.id : lhs.bytes > rhs.bytes
        }
    }

    // MARK: Names

    /// A trailing format or quantization label, as the engine strips it from model names.
    private static let quantSuffix =
        #"[-_.](?:mlx|vq|\d+(?:\.\d+)?-?bits?|\d+(?:\.\d+)?bpw|bf16|fp16|f16|fp32|f32|mxfp[48]|nvfp4|q[2-8](?:_[0-9a-z]+)*)$"#

    /// A model name without its file extension and trailing quantization labels.
    static func stem(_ name: String) -> String {
        var stem = name.lowercased().hasSuffix(".gguf") ? String(name.dropLast(5)) : name
        while let range = stem.range(of: quantSuffix, options: [.regularExpression, .caseInsensitive]),
              range.lowerBound > stem.startIndex {
            stem.removeSubrange(range)
        }
        return stem
    }

    /// The shortest stem among the non-Ollama versions, else among all.
    static func displayName(_ members: [StoredModel]) -> String {
        let named = members.filter { $0.kind != "ollama" }
        let stems = (named.isEmpty ? members : named).map { stem($0.name) }
        return stems.min { ($0.count, $0) < ($1.count, $1) } ?? members.first?.name ?? ""
    }

    /// How one version differs from the others: its format, quantization and store.
    static func versionLabel(_ item: StoredModel, model: DiskModel) -> String {
        if item.store == "ollama" { return "Ollama " + item.name }
        var name = item.name.lowercased().hasSuffix(".gguf") ? String(item.name.dropLast(5)) : item.name
        if name.lowercased().hasPrefix(model.name.lowercased()) { name.removeFirst(model.name.count) }
        let label = name.trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
        let format = (item.format ?? item.kind).uppercased()
        let base = label.isEmpty ? format : (label.uppercased().hasPrefix(format) ? label : format + " " + label)
        return item.store == "huggingface" ? base + " (Hugging Face cache)" : base
    }

    private static func place(_ item: StoredModel) -> String {
        switch item.store {
        case "huggingface": "the Hugging Face cache"
        case "ollama": "Ollama"
        default: URL(fileURLWithPath: item.path).deletingLastPathComponent().lastPathComponent
        }
    }

    // MARK: Bytes

    /// Bytes that leave the disk when these copies go. A file shared with a
    /// copy that stays is not freed; removing a Hugging Face snapshot takes
    /// its whole cache repository with it.
    static func freedBytes(removing paths: Set<String>, items: [StoredModel]) -> Int64 {
        HolderIndex(items: items).freedBytes(removing: paths)
    }

    static func freedBytes(removing paths: Set<String>, index: HolderIndex) -> Int64 {
        index.freedBytes(removing: paths)
    }

    /// Selected copies plus every snapshot that shares a selected snapshot's cache repository.
    static func expanded(_ paths: Set<String>, items: [StoredModel]) -> Set<String> {
        let repositories = Set(items.filter { paths.contains($0.path) }.compactMap(cacheRepository))
        return paths.union(items.filter { cacheRepository($0).map(repositories.contains) ?? false }.map(\.path))
    }

    /// The `models--…` directory holding a Hugging Face snapshot.
    static func cacheRepository(_ item: StoredModel) -> String? {
        guard item.store == "huggingface" else { return nil }
        var url = URL(fileURLWithPath: item.path)
        while url.path != "/" {
            if url.lastPathComponent.hasPrefix("models--") { return url.path }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// Files a removal moves: a GGUF copy moves its GGUF files and leaves
    /// notes beside them; folders, cache repositories and Ollama models move whole.
    static func removedFiles(of item: StoredModel) -> [StoredFile] {
        item.kind == "gguf" ? item.files.filter { $0.path.lowercased().hasSuffix(".gguf") } : item.files
    }

    static func uniqueBytes(_ files: [StoredFile]) -> Int64 {
        var seen = Set<String>()
        return files.reduce(0) { total, file in seen.insert(file.id).inserted ? total + file.bytes : total }
    }

    static func isProtected(_ path: String, by protected: Set<String>) -> Bool {
        protected.contains { entry in
            guard entry.hasPrefix("/") else { return HFRepoID.forPath(path) == entry }
            return Quarantine.isWithin(path, parent: entry) || Quarantine.isWithin(entry, parent: path)
        }
    }

    /// Protect a claimed version; usage history never chooses the keeper.
    private static func defaultKeep(_ copies: [DiskCopy]) -> (String, DiskModel.KeepReason)? {
        if let held = copies.first(where: \.isProtected) { return (held.id, .protected) }
        return nil
    }
}
