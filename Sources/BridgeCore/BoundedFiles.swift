import Foundation

private let boundedFileLock = NSLock()

package func appendRotatingFile(
    _ data: Data,
    to url: URL,
    maximumBytes: UInt64 = 5 * 1_024 * 1_024,
    generations: Int = 5
) throws {
    guard maximumBytes > 0 else { return }
    let boundedData: Data
    if UInt64(data.count) > maximumBytes {
        let retainedCount = Int(min(maximumBytes, UInt64(Int.max)))
        boundedData = Data(data.suffix(retainedCount))
    } else {
        boundedData = data
    }
    try boundedFileLock.withLock {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let currentSize = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        if currentSize > 0, currentSize + UInt64(boundedData.count) > maximumBytes {
            if generations > 0 {
                let oldest = URL(fileURLWithPath: url.path + ".\(generations)")
                try? FileManager.default.removeItem(at: oldest)
                if generations > 1 {
                    for generation in stride(from: generations - 1, through: 1, by: -1) {
                        let source = URL(fileURLWithPath: url.path + ".\(generation)")
                        let destination = URL(fileURLWithPath: url.path + ".\(generation + 1)")
                        if FileManager.default.fileExists(atPath: source.path) {
                            try? FileManager.default.moveItem(at: source, to: destination)
                        }
                    }
                }
                try FileManager.default.moveItem(at: url, to: URL(fileURLWithPath: url.path + ".1"))
            } else {
                try FileManager.default.removeItem(at: url)
            }
        }
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: boundedData)
            try handle.close()
        } else {
            try boundedData.write(to: url, options: .atomic)
        }
    }
}

package func tailTextLines(from url: URL, maximumBytes: Int = 256 * 1_024) throws -> [String] {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let end = try handle.seekToEnd()
    let length = UInt64(max(1, maximumBytes))
    let start = end > length ? end - length : 0
    try handle.seek(toOffset: start)
    let data = try handle.readToEnd() ?? Data()
    var text = String(decoding: data, as: UTF8.self)
    if start > 0, let newline = text.firstIndex(of: "\n") {
        text.removeSubrange(text.startIndex...newline)
    }
    return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
}
