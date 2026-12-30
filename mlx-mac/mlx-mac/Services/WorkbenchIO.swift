import Foundation
import os

/// Carries a file manager to a background queue. One without a delegate accepts calls from any thread.
struct SharedFileManager: Sendable {
    private let stored: OSAllocatedUnfairLock<FileManager>

    init(_ fileManager: FileManager) {
        stored = OSAllocatedUnfairLock(uncheckedState: fileManager)
    }

    var value: FileManager { stored.withLockUnchecked { $0 } }
}

/// Blocking filesystem and process work does not occupy the UI or Swift's cooperative pool.
enum WorkbenchIO {
    static func perform<Value>(on queue: DispatchQueue = .global(qos: .utility), _ operation: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: operation())
            }
        }
    }
}
