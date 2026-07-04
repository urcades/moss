import Foundation

extension BridgeState {
    mutating func applyAutomationCreationStatus(
        origin: MessageItem?,
        phase: String,
        automationId: String?,
        name: String?,
        createdFilePath: String?,
        routeStatus: String?,
        confirmationSendStatus: String?,
        failureText: String?,
        updatedAt: String
    ) {
        automationCreationStatus = AutomationCreationStatus(
            automationId: automationId ?? automationCreationStatus?.automationId,
            name: name ?? automationCreationStatus?.name,
            sourceRowId: origin?.rowId,
            sourceGuid: origin?.guid,
            phase: phase,
            createdFilePath: createdFilePath ?? automationCreationStatus?.createdFilePath,
            routeStatus: routeStatus ?? automationCreationStatus?.routeStatus,
            confirmationSendStatus: confirmationSendStatus ?? automationCreationStatus?.confirmationSendStatus,
            failureText: failureText,
            updatedAt: updatedAt
        )
    }

    mutating func upsertAutomationRoute(_ route: CodexAutomationRoute) {
        automationRoutes = upsertCodexAutomationRoute(route, into: automationRoutes ?? [])
    }

    mutating func markAutomationRouteDelivered(automationId: String, sessionId: String, deliveredAt: String) {
        guard let index = automationRoutes?.firstIndex(where: { $0.automationId == automationId }) else { return }
        automationRoutes?[index].lastSeenSessionId = sessionId
        automationRoutes?[index].lastDeliveredSessionId = sessionId
        automationRoutes?[index].lastDeliveredAt = deliveredAt
        // A successful delivery ends the staleness episode and re-arms the
        // alarm; the concurrent-save merge keeps this clear because the
        // delivery stamp is at or after any prior warning stamp.
        automationRoutes?[index].staleWarnedAt = nil
    }

    /// Ensures the pinned registry thread that anchors an automation route's
    /// deliveries, persisting the chosen `threadKey` on the route so it never
    /// re-slugs. Runs inside the same mutation that advances the delivery
    /// watermark. Returns the thread key, or nil when the thread registry has
    /// not been migrated yet (`threads == nil`): running the legacy migration
    /// from a delivery path could wipe legacy activeJob/session mirrors, so a
    /// pre-migration state delivers un-anchored instead.
    @discardableResult
    mutating func ensureAutomationRouteThread(automationId: String, codexThreadId: String?, at timestamp: String) -> String? {
        guard threads != nil else { return nil }
        guard let index = automationRoutes?.firstIndex(where: { $0.automationId == automationId }) else { return nil }
        guard let route = automationRoutes?[index] else { return nil }
        let key: String
        if let persisted = route.threadKey {
            key = persisted
        } else {
            key = threadKeySlug(from: route.name, existingKeys: (threads ?? []).map(\.key))
            automationRoutes?[index].threadKey = key
        }
        if var existing = thread(forKey: key) {
            existing.recipient = route.recipient
            existing.service = route.service
            existing.pinned = true
            // The automation.toml heartbeat target is authoritative when
            // declared; otherwise keep whatever session the thread holds
            // (for example from an earlier reply-to-digest turn).
            if let codexThreadId {
                existing.codexThreadId = codexThreadId
            }
            // A new delivery revives a closed automation thread: the channel
            // is proactive, so the freshest run always has a live anchor.
            existing.closedAt = nil
            existing.lastActivityAt = timestamp
            upsertThread(existing)
        } else {
            upsertThread(BridgeThread(
                key: key,
                displayName: key,
                recipient: route.recipient,
                service: route.service,
                codexThreadId: codexThreadId,
                createdAt: timestamp,
                lastActivityAt: timestamp,
                pinned: true
            ))
        }
        return key
    }
}
