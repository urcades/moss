import Foundation

package struct MessagesDatabaseFileSnapshot: Equatable, Sendable {
    package var database: MessagesDatabaseFileIdentity
    package var writeAheadLog: MessagesDatabaseFileIdentity?
}

package struct MessagesDatabaseFileIdentity: Equatable, Sendable {
    package var identity: String
    package var size: UInt64
    package var modificationStamp: UInt64
    package var changeStamp: UInt64
}

/// Captures the files that change when Messages commits new rows. The shared
/// memory file is intentionally excluded because read-only SQLite connections
/// can update its lock state and would otherwise trigger their own next poll.
package func messagesDatabaseFileSnapshot(path: String) -> MessagesDatabaseFileSnapshot? {
    let databaseURL = URL(fileURLWithPath: path)
    guard let database = try? strictFileMetadata(at: databaseURL, followSymbolicLinks: true) else { return nil }
    let wal = (try? strictFileMetadata(
        at: URL(fileURLWithPath: path + "-wal"),
        followSymbolicLinks: true
    )) ?? nil
    func identity(_ metadata: StrictFileMetadata) -> MessagesDatabaseFileIdentity {
        MessagesDatabaseFileIdentity(
            identity: metadata.identity,
            size: metadata.size,
            modificationStamp: metadata.modificationStamp,
            changeStamp: metadata.changeStamp
        )
    }
    return MessagesDatabaseFileSnapshot(
        database: identity(database),
        writeAheadLog: wal.map(identity)
    )
}
