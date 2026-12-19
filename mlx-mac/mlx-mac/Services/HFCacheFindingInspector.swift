import AppKit
import Foundation

/// Detailed filesystem diagnosis of a Hugging Face cache directory flagged by Doctor.
struct HFCacheFindingDiagnosis: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case intactRevisionPinned(revisions: [String])
        case staleWithCompleteCopy(libraryPaths: [String], incompleteFiles: Int)
        case partialDownload(incompleteFiles: Int, incompleteBytes: Int64)
        case brokenSnapshot(missingBlobs: Int, validRevisions: [String])
        case metadataOnly
        case missingOnDisk
    }

    let repo: String
    let cachePath: String?
    let totalBytes: Int64
    let lastModified: Date?
    let isProtected: Bool
    let status: Status

    var badgeTitle: String {
        switch status {
        case .intactRevisionPinned: return "Intact (pinned revision)"
        case .staleWithCompleteCopy: return "Stale · Complete copy in Library"
        case .partialDownload: return "Incomplete download"
        case .brokenSnapshot: return "Broken snapshot"
        case .metadataOnly: return "Metadata only"
        case .missingOnDisk: return "Already removed"
        }
    }

    var explanation: String {
        switch status {
        case .intactRevisionPinned(let revisions):
            let rev = revisions.first.map { String($0.prefix(8)) } ?? "pinned commit"
            return "Snapshot \(rev) has intact weights on disk without a refs/main pointer (expected for revision-pinned downloads). Safe to keep."
        case .staleWithCompleteCopy(let libraryPaths, let incompleteFiles):
            let location = libraryPaths.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Library"
            if incompleteFiles > 0 {
                return "An earlier incomplete attempt (\(incompleteFiles) partial file\(incompleteFiles == 1 ? "" : "s")) sits in cache, while a ready copy exists at \(location)."
            }
            return "A ready copy of this model already exists in Library (\(location)); this incomplete cache folder is safe to remove."
        case .partialDownload(let incompleteFiles, let incompleteBytes):
            let sizeText = ReclaimFormat.byteCount(incompleteBytes)
            return "Stopped mid-download (\(incompleteFiles) partial file\(incompleteFiles == 1 ? "" : "s"), \(sizeText)). Incomplete Workbench cache entries cannot resume directly here; re-download or move to Trash."
        case .brokenSnapshot(let missingBlobs, let validRevisions):
            if !validRevisions.isEmpty {
                return "\(missingBlobs) broken snapshot link\(missingBlobs == 1 ? "" : "s"), alongside \(validRevisions.count) intact revision\(validRevisions.count == 1 ? "" : "s"). Inspect in Finder before removing."
            }
            return "\(missingBlobs) snapshot file\(missingBlobs == 1 ? "" : "s") point to missing blobs. Re-download or move to Trash."
        case .metadataOnly:
            return "Cache directory has metadata only with no weight files. Safe to move to Trash or re-download."
        case .missingOnDisk:
            return "No cache folder remains on disk. Re-run doctor to refresh."
        }
    }

    var isSafeBatchTrashCandidate: Bool {
        guard !isProtected, cachePath != nil else { return false }
        switch status {
        case .staleWithCompleteCopy, .partialDownload, .metadataOnly:
            return true
        case .brokenSnapshot(_, let validRevisions):
            return validRevisions.isEmpty
        case .intactRevisionPinned, .missingOnDisk:
            return false
        }
    }

    var canResumeOrRedownload: Bool {
        switch status {
        case .partialDownload, .brokenSnapshot, .metadataOnly:
            return true
        case .intactRevisionPinned, .staleWithCompleteCopy, .missingOnDisk:
            return false
        }
    }

    var primaryLibraryPath: String? {
        if case .staleWithCompleteCopy(let paths, _) = status { return paths.first }
        return nil
    }
}

/// Inspects `hf_cache_incomplete` doctor findings directly on disk off the main thread.
enum HFCacheFindingInspector {
    private static let weightExtensions: Set<String> = ["safetensors", "gguf", "npz", "bin", "pt"]

    private static func directoryName(for repo: String) -> String? {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return "models--\(parts[0])--\(parts[1])"
    }

    static func cacheDirectory(for repo: String, hfCacheRoot: String?) -> String? {
        guard let hfCacheRoot, !hfCacheRoot.isEmpty, let name = directoryName(for: repo) else { return nil }
        let expanded = NSString(string: hfCacheRoot).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
            .standardizedFileURL
            .path
    }

    private static func resolvedFindingCacheDirectory(
        for finding: DoctorFinding,
        repo: String,
        hfCacheRoot: String?,
        fileManager fm: FileManager
    ) -> String? {
        if let name = directoryName(for: repo), !finding.path.isEmpty {
            let expanded = NSString(string: finding.path).expandingTildeInPath
            if expanded.hasPrefix("/"), fm.fileExists(atPath: expanded) {
                var candidate = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
                while candidate.pathComponents.count > 1 {
                    if candidate.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame,
                       candidate.resolvingSymlinksInPath().lastPathComponent.caseInsensitiveCompare(name) == .orderedSame {
                        return candidate.path
                    }
                    candidate.deleteLastPathComponent()
                }
            }
        }
        return cacheDirectory(for: repo, hfCacheRoot: hfCacheRoot)
    }

    static func inspect(
        findings: [DoctorFinding],
        hfCacheRoot: String?,
        models: [LibraryModel],
        managedInstalls: [ManagedModelInstall] = [],
        protectedPaths: Set<String>,
        fileManager fm: FileManager = .default
    ) -> [String: HFCacheFindingDiagnosis] {
        var readyByRepo: [String: [String]] = [:]
        for model in models where model.readiness == .ready {
            if let repo = ownedRepo(for: model, managedInstalls: managedInstalls) {
                readyByRepo[repo.lowercased(), default: []].append(model.item.path)
            }
        }

        let resolvedProtected = protectedPaths.map {
            URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
        }

        var result: [String: HFCacheFindingDiagnosis] = [:]
        for finding in findings where finding.kind == DoctorFinding.incompleteDownloadCode {
            let repo = finding.model ?? HFRepoID.forPath(finding.path) ?? finding.path
            let key = repo.lowercased()
            guard result[key] == nil else { continue }
            let cachePath = resolvedFindingCacheDirectory(for: finding, repo: repo, hfCacheRoot: hfCacheRoot, fileManager: fm)
            let readyLibraryPaths = readyByRepo[key] ?? []
            result[key] = inspectOne(
                repo: repo,
                cachePath: cachePath,
                readyLibraryPaths: readyLibraryPaths,
                resolvedProtected: resolvedProtected,
                fileManager: fm
            )
        }
        return result
    }

    private static func inspectOne(
        repo: String,
        cachePath: String?,
        readyLibraryPaths: [String],
        resolvedProtected: [String],
        fileManager fm: FileManager
    ) -> HFCacheFindingDiagnosis {
        guard let cachePath, fm.fileExists(atPath: cachePath) else {
            return HFCacheFindingDiagnosis(
                repo: repo,
                cachePath: cachePath,
                totalBytes: 0,
                lastModified: nil,
                isProtected: false,
                status: .missingOnDisk
            )
        }

        let rawCacheURL = URL(fileURLWithPath: cachePath, isDirectory: true).standardizedFileURL
        let cacheURL = rawCacheURL.resolvingSymlinksInPath()
        let resolvedCache = cacheURL.path
        let isProtected = resolvedProtected.contains { protected in
            protected == resolvedCache
                || protected.hasPrefix(resolvedCache + "/")
                || resolvedCache.hasPrefix(protected + "/")
        }

        let snapshotsURL = cacheURL.appendingPathComponent("snapshots", isDirectory: true)
        let refsMainURL = cacheURL.appendingPathComponent("refs/main", isDirectory: false)
        let hasRefsMain = fm.fileExists(atPath: refsMainURL.path)

        var totalBytes: Int64 = 0
        var incompleteFiles = 0
        var incompleteBytes: Int64 = 0
        var latestModified: Date? = (try? fm.attributesOfItem(atPath: resolvedCache))?[.modificationDate] as? Date

        if let enumerator = fm.enumerator(
            at: cacheURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let itemURL as URL in enumerator {
                let values = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                if let modified = values?.contentModificationDate, latestModified.map({ modified > $0 }) ?? true {
                    latestModified = modified
                }
                if values?.isSymbolicLink == true { continue }
                if values?.isRegularFile == true {
                    let size = Int64(values?.fileSize ?? 0)
                    totalBytes += size
                    if itemURL.deletingLastPathComponent().lastPathComponent == "blobs" && itemURL.lastPathComponent.hasSuffix(".incomplete") {
                        incompleteFiles += 1
                        incompleteBytes += size
                    }
                }
            }
        }

        var missingBlobs = 0
        var validRevisions: [String] = []
        var hasRealWeightsInSnapshots = false

        if let revisions = try? fm.contentsOfDirectory(at: snapshotsURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for revURL in revisions {
                let isDir = (try? revURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                var revMissing = 0
                var revHasWeights = false
                if let snapEnum = fm.enumerator(at: revURL, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey], options: [.skipsHiddenFiles]) {
                    for case let entryURL as URL in snapEnum {
                        let vals = try? entryURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                        if vals?.isSymbolicLink == true {
                            let resolved = entryURL.resolvingSymlinksInPath()
                            if !fm.fileExists(atPath: resolved.path) {
                                revMissing += 1
                            } else if weightExtensions.contains(entryURL.pathExtension.lowercased()) {
                                revHasWeights = true
                            }
                        } else if vals?.isRegularFile == true {
                            if weightExtensions.contains(entryURL.pathExtension.lowercased()) {
                                revHasWeights = true
                            }
                        }
                    }
                }
                missingBlobs += revMissing
                if revMissing == 0 {
                    validRevisions.append(revURL.lastPathComponent)
                    if revHasWeights { hasRealWeightsInSnapshots = true }
                }
            }
        }

        // Filter ready library paths to copies OUTSIDE this incomplete cache folder.
        let externalReadyPaths = readyLibraryPaths.filter { readyPath in
            let resolvedReady = URL(fileURLWithPath: readyPath).standardizedFileURL.resolvingSymlinksInPath().path
            return !resolvedReady.hasPrefix(resolvedCache + "/") && resolvedReady != resolvedCache
                && !readyPath.hasPrefix(cachePath + "/") && readyPath != cachePath
        }

        let status: HFCacheFindingDiagnosis.Status
        if !hasRefsMain && missingBlobs == 0 && incompleteFiles == 0 && !validRevisions.isEmpty && hasRealWeightsInSnapshots {
            status = .intactRevisionPinned(revisions: validRevisions.sorted())
        } else if !externalReadyPaths.isEmpty {
            status = .staleWithCompleteCopy(libraryPaths: externalReadyPaths, incompleteFiles: incompleteFiles)
        } else if incompleteFiles > 0 {
            status = .partialDownload(incompleteFiles: incompleteFiles, incompleteBytes: incompleteBytes)
        } else if missingBlobs > 0 {
            status = .brokenSnapshot(missingBlobs: missingBlobs, validRevisions: validRevisions.sorted())
        } else if !hasRealWeightsInSnapshots {
            status = .metadataOnly
        } else {
            status = .brokenSnapshot(missingBlobs: 0, validRevisions: validRevisions.sorted())
        }

        return HFCacheFindingDiagnosis(
            repo: repo,
            cachePath: cachePath,
            totalBytes: totalBytes,
            lastModified: latestModified,
            isProtected: isProtected,
            status: status
        )
    }

    /// Extracts an owner/repo identifier for a LibraryModel across HF cache, scan repo metadata,
    /// Workbench-managed directories, and LM Studio folder layout.
    static func ownedRepo(for model: LibraryModel, managedInstalls: [ManagedModelInstall] = []) -> String? {
        if let repo = normalizedRepo(model.item.repo) {
            return repo
        }
        if let repo = HFRepoID.forPath(model.item.path) {
            return repo
        }
        if let identity = ManagedModelInstallStore.presentationIdentity(path: model.item.path),
           let repo = normalizedRepo(identity.family) {
            return repo
        }
        let standardized = URL(fileURLWithPath: NSString(string: model.item.path).expandingTildeInPath).standardizedFileURL.path
        for install in managedInstalls {
            let installPath = URL(fileURLWithPath: NSString(string: install.path).expandingTildeInPath).standardizedFileURL.path
            if standardized == installPath || standardized.hasPrefix(installPath + "/") || installPath.hasPrefix(standardized + "/") {
                if let repo = normalizedRepo(install.repo) {
                    return repo
                }
            }
        }
        if let lmStudioRepo = lmStudioRepo(from: standardized) {
            return lmStudioRepo
        }
        return nil
    }

    static func normalizedRepo(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let parts = trimmed.split(separator: "/", maxSplits: 2).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return "\(parts[0])/\(parts[1])"
    }

    private static func lmStudioRepo(from standardizedPath: String) -> String? {
        let components = URL(fileURLWithPath: standardizedPath).pathComponents
        for index in 0..<components.count {
            let comp = components[index].lowercased()
            if (comp == ".lmstudio" || comp == "lm-studio"),
               index + 3 < components.count,
               components[index + 1].lowercased() == "models" {
                let org = components[index + 2]
                let name = components[index + 3]
                if !org.isEmpty, !name.isEmpty, org != ".", org != ".." {
                    return "\(org)/\(name)"
                }
            }
        }
        return nil
    }

    static func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
