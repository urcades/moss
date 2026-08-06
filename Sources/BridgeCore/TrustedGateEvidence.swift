import Foundation

package struct TrustedGateEvidence: Codable, Equatable, Sendable {
    package var command: String
    package var inboundRowId: Int64?
    package var inboundGuid: String?
    package var inboundAt: String?
    package var outboundRowId: Int64?
    package var outboundGuid: String?
    package var outboundError: Int?
    package var outboundDateDelivered: Int64?
    package var outboundSnippet: String?
    package var followUpInboundRowId: Int64?
    package var followUpInboundGuid: String?
    package var followUpInboundAt: String?
    package var completionOutboundRowId: Int64?
    package var completionOutboundGuid: String?
    package var completionOutboundError: Int?
    package var completionOutboundDateDelivered: Int64?
    package var completionOutboundSnippet: String?

    package init(
        command: String,
        inboundRowId: Int64? = nil,
        inboundGuid: String? = nil,
        inboundAt: String? = nil,
        outboundRowId: Int64? = nil,
        outboundGuid: String? = nil,
        outboundError: Int? = nil,
        outboundDateDelivered: Int64? = nil,
        outboundSnippet: String? = nil,
        followUpInboundRowId: Int64? = nil,
        followUpInboundGuid: String? = nil,
        followUpInboundAt: String? = nil,
        completionOutboundRowId: Int64? = nil,
        completionOutboundGuid: String? = nil,
        completionOutboundError: Int? = nil,
        completionOutboundDateDelivered: Int64? = nil,
        completionOutboundSnippet: String? = nil
    ) {
        self.command = command
        self.inboundRowId = inboundRowId
        self.inboundGuid = inboundGuid
        self.inboundAt = inboundAt
        self.outboundRowId = outboundRowId
        self.outboundGuid = outboundGuid
        self.outboundError = outboundError
        self.outboundDateDelivered = outboundDateDelivered
        self.outboundSnippet = outboundSnippet
        self.followUpInboundRowId = followUpInboundRowId
        self.followUpInboundGuid = followUpInboundGuid
        self.followUpInboundAt = followUpInboundAt
        self.completionOutboundRowId = completionOutboundRowId
        self.completionOutboundGuid = completionOutboundGuid
        self.completionOutboundError = completionOutboundError
        self.completionOutboundDateDelivered = completionOutboundDateDelivered
        self.completionOutboundSnippet = completionOutboundSnippet
    }

    package var status: String {
        guard inboundRowId != nil else { return "missing-inbound" }
        guard outboundRowId != nil else { return "missing-outbound" }
        if let outboundError, outboundError != 0 { return "outbound-error-\(outboundError)" }
        if commandRequiresTrustedFollowUp(command) {
            guard followUpInboundRowId != nil else { return "awaiting-followup" }
            guard completionOutboundRowId != nil else { return "awaiting-completion" }
            if let completionOutboundError, completionOutboundError != 0 {
                return "completion-outbound-error-\(completionOutboundError)"
            }
        }
        return "observed"
    }
}

internal let defaultTrustedGateCommands: [String] = [
    "/codex status",
    "/codex gates",
    "/codex smoke text",
    "/codex smoke attachment",
    "/codex smoke bridge-attach",
    "/codex smoke generated-image",
    "/codex smoke edit-image-check",
    "/codex smoke app-server",
    "/codex smoke inbound-image-check",
    "/codex smoke outbound-image-check",
    "/codex smoke chrome",
    "/codex smoke browser",
    "/codex smoke computer-use",
    "/codex smoke automation",
    "/codex smoke callback",
    "/codex smoke app-server-callback",
    "/codex smoke mcp-elicitation-callback"
]

/// Two-step commands that require a trusted follow-up reply and a completion
/// outbound message before they count as observed.
internal let trustedGateCallbackCommands: [String] = [
    trustedGateCallbackSmokeCommand,
    trustedGateAppServerCallbackCommand,
    trustedGateMCPElicitationCallbackCommand
]

private let trustedGateCallbackSmokeCommand = "/codex smoke callback"
private let trustedGateAppServerCallbackCommand = "/codex smoke app-server-callback"
private let trustedGateMCPElicitationCallbackCommand = "/codex smoke mcp-elicitation-callback"

package func trustedGateEvidence(
    config: BridgeConfig,
    recipient: String? = nil,
    service: String = "iMessage",
    commands: [String] = defaultTrustedGateCommands,
    runner: ProcessRunner = ProcessRunner()
) async throws -> [TrustedGateEvidence] {
    let trusted = recipient ?? config.allowedSender
    let values = trustedSenderComparisonValues(trusted)
    guard !values.isEmpty else {
        return commands.map { TrustedGateEvidence(command: $0) }
    }
    let sql = trustedGateEvidenceSQL(commands: commands, service: service, senderValues: values)
    let result = try await runSQLiteCompatibilityQuery(["-readonly", "-json", config.messagesDbPath, sql], runner: runner)
    let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    let rows = output.isEmpty ? [] : try JSONDecoder().decode([SQLiteRow].self, from: Data(output.utf8))
    var byCommand = Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, TrustedGateEvidence)? in
        guard let command = row.string("command") else { return nil }
        return (
            command,
            TrustedGateEvidence(
                command: command,
                inboundRowId: row.int64("inboundRowId"),
                inboundGuid: row.string("inboundGuid"),
                inboundAt: appleTimestampToISO(row.string("inboundRawDate")),
                outboundRowId: row.int64("outboundRowId"),
                outboundGuid: row.string("outboundGuid"),
                outboundError: row.int64("outboundError").map(Int.init),
                outboundDateDelivered: row.int64("outboundDateDelivered"),
                outboundSnippet: row.string("outboundSnippet"),
                followUpInboundRowId: row.int64("followUpInboundRowId"),
                followUpInboundGuid: row.string("followUpInboundGuid"),
                followUpInboundAt: appleTimestampToISO(row.string("followUpInboundRawDate")),
                completionOutboundRowId: row.int64("completionOutboundRowId"),
                completionOutboundGuid: row.string("completionOutboundGuid"),
                completionOutboundError: row.int64("completionOutboundError").map(Int.init),
                completionOutboundDateDelivered: row.int64("completionOutboundDateDelivered"),
                completionOutboundSnippet: row.string("completionOutboundSnippet")
            )
        )
    })
    return commands.map { command in
        byCommand.removeValue(forKey: command.lowercased()) ?? TrustedGateEvidence(command: command)
    }
}

package func formatTrustedGateEvidence(_ evidence: [TrustedGateEvidence]) -> String {
    guard !evidence.isEmpty else { return "Trusted Messages gate evidence: no commands configured." }
    var lines = ["Trusted Messages gate evidence:"]
    for item in evidence {
        var parts = ["- \(item.command): \(item.status)"]
        if let inboundRowId = item.inboundRowId {
            parts.append("inbound row \(inboundRowId)")
        }
        if let outboundRowId = item.outboundRowId {
            parts.append("outbound row \(outboundRowId)")
        }
        if let outboundError = item.outboundError {
            parts.append("error \(outboundError)")
        }
        if let snippet = item.outboundSnippet, !snippet.isEmpty {
            parts.append("reply \"\(snippet)\"")
        }
        if let followUpInboundRowId = item.followUpInboundRowId {
            parts.append("follow-up inbound row \(followUpInboundRowId)")
        }
        if let completionOutboundRowId = item.completionOutboundRowId {
            parts.append("completion outbound row \(completionOutboundRowId)")
        }
        if let completionOutboundError = item.completionOutboundError,
           item.completionOutboundRowId != nil,
           completionOutboundError != 0 {
            parts.append("completion error \(completionOutboundError)")
        }
        if let completionSnippet = item.completionOutboundSnippet, !completionSnippet.isEmpty {
            parts.append("completion \"\(completionSnippet)\"")
        }
        if item.status == "awaiting-followup" {
            parts.append("Reply in Apple Messages to complete \(item.command)")
        } else if item.status == "awaiting-completion" {
            parts.append("Waiting for completion reply for \(item.command)")
        }
        lines.append(parts.joined(separator: "; "))
    }
    let missingInbound = evidence.filter { $0.status == "missing-inbound" }
    if let next = missingInbound.first {
        lines.append("")
        lines.append("Missing trusted inbound commands: \(missingInbound.count)")
        lines.append("Next trusted command to send from Apple Messages: \(next.command)")
    }
    return lines.joined(separator: "\n")
}

package func trustedGateSummaryText(_ evidence: [TrustedGateEvidence]) -> String {
    guard !evidence.isEmpty else { return "no commands configured" }
    let observed = evidence.filter { $0.status == "observed" }.count
    let missingInbound = evidence.filter { $0.status == "missing-inbound" }.count
    let incomplete = evidence.count - observed - missingInbound
    var parts = ["\(observed)/\(evidence.count) observed"]
    if missingInbound > 0 {
        parts.append("\(missingInbound) missing inbound")
    }
    if incomplete > 0 {
        parts.append("\(incomplete) incomplete")
    }
    if let next = evidence.first(where: { $0.status != "observed" }) {
        parts.append("next \(next.command) (\(next.status))")
    }
    return parts.joined(separator: "; ")
}

package func trustedGateRunbookText(commands: [String] = defaultTrustedGateCommands) -> String {
    var lines = [
        "Trusted Messages gate runbook",
        "Send these exact messages from the trusted Apple Messages chat, one at a time. After each command finishes, run /codex trusted-gates to inspect evidence."
    ]
    lines += commands.enumerated().map { index, command in
        "\(index + 1). \(command)"
    }
    lines += [
        "",
        "Two-step callback replies:",
        "After `/codex smoke callback` prompts, reply exactly: callback smoke reply",
        "After `/codex smoke app-server-callback` prompts, reply exactly: app-server callback smoke reply",
        "After `/codex smoke mcp-elicitation-callback` prompts, reply exactly: mcp elicitation smoke reply"
    ]
    return lines.joined(separator: "\n")
}

/// Composes the read-only chat.db query behind `trustedGateEvidence`. For each
/// command it selects the latest trusted inbound row, the earliest outbound
/// reply after it, and — for two-step callback commands — the trusted
/// follow-up inbound row and the completion outbound row. All injected values
/// flow through `sqlQuotedLiteral`.
internal func trustedGateEvidenceSQL(commands: [String], service: String, senderValues: [String]) -> String {
    let serviceLiteral = sqlQuotedLiteral(service)
    let commandList = commands.map { sqlQuotedLiteral($0.lowercased()) }.joined(separator: ", ")
    let callbackCommandList = trustedGateCallbackCommands.map { sqlQuotedLiteral($0) }.joined(separator: ", ")
    let inboundCTE = latestInboundPerCommandCTESQL(
        serviceLiteral: serviceLiteral,
        senderClause: trustedSenderSQLClause(column: "h.id", values: senderValues),
        commandList: commandList
    )
    let outboundJoin = earliestOutboundReplyJoinSQL(
        serviceLiteral: serviceLiteral,
        senderClause: trustedSenderSQLClause(column: "oh.id", values: senderValues)
    )
    let followUpJoin = callbackFollowUpInboundJoinSQL(
        serviceLiteral: serviceLiteral,
        senderClause: trustedSenderSQLClause(column: "fh.id", values: senderValues),
        boundarySenderClause: trustedSenderSQLClause(column: "bh.id", values: senderValues),
        commandList: commandList,
        callbackCommandList: callbackCommandList
    )
    let completionJoin = callbackCompletionOutboundJoinSQL(
        serviceLiteral: serviceLiteral,
        senderClause: trustedSenderSQLClause(column: "coh.id", values: senderValues),
        callbackCommandList: callbackCommandList
    )
    return """
    \(inboundCTE)
    SELECT
      li.command AS command,
      li.inboundRowId AS inboundRowId,
      li.inboundGuid AS inboundGuid,
      li.inboundRawDate AS inboundRawDate,
      o.ROWID AS outboundRowId,
      o.guid AS outboundGuid,
      COALESCE(o.error, 0) AS outboundError,
      COALESCE(o.date_delivered, 0) AS outboundDateDelivered,
      substr(COALESCE(NULLIF(o.text, ''), CAST(o.attributedBody AS TEXT), ''), 1, 160) AS outboundSnippet,
      f.ROWID AS followUpInboundRowId,
      f.guid AS followUpInboundGuid,
      CAST(f.date AS TEXT) AS followUpInboundRawDate,
      c.ROWID AS completionOutboundRowId,
      c.guid AS completionOutboundGuid,
      COALESCE(c.error, 0) AS completionOutboundError,
      COALESCE(c.date_delivered, 0) AS completionOutboundDateDelivered,
      substr(COALESCE(NULLIF(c.text, ''), CAST(c.attributedBody AS TEXT), ''), 1, 160) AS completionOutboundSnippet
    FROM latest_inbound li
    \(outboundJoin)
    \(followUpJoin)
    \(completionJoin)
    ORDER BY li.inboundRowId DESC;
    """
}

/// CTE pair that finds the newest trusted inbound row per gate command.
private func latestInboundPerCommandCTESQL(serviceLiteral: String, senderClause: String, commandList: String) -> String {
    """
    WITH trusted_inbound AS (
      SELECT
        lower(trim(COALESCE(m.text, ''))) AS command,
        m.ROWID AS inboundRowId,
        m.guid AS inboundGuid,
        CAST(m.date AS TEXT) AS inboundRawDate
      FROM message m
      LEFT JOIN handle h ON h.ROWID = m.handle_id
      WHERE m.is_from_me = 0
        AND COALESCE(m.service, h.service, 'iMessage') = \(serviceLiteral)
        AND (\(senderClause))
        AND lower(trim(COALESCE(m.text, ''))) IN (\(commandList))
    ),
    latest_inbound AS (
      SELECT ti.*
      FROM trusted_inbound ti
      JOIN (
        SELECT command, MAX(inboundRowId) AS maxInboundRowId
        FROM trusted_inbound
        GROUP BY command
      ) latest ON latest.command = ti.command AND latest.maxInboundRowId = ti.inboundRowId
    )
    """
}

/// Join selecting the earliest outbound message after the trusted inbound row.
private func earliestOutboundReplyJoinSQL(serviceLiteral: String, senderClause: String) -> String {
    """
    LEFT JOIN message o ON o.ROWID = (
      SELECT MIN(m2.ROWID)
      FROM message m2
      LEFT JOIN handle oh ON oh.ROWID = m2.handle_id
      WHERE m2.is_from_me = 1
        AND m2.ROWID > li.inboundRowId
        AND COALESCE(m2.service, oh.service, \(serviceLiteral)) = \(serviceLiteral)
        AND (m2.handle_id IS NULL OR \(senderClause))
    )
    """
}

/// Join selecting the trusted non-command follow-up reply for callback
/// commands, bounded by the next trusted inbound gate command.
private func callbackFollowUpInboundJoinSQL(
    serviceLiteral: String,
    senderClause: String,
    boundarySenderClause: String,
    commandList: String,
    callbackCommandList: String
) -> String {
    """
    LEFT JOIN message f ON f.ROWID = (
      SELECT MIN(m3.ROWID)
      FROM message m3
      LEFT JOIN handle fh ON fh.ROWID = m3.handle_id
      WHERE li.command IN (\(callbackCommandList))
        AND m3.is_from_me = 0
        AND m3.ROWID > o.ROWID
        AND COALESCE(m3.service, fh.service, \(serviceLiteral)) = \(serviceLiteral)
        AND (\(senderClause))
        AND trim(COALESCE(m3.text, '')) != ''
        AND lower(trim(COALESCE(m3.text, ''))) NOT LIKE '/codex%'
        AND m3.ROWID < COALESCE((
          SELECT MIN(bound.ROWID)
          FROM message bound
          LEFT JOIN handle bh ON bh.ROWID = bound.handle_id
          WHERE bound.is_from_me = 0
            AND bound.ROWID > li.inboundRowId
            AND COALESCE(bound.service, bh.service, \(serviceLiteral)) = \(serviceLiteral)
            AND (\(boundarySenderClause))
            AND lower(trim(COALESCE(bound.text, ''))) IN (\(commandList))
        ), 9223372036854775807)
    )
    """
}

/// Join selecting the completion outbound message that acknowledges a callback
/// follow-up, matched per callback command.
private func callbackCompletionOutboundJoinSQL(serviceLiteral: String, senderClause: String, callbackCommandList: String) -> String {
    let completionText = "lower(COALESCE(NULLIF(m4.text, ''), CAST(m4.attributedBody AS TEXT), ''))"
    return """
    LEFT JOIN message c ON c.ROWID = (
      SELECT MIN(m4.ROWID)
      FROM message m4
      LEFT JOIN handle coh ON coh.ROWID = m4.handle_id
      WHERE li.command IN (\(callbackCommandList))
        AND f.ROWID IS NOT NULL
        AND m4.is_from_me = 1
        AND m4.ROWID > f.ROWID
        AND COALESCE(m4.service, coh.service, \(serviceLiteral)) = \(serviceLiteral)
        AND (m4.handle_id IS NULL OR \(senderClause))
        AND (
          (li.command = \(sqlQuotedLiteral(trustedGateCallbackSmokeCommand))
            AND \(completionText) LIKE '%smoke callback passed:%')
          OR
          (li.command = \(sqlQuotedLiteral(trustedGateAppServerCallbackCommand))
            AND (
              \(completionText) LIKE '%success callback reply:%'
              OR \(completionText) LIKE '%callback completed with%'
            ))
          OR
          (li.command = \(sqlQuotedLiteral(trustedGateMCPElicitationCallbackCommand))
            AND \(completionText) LIKE '%success elicitation reply:%')
        )
    )
    """
}

private func commandRequiresTrustedFollowUp(_ command: String) -> Bool {
    trustedGateCallbackCommands.contains(command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
}

/// OR-joined equality clause matching a Messages handle column against the
/// trusted sender comparison values. Numeric values compare against the
/// punctuation-stripped handle; everything else compares lowercased text.
internal func trustedSenderSQLClause(column: String, values: [String]) -> String {
    let phoneExpression = normalizedSQLHandleExpression(column)
    let textExpression = "lower(coalesce(\(column), ''))"
    return values.map { value in
        let literal = sqlQuotedLiteral(value.lowercased())
        if value.allSatisfy(\.isNumber) {
            return "\(phoneExpression) = \(literal)"
        }
        return "\(textExpression) = \(literal)"
    }.joined(separator: " OR ")
}
