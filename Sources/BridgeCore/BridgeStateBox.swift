import Foundation

package final class BridgeStateBox: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var value: BridgeState

    package init(_ value: BridgeState) {
        self.value = value
    }

    package func snapshot() -> BridgeState {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    package func replace(_ value: BridgeState) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    @discardableResult
    package func mutate<T>(_ update: (inout BridgeState) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try update(&value)
    }
}
