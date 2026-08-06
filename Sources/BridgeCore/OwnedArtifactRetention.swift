import Foundation

package enum OwnedArtifactRetentionMode: String, Codable, Sendable {
    case reportOnly
    case enforce
}

package struct OwnedArtifactRetentionReport: Codable, Equatable, Sendable {
    package var generatedAt: String
    package var mode: OwnedArtifactRetentionMode
    package var rootsScanned: Int
    package var filesExamined: Int
    package var referencedFiles: Int
    package var youngFiles: Int
    package var candidates: Int
    package var removedFiles: Int
    package var rejectedSymlinks: Int
    package var rejectedPathEscapes: Int
    package var errors: Int
}

package struct OwnedArtifactRetention {
    package static let minimumAge: TimeInterval = 8 * 24 * 60 * 60

    private let roots: [URL]
    private let fileManager: FileManager

    package init(paths: RuntimePaths, temporaryDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory())) {
        roots = [
            paths.tmpDir,
            temporaryDirectory.appendingPathComponent("MessagesCodexBridgeInboundMedia", isDirectory: true),
            temporaryDirectory.appendingPathComponent("MessagesCodexBridgeAttachments", isDirectory: true)
        ]
        fileManager = .default
    }

    package init(roots: [URL], fileManager: FileManager = .default) {
        self.roots = roots
        self.fileManager = fileManager
    }

    package func run(
        mode: OwnedArtifactRetentionMode,
        referencedPaths: Set<String>,
        now: Date = Date(),
        minimumAge: TimeInterval = minimumAge
    ) -> OwnedArtifactRetentionReport {
        let protected = Set(referencedPaths.map(canonicalPath))
        var report = OwnedArtifactRetentionReport(
            generatedAt: DateCodec.iso(now),
            mode: mode,
            rootsScanned: 0,
            filesExamined: 0,
            referencedFiles: 0,
            youngFiles: 0,
            candidates: 0,
            removedFiles: 0,
            rejectedSymlinks: 0,
            rejectedPathEscapes: 0,
            errors: 0
        )

        for root in roots {
            let rootPath = canonicalPath(root.path)
            guard isSafeOwnedRoot(root, canonicalPath: rootPath) else {
                report.rejectedPathEscapes += 1
                continue
            }
            guard fileManager.fileExists(atPath: root.path) else { continue }
            report.rootsScanned += 1
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsPackageDescendants],
                errorHandler: { _, _ in true }
            ) else {
                report.errors += 1
                continue
            }

            for case let candidate as URL in enumerator {
                do {
                    let values = try candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey])
                    if values.isSymbolicLink == true {
                        report.rejectedSymlinks += 1
                        enumerator.skipDescendants()
                        continue
                    }
                    guard values.isRegularFile == true else { continue }
                    report.filesExamined += 1
                    let candidatePath = canonicalPath(candidate.path)
                    guard isStrictDescendant(candidatePath, of: rootPath) else {
                        report.rejectedPathEscapes += 1
                        continue
                    }
                    if protected.contains(candidatePath) {
                        report.referencedFiles += 1
                        continue
                    }
                    guard let modifiedAt = values.contentModificationDate,
                          now.timeIntervalSince(modifiedAt) > minimumAge else {
                        report.youngFiles += 1
                        continue
                    }
                    report.candidates += 1
                    if mode == .enforce {
                        try fileManager.removeItem(at: candidate)
                        report.removedFiles += 1
                    }
                } catch {
                    report.errors += 1
                }
            }
        }
        return report
    }

    private func isSafeOwnedRoot(_ root: URL, canonicalPath: String) -> Bool {
        guard root.isFileURL, root.path == canonicalPath || root.standardizedFileURL.path == canonicalPath else { return false }
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue,
                  (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return false }
        }
        return true
    }

    private func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func isStrictDescendant(_ path: String, of root: String) -> Bool {
        path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

package func ownedArtifactReferencedPaths(state: BridgeState) -> Set<String> {
    var paths = Set((state.recentMediaRefs ?? []).map(\.path))
    for record in (state.streamPublishLedger ?? [:]).values {
        if let path = record.eventJsonPath { paths.insert(path) }
        if let path = record.resultJsonPath { paths.insert(path) }
    }
    return paths
}
