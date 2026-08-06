@testable import BridgeCore
import Darwin
import Foundation

/// Emergency cleanup for tests that intentionally exercise live signals.
/// It records only suite-owned exact process identities and revalidates each
/// identity before an emergency SIGKILL.
final class ExactProcessFixtureJanitor: @unchecked Sendable {
    private let lock = NSLock()
    private var identities: [ProcessIdentity] = []
    private var failedPids: [Int32] = []

    var registrationFailures: [Int32] { lock.withLock { failedPids } }

    func register(_ pid: Int32) {
        guard pid > 1 else {
            lock.withLock { failedPids.append(pid) }
            return
        }
        for _ in 0..<20 {
            if let identity = DirectProcessTree.identity(of: pid) {
                lock.withLock {
                    if !identities.contains(identity) { identities.append(identity) }
                }
                return
            }
            Thread.sleep(forTimeInterval: 0.001)
        }
        lock.withLock { failedPids.append(pid) }
    }

    func cleanup() {
        let registered = lock.withLock { identities }
        let snapshot = DirectProcessTree.systemSnapshot()
        let byParent = Dictionary(grouping: snapshot.values, by: \.parentPid)
        var expanded: Set<Int32> = []
        func descendants(of identity: ProcessIdentity) -> [ProcessIdentity] {
            guard snapshot[identity.pid]?.identity == identity,
                  expanded.insert(identity.pid).inserted else { return [] }
            return (byParent[identity.pid] ?? []).flatMap { child in
                descendants(of: child.identity) + [child.identity]
            }
        }
        let discovered = registered.flatMap { descendants(of: $0) }
        var seen: Set<ProcessIdentity> = []
        let exactTargets = (discovered + registered).filter { seen.insert($0).inserted }
        for identity in exactTargets {
            _ = DirectProcessTree.signalIfIdentityMatches(identity, signal: .kill)
        }
        for identity in exactTargets {
            for _ in 0..<200 {
                if DirectProcessTree.identity(of: identity.pid) != identity { break }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }
}
