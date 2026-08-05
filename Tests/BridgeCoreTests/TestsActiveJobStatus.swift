@testable import BridgeCore
import Foundation

func runActiveJobStatusTests() throws {
    try testActiveJobStatusRawValuesRoundTrip()
    try testActiveJobStatusKindIsNilForUnknownOrMissingStatus()
    try testActiveJobSetStatusWritesLegacyStatusString()
    try testActiveJobDecodesLegacyStatusStringIntoStatusKind()
}

func testActiveJobStatusRawValuesRoundTrip() throws {
    let expectedRawValues: [ActiveJobStatus: String] = [
        .starting: "starting",
        .running: "running",
        .completed: "completed",
        .failed: "failed",
        .canceling: "canceling",
        .waitingForUser: "waitingForUser",
        .waitingForPermission: "waitingForPermission"
    ]
    for (kind, raw) in expectedRawValues {
        try expect(kind.rawValue == raw, "\(raw) case exposes the legacy raw value")
        try expect(ActiveJobStatus(rawValue: raw) == kind, "\(raw) raw value round-trips back to its case")
    }
    try expect(ActiveJobStatus.allCases.count == expectedRawValues.count, "every ActiveJobStatus case is covered by the round-trip table")
}

func testActiveJobStatusKindIsNilForUnknownOrMissingStatus() throws {
    var job = makeActiveJobStatusFixture(status: "some-future-status")
    try expect(job.statusKind == nil, "unknown status string maps to nil statusKind for forward compatibility")
    try expect(job.status == "some-future-status", "unknown status string is preserved verbatim")
    job.status = nil
    try expect(job.statusKind == nil, "missing status maps to nil statusKind")
}

func testActiveJobSetStatusWritesLegacyStatusString() throws {
    var job = makeActiveJobStatusFixture(status: nil)
    job.setStatus(.waitingForPermission)
    try expect(job.status == "waitingForPermission", "setStatus writes the exact legacy waitingForPermission string")
    try expect(job.statusKind == .waitingForPermission, "setStatus is observable through statusKind")
    job.setStatus(.canceling)
    try expect(job.status == "canceling", "setStatus writes the exact legacy canceling string")
}

func testActiveJobDecodesLegacyStatusStringIntoStatusKind() throws {
    let fixture = """
    {
        "jobId": "job-status-fixture",
        "type": "promptBatch",
        "receivedAt": "2026-07-03T08:00:00.000Z",
        "promptPreview": "do work",
        "status": "waitingForPermission"
    }
    """
    let job = try JSONDecoder().decode(ActiveJob.self, from: Data(fixture.utf8))
    try expect(job.status == "waitingForPermission", "decoded fixture keeps the raw status string")
    try expect(job.statusKind == .waitingForPermission, "decoded legacy status string yields the matching statusKind")
}

private func makeActiveJobStatusFixture(status: String?) -> ActiveJob {
    ActiveJob(
        jobId: "job-status-fixture",
        guid: "guid-status-fixture",
        rowId: 1,
        type: "promptBatch",
        receivedAt: "2026-07-03T08:00:00.000Z",
        promptPreview: "do work",
        recipient: "+1",
        service: "iMessage",
        startedAt: nil,
        lastProgressAt: nil,
        lastUserUpdateAt: nil,
        lastEventAt: nil,
        codexPid: nil,
        codexSessionId: nil,
        codexTurnId: nil,
        outputPath: nil,
        sessionLogPath: nil,
        status: status,
        lastObservedSummary: nil,
        permissionRecoveryAttempts: nil,
        waitingForPermissionSince: nil,
        lastPermissionEventId: nil
    )
}
