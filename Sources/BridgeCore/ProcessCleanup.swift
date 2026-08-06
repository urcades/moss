import Darwin
import Foundation

internal struct ProcessIdentity: Hashable, Sendable {
    var pid: Int32
    var startToken: String

    init(pid: Int32, startToken: String) {
        self.pid = pid
        self.startToken = startToken
    }
}

internal struct ProcessSnapshot: Equatable, Sendable {
    var identity: ProcessIdentity
    var parentPid: Int32
}

internal enum ProcessTreeSignal: Int32, Sendable {
    case terminate = 15
    case kill = 9
}

internal enum ProcessTreeTerminationStatus: Equatable, Sendable {
    case complete
    case unsafeToTerminate(pid: Int32)
}

internal struct ProcessTreeSeed: Sendable {
    var identities: [Int32: ProcessIdentity]
    var parentPids: [Int32: Int32]
}

/// Captures validated ownership edges while the launched root is still alive,
/// so cleanup can follow descendants that are later reparented.
internal final class ProcessTreeTracker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MessagesCodexBridge.ProcessTreeTracker")
    private var identities: [Int32: ProcessIdentity]
    private var parentPids: [Int32: Int32]
    private var timer: DispatchSourceTimer?

    init(rootIdentity: ProcessIdentity) {
        identities = [rootIdentity.pid: rootIdentity]
        parentPids = [:]
    }

    func start() {
        let initial = DirectProcessTree.systemSnapshot()
        queue.sync { capture(initial) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.capture(DirectProcessTree.systemSnapshot())
        }
        queue.sync { self.timer = timer }
        timer.resume()
    }

    func stopAndSeed() -> ProcessTreeSeed {
        queue.sync {
            timer?.cancel()
            timer = nil
            return ProcessTreeSeed(identities: identities, parentPids: parentPids)
        }
    }

    private func capture(_ snapshot: [Int32: ProcessSnapshot]) {
        let byParent = Dictionary(grouping: snapshot.values, by: \.parentPid)
        var expanded: Set<Int32> = []
        func visitChildren(of parent: Int32) {
            guard expanded.insert(parent).inserted else { return }
            for child in (byParent[parent] ?? []).sorted(by: { $0.identity.pid < $1.identity.pid }) {
                let pid = child.identity.pid
                guard pid > 1 else { continue }
                if let expected = identities[pid], child.identity != expected { continue }
                if identities[pid] == nil {
                    identities[pid] = child.identity
                    parentPids[pid] = parent
                }
                visitChildren(of: pid)
            }
        }
        let liveTracked = identities
            .filter { snapshot[$0.key]?.identity == $0.value }
            .map(\.key)
            .sorted()
        for pid in liveTracked { visitChildren(of: pid) }
    }
}

/// Pure process-tree traversal. The caller supplies snapshots, time, sleep, and
/// signalling; deterministic tests therefore never address a real PID.
internal enum DirectProcessTree {
    private static let nanosecondsPerSecond: UInt64 = 1_000_000_000

    static func graceNanoseconds(for seconds: Double) -> UInt64 {
        guard seconds > 0 else { return 0 }
        guard seconds.isFinite else { return .max }

        let wholeSecondsValue = seconds.rounded(.towardZero)
        let maximumWholeSeconds = UInt64.max / nanosecondsPerSecond
        guard wholeSecondsValue <= Double(maximumWholeSeconds) else { return .max }

        let wholeSeconds = UInt64(wholeSecondsValue)
        let (wholeNanoseconds, multiplicationOverflow) = wholeSeconds.multipliedReportingOverflow(
            by: nanosecondsPerSecond
        )
        guard !multiplicationOverflow else { return .max }

        let fractionalSeconds = seconds - wholeSecondsValue
        let fractionalNanoseconds = UInt64(
            (fractionalSeconds * Double(nanosecondsPerSecond)).rounded(.towardZero)
        )
        let (total, additionOverflow) = wholeNanoseconds.addingReportingOverflow(fractionalNanoseconds)
        return additionOverflow ? .max : total
    }

    static func saturatingDeadline(startingAt start: UInt64, graceNanoseconds: UInt64) -> UInt64 {
        let (deadline, overflow) = start.addingReportingOverflow(graceNanoseconds)
        return overflow ? .max : deadline
    }

    static func identity(of pid: Int32) -> ProcessIdentity? {
        snapshot(of: pid)?.identity
    }

    /// Revalidates the PID's start identity immediately before addressing that
    /// exact PID. A reused PID, an unreadable identity, and pid 1 are all
    /// rejected without invoking the signalling primitive.
    @discardableResult
    static func signalIfIdentityMatches(
        _ expected: ProcessIdentity,
        signal: ProcessTreeSignal,
        identity: (Int32) -> ProcessIdentity? = DirectProcessTree.identity,
        send: (Int32, Int32) -> Int32 = { Darwin.kill($0, $1) }
    ) -> Bool {
        guard expected.pid > 1, identity(expected.pid) == expected else { return false }
        return send(expected.pid, signal.rawValue) == 0
    }

    static func terminate(
        rootPid: Int32,
        rootIdentity: ProcessIdentity?,
        seed: ProcessTreeSeed? = nil,
        graceSeconds: Double,
        pollIntervalSeconds: Double = 0.05,
        monotonicNow: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        sleep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) },
        snapshots: () -> [Int32: ProcessSnapshot] = systemSnapshot,
        signal: (ProcessIdentity, ProcessTreeSignal) -> Bool
    ) -> ProcessTreeTerminationStatus {
        guard rootPid > 1 else { return .unsafeToTerminate(pid: rootPid) }
        guard let rootIdentity else { return .unsafeToTerminate(pid: rootPid) }
        var current = snapshots()
        if let currentRoot = current[rootPid] {
            guard currentRoot.identity == rootIdentity else { return .complete }
        } else {
            guard seed?.identities[rootPid] == rootIdentity else { return .complete }
        }
        var tracked = seed?.identities ?? [rootPid: rootIdentity]
        tracked[rootPid] = rootIdentity
        var trackedParent = seed?.parentPids ?? [:]
        trackedParent[rootPid] = trackedParent[rootPid] ?? current[rootPid]?.parentPid ?? 0

        func discoverNew(_ snapshot: [Int32: ProcessSnapshot], sendTerminate: Bool) -> ProcessTreeTerminationStatus {
            let byParent = Dictionary(grouping: snapshot.values, by: \.parentPid)
            var expanded: Set<Int32> = []

            func visitChildren(of parent: Int32) -> ProcessTreeTerminationStatus {
                guard expanded.insert(parent).inserted else { return .complete }
                let children = (byParent[parent] ?? []).sorted { $0.identity.pid < $1.identity.pid }
                for child in children where child.identity.pid > 1 {
                    let pid = child.identity.pid
                    let isNew = tracked[pid] == nil
                    if let expected = tracked[pid], child.identity != expected {
                        // A reused tracked PID is neither signalled nor used as
                        // an ownership edge to discover further processes.
                        continue
                    }
                    if isNew {
                        tracked[pid] = child.identity
                        trackedParent[pid] = parent
                    }
                    let childStatus = visitChildren(of: pid)
                    guard childStatus == .complete else { return childStatus }
                    if isNew, sendTerminate, !signal(child.identity, .terminate) {
                        return .unsafeToTerminate(pid: child.identity.pid)
                    }
                }
                return .complete
            }

            let liveTrackedRoots = tracked
                .filter { snapshot[$0.key]?.identity == $0.value }
                .map(\.key)
                .sorted()
            for pid in liveTrackedRoots {
                let status = visitChildren(of: pid)
                guard status == .complete else { return status }
            }
            return .complete
        }

        func trackedDescendantsFirst() -> [Int32] {
            let byParent = Dictionary(grouping: trackedParent.keys.filter { $0 != rootPid }) {
                trackedParent[$0] ?? 0
            }
            var visited: Set<Int32> = [rootPid]
            func visit(_ parent: Int32) -> [Int32] {
                let children = (byParent[parent] ?? [])
                    .sorted()
                    .filter { visited.insert($0).inserted }
                return children.flatMap { visit($0) + [$0] }
            }
            return visit(rootPid) + [rootPid]
        }

        var status = discoverNew(current, sendTerminate: false)
        guard status == .complete else { return status }
        for pid in trackedDescendantsFirst() {
            guard let expected = tracked[pid], current[pid]?.identity == expected else { continue }
            guard signal(expected, .terminate) else { return .unsafeToTerminate(pid: expected.pid) }
        }

        let graceNanoseconds = graceNanoseconds(for: graceSeconds)
        let startedAt = monotonicNow()
        let deadline = saturatingDeadline(startingAt: startedAt, graceNanoseconds: graceNanoseconds)
        while true {
            let currentUptime = monotonicNow()
            guard currentUptime < deadline else { break }
            let remaining = Double(deadline - currentUptime) / Double(nanosecondsPerSecond)
            sleep(min(max(0.001, pollIntervalSeconds), remaining))
            current = snapshots()
            status = discoverNew(current, sendTerminate: true)
            guard status == .complete else { return status }
            if tracked.allSatisfy({ current[$0.key]?.identity != $0.value }) { return .complete }
        }

        current = snapshots()
        status = discoverNew(current, sendTerminate: true)
        guard status == .complete else { return status }
        for pid in trackedDescendantsFirst() {
            guard let expected = tracked[pid], current[pid]?.identity == expected else { continue }
            // The final snapshot identity is passed to the signalling adapter;
            // the system adapter must revalidate it immediately before use.
            guard signal(expected, .kill) else { return .unsafeToTerminate(pid: expected.pid) }
        }
        return .complete
    }

    static func systemSnapshot() -> [Int32: ProcessSnapshot] {
        let capacity = max(64, Int(proc_listallpids(nil, 0)) + 64)
        var pids = [Int32](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride)))
        guard count > 0 else { return [:] }
        var result: [Int32: ProcessSnapshot] = [:]
        for pid in pids.prefix(min(count, pids.count)) where pid > 1 {
            guard let snapshot = snapshot(of: pid) else { continue }
            result[pid] = snapshot
        }
        return result
    }

    private static func snapshot(of pid: Int32) -> ProcessSnapshot? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize else { return nil }
        return ProcessSnapshot(
            identity: ProcessIdentity(
                pid: pid,
                startToken: "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
            ),
            parentPid: Int32(info.pbi_ppid)
        )
    }
}

package struct ProcessCleanupResult: Equatable, Sendable {
    package var rootPid: Int32
    package var terminatedPids: [Int32]
    /// Pids that survived SIGTERM through the grace period and were sent SIGKILL.
    package var killedPids: [Int32]

    package init(rootPid: Int32, terminatedPids: [Int32], killedPids: [Int32] = []) {
        self.rootPid = rootPid
        self.terminatedPids = terminatedPids
        self.killedPids = killedPids
    }
}

/// Command seam for process cleanup so signalling and probing can be faked in tests.
/// Implementations throw when the command fails (non-zero exit), so `kill -0 <pid>`
/// succeeding means the process is still alive.
internal protocol ProcessCleanupCommandRunning {
    @discardableResult
    func runCleanupCommand(_ executable: String, _ arguments: [String]) throws -> String
}

extension ProcessRunner: ProcessCleanupCommandRunning {
    @discardableResult
    func runCleanupCommand(_ executable: String, _ arguments: [String]) throws -> String {
        let result = try ProcessRunner.runSyncResult(executable, arguments, timeoutMs: nil)
        guard result.exitCode == 0 else {
            throw ProcessRunnerError.nonZero("\(executable) exited with code \(result.exitCode)", result)
        }
        return result.stdout
    }
}

internal func descendantProcessIds(of pid: Int32, runner: any ProcessCleanupCommandRunning) -> [Int32] {
    let output = (try? runner.runCleanupCommand("/usr/bin/pgrep", ["-P", "\(pid)"])) ?? ""
    let children = output
        .split(whereSeparator: \.isNewline)
        .compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    return children.flatMap { descendantProcessIds(of: $0, runner: runner) + [$0] }
}

/// Identity-safe system implementation. It snapshots the root start identity,
/// revalidates every exact PID immediately before signalling, rediscovers
/// descendants during the grace period, and never addresses a process group.
@discardableResult
package func terminateProcessTree(
    rootPid: Int32,
    graceSeconds: Double = 2,
    killPollIntervalSeconds: Double = 0.1,
    sleeper: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }
) -> ProcessCleanupResult {
    let rootIdentity = DirectProcessTree.identity(of: rootPid)
    var terminated: [Int32] = []
    var killed: [Int32] = []
    _ = DirectProcessTree.terminate(
        rootPid: rootPid,
        rootIdentity: rootIdentity,
        graceSeconds: graceSeconds,
        pollIntervalSeconds: killPollIntervalSeconds,
        sleep: sleeper,
        signal: { identity, signal in
            guard DirectProcessTree.signalIfIdentityMatches(identity, signal: signal) else { return false }
            switch signal {
            case .terminate: terminated.append(identity.pid)
            case .kill: killed.append(identity.pid)
            }
            return true
        }
    )
    return ProcessCleanupResult(rootPid: rootPid, terminatedPids: terminated, killedPids: killed)
}

/// Injectable legacy command seam retained for deterministic existing fakes.
/// Production callers use the identity-safe overload above.
@discardableResult
internal func terminateProcessTree(
    rootPid: Int32,
    runner: any ProcessCleanupCommandRunning,
    graceSeconds: Double = 2,
    killPollIntervalSeconds: Double = 0.1,
    sleeper: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) },
    clock: () -> Date = Date.init
) -> ProcessCleanupResult {
    let targets = descendantProcessIds(of: rootPid, runner: runner) + [rootPid]
    for pid in targets {
        _ = try? runner.runCleanupCommand("/bin/kill", ["-TERM", "\(pid)"])
    }
    let deadline = clock().addingTimeInterval(max(0, graceSeconds))
    var survivors = survivingProcessIds(targets, runner: runner)
    while !survivors.isEmpty, clock() < deadline {
        sleeper(max(0.01, killPollIntervalSeconds))
        survivors = survivingProcessIds(survivors, runner: runner)
    }
    for pid in survivors {
        _ = try? runner.runCleanupCommand("/bin/kill", ["-KILL", "\(pid)"])
    }
    return ProcessCleanupResult(rootPid: rootPid, terminatedPids: targets, killedPids: survivors)
}

private func survivingProcessIds(_ pids: [Int32], runner: any ProcessCleanupCommandRunning) -> [Int32] {
    pids.filter { pid in
        (try? runner.runCleanupCommand("/bin/kill", ["-0", "\(pid)"])) != nil
    }
}
