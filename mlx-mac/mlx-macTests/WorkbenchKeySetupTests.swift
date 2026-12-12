import LocalAuthentication
import os
import Security
import XCTest
@testable import mlx_workbench

final class WorkbenchKeySetupTests: XCTestCase {
    @MainActor
    func testPinnedAgentCreatesAndInspectsServingKeysWithoutChangingTheSelectedFile() async throws {
        let agent = try XCTUnwrap(WorkbenchPython.buildSourceRoot()).appendingPathComponent("vendor/mlx-agent")
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: agent.path)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("router key")
        let reply = try await api.raw(["serve", "key", "create", "--api-key-file", file.path], useWorker: false)
        let digest = try XCTUnwrap(reply["api_key_sha256"] as? String)
        let original = try Data(contentsOf: file)
        let selected = try await api.servingKey(from: file)
        XCTAssertEqual(EndpointCredentialStore.digest(selected), digest)
        XCTAssertTrue(try Data(contentsOf: file) == original)
        let generated = try await api.servingKey()
        XCTAssertNotEqual(EndpointCredentialStore.digest(generated), digest)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        await assertAsyncThrows(try await api.servingKey(from: file))
        XCTAssertTrue(try Data(contentsOf: file) == original)
    }

    @MainActor
    func testChangedKeyIsRejectedAndTemporaryFileIsRemoved() async throws {
        let created = OSAllocatedUnfairLock(initialState: "")
        let api = WorkbenchAPI(cli: CLIProcess(), agentPath: "/engine", command: { _, argv, _, _ in
            XCTAssertEqual(Array(argv.prefix(4)), ["serve", "key", "create", "--api-key-file"])
            let file = try XCTUnwrap(argv.last)
            created.withLock { $0 = file }
            let digest = EndpointCredentialStore.digest(UUID().uuidString)
            try Data(UUID().uuidString.utf8).write(to: URL(fileURLWithPath: file))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
            return ["api_key_file": file, "api_key_sha256": digest]
        })
        await assertAsyncThrows(try await api.servingKey())
        let file = created.withLock { $0 }
        XCTAssertFalse(file.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: file).deletingLastPathComponent().path))
    }

    private let digest = EndpointCredentialStore.digest("mlxw_" + String(repeating: "1", count: 64))

    private func slot(_ port: Int, key: String?) -> EndpointSlot {
        var slot = EndpointSlot(enabled: false, port: port, modelPath: "/Models/m\(port)", loadOnRequest: true)
        slot.apiKeySHA256 = key
        return slot
    }

    func testChosenExcludesSelectedEndpointsThatAreNowProtected() {
        let a = slot(8932, key: nil), b = slot(8930, key: nil), protected = slot(8931, key: digest)
        let setup = WorkbenchKeySetup(keyDigest: digest, slots: [a, b, protected])
        XCTAssertEqual(setup.chosen([a.id, b.id, protected.id]).map(\.port), [8930, 8932])
        XCTAssertEqual(setup.chosen(nil).map(\.port), [8930, 8932])
        XCTAssertEqual(setup.chosen([]).map(\.port), [])
    }

    func testDuplicateSaveUpdatesExistingKeychainItemViaSecItemUpdate() throws {
        let mirror = KeychainMirror()
        let token = "mlxw_" + String(repeating: "a", count: 64)
        let hash = EndpointCredentialStore.digest(token)

        try EndpointCredentialStore.save(token, allowInteraction: true, backend: mirror.backend)
        XCTAssertEqual(mirror.addCount, 1)
        XCTAssertEqual(mirror.updateCount, 0)

        // Second save of the same key hits errSecDuplicateItem and updates in place via SecItemUpdate.
        try EndpointCredentialStore.save(token, allowInteraction: true, backend: mirror.backend)
        XCTAssertEqual(mirror.addCount, 2)
        XCTAssertEqual(mirror.updateCount, 1)
        XCTAssertEqual(try EndpointCredentialStore.token(for: hash, allowInteraction: true, backend: mirror.backend), token)
    }

    func testInteractiveKeychainOperationsDoNotSuppressUserInteraction() throws {
        let mirror = KeychainMirror()
        let token = "mlxw_" + String(repeating: "b", count: 64)
        let hash = EndpointCredentialStore.digest(token)

        try EndpointCredentialStore.save(token, allowInteraction: true, backend: mirror.backend)
        XCTAssertEqual(try EndpointCredentialStore.token(for: hash, allowInteraction: true, backend: mirror.backend), token)
        try EndpointCredentialStore.remove(hash, allowInteraction: true, backend: mirror.backend)

        XCTAssertTrue(mirror.setUserInteractionHistory.isEmpty, "Interactive Keychain actions must not toggle SecKeychainSetUserInteractionAllowed(false)")
        XCTAssertNil(mirror.lastCopyLAContextInteractionNotAllowed, "Interactive Keychain reads must not set LAContext.interactionNotAllowed = true")
    }

    func testNonInteractiveKeychainOperationsEnforceInteractionFenceAndLAContext() throws {
        let mirror = KeychainMirror()
        let token = "mlxw_" + String(repeating: "c", count: 64)
        let hash = EndpointCredentialStore.digest(token)

        try EndpointCredentialStore.save(token, allowInteraction: false, backend: mirror.backend)
        XCTAssertEqual(try EndpointCredentialStore.token(for: hash, allowInteraction: false, backend: mirror.backend), token)
        try EndpointCredentialStore.remove(hash, allowInteraction: false, backend: mirror.backend)

        XCTAssertEqual(mirror.setUserInteractionHistory, [false, true, false, true, false, true])
        XCTAssertEqual(mirror.lastCopyLAContextInteractionNotAllowed, true)
    }

    func testErrSecInteractionNotAllowedSurfacesACLRecoveryGuidanceWithoutLeakingSecret() throws {
        let mirror = KeychainMirror()
        let token = "mlxw_" + String(repeating: "d", count: 64)
        let hash = EndpointCredentialStore.digest(token)
        try EndpointCredentialStore.save(token, allowInteraction: true, backend: mirror.backend)

        mirror.copyError = errSecInteractionNotAllowed
        do {
            _ = try EndpointCredentialStore.token(for: hash, allowInteraction: false, backend: mirror.backend)
            XCTFail("Expected errSecInteractionNotAllowed to throw")
        } catch {
            let description = error.localizedDescription
            XCTAssertTrue(description.contains("Keychain"), "Expected Keychain recovery guidance, got: \(description)")
            XCTAssertTrue(description.contains("Keychain Access") || description.contains("Settings"))
            XCTAssertFalse(description.contains(token))
            XCTAssertFalse(description.contains(hash))
        }

        mirror.copyError = nil
        mirror.updateError = errSecInteractionNotAllowed
        do {
            try EndpointCredentialStore.save(token, allowInteraction: false, backend: mirror.backend)
            XCTFail("Expected duplicate update errSecInteractionNotAllowed to throw")
        } catch {
            let description = error.localizedDescription
            XCTAssertTrue(description.contains("Keychain"), "Expected Keychain recovery guidance, got: \(description)")
            XCTAssertFalse(description.contains(token))
            XCTAssertFalse(description.contains(hash))
        }
    }

    func testDefaultMethodsRemainIsolatedInHostedUnitTest() throws {
        XCTAssertTrue(WorkbenchStatePaths.isHostedUnitTest())
        let token = "mlxw_" + String(repeating: "e", count: 64)
        let hash = EndpointCredentialStore.digest(token)
        XCTAssertThrowsError(try EndpointCredentialStore.save(token))
        XCTAssertThrowsError(try EndpointCredentialStore.token(for: hash))
        XCTAssertThrowsError(try EndpointCredentialStore.remove(hash))
    }
}

private final class KeychainMirror {
    private var entries: [String: Data] = [:]
    private var userInteractionAllowed = true
    var addCount = 0
    var updateCount = 0
    var setUserInteractionHistory: [Bool] = []
    var lastCopyLAContextInteractionNotAllowed: Bool?
    var copyError: OSStatus?
    var updateError: OSStatus?

    var backend: EndpointCredentialStore.KeychainBackend {
        EndpointCredentialStore.KeychainBackend(
            isLive: false,
            add: { [self] item in
                addCount += 1
                guard let key = Self.storageKey(item), let value = item[kSecValueData as String] as? Data else {
                    return errSecParam
                }
                if entries[key] != nil { return errSecDuplicateItem }
                entries[key] = value
                return errSecSuccess
            },
            copyMatching: { [self] query in
                if let context = query[kSecUseAuthenticationContext as String] as? LAContext {
                    lastCopyLAContextInteractionNotAllowed = context.interactionNotAllowed
                } else {
                    lastCopyLAContextInteractionNotAllowed = nil
                }
                if let copyError { return (copyError, nil) }
                guard let key = Self.storageKey(query) else { return (errSecParam, nil) }
                guard let value = entries[key] else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, value)
            },
            update: { [self] query, attributes in
                updateCount += 1
                if let updateError { return updateError }
                guard let key = Self.storageKey(query), let value = attributes[kSecValueData as String] as? Data else {
                    return errSecParam
                }
                guard entries[key] != nil else { return errSecItemNotFound }
                entries[key] = value
                return errSecSuccess
            },
            delete: { [self] query in
                guard let key = Self.storageKey(query) else { return errSecParam }
                return entries.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess
            },
            getUserInteractionAllowed: { [self] in
                (errSecSuccess, userInteractionAllowed)
            },
            setUserInteractionAllowed: { [self] allowed in
                userInteractionAllowed = allowed
                setUserInteractionHistory.append(allowed)
                return errSecSuccess
            }
        )
    }

    private static func storageKey(_ attributes: [String: Any]) -> String? {
        guard let service = attributes[kSecAttrService as String] as? String,
              let account = attributes[kSecAttrAccount as String] as? String else { return nil }
        return "\(service)|\(account)"
    }
}
