import Darwin
import Foundation
import Security
import CryptoKit
import LocalAuthentication

/// Inference credentials are separate from host credentials and exported endpoint settings.
enum EndpointCredentialStore {
    private static let service = "xyz.cavi.mlx-workbench.endpoint"

    static func digest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    struct KeychainBackend: @unchecked Sendable {
        let isLive: Bool
        let add: ([String: Any]) -> OSStatus
        let copyMatching: ([String: Any]) -> (status: OSStatus, result: Any?)
        let update: ([String: Any], [String: Any]) -> OSStatus
        let delete: ([String: Any]) -> OSStatus
        let getUserInteractionAllowed: () -> (OSStatus, Bool)
        let setUserInteractionAllowed: (Bool) -> OSStatus

        static let live = KeychainBackend(
            isLive: true,
            add: { SecItemAdd($0 as CFDictionary, nil) },
            copyMatching: { query in
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                return (status, result)
            },
            update: { query, attributes in
                SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            },
            delete: { SecItemDelete($0 as CFDictionary) },
            getUserInteractionAllowed: {
                var allowed = DarwinBoolean(false)
                let status = SecKeychainGetUserInteractionAllowed(&allowed)
                return (status, allowed.boolValue)
            },
            setUserInteractionAllowed: { allowed in
                SecKeychainSetUserInteractionAllowed(allowed)
            }
        )
    }

    static func save(_ token: String) throws {
        try save(token, allowInteraction: !WorkbenchStatePaths.isHostedUnitTest())
    }

    static func save(_ token: String, allowInteraction: Bool) throws {
        try save(token, allowInteraction: allowInteraction, backend: .live)
    }

    static func save(_ token: String, allowInteraction: Bool, backend: KeychainBackend) throws {
        try runKeychainOperation(allowInteraction: allowInteraction, backend: backend) {
            guard (32...512).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw WorkflowEvidenceError.invalid("The API key must contain 32–512 printable characters without spaces.")
            }
            let hash = digest(token)
            let query = try identity(hash, backend: backend)
            let value = Data(token.utf8)
            var item = query
            item[kSecValueData as String] = value
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = backend.add(item)
            if addStatus == errSecDuplicateItem {
                let updateStatus = backend.update(query, [kSecValueData as String: value])
                if updateStatus == errSecInteractionNotAllowed { throw interactionNotAllowed }
                guard updateStatus == errSecSuccess else { throw unavailable }
                return
            }
            if addStatus == errSecInteractionNotAllowed { throw interactionNotAllowed }
            guard addStatus == errSecSuccess else { throw unavailable }
        }
    }

    static func token(for hash: String) throws -> String {
        try token(for: hash, allowInteraction: !WorkbenchStatePaths.isHostedUnitTest())
    }

    static func token(for hash: String, allowInteraction: Bool) throws -> String {
        try token(for: hash, allowInteraction: allowInteraction, backend: .live)
    }

    static func token(for hash: String, allowInteraction: Bool, backend: KeychainBackend) throws -> String {
        return try runKeychainOperation(allowInteraction: allowInteraction, backend: backend) {
            var query = try identity(hash, backend: backend)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            if !allowInteraction {
                let context = LAContext()
                context.interactionNotAllowed = true
                query[kSecUseAuthenticationContext as String] = context
            }
            let (status, result) = backend.copyMatching(query)
            if status == errSecInteractionNotAllowed { throw interactionNotAllowed }
            guard status == errSecSuccess,
                  let data = result as? Data, let token = String(data: data, encoding: .utf8), digest(token) == hash else {
                throw unavailable
            }
            return token
        }
    }

    static func ensurePrivateKeyFile(for hash: String) throws -> String {
        try materializePrivateKeyFile(token(for: hash)).path
    }

    static var activeAgentKeyFileURL: URL {
        WorkbenchStatePaths.applicationSupport()
            .appendingPathComponent("keys", isDirectory: true)
            .appendingPathComponent("active.key")
    }

    static var activeAgentKeyShellExportCommand: String {
        "export MLX_AGENT_API_KEY=\"$(cat \"$HOME/Library/Application Support/mlx-workbench/keys/active.key\")\""
    }

    @discardableResult
    static func syncActiveAgentKeyFile(token: String, directory: URL? = nil) throws -> URL {
        guard (32...512).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw WorkflowEvidenceError.invalid("The API key must contain 32–512 printable characters without spaces.")
        }
        let target = directory.map { $0.appendingPathComponent("active.key") } ?? activeAgentKeyFileURL
        let base = target.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var directoryInfo = stat()
        guard lstat(base.path, &directoryInfo) == 0,
              directoryInfo.st_mode & S_IFMT == S_IFDIR,
              directoryInfo.st_uid == getuid(),
              directoryInfo.st_mode & 0o077 == 0 else {
            throw WorkflowEvidenceError.invalid("The agent key directory must be owned by you and not group or world accessible.")
        }
        var existingInfo = stat()
        if lstat(target.path, &existingInfo) == 0 {
            guard existingInfo.st_mode & S_IFMT != S_IFLNK else {
                throw WorkflowEvidenceError.invalid("Refusing a symbolic-link agent key file.")
            }
        } else if errno != ENOENT {
            throw WorkflowEvidenceError.invalid("The agent key file location could not be verified.")
        }

        let temp = base.appendingPathComponent(".active.key.\(UUID().uuidString).tmp")
        let fd = Darwin.open(temp.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw WorkflowEvidenceError.invalid("Could not create a private temporary agent key file.")
        }
        var moved = false
        defer {
            if !moved { unlink(temp.path) }
        }
        do {
            let bytes = Array((token + "\n").utf8)
            var written = 0
            while written < bytes.count {
                let n = bytes.withUnsafeBytes { ptr in
                    Darwin.write(fd, ptr.baseAddress!.advanced(by: written), bytes.count - written)
                }
                if n <= 0 {
                    throw WorkflowEvidenceError.invalid("Failed to write the active agent key file.")
                }
                written += n
            }
            if Darwin.fchmod(fd, 0o600) != 0 || Darwin.fsync(fd) != 0 {
                throw WorkflowEvidenceError.invalid("Failed to flush permissions on the active agent key file.")
            }
            Darwin.close(fd)
        } catch {
            Darwin.close(fd)
            throw error
        }

        guard Darwin.rename(temp.path, target.path) == 0 else {
            throw WorkflowEvidenceError.invalid("Could not atomically replace active.key.")
        }
        moved = true
        let dirFD = Darwin.open(base.path, O_RDONLY | O_DIRECTORY)
        if dirFD >= 0 {
            _ = Darwin.fsync(dirFD)
            Darwin.close(dirFD)
        }
        return target
    }

    @discardableResult
    static func syncActiveAgentKeyFile(
        for hash: String,
        directory: URL? = nil,
        allowInteraction: Bool = !WorkbenchStatePaths.isHostedUnitTest()
    ) throws -> URL {
        let secret = try token(for: hash, allowInteraction: allowInteraction)
        return try syncActiveAgentKeyFile(token: secret, directory: directory)
    }

    private static func keyFileURL(for hash: String, directory: URL? = nil) -> URL {
        let base = directory ?? WorkbenchStatePaths.applicationSupport().appendingPathComponent("keys", isDirectory: true)
        return base.appendingPathComponent("\(hash).key")
    }

    /// Use the same path for draft previews and confirmed launches, since the engine hashes it into the plan.
    static func materializePrivateKeyFile(_ token: String, directory: URL? = nil) throws -> (path: String, created: Bool) {
        guard token.range(of: "^[A-Za-z0-9._~-]{32,256}$", options: .regularExpression) == token.startIndex..<token.endIndex else {
            throw WorkflowEvidenceError.invalid("Shared prefix cache needs a 32–256 character URL-safe API key.")
        }
        let file = keyFileURL(for: digest(token), directory: directory)
        let base = file.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var directoryInfo = stat()
        guard lstat(base.path, &directoryInfo) == 0, directoryInfo.st_mode & S_IFMT == S_IFDIR,
              directoryInfo.st_uid == getuid(), directoryInfo.st_mode & 0o077 == 0 else {
            throw WorkflowEvidenceError.invalid("The shared prefix cache key directory must be private.")
        }
        let data = Data((token + "\n").utf8)
        var fileInfo = stat()
        if lstat(file.path, &fileInfo) == 0 {
            guard fileInfo.st_mode & S_IFMT == S_IFREG, fileInfo.st_uid == getuid(),
                  fileInfo.st_mode & 0o777 == 0o600, fileInfo.st_nlink == 1, fileInfo.st_size == data.count,
                  try Data(contentsOf: file) == data else {
                throw WorkflowEvidenceError.invalid("The existing shared prefix cache key file is unavailable or not private.")
            }
            return (file.path, false)
        }
        guard errno == ENOENT else {
            throw WorkflowEvidenceError.invalid("The shared prefix cache key file is unavailable.")
        }
        try data.write(to: file, options: .withoutOverwriting)
        do { try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        catch { try? manager.removeItem(at: file); throw error }
        return (file.path, true)
    }

    static func remove(_ hash: String) throws {
        try remove(hash, allowInteraction: !WorkbenchStatePaths.isHostedUnitTest())
    }

    static func remove(_ hash: String, allowInteraction: Bool) throws {
        try remove(hash, allowInteraction: allowInteraction, backend: .live)
    }

    static func remove(_ hash: String, allowInteraction: Bool, backend: KeychainBackend) throws {
        try runKeychainOperation(allowInteraction: allowInteraction, backend: backend) {
            let result = backend.delete(try identity(hash, backend: backend))
            if result == errSecInteractionNotAllowed { throw interactionNotAllowed }
            guard result == errSecSuccess || result == errSecItemNotFound else { throw unavailable }
        }
        let file = keyFileURL(for: hash)
        do { try FileManager.default.removeItem(at: file) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }

    private static let interactionLock = NSLock()

    private static func runKeychainOperation<T>(allowInteraction: Bool, backend: KeychainBackend, _ operation: () throws -> T) throws -> T {
        if allowInteraction {
            return try operation()
        }
        return try withoutInteraction(backend: backend, operation)
    }

    /// Legacy keychains need their own interaction fence; LAContext covers data-protection items.
    private static func withoutInteraction<T>(backend: KeychainBackend, _ operation: () throws -> T) throws -> T {
        interactionLock.lock()
        defer { interactionLock.unlock() }
        let (status, allowed) = backend.getUserInteractionAllowed()
        guard status == errSecSuccess, backend.setUserInteractionAllowed(false) == errSecSuccess else { throw unavailable }
        defer { _ = backend.setUserInteractionAllowed(allowed) }
        return try operation()
    }

    private static var unavailable: WorkflowEvidenceError {
        .invalid("The endpoint API key could not be read or saved in Keychain.")
    }

    private static var interactionNotAllowed: WorkflowEvidenceError {
        .invalid("Keychain denied access to the endpoint API key because user interaction was not allowed. Unlock the login keychain or grant mlx-workbench access in Keychain Access, or reset the key in Settings.")
    }

    private static func identity(_ hash: String, backend: KeychainBackend = .live) throws -> [String: Any] {
        guard !(WorkbenchStatePaths.isHostedUnitTest() && backend.isLive),
              hash.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { throw unavailable }
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: hash, kSecAttrSynchronizable as String: false]
    }
}

/// Host tokens live in the macOS login keychain, separate from exported connection settings.
enum HostCredentialStore {
    private static let service = "xyz.cavi.mlx-workbench.model-host"

    static func token(for id: UUID) throws -> String? {
        var query = identity(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else { throw HostCredentialError.unavailable }
        return token
    }

    static func setToken(_ token: String?, for id: UUID) throws {
        let query = identity(id)
        guard let token, !token.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw HostCredentialError.unavailable }
            return
        }
        guard token.utf8.count <= 16384,
              !token.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw HostCredentialError.invalidToken
        }
        let value = Data(token.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = value
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw HostCredentialError.unavailable }
        } else if status != errSecSuccess { throw HostCredentialError.unavailable }
    }

    private static func identity(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString]
    }
}

enum HostCredentialError: LocalizedError {
    case unavailable, invalidToken
    var errorDescription: String? {
        switch self {
        case .unavailable: return "The host token could not be read or saved in Keychain."
        case .invalidToken: return "The host token is invalid."
        }
    }
}
