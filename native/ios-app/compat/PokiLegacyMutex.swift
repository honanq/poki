// Stand-in for Synchronization.Mutex, which needs iOS 18, so that PiSwift runs on iOS 17.
// Like Mutex it is not recursive and must not be held across an await.
import Foundation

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

    @discardableResult
    borrowing func withLock<Result: ~Copyable>(_ body: (inout sending Value) throws -> sending Result) rethrows -> sending Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value.pointee)
    }
}
