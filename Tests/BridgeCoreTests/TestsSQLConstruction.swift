@testable import BridgeCore
import Foundation

func runSQLConstructionTests() throws {
    try testTrustedGateEvidenceSQLMatchesGolden()
    try testTrustedGateEvidenceSQLEscapesEmbeddedQuotes()
    try testTrustedSenderSQLClauseMatchesGoldenAndEscapesQuotes()
    try testOutgoingEvidenceSQLBuildersEscapeQuotes()
    try testTrustedGateCallbackCommandsMatchHardcodedList()
}

func testTrustedGateEvidenceSQLMatchesGolden() throws {
    let sql = trustedGateEvidenceSQL(
        commands: ["/codex status", "/codex smoke callback"],
        service: "iMessage",
        senderValues: ["5550104477", "codex@example.com"]
    )
    if sql != goldenTrustedGateEvidenceSQL {
        printFirstDifference(expected: goldenTrustedGateEvidenceSQL, actual: sql)
    }
    try expect(sql == goldenTrustedGateEvidenceSQL, "trusted gate evidence SQL matches golden fixture byte-for-byte")

    // Key composed fragments, asserted independently for clearer failures.
    try expect(sql.contains("WITH trusted_inbound AS ("), "evidence SQL declares trusted_inbound CTE")
    try expect(sql.contains("latest_inbound AS ("), "evidence SQL declares latest_inbound CTE")
    try expect(
        sql.contains("AND lower(trim(COALESCE(m.text, ''))) IN ('/codex status', '/codex smoke callback')"),
        "evidence SQL filters inbound rows to the quoted command list"
    )
    try expect(
        sql.contains("AND COALESCE(m.service, h.service, 'iMessage') = 'iMessage'"),
        "evidence SQL constrains inbound rows to the quoted service literal"
    )
    try expect(sql.contains("LEFT JOIN message o ON o.ROWID = (\n  SELECT MIN(m2.ROWID)"), "evidence SQL joins earliest outbound reply after inbound")
    try expect(sql.contains("LEFT JOIN message f ON f.ROWID = (\n  SELECT MIN(m3.ROWID)"), "evidence SQL joins callback follow-up inbound")
    try expect(sql.contains("LEFT JOIN message c ON c.ROWID = (\n  SELECT MIN(m4.ROWID)"), "evidence SQL joins callback completion outbound")
    try expect(
        sql.contains("WHERE li.command IN ('/codex smoke callback', '/codex smoke app-server-callback', '/codex smoke mcp-elicitation-callback')"),
        "evidence SQL scopes follow-up tracking to the callback command list"
    )
    try expect(sql.hasSuffix("ORDER BY li.inboundRowId DESC;"), "evidence SQL orders by inbound row id")
}

func testTrustedGateEvidenceSQLEscapesEmbeddedQuotes() throws {
    let sql = trustedGateEvidenceSQL(
        commands: ["/codex it's"],
        service: "it's-svc",
        senderValues: ["o'brien@example.com"]
    )
    try expect(sql.contains("'o''brien@example.com'"), "sender value quote is doubled in evidence SQL")
    try expect(!sql.contains("o'brien"), "raw unescaped sender value never appears in evidence SQL")
    try expect(sql.contains("IN ('/codex it''s')"), "command quote is doubled in evidence SQL command list")
    try expect(!sql.contains("/codex it's"), "raw unescaped command never appears in evidence SQL")
    try expect(sql.contains("'it''s-svc'"), "service quote is doubled in evidence SQL")
    try expect(!sql.contains("it's-svc"), "raw unescaped service never appears in evidence SQL")
}

func testTrustedSenderSQLClauseMatchesGoldenAndEscapesQuotes() throws {
    let clause = trustedSenderSQLClause(column: "h.id", values: ["5550104477", "codex@example.com"])
    let goldenClause = "replace(replace(replace(replace(replace(replace(coalesce(h.id, ''), '+', ''), '-', ''), ' ', ''), '(', ''), ')', ''), '.', '') = '5550104477' OR lower(coalesce(h.id, '')) = 'codex@example.com'"
    try expect(clause == goldenClause, "trusted sender clause matches golden fixture byte-for-byte")

    let quoted = trustedSenderSQLClause(column: "h.id", values: ["o'brien@example.com"])
    try expect(quoted == "lower(coalesce(h.id, '')) = 'o''brien@example.com'", "trusted sender clause doubles embedded quotes")
    try expect(!quoted.contains("o'brien"), "raw unescaped sender value never appears in trusted sender clause")
}

func testOutgoingEvidenceSQLBuildersEscapeQuotes() throws {
    let textSQL = outgoingTextEvidenceSQL(afterRowId: 42, text: "it's done")
    try expect(textSQL.contains("'it''s done'"), "outgoing text quote is doubled in delivery evidence SQL")
    try expect(!textSQL.contains("it's done"), "raw unescaped text never appears in delivery evidence SQL")

    let attachmentSQL = outgoingAttachmentEvidenceSQL(afterRowId: 42, originalFileName: "shot's.png")
    let goldenAttachmentSQL = """
    SELECT m.ROWID || '|' || COALESCE(m.error, 0) || '|' || COALESCE(a.transfer_state, 0) || '|' || COALESCE(m.date_delivered, 0) || '|' || COALESCE(m.guid, '')
    FROM message m
    JOIN message_attachment_join maj ON maj.message_id = m.ROWID
    JOIN attachment a ON a.ROWID = maj.attachment_id
    WHERE m.is_from_me = 1
      AND m.ROWID > 42
      AND a.transfer_name = 'shot''s.png'
    ORDER BY m.ROWID DESC
    LIMIT 1;
    """
    try expect(attachmentSQL == goldenAttachmentSQL, "attachment delivery evidence SQL matches golden fixture byte-for-byte")
    try expect(!attachmentSQL.contains("shot's"), "raw unescaped file name never appears in attachment evidence SQL")

    let unnamedSQL = outgoingAttachmentEvidenceSQL(afterRowId: 7, originalFileName: nil)
    try expect(unnamedSQL.contains("AND m.ROWID > 7"), "attachment evidence SQL keeps row bound without a name filter")
    try expect(!unnamedSQL.contains("transfer_name ="), "attachment evidence SQL omits the name filter when no file name is given")
}

func testTrustedGateCallbackCommandsMatchHardcodedList() throws {
    try expect(
        trustedGateCallbackCommands == [
            "/codex smoke callback",
            "/codex smoke app-server-callback",
            "/codex smoke mcp-elicitation-callback"
        ],
        "trustedGateCallbackCommands matches the previously hardcoded two-step command list"
    )
    try expect(
        trustedGateCallbackCommands.allSatisfy { defaultTrustedGateCommands.contains($0) },
        "every callback command is part of the default trusted gate command list"
    )
}

private func printFirstDifference(expected: String, actual: String) {
    let expectedLines = expected.components(separatedBy: "\n")
    let actualLines = actual.components(separatedBy: "\n")
    for index in 0..<max(expectedLines.count, actualLines.count) {
        let expectedLine = index < expectedLines.count ? expectedLines[index] : "<missing>"
        let actualLine = index < actualLines.count ? actualLines[index] : "<missing>"
        if expectedLine != actualLine {
            print("SQL golden mismatch at line \(index + 1):")
            print("  expected: \(expectedLine)")
            print("  actual:   \(actualLine)")
            break
        }
    }
}

private let goldenTrustedGateEvidenceSQL = """
WITH trusted_inbound AS (
  SELECT
    lower(trim(COALESCE(m.text, ''))) AS command,
    m.ROWID AS inboundRowId,
    m.guid AS inboundGuid,
    CAST(m.date AS TEXT) AS inboundRawDate
  FROM message m
  LEFT JOIN handle h ON h.ROWID = m.handle_id
  WHERE m.is_from_me = 0
    AND COALESCE(m.service, h.service, 'iMessage') = 'iMessage'
    AND (replace(replace(replace(replace(replace(replace(coalesce(h.id, ''), '+', ''), '-', ''), ' ', ''), '(', ''), ')', ''), '.', '') = '5550104477' OR lower(coalesce(h.id, '')) = 'codex@example.com')
    AND lower(trim(COALESCE(m.text, ''))) IN ('/codex status', '/codex smoke callback')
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
LEFT JOIN message o ON o.ROWID = (
  SELECT MIN(m2.ROWID)
  FROM message m2
  LEFT JOIN handle oh ON oh.ROWID = m2.handle_id
  WHERE m2.is_from_me = 1
    AND m2.ROWID > li.inboundRowId
    AND COALESCE(m2.service, oh.service, 'iMessage') = 'iMessage'
    AND (m2.handle_id IS NULL OR replace(replace(replace(replace(replace(replace(coalesce(oh.id, ''), '+', ''), '-', ''), ' ', ''), '(', ''), ')', ''), '.', '') = '5550104477' OR lower(coalesce(oh.id, '')) = 'codex@example.com')
)
LEFT JOIN message f ON f.ROWID = (
  SELECT MIN(m3.ROWID)
  FROM message m3
  LEFT JOIN handle fh ON fh.ROWID = m3.handle_id
  WHERE li.command IN ('/codex smoke callback', '/codex smoke app-server-callback', '/codex smoke mcp-elicitation-callback')
    AND m3.is_from_me = 0
    AND m3.ROWID > o.ROWID
    AND COALESCE(m3.service, fh.service, 'iMessage') = 'iMessage'
    AND (replace(replace(replace(replace(replace(replace(coalesce(fh.id, ''), '+', ''), '-', ''), ' ', ''), '(', ''), ')', ''), '.', '') = '5550104477' OR lower(coalesce(fh.id, '')) = 'codex@example.com')
    AND trim(COALESCE(m3.text, '')) != ''
    AND lower(trim(COALESCE(m3.text, ''))) NOT LIKE '/codex%'
    AND m3.ROWID < COALESCE((
      SELECT MIN(bound.ROWID)
      FROM message bound
      LEFT JOIN handle bh ON bh.ROWID = bound.handle_id
      WHERE bound.is_from_me = 0
        AND bound.ROWID > li.inboundRowId
        AND COALESCE(bound.service, bh.service, 'iMessage') = 'iMessage'
        AND (replace(replace(replace(replace(replace(replace(coalesce(bh.id, ''), '+', ''), '-', ''), ' ', ''), '(', ''), ')', ''), '.', '') = '5550104477' OR lower(coalesce(bh.id, '')) = 'codex@example.com')
        AND lower(trim(COALESCE(bound.text, ''))) IN ('/codex status', '/codex smoke callback')
    ), 9223372036854775807)
)
LEFT JOIN message c ON c.ROWID = (
  SELECT MIN(m4.ROWID)
  FROM message m4
  LEFT JOIN handle coh ON coh.ROWID = m4.handle_id
  WHERE li.command IN ('/codex smoke callback', '/codex smoke app-server-callback', '/codex smoke mcp-elicitation-callback')
    AND f.ROWID IS NOT NULL
    AND m4.is_from_me = 1
    AND m4.ROWID > f.ROWID
    AND COALESCE(m4.service, coh.service, 'iMessage') = 'iMessage'
    AND (m4.handle_id IS NULL OR replace(replace(replace(replace(replace(replace(coalesce(coh.id, ''), '+', ''), '-', ''), ' ', ''), '(', ''), ')', ''), '.', '') = '5550104477' OR lower(coalesce(coh.id, '')) = 'codex@example.com')
    AND (
      (li.command = '/codex smoke callback'
        AND lower(COALESCE(NULLIF(m4.text, ''), CAST(m4.attributedBody AS TEXT), '')) LIKE '%smoke callback passed:%')
      OR
      (li.command = '/codex smoke app-server-callback'
        AND (
          lower(COALESCE(NULLIF(m4.text, ''), CAST(m4.attributedBody AS TEXT), '')) LIKE '%success callback reply:%'
          OR lower(COALESCE(NULLIF(m4.text, ''), CAST(m4.attributedBody AS TEXT), '')) LIKE '%callback completed with%'
        ))
      OR
      (li.command = '/codex smoke mcp-elicitation-callback'
        AND lower(COALESCE(NULLIF(m4.text, ''), CAST(m4.attributedBody AS TEXT), '')) LIKE '%success elicitation reply:%')
    )
)
ORDER BY li.inboundRowId DESC;
"""
