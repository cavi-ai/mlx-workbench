import Darwin
import Foundation
import os

// MARK: - JSONStore
//
// Generic durable list store: JSON array on disk, atomic replace, and a
// throw on corrupt data so a damaged file is never silently overwritten
// (upsert loads first, so corruption blocks writes until a human looks).
// New state stores should use this instead of cloning the pattern.

final class JSONStore<Value: Codable>: Sendable {
    private let fileURL: URL
    private let sharedFileManager: SharedFileManager
    private var fileManager: FileManager { sharedFileManager.value }
    private let replaceItem: @Sendable (URL, URL) throws -> Void
    private let file: JSONStoreFile

    /// The on-disk location, for stores that derive sibling files.
    var url: URL { fileURL }

    init(fileURL: URL, fileManager: FileManager = .default) {
        let shared = SharedFileManager(fileManager)
        self.fileURL = fileURL
        self.sharedFileManager = shared
        self.replaceItem = { existingURL, temporaryURL in
            _ = try shared.value.replaceItemAt(
                existingURL,
                withItemAt: temporaryURL,
                backupItemName: nil,
                options: .usingNewMetadataOnly
            )
        }
        file = JSONStoreFile.shared(for: fileURL)
    }

    init(
        fileURL: URL,
        fileManager: FileManager = .default,
        replaceItem: @escaping @Sendable (URL, URL) throws -> Void
    ) {
        self.fileURL = fileURL
        self.sharedFileManager = SharedFileManager(fileManager)
        self.replaceItem = replaceItem
        file = JSONStoreFile.shared(for: fileURL)
    }

    func load() throws -> [Value] {
        try withLock {
            try loadUnlocked()
        }
    }

    func replaceAll(_ values: [Value]) throws {
        try withLock {
            try write(values)
        }
    }

    /// One atomic read-modify-write for a batch, preserving concurrent store edits.
    func mutate<Result>(_ mutation: (inout [Value]) throws -> Result) throws -> Result {
        try withLock {
            var values = try loadUnlocked()
            let result = try mutation(&values)
            try write(values)
            return result
        }
    }

    func upsert<ID: Equatable>(_ value: Value, id keyPath: KeyPath<Value, ID>) throws {
        try withLock {
            var values = try loadUnlocked()
            if let index = values.firstIndex(where: { $0[keyPath: keyPath] == value[keyPath: keyPath] }) {
                values[index] = value
            } else {
                values.append(value)
            }
            try write(values)
        }
    }

    /// Append a fresh identity only while the source snapshot still matches, under the mutation lock.
    @discardableResult
    func insert<ID: Equatable>(_ value: Value, requiring original: Value, id keyPath: KeyPath<Value, ID>) throws -> Bool where Value: Equatable {
        try withLock {
            var values = try loadUnlocked()
            guard values.first(where: { $0[keyPath: keyPath] == original[keyPath: keyPath] }) == original,
                  !values.contains(where: { $0[keyPath: keyPath] == value[keyPath: keyPath] }) else { return false }
            values.append(value)
            try write(values)
            return true
        }
    }

    /// Read and change one existing identity under the same mutation lock.
    /// Returning nil removes it; a missing identity never creates a store.
    @discardableResult
    func update<ID: Equatable>(id: ID, keyPath: KeyPath<Value, ID>, transform: (Value) throws -> Value?) throws -> Bool {
        try withLock {
            var values = try loadUnlocked()
            guard let index = values.firstIndex(where: { $0[keyPath: keyPath] == id }) else { return false }
            if let updated = try transform(values[index]) { values[index] = updated }
            else { values.remove(at: index) }
            try write(values)
            return true
        }
    }

    private func loadUnlocked() throws -> [Value] {
        guard let stamp = JSONStoreFile.Stamp(path: fileURL.path) else {
            file.cached = nil
            return []
        }
        if let cached = file.cached, cached.stamp == stamp, let values = cached.values as? [Value] { return values }
        let values = try JSONDecoder().decode([Value].self, from: Data(contentsOf: fileURL))
        file.cached = (stamp, values)
        return values
    }

    private func write(_ values: [Value]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(values)
        let directory = fileURL.deletingLastPathComponent()
        let temporaryURL = fileURL.appendingPathExtension("tmp-\(UUID().uuidString)")

        // A symbolic link at the store path would redirect every durable
        // write to wherever the link points. Refuse, never follow.
        try Self.refuseSymlink(fileURL, fileManager: fileManager)

        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: temporaryURL.path) {
            try? fileManager.removeItem(at: temporaryURL)
        }

        file.cached = nil
        do {
            try Data().write(to: temporaryURL, options: .withoutOverwriting)
            let output = try FileHandle(forWritingTo: temporaryURL)
            do {
                try output.write(contentsOf: data)
                try output.synchronize()
                try output.close()
            } catch {
                try? output.close()
                throw error
            }
            if fileManager.fileExists(atPath: fileURL.path) {
                try replaceItem(fileURL, temporaryURL)
            } else {
                try fileManager.moveItem(at: temporaryURL, to: fileURL)
            }
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
        Self.synchronizeDirectory(directory)
        if let stamp = JSONStoreFile.Stamp(path: fileURL.path) { file.cached = (stamp, values) }
    }

    /// Object-array history reads retain at most one encoded record at a time.
    func loadStreaming() throws -> [Value] {
        try withLock {
            var values: [Value] = []
            try JSONRecordStream.forEach(at: fileURL) { data in
                values.append(try JSONDecoder().decode(Value.self, from: data))
            }
            return values
        }
    }

    func findStreaming<ID: Equatable>(id: ID, keyPath: KeyPath<Value, ID>) throws -> Value? {
        try withLock {
            var found: Value?
            try JSONRecordStream.forEach(at: fileURL) { data in
                let value = try JSONDecoder().decode(Value.self, from: data)
                if found == nil, value[keyPath: keyPath] == id { found = value }
            }
            return found
        }
    }

    func upsertStreaming<ID: Equatable>(_ value: Value, id keyPath: KeyPath<Value, ID>) throws {
        try withLock {
            var found = false
            try rewriteStreaming(append: { found ? nil : value }) { current in
                guard !found, current[keyPath: keyPath] == value[keyPath: keyPath] else { return .keep }
                found = true
                return .replace(value)
            }
        }
    }

    @discardableResult
    func updateStreaming<ID: Equatable>(id: ID, keyPath: KeyPath<Value, ID>,
                                        transform: (Value) throws -> Value?) throws -> Bool {
        try withLock {
            guard fileManager.fileExists(atPath: fileURL.path) else { return false }
            var found = false
            try rewriteStreaming(append: { nil }) { current in
                guard !found, current[keyPath: keyPath] == id else { return .keep }
                found = true
                return try transform(current).map(RecordChange.replace) ?? .remove
            }
            return found
        }
    }

    private enum RecordChange { case keep, replace(Value), remove }

    /// Untouched records keep their bytes, including fields this version does not decode.
    /// Publication happens only after every record has decoded and the staged file is synced.
    private func rewriteStreaming(append: () -> Value?, change: (Value) throws -> RecordChange) throws {
        try Self.refuseSymlink(fileURL, fileManager: fileManager)
        file.cached = nil
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporaryURL = fileURL.appendingPathExtension("tmp-\(UUID().uuidString)")
        try Data().write(to: temporaryURL, options: .withoutOverwriting)
        defer { try? fileManager.removeItem(at: temporaryURL) }
        let output = try FileHandle(forWritingTo: temporaryURL)
        defer { try? output.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        var first = true, changed = false
        func emit(_ data: Data) throws {
            if !first { try output.write(contentsOf: Data(",\n".utf8)) }
            try output.write(contentsOf: data)
            first = false
        }
        try output.write(contentsOf: Data("[\n".utf8))
        try JSONRecordStream.forEach(at: fileURL) { data in
            let value = try JSONDecoder().decode(Value.self, from: data)
            switch try change(value) {
            case .keep: try emit(data)
            case .replace(let replacement): try emit(encoder.encode(replacement)); changed = true
            case .remove: changed = true
            }
        }
        if let value = append() { try emit(encoder.encode(value)); changed = true }
        guard changed else { return }
        try output.write(contentsOf: Data("\n]\n".utf8))
        try output.synchronize()
        try output.close()
        try Self.refuseSymlink(fileURL, fileManager: fileManager)
        if fileManager.fileExists(atPath: fileURL.path) { try replaceItem(fileURL, temporaryURL) }
        else { try fileManager.moveItem(at: temporaryURL, to: fileURL) }
        Self.synchronizeDirectory(directory)
    }

    static func refuseSymlink(_ url: URL, fileManager: FileManager) throws {
        do {
            _ = try fileManager.destinationOfSymbolicLink(atPath: url.path)
        } catch {
            return // Not a symbolic link; normal write proceeds.
        }
        throw JSONStoreError.symlinkRefused(url.path)
    }

    private static func synchronizeDirectory(_ directory: URL) {
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { return }
        _ = fsync(descriptor)
        close(descriptor)
    }

    private func withLock<T>(_ operation: () throws -> T) rethrows -> T {
        file.lock.lock()
        defer { file.lock.unlock() }
        return try operation()
    }

    static func defaultFileURL(_ fileName: String, fileManager: FileManager = .default) -> URL {
        WorkbenchStatePaths.applicationSupport(fileManager: fileManager)
            .appendingPathComponent(fileName, isDirectory: false)
    }
}

final class JSONStoreFile: Sendable {
    struct Stamp: Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modified: timespec

        init?(path: String) {
            var status = stat()
            guard stat(path, &status) == 0 else { return nil }
            device = status.st_dev
            inode = status.st_ino
            size = status.st_size
            modified = status.st_mtimespec
        }

        static func == (lhs: Stamp, rhs: Stamp) -> Bool {
            lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
                && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
        }
    }

    /// Held for a whole read or read-modify-write; `cached` is only used under it.
    let lock = NSLock()
    private let cache = OSAllocatedUnfairLock<(stamp: Stamp, values: Any)?>(uncheckedState: nil)
    var cached: (stamp: Stamp, values: Any)? {
        get { cache.withLockUnchecked { $0 } }
        set { cache.withLockUnchecked { $0 = newValue } }
    }

    private static let registry = OSAllocatedUnfairLock(initialState: [String: JSONStoreFile]())

    static func shared(for url: URL) -> JSONStoreFile {
        let key = url.standardizedFileURL.path
        return registry.withLock { registry in
            if let file = registry[key] { return file }
            let file = JSONStoreFile()
            registry[key] = file
            return file
        }
    }
}

enum JSONStoreError: LocalizedError {
    case symlinkRefused(String)

    var errorDescription: String? {
        switch self {
        case .symlinkRefused(let path):
            return "Refusing to write a durable store through a symbolic link: \(path)"
        }
    }
}
