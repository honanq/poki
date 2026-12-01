// Poki's iOS 17 backport; independently implemented, not a Synchronization typealias.
import Foundation

/// Only the Mutex operations used by the pinned PiSwift build targets.
/// Like Mutex, this lock is nonrecursive and must not span an await.
struct PokiLegacyMutex<Value: ~Copyable>: ~Copyable, @unchecked Sendable {
    private let lock = NSLock()
    private let value: UnsafeMutablePointer<Value>

    init(_ initialValue: consuming sending Value) {
        value = .allocate(capacity: 1)
        value.initialize(to: consume initialValue)
    }

    deinit {
        value.deinitialize(count: 1)
        value.deallocate()
    }

    // Safety: the pointer never escapes, and every access is under this lock.
    // `sending` prevents non-Sendable aliases entering or leaving the stored region.
    // The noncopyable owner keeps one allocation alive through each borrowing call.
    @discardableResult
    borrowing func withLock<Result: ~Copyable>(
        _ body: (inout sending Value) throws -> sending Result
    ) rethrows -> sending Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value.pointee)
    }
}
