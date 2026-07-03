import Foundation

public struct ProcessCleanupResult: Equatable, Sendable {
    public var rootPid: Int32
    public var terminatedPids: [Int32]
    /// Pids that survived SIGTERM through the grace period and were sent SIGKILL.
    public var killedPids: [Int32]

    public init(rootPid: Int32, terminatedPids: [Int32], killedPids: [Int32] = []) {
        self.rootPid = rootPid
        self.terminatedPids = terminatedPids
        self.killedPids = killedPids
    }
}

/// Command seam for process cleanup so signalling and probing can be faked in tests.
/// Implementations throw when the command fails (non-zero exit), so `kill -0 <pid>`
/// succeeding means the process is still alive.
public protocol ProcessCleanupCommandRunning {
    @discardableResult
    func runCleanupCommand(_ executable: String, _ arguments: [String]) throws -> String
}

extension ProcessRunner: ProcessCleanupCommandRunning {
    @discardableResult
    public func runCleanupCommand(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else {
            throw ProcessRunnerError.nonZero(
                "\(executable) exited with code \(process.terminationStatus)",
                ProcessResult(stdout: text, stderr: "", exitCode: process.terminationStatus)
            )
        }
        return text
    }
}

public func descendantProcessIds(of pid: Int32, runner: any ProcessCleanupCommandRunning = ProcessRunner()) -> [Int32] {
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
public func terminateProcessTree(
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
