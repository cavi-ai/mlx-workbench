import Foundation
import os

// MARK: - WorkbenchPython
//
// Single resolution point for the Python interpreter that runs conversions,
// serving, and runtime probes. Resolution order:
//
//   1. MLX_WORKBENCH_PYTHON / PYTHON environment overrides (tests, debugging)
//   2. The repository's own `.venv/bin/python` (what `make install` creates)
//   3. A Python >= 3.11 interpreter on PATH or standard macOS install locations
//      (Homebrew, ~/.local/bin, uv-managed Pythons), falling back to an older
//      executable `python3` only if no >= 3.11 interpreter exists anywhere.
//
// Before this existed, the app only ever probed PATH python3, so a machine
// with a fully installed repo .venv still showed "needs attention — make
// install" forever.
//
// The repository is the checkout the app was built from or, for installed
// builds, the checkout whose `vendor/mlx-agent` is the configured agent path.

enum WorkbenchPython {
    static let minimumSupportedVersion = (major: 3, minor: 11)
    private static let candidateNames = ["python3", "python3.13", "python3.12", "python3.11"]

    private struct VersionCacheKey: Hashable {
        let path: String
        let resolvedPath: String
        let modificationDate: Date?
        let fileSize: Int64?
    }

    private struct CachedVersion: Sendable {
        let major: Int
        let minor: Int
    }

    private static let versionCache = OSAllocatedUnfairLock<[VersionCacheKey: CachedVersion?]>(initialState: [:])

    /// The source tree this binary was built from
    /// (<root>/mlx-mac/mlx-mac/Services/WorkbenchPython.swift). `make dmg`
    /// compiles with MLX_WORKBENCH_DISTRIBUTION, so installed builds carry
    /// no source path.
    static func buildSourceRoot() -> URL? {
        #if MLX_WORKBENCH_DISTRIBUTION
        return nil
        #else
        return URL(fileURLWithPath: #file)
            .deletingLastPathComponent() // Services
            .deletingLastPathComponent() // mlx-mac (app package)
            .deletingLastPathComponent() // mlx-mac (project dir)
            .deletingLastPathComponent() // repo root
        #endif
    }

    /// The build source tree when it is still a workbench checkout.
    static func buildCheckoutRoot(fileManager: FileManager = .default) -> URL? {
        guard let root = buildSourceRoot(), isCheckout(root, fileManager: fileManager) else { return nil }
        return root
    }

    /// The build checkout, else the checkout holding the configured agent
    /// path (`<root>/vendor/mlx-agent`).
    static func repoRoot(
        agentPath: String? = nil,
        buildRoot: URL? = WorkbenchPython.buildCheckoutRoot(),
        fileManager: FileManager = .default
    ) -> URL? {
        if let buildRoot { return buildRoot }
        let configured = agentPath ?? ConfigModule().load().mlxAgentPath
        return checkoutRoot(containingAgent: configured, fileManager: fileManager)
    }

    /// `<root>/vendor/mlx-agent` → `<root>` when `<root>` is a workbench checkout.
    static func checkoutRoot(containingAgent agentPath: String, fileManager: FileManager = .default) -> URL? {
        let trimmed = agentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let agent = Path.expandedURL(trimmed).standardizedFileURL
        let vendor = agent.deletingLastPathComponent()
        guard agent.lastPathComponent == "mlx-agent", vendor.lastPathComponent == "vendor" else { return nil }
        let root = vendor.deletingLastPathComponent()
        return isCheckout(root, fileManager: fileManager) ? root : nil
    }

    static func isCheckout(_ root: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: root.appendingPathComponent("Makefile").path)
            && fileManager.fileExists(atPath: root.appendingPathComponent("vendor/mlx-agent/scripts/mlx-agent").path)
    }

    /// The repo's own virtualenv interpreter, when it exists and is executable.
    static func repoVenvPython(repoRoot: URL?, fileManager: FileManager = .default) -> URL? {
        guard let repoRoot else { return nil }
        let python = repoRoot.appendingPathComponent(".venv/bin/python")
        guard isValidExecutable(python, fileManager: fileManager) else { return nil }
        return python
    }

    /// Standard macOS Python installation directories searched after PATH.
    static func defaultSearchDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = WorkbenchStatePaths.userHome(),
        fileManager: FileManager = .default
    ) -> [URL] {
        var directories = [
            "/opt/homebrew/bin",
            "/opt/homebrew/opt/python@3.13/bin",
            "/opt/homebrew/opt/python@3.12/bin",
            "/opt/homebrew/opt/python@3.11/bin",
            "/usr/local/bin",
            "/usr/local/opt/python@3.13/bin",
            "/usr/local/opt/python@3.12/bin",
            "/usr/local/opt/python@3.11/bin",
            home.appendingPathComponent(".local/bin").path,
        ]
        directories.append(contentsOf: uvPythonBinDirectories(environment: environment, home: home, fileManager: fileManager))
        var seen: Set<String> = []
        return directories.compactMap { path in
            guard path.hasPrefix("/"), seen.insert(path).inserted else { return nil }
            return URL(fileURLWithPath: path)
        }
    }

    /// Discovers `bin` directories under uv-managed Python installations (newest version first).
    static func uvPythonBinDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = WorkbenchStatePaths.userHome(),
        fileManager: FileManager = .default
    ) -> [String] {
        var bases: [URL] = []
        if let explicit = environment["UV_PYTHON_INSTALL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty, explicit.hasPrefix("/") {
            bases.append(URL(fileURLWithPath: explicit, isDirectory: true))
        }
        if let xdgData = environment["XDG_DATA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xdgData.isEmpty, xdgData.hasPrefix("/") {
            bases.append(URL(fileURLWithPath: xdgData, isDirectory: true).appendingPathComponent("uv/python", isDirectory: true))
        }
        bases.append(home.appendingPathComponent(".local/share/uv/python", isDirectory: true))

        var result: [String] = []
        var seenBases: Set<String> = []
        for base in bases {
            let standardized = base.standardizedFileURL.path
            guard seenBases.insert(standardized).inserted,
                  let entries = try? fileManager.contentsOfDirectory(
                      at: base,
                      includingPropertiesForKeys: [.isDirectoryKey],
                      options: [.skipsHiddenFiles]
                  )
            else { continue }
            for entry in entries.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                let bin = base
                    .appendingPathComponent(entry.lastPathComponent, isDirectory: true)
                    .appendingPathComponent("bin", isDirectory: true)
                var isDir: ObjCBool = false
                if fileManager.fileExists(atPath: bin.path, isDirectory: &isDir), isDir.boolValue {
                    result.append(bin.path)
                }
            }
        }
        return result
    }

    /// The interpreter to use, honoring environment overrides first.
    /// Returns nil when nothing executable can be resolved (callers treat
    /// that as "runtime unavailable" rather than throwing at launch).
    static func preferredExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        repoRoot: URL? = WorkbenchPython.repoRoot(),
        extraSearchDirectories: [URL]? = nil,
        fileManager: FileManager = .default
    ) -> URL? {
        let extras = extraSearchDirectories ?? defaultSearchDirectories(environment: environment, fileManager: fileManager)
        for key in ["MLX_WORKBENCH_PYTHON", "PYTHON"] {
            if let override = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty {
                let expanded = NSString(string: override).expandingTildeInPath
                if expanded.hasPrefix("/") {
                    let url = URL(fileURLWithPath: expanded)
                    if isValidExecutable(url, fileManager: fileManager) {
                        return url
                    }
                } else if let resolved = resolveOnPath(
                    expanded,
                    environment: environment,
                    extraSearchDirectories: extras,
                    fileManager: fileManager
                ) {
                    return resolved
                }
            }
        }
        if let venv = repoVenvPython(repoRoot: repoRoot, fileManager: fileManager) {
            return venv
        }

        var fallbackCandidate: URL?
        for dir in searchDirectories(environment: environment, extraSearchDirectories: extras) {
            for name in candidateNames {
                let candidate = dir.appendingPathComponent(name)
                guard isValidExecutable(candidate, fileManager: fileManager) else { continue }
                if pythonVersionMeetsMinimum(candidate, fileManager: fileManager) {
                    return candidate
                }
                if fallbackCandidate == nil && name == "python3" {
                    fallbackCandidate = candidate
                }
            }
        }
        return fallbackCandidate
    }

    static func resolveOnPath(
        _ name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        extraSearchDirectories: [URL] = [],
        fileManager: FileManager = .default
    ) -> URL? {
        for dir in searchDirectories(environment: environment, extraSearchDirectories: extraSearchDirectories) {
            let candidate = dir.appendingPathComponent(name)
            if isValidExecutable(candidate, fileManager: fileManager) {
                return candidate
            }
        }
        return nil
    }

    /// Validates that `executable` reports Python >= `minimum` (`(3, 11)` by default).
    /// Results are cached in memory per `(path, resolvedPath, mtime, size)`.
    static func pythonVersionMeetsMinimum(
        _ executable: URL,
        minimum: (Int, Int) = (minimumSupportedVersion.major, minimumSupportedVersion.minor),
        fileManager: FileManager = .default
    ) -> Bool {
        guard isValidExecutable(executable, fileManager: fileManager),
              let version = pythonVersion(executable, fileManager: fileManager)
        else { return false }
        return (version.major, version.minor) >= minimum
    }

    private static func searchDirectories(
        environment: [String: String],
        extraSearchDirectories: [URL]
    ) -> [URL] {
        let pathValue = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var dirs: [URL] = []
        var seen: Set<String> = []
        for entry in pathValue.split(separator: ":") {
            let path = String(entry)
            guard path.hasPrefix("/"), seen.insert(path).inserted else { continue }
            dirs.append(URL(fileURLWithPath: path))
        }
        for extra in extraSearchDirectories {
            let path = extra.path
            guard path.hasPrefix("/"), seen.insert(path).inserted else { continue }
            dirs.append(extra)
        }
        return dirs
    }

    private static func isValidExecutable(_ candidate: URL, fileManager: FileManager) -> Bool {
        guard candidate.path.hasPrefix("/"),
              fileManager.isExecutableFile(atPath: candidate.path)
        else { return false }
        let resolved = candidate.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true
        else { return false }
        return true
    }

    private static func pythonVersion(_ executable: URL, fileManager: FileManager) -> CachedVersion? {
        let resolved = executable.resolvingSymlinksInPath()
        let attrs = try? fileManager.attributesOfItem(atPath: resolved.path)
        let key = VersionCacheKey(
            path: executable.path,
            resolvedPath: resolved.path,
            modificationDate: attrs?[.modificationDate] as? Date,
            fileSize: (attrs?[.size] as? NSNumber)?.int64Value
        )
        if let cached = versionCache.withLock({ $0[key] }) {
            return cached
        }
        // Apple's /usr/bin/python3 shim opens a GUI installer dialog when Command Line Tools are absent.
        if resolved.path == "/usr/bin/python3" && !hasDeveloperTools(fileManager: fileManager) {
            versionCache.withLock { $0[key] = .some(nil) }
            return nil
        }
        let script = "import sys; print(str(sys.version_info.major) + '.' + str(sys.version_info.minor))"
        guard let output = try? BoundedProcessCapture.run(
            executable: executable,
            arguments: ["-I", "-S", "-c", script],
            timeout: 5,
            outputLimit: 4096
        ), output.status == 0 else {
            versionCache.withLock { $0[key] = .some(nil) }
            return nil
        }
        let parsed = parseMajorMinor(output.stdout)
        versionCache.withLock { $0[key] = .some(parsed) }
        return parsed
    }

    private static func parseMajorMinor(_ stdout: String) -> CachedVersion? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2,
              let major = Int(parts[0]),
              let minor = Int(parts[1])
        else { return nil }
        return CachedVersion(major: major, minor: minor)
    }

    private static func hasDeveloperTools(fileManager: FileManager) -> Bool {
        guard fileManager.isExecutableFile(atPath: "/usr/bin/xcode-select"),
              let result = try? BoundedProcessCapture.run(
                  executable: URL(fileURLWithPath: "/usr/bin/xcode-select"),
                  arguments: ["-p"],
                  timeout: 2,
                  outputLimit: 4096
              ),
              result.status == 0
        else { return false }
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        var isDir: ObjCBool = false
        return path.hasPrefix("/") && fileManager.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}
