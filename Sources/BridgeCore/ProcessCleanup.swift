import Foundation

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
package protocol ProcessCleanupCommandRunning {
    @discardableResult
    func runCleanupCommand(_ executable: String, _ arguments: [String]) throws -> String
}

extension ProcessRunner: ProcessCleanupCommandRunning {
    @discardableResult
    package func runCleanupCommand(_ executable: String, _ arguments: [String]) throws -> String {
        let result = try ProcessRunner.runSyncResult(executable, arguments, timeoutMs: nil)
        guard result.exitCode == 0 else {
            throw ProcessRunnerError.nonZero("\(executable) exited with code \(result.exitCode)", result)
        }
        return result.stdout
    }
}

internal func descendantProcessIds(of pid: Int32, runner: any ProcessCleanupCommandRunning = ProcessRunner()) -> [Int32] {
    let output = (try? runner.runCleanupCommand("/usr/bin/pgrep", ["-P", "\(pid)"])) ?? ""
    let children = output
        .split(whereSeparator: \.isNewline)
        .compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    return children.flatMap { descendantProcessIds(of: $0, runner: runner) + [$0] }
}

/// Sends SIGTERM to the process tree rooted at `rootPid` (descendants first), waits up to
/// `graceSeconds` for the tree to exit, then sends SIGKILL to any survivors.
/// `sleeper` and `clock` are injectable so tests can advance time without sleeping.
@discardableResult
package func terminateProcessTree(
    rootPid: Int32,
    runner: any ProcessCleanupCommandRunning = ProcessRunner(),
    graceSeconds: Double = 5,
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
