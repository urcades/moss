import Darwin
import Foundation

internal struct StrictFileMetadata: Equatable, Sendable {
    var identity: String
    var size: UInt64
    var modificationStamp: UInt64
    var changeStamp: UInt64
}

internal func strictFileMetadata(at url: URL, followSymbolicLinks: Bool = false) throws -> StrictFileMetadata? {
    var value = stat()
    let result = url.withUnsafeFileSystemRepresentation { path in
        guard let path else { return Int32(-1) }
        return followSymbolicLinks ? stat(path, &value) : lstat(path, &value)
    }
    if result != 0 {
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    guard value.st_dev != 0, value.st_ino != 0, value.st_size >= 0 else {
        throw StoreError.validation("Required file identity metadata is unavailable for \(url.lastPathComponent).")
    }
    return StrictFileMetadata(
        identity: "\(UInt64(value.st_dev)):\(UInt64(value.st_ino))",
        size: UInt64(value.st_size),
        modificationStamp: nanosecondFileStamp(value.st_mtimespec),
        changeStamp: nanosecondFileStamp(value.st_ctimespec)
    )
}

private func nanosecondFileStamp(_ value: timespec) -> UInt64 {
    UInt64(bitPattern: Int64(value.tv_sec)) &* 1_000_000_000 &+ UInt64(value.tv_nsec)
}
