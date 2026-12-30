import Foundation
import XCTest

@testable import mlx_workbench

/// WorkbenchPython resolution order: env override → repo .venv → PATH.
/// Everything is injectable; tests build fake interpreters in temp dirs.
final class WorkbenchPythonTests: XCTestCase {
    func testAbsoluteEnvOverrideWins() throws {
        let override = try makeExecutable("override-python")
        let venvRoot = try makeRepoWithVenv()
        let pathDir = try makePathDir(with: ["python3"])

        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["MLX_WORKBENCH_PYTHON": override.path, "PATH": pathDir.path],
            repoRoot: venvRoot
        )
        XCTAssertEqual(resolved?.path, override.path)
    }

    func testNonExecutableEnvOverrideFallsThroughToVenv() throws {
        let dead = try makeRoot().appendingPathComponent("not-there")
        let venvRoot = try makeRepoWithVenv()

        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["MLX_WORKBENCH_PYTHON": dead.path, "PATH": "/nonexistent"],
            repoRoot: venvRoot
        )
        XCTAssertEqual(resolved?.path, venvRoot.appendingPathComponent(".venv/bin/python").path)
    }

    func testRelativeEnvOverrideResolvesViaPATH() throws {
        let pathDir = try makePathDir(with: ["custom-python"])

        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["PYTHON": "custom-python", "PATH": pathDir.path],
            repoRoot: nil
        )
        XCTAssertEqual(resolved?.path, pathDir.appendingPathComponent("custom-python").path)
    }

    func testTildeOverrideExpands() throws {
        // "~/anything" expands under the real home; it won't exist, so it must
        // be treated as absolute-and-missing (fall through), never as PATH-relative.
        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["PYTHON": "~/no/such/python", "PATH": "/nonexistent"],
            repoRoot: nil,
            extraSearchDirectories: []
        )
        XCTAssertNil(resolved)
    }

    func testVenvPreferredOverPATH() throws {
        let venvRoot = try makeRepoWithVenv()
        let pathDir = try makePathDir(with: ["python3"])

        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["PATH": pathDir.path],
            repoRoot: venvRoot
        )
        XCTAssertEqual(resolved?.path, venvRoot.appendingPathComponent(".venv/bin/python").path)
    }

    func testPATHIsLastResort() throws {
        let pathDir = try makePathDir(with: ["python3"])

        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["PATH": pathDir.path],
            repoRoot: nil
        )
        XCTAssertEqual(resolved?.path, pathDir.appendingPathComponent("python3").path)
    }

    func testNothingResolvableReturnsNil() throws {
        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["PATH": "/nonexistent"],
            repoRoot: nil,
            extraSearchDirectories: []
        )
        XCTAssertNil(resolved)
    }

    func testResolveOnPathScansInOrder() throws {
        let first = try makePathDir(with: ["target"])
        let second = try makePathDir(with: ["target"])

        let resolved = WorkbenchPython.resolveOnPath(
            "target",
            environment: ["PATH": "\(first.path):\(second.path)"]
        )
        XCTAssertEqual(resolved?.path, first.appendingPathComponent("target").path)
    }

    func testResolveOnPathSkipsNonExecutables() throws {
        let dir = try makeRoot()
        let file = dir.appendingPathComponent("target")
        try Data("x".utf8).write(to: file) // not executable

        XCTAssertNil(WorkbenchPython.resolveOnPath("target", environment: ["PATH": dir.path]))
    }

    // MARK: - Repository root

    func testInstalledBuildFindsCheckoutThroughAgentPath() throws {
        let checkout = try makeCheckout()
        let agent = checkout.appendingPathComponent("vendor/mlx-agent").path

        let root = WorkbenchPython.repoRoot(agentPath: agent, buildRoot: nil)
        XCTAssertEqual(root?.standardizedFileURL.path, checkout.standardizedFileURL.path)

        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["PATH": "/nonexistent"],
            repoRoot: root
        )
        XCTAssertEqual(
            resolved?.standardizedFileURL.path,
            checkout.appendingPathComponent(".venv/bin/python").standardizedFileURL.path
        )
    }

    func testAgentPathWithTrailingSlashFindsCheckout() throws {
        let checkout = try makeCheckout()
        let agent = checkout.appendingPathComponent("vendor/mlx-agent").path + "/"

        let root = WorkbenchPython.repoRoot(agentPath: agent, buildRoot: nil)
        XCTAssertEqual(root?.standardizedFileURL.path, checkout.standardizedFileURL.path)
    }

    func testConfiguredAgentCheckoutWinsOverBuildCheckout() throws {
        let build = try makeCheckout()
        let other = try makeCheckout()

        let root = WorkbenchPython.repoRoot(
            agentPath: other.appendingPathComponent("vendor/mlx-agent").path,
            buildRoot: build
        )
        XCTAssertEqual(root, other)
    }

    func testAgentPathOutsideACheckoutHasNoRepoRoot() throws {
        // A standalone mlx-agent checkout is not under vendor/.
        let standalone = try makeRoot().appendingPathComponent("mlx-agent")
        try makeAgentScript(in: standalone)
        XCTAssertNil(WorkbenchPython.repoRoot(agentPath: standalone.path, buildRoot: nil))

        // vendor/mlx-agent without the workbench Makefile is not a checkout.
        let bare = try makeRoot()
        let vendored = bare.appendingPathComponent("vendor/mlx-agent")
        try makeAgentScript(in: vendored)
        XCTAssertNil(WorkbenchPython.repoRoot(agentPath: vendored.path, buildRoot: nil))

        XCTAssertNil(WorkbenchPython.repoRoot(agentPath: "  ", buildRoot: nil))
    }

    func testDistributionBuildsCarryNoSourcePath() {
        #if MLX_WORKBENCH_DISTRIBUTION
        XCTAssertNil(WorkbenchPython.buildSourceRoot())
        XCTAssertNil(WorkbenchPython.buildCheckoutRoot())
        #else
        XCTAssertNotNil(WorkbenchPython.buildSourceRoot())
        #endif
    }

    // MARK: - Version validation & fallback directories

    func testPreferredExecutableSkipsPython39AndSelectsPython312OnPath() throws {
        let unsupportedDir = try makeRoot()
        let modernDir = try makeRoot()
        _ = try makePythonStub(in: unsupportedDir, version: "3.9")
        let modern = try makePythonStub(in: modernDir, version: "3.12")

        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["PATH": "\(unsupportedDir.path):\(modernDir.path)"],
            repoRoot: nil,
            extraSearchDirectories: []
        )
        XCTAssertEqual(resolved?.path, modern.path)
    }

    func testPreferredExecutableFindsPython312InExtraSearchDirectoriesOnMinimalFinderPath() throws {
        let minimalPathDir = try makeRoot()
        let homebrewDir = try makeRoot()
        _ = try makePythonStub(in: minimalPathDir, version: "3.9")
        let modern = try makePythonStub(in: homebrewDir, version: "3.12")

        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["PATH": minimalPathDir.path],
            repoRoot: nil,
            extraSearchDirectories: [homebrewDir]
        )
        XCTAssertEqual(resolved?.path, modern.path)
    }

    func testPreferredExecutableFindsVersionedPythonInExtraSearchDirectories() throws {
        let homebrewDir = try makeRoot()
        let versioned = try makePythonStub(in: homebrewDir, name: "python3.12", version: "3.12")

        let resolved = WorkbenchPython.preferredExecutable(
            environment: ["PATH": "/nonexistent"],
            repoRoot: nil,
            extraSearchDirectories: [homebrewDir]
        )
        XCTAssertEqual(resolved?.path, versioned.path)
    }

    func testUvPythonBinDirectoriesDiscoversManagedInstallationsNewestFirst() throws {
        let home = try makeRoot().resolvingSymlinksInPath()
        let olderBin = home.appendingPathComponent(".local/share/uv/python/cpython-3.11.9-macos-aarch64-none/bin", isDirectory: true)
        let newerBin = home.appendingPathComponent(".local/share/uv/python/cpython-3.12.8-macos-aarch64-none/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: olderBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newerBin, withIntermediateDirectories: true)

        let uvDirs = WorkbenchPython.uvPythonBinDirectories(environment: [:], home: home)
        XCTAssertEqual(uvDirs, [newerBin.path, olderBin.path])

        let searchDirs = WorkbenchPython.defaultSearchDirectories(environment: [:], home: home).map(\.path)
        XCTAssertTrue(searchDirs.contains("/opt/homebrew/bin"))
        XCTAssertTrue(searchDirs.contains("/usr/local/bin"))
        XCTAssertTrue(searchDirs.contains(home.appendingPathComponent(".local/bin").path))
        XCTAssertTrue(searchDirs.contains(newerBin.path))
    }

    func testPythonVersionMeetsMinimumRejectsNonPythonAndInvalidatesCacheWhenUpdated() throws {
        let dir = try makeRoot()
        let stub = dir.appendingPathComponent("python3")
        try Data("#!/bin/sh\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        XCTAssertFalse(WorkbenchPython.pythonVersionMeetsMinimum(stub))

        let updatedDate = Date().addingTimeInterval(5)
        try Data("#!/bin/sh\necho 3.12\n".utf8).write(to: stub)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755, .modificationDate: updatedDate],
            ofItemAtPath: stub.path
        )

        XCTAssertTrue(WorkbenchPython.pythonVersionMeetsMinimum(stub))
    }

    // MARK: - Helpers

    private func makeCheckout() throws -> URL {
        let root = try makeRepoWithVenv()
        FileManager.default.createFile(
            atPath: root.appendingPathComponent("Makefile").path, contents: Data("all:\n".utf8)
        )
        try makeAgentScript(in: root.appendingPathComponent("vendor/mlx-agent"))
        return root
    }

    private func makeAgentScript(in agent: URL) throws {
        let script = agent.appendingPathComponent("scripts/mlx-agent")
        try FileManager.default.createDirectory(
            at: script.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: script.path, contents: Data("#!/bin/sh\n".utf8))
    }

    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-python-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeExecutable(_ name: String) throws -> URL {
        let url = try makeRoot().appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makePathDir(with names: [String]) throws -> URL {
        let dir = try makeRoot()
        for name in names {
            let file = dir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: file.path, contents: Data("#!/bin/sh\necho 3.12\n".utf8))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        return dir
    }

    private func makePythonStub(in dir: URL, name: String = "python3", version: String) throws -> URL {
        let file = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: file.path, contents: Data("#!/bin/sh\necho \(version)\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    private func makeRepoWithVenv() throws -> URL {
        let root = try makeRoot()
        let python = root.appendingPathComponent(".venv/bin/python")
        try FileManager.default.createDirectory(
            at: python.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: python.path, contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        return root
    }
}
