import Foundation

internal func recentImageIsEligible(
    _ ref: RecentMediaRef,
    for handleId: String,
    service: String,
    direction: String? = nil,
    requiresAppServerCompatibility: Bool = true
) -> Bool {
    ref.handleId == handleId &&
        ref.service == service &&
        direction.map { ref.direction == $0 } != false &&
        recentImageIsAppServerCandidate(ref, requiresCompatibility: requiresAppServerCompatibility) &&
        ref.exists &&
        FileManager.default.fileExists(atPath: ref.path)
}

internal func recentImageIsAppServerCandidate(
    _ ref: RecentMediaRef,
    requiresCompatibility: Bool = true
) -> Bool {
    ref.kind == "image" &&
        (!requiresCompatibility || appServerSupportedLocalImagePath(ref.path))
}

package func latestEligibleRecentImage(
    for handleId: String,
    service: String,
    direction: String? = nil,
    in recentMediaRefs: [RecentMediaRef],
    requiresAppServerCompatibility: Bool = true
) -> RecentMediaRef? {
    recentMediaRefs.reversed().first {
        recentImageIsEligible(
            $0,
            for: handleId,
            service: service,
            direction: direction,
            requiresAppServerCompatibility: requiresAppServerCompatibility
        )
    }
}
