import Foundation

/// A value guarded by a lock.
///
/// Used for the handful of flags the socket queue reads while the main thread
/// writes them — chiefly whether the popup is on screen, which is consulted in
/// the middle of answering a keystroke and so must not involve a thread hop.
public final class Atomic<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    public init(_ value: Value) {
        self.value = value
    }

    public func get() -> Value {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    public func set(_ newValue: Value) {
        lock.lock(); defer { lock.unlock() }
        value = newValue
    }

    @discardableResult
    public func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}
