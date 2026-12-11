import Darwin
import Foundation
import os

enum ModelLibraryBuilder {
    private struct SignatureCacheKey: Hashable, Sendable {
        let canonicalPath: String
        let dirMtimeSec: Int
        let dirMtimeNS: Int
        let dirCtimeSec: Int
        let dirCtimeNS: Int
        let bytes: Int64
    }

    private static let signatureCache = OSAllocatedUnfairLock(initialState: [SignatureCacheKey: String]())
    private static let maxSignatureCacheEntries = 2048

    static func clearSignatureCache() {
        signatureCache.withLock { $0.removeAll(keepingCapacity: false) }
    }

    static func build(scan: ScanResult, hardware: HardwareProfile, now: Date) -> LibrarySnapshot {
        build(
            scan: scan,
            hardware: hardware,
            now: now,
            footprint: { directoryFootprint(at: $0) },
            computeSignature: { try ManagedModelInstallStore.signature(path: $0) }
        )
    }

    static func build(
        scan: ScanResult,
        hardware: HardwareProfile,
        now: Date,
        footprint: (String) -> (bytes: Int64, modifiedAt: Int?),
        computeSignature: (String) throws -> String
    ) -> LibrarySnapshot {
        let duplicatePaths = redundantDuplicatePaths(in: scan.duplicates)
        let pendingPaths = Set(scan.pending)
        let models = buildModels(
            scan: scan,
            duplicatePaths: duplicatePaths,
            pendingPaths: pendingPaths,
            footprint: footprint,
            computeSignature: computeSignature
        )
        let groups = buildGroups(from: models)
        // Total storage counts every displayed model — GGUF sources and MLX
        // outputs alike. scan.models alone would show Zero KB for a library
        // that is entirely converted/HF-cache outputs.
        let pathBytes = uniquePathBytes(for: models.map(\.item))

        return LibrarySnapshot(
            models: models,
            groups: groups,
            hardware: hardware,
            totalBytes: pathBytes.values.reduce(0, +),
            reclaimableBytes: reclaimableBytes(
                duplicates: scan.duplicates,
                pathBytes: pathBytes
            ),
            generatedAt: now
        )
    }

    private static func buildModels(
        scan: ScanResult,
        duplicatePaths: Set<String>,
        pendingPaths: Set<String>,
        footprint: (String) -> (bytes: Int64, modifiedAt: Int?),
        computeSignature: (String) throws -> String
    ) -> [LibraryModel] {
        var storageBytesByPath: [String: Int64] = [:]
        if let items = scan.storage?.items {
            storageBytesByPath.reserveCapacity(items.count * 2)
            for stored in items where stored.bytes > 0 {
                storageBytesByPath[stored.path] = stored.bytes
                let standardized = URL(fileURLWithPath: stored.path).standardizedFileURL.path
                if storageBytesByPath[standardized] == nil {
                    storageBytesByPath[standardized] = stored.bytes
                }
            }
        }
        func projectorIdentity(path: String, bytes: Int64) -> MLXOutput.Projector {
            let path = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
            return MLXOutput.Projector(path: path, bytes: bytes)
        }
        var outputsByProjector: [MLXOutput.Projector: [String]] = [:]
        for output in scan.outputs {
            guard let projector = output.projector else { continue }
            let identity = projectorIdentity(path: projector.path, bytes: projector.bytes)
            outputsByProjector[identity, default: []].append(output.path)
        }
        let scannedOutputs = Set(scan.outputs.map(\.path))
        let ggufModels = scan.models.map { item in
            var projectorOutputs: [String]? = nil
            if item.isCompanion {
                let identity = projectorIdentity(path: item.path, bytes: item.bytes)
                projectorOutputs = uniqueStrings((outputsByProjector[identity] ?? []) + item.outputs.filter(scannedOutputs.contains))
            }
            return LibraryModel(
                item: item,
                normalizedFamilyKey: normalizedFamilyKey(
                    modelKey: item.modelKey,
                    path: item.path,
                    fallbackName: item.name
                ),
                displayName: displayName(path: item.path, fallbackName: item.name),
                readiness: readiness(
                    for: item,
                    projectorOutputs: projectorOutputs,
                    duplicatePaths: duplicatePaths,
                    pendingPaths: pendingPaths
                ),
                outputPaths: item.isCompanion ? [] : nil,
                projectorOutputPaths: projectorOutputs
            )
        }
        let outputModels = scan.outputs.map { output in
            let config = configObject(at: output.path)
            let resolvedFootprint: (bytes: Int64, modifiedAt: Int?)
            if let scannedBytes = scannedOutputBytes(for: output.path, in: storageBytesByPath), scannedBytes > 0 {
                resolvedFootprint = (bytes: scannedBytes, modifiedAt: directoryModifiedAt(at: output.path))
            } else {
                resolvedFootprint = footprint(output.path)
            }
            let signature = cachedSignature(for: output.path, bytes: resolvedFootprint.bytes, compute: computeSignature)
                ?? output.provenance
            let readiness: ModelReadiness = output.backend?.installed == false ? .needsRuntime : .ready
            let item = ModelItem(
                path: output.path,
                name: output.name,
                bytes: resolvedFootprint.bytes,
                modifiedAt: resolvedFootprint.modifiedAt,
                shard: nil,
                modelKey: output.modelKey,
                architecture: configModelType(config),
                quantization: output.quantization.map { "q\($0.bits)" } ?? output.precision,
                parameters: nil,
                structure: nil,
                signature: signature,
                companion: nil,
                readable: true,
                status: readiness == .ready ? "ready" : "needs_runtime",
                outputs: [output.path],
                tensorCount: nil,
                error: nil,
                task: output.task,
                draft: configDraft(config),
                servingRuntime: output.runtime,
                backend: output.backend,
                splashFamily: output.splashFamily
            )
            return LibraryModel(
                item: item,
                normalizedFamilyKey: normalizedFamilyKey(
                    modelKey: output.modelKey,
                    path: output.path,
                    fallbackName: output.name
                ),
                displayName: displayName(path: output.path, fallbackName: output.name),
                readiness: readiness,
                sourcePaths: [output.path],
                outputPaths: [output.path],
                evidence: outputEvidence(for: output)
            )
        }

        return (ggufModels + outputModels).sorted(by: modelSort)
    }

    private static func buildGroups(from models: [LibraryModel]) -> [ModelGroup] {
        Dictionary(grouping: models, by: \.normalizedFamilyKey)
            .map { key, variants in
                ModelGroup(
                    variants: variants.sorted(by: modelSort),
                    normalizedModelKey: key
                )
            }
            .sorted(by: groupSort)
    }

    private static func outputEvidence(for output: MLXOutput) -> [String] {
        var evidence = [
            "path=\(output.path)",
            output.backend?.installed == false ? "status=needs_runtime" : "status=ready",
            output.runtime == "strata" ? "origin=strata_profile" : "origin=mlx_output",
        ]
        if let runtime = output.runtime { evidence.append("runtime=\(runtime)") }
        if let backend = output.backend {
            evidence.append("backend=\(backend.id)\(backend.installed ? "" : " (not installed)")")
        }
        if let modelKey = output.modelKey?.trimmingCharacters(in: .whitespacesAndNewlines), !modelKey.isEmpty {
            evidence.append("model_key=\(modelKey)")
        }
        if let provenance = output.provenance?.trimmingCharacters(in: .whitespacesAndNewlines), !provenance.isEmpty {
            evidence.append("provenance=\(provenance)")
        }
        if let quantization = output.quantization {
            evidence.append("quant_bits=\(quantization.bits)")
        }
        return evidence
    }

    private static func readiness(
        for item: ModelItem,
        projectorOutputs: [String]?,
        duplicatePaths: Set<String>,
        pendingPaths: Set<String>
    ) -> ModelReadiness {
        let status = normalizedToken(item.status)

        if status.contains("quarantine") || item.path.localizedCaseInsensitiveContains("/quarantine/") {
            return .quarantined
        }
        if item.readable == false || !(item.error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            return .unsupported
        }
        if !(item.shard?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || ["incompletecache", "cacheincomplete", "incomplete", "partial", "shard"].contains(status) {
            return .incompleteCache
        }
        if ["missingruntime", "needsruntime", "runtimemissing"].contains(status) {
            return .needsRuntime
        }
        if let projectorOutputs {
            return projectorOutputs.isEmpty ? .companion : .ready
        }
        if item.isUnsupportedDraft {
            return .companion
        }
        if duplicatePaths.contains(item.path) {
            return .duplicate
        }
        if ["ready", "converted", "available"].contains(status) || !item.outputs.isEmpty {
            return .ready
        }
        if pendingPaths.contains(item.path) || ["needsconversion", "pending", "queued", "conversionpending"].contains(status) {
            return .needsConversion
        }
        return .unsupported
    }

    private static func reclaimableBytes(
        duplicates: [DuplicateGroup],
        pathBytes: [String: Int64]
    ) -> Int64 {
        var countedPaths = Set<String>()
        var total: Int64 = 0

        for group in duplicates {
            let redundantPaths = candidateRedundantPaths(in: group)
            var visibleRedundantBytes: Int64 = 0
            var newlyCountedVisibleBytes: Int64 = 0

            for path in redundantPaths {
                guard let bytes = pathBytes[path] else {
                    continue
                }

                visibleRedundantBytes += bytes

                if countedPaths.insert(path).inserted {
                    newlyCountedVisibleBytes += bytes
                }
            }

            total += newlyCountedVisibleBytes

            if let authoritativeBytes = group.reclaimableBytes {
                total += max(0, authoritativeBytes - visibleRedundantBytes)
            }
        }

        return total
    }

    private static func uniquePathBytes(for items: [ModelItem]) -> [String: Int64] {
        var result: [String: Int64] = [:]
        for item in items where result[item.path] == nil {
            result[item.path] = item.bytes
        }
        return result
    }

    private static func redundantDuplicatePaths(in groups: [DuplicateGroup]) -> Set<String> {
        Set(groups.flatMap(candidateRedundantPaths))
    }

    private static func candidateRedundantPaths(in group: DuplicateGroup) -> [String] {
        let keep = group.keep?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPaths = (group.redundant ?? group.paths).filter { path in
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            return trimmed != keep
        }
        return uniqueStrings(rawPaths)
    }

    private static func normalizedFamilyKey(modelKey: String?, path: String, fallbackName: String) -> String {
        if let modelKey = modelKey?.trimmingCharacters(in: .whitespacesAndNewlines), !modelKey.isEmpty {
            return normalizedToken(modelKey)
        }

        // HF-cache snapshots live at …/hub/models--org--name/snapshots/<rev>;
        // the revision hash must never become the family identity.
        if let repoID = HFRepoID.forPath(path) {
            return normalizedToken(repoID)
        }

        let pathCandidate = normalizedToken(cleanedFamilyStem(from: path))
        if !pathCandidate.isEmpty {
            return pathCandidate
        }

        let nameCandidate = normalizedToken(cleanedFamilyStem(from: fallbackName))
        if !nameCandidate.isEmpty {
            return nameCandidate
        }

        return normalizedToken(path)
    }

    private static func displayName(path: String, fallbackName: String) -> String {
        if let managed = ManagedModelInstallStore.presentationIdentity(path: path) { return managed.displayName }
        // HF-cache snapshots name their revision hash; the repo id is the
        // identity the user recognizes.
        if let repoID = HFRepoID.forPath(path) {
            return repoID
        }

        let trimmedName = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            return trimmedName
        }

        let stem = cleanedFamilyStem(from: path)
        return stem.isEmpty ? path : stem
    }

    /// Byte size of a model directory. HF-cache snapshots symlink into a
    /// shared blobs dir and the links themselves report zero, so symlink
    /// destinations are resolved; broken links contribute nothing.
    /// Total file bytes and the newest file modification time (Unix seconds)
    /// beneath an output folder; cache symlinks count their resolved blob.
    static func directoryFootprint(at path: String, fileManager: FileManager = .default) -> (bytes: Int64, modifiedAt: Int?) {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return (0, nil) }
        guard isDirectory.boolValue else {
            let values = try? url.resourceValues(forKeys: keys)
            return (Int64(values?.fileSize ?? 0), values?.contentModificationDate.map { Int($0.timeIntervalSince1970) })
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return (0, nil) }
        var total: Int64 = 0
        var newest: Date?
        for case let item as URL in enumerator {
            var values = try? item.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: item.path) else { continue }
                let resolved = URL(fileURLWithPath: destination, relativeTo: item.deletingLastPathComponent())
                    .standardizedFileURL
                values = try? resolved.resourceValues(forKeys: keys)
            }
            guard let size = values?.fileSize else { continue }
            total += Int64(size)
            if let date = values?.contentModificationDate, newest.map({ date > $0 }) ?? true {
                newest = date
            }
        }
        return (total, newest.map { Int($0.timeIntervalSince1970) })
    }

    private static func scannedOutputBytes(for path: String, in storageBytesByPath: [String: Int64]) -> Int64? {
        if let direct = storageBytesByPath[path] { return direct }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return storageBytesByPath[standardized]
    }

    private static func directoryModifiedAt(at path: String) -> Int? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Int(info.st_mtimespec.tv_sec)
    }

    private static func cachedSignature(
        for path: String,
        bytes: Int64,
        compute: (String) throws -> String
    ) -> String? {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        var dirInfo = stat()
        guard stat(canonical, &dirInfo) == 0 else {
            return try? compute(path)
        }
        let key = SignatureCacheKey(
            canonicalPath: canonical,
            dirMtimeSec: Int(dirInfo.st_mtimespec.tv_sec),
            dirMtimeNS: Int(dirInfo.st_mtimespec.tv_nsec),
            dirCtimeSec: Int(dirInfo.st_ctimespec.tv_sec),
            dirCtimeNS: Int(dirInfo.st_ctimespec.tv_nsec),
            bytes: bytes
        )
        if let cached = signatureCache.withLock({ $0[key] }) {
            return cached
        }
        guard let computed = try? compute(path) else { return nil }
        signatureCache.withLock { cache in
            if cache.count >= maxSignatureCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = computed
        }
        return computed
    }

    /// The output's config.json, read once at build time; absence is fine.
    private static func configObject(at path: String) -> [String: Any]? {
        let configURL = URL(fileURLWithPath: path).appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Architecture from the config (`model_type`), when the scan didn't report one.
    private static func configModelType(_ object: [String: Any]?) -> String? {
        guard let object else { return nil }
        if let modelType = object["model_type"] as? String, !modelType.isEmpty {
            return modelType
        }
        if let architectures = object["architectures"] as? [String], let first = architectures.first, !first.isEmpty {
            return first
        }
        return nil
    }

    /// A converted DSpark drafter's config names the model it drafts for.
    private static func configDraft(_ object: [String: Any]?) -> ModelDraft? {
        guard let object, object["dspark_target_layer_ids"] != nil else { return nil }
        return ModelDraft(
            port: nil,
            target: object["dspark_target_name"] as? String,
            blockSize: object["dspark_block_size"] as? Int
        )
    }

    private static func cleanedFamilyStem(from rawValue: String) -> String {
        let pathComponent = URL(fileURLWithPath: rawValue).lastPathComponent
        let base = pathComponent.isEmpty ? rawValue : pathComponent
        let withoutExtension = stripKnownExtensions(from: base)
        let withoutShard = withoutExtension.replacingOccurrences(
            of: #"(?i)([-_.]?\d{5}-of-\d{5})$"#,
            with: "",
            options: .regularExpression
        )
        let withoutQuantization = withoutShard.replacingOccurrences(
            of: #"(?i)([-_. ](?:q\d+(?:_[a-z0-9]+)*|iq\d+(?:_[a-z0-9]+)*|bf16|f16|fp16|fp32|int4|int8|4bit|8bit))+$"#,
            with: "",
            options: .regularExpression
        )
        let trimmed = withoutQuantization.trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
        return trimmed.isEmpty ? withoutExtension : trimmed
    }

    private static func stripKnownExtensions(from value: String) -> String {
        var current = value
        let knownExtensions = [".gguf", ".safetensors", ".bin", ".json"]
        while let ext = knownExtensions.first(where: { current.lowercased().hasSuffix($0) }) {
            current.removeLast(ext.count)
        }
        return current
    }

    private static func modelSort(lhs: LibraryModel, rhs: LibraryModel) -> Bool {
        let displayOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
        if displayOrder != .orderedSame {
            return displayOrder == .orderedAscending
        }
        return lhs.item.path < rhs.item.path
    }

    private static func groupSort(lhs: ModelGroup, rhs: ModelGroup) -> Bool {
        let displayOrder = lhs.primaryDisplayName.localizedCaseInsensitiveCompare(rhs.primaryDisplayName)
        if displayOrder != .orderedSame {
            return displayOrder == .orderedAscending
        }
        return primaryPath(for: lhs) < primaryPath(for: rhs)
    }

    private static func primaryPath(for group: ModelGroup) -> String {
        group.variants.first?.item.path ?? ""
    }
}

private func normalizedToken(_ value: String) -> String {
    value.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
}

private func uniqueStrings(_ values: [String]) -> [String] {
    var seen = Set<String>()
    var ordered: [String] = []
    for value in values {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
        ordered.append(trimmed)
    }
    return ordered
}
