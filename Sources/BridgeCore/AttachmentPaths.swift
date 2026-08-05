import Foundation

func normalizedAttachmentPath(
    _ rawPath: String?,
    homeDirectory: String = NSHomeDirectory()
) -> String? {
    guard let rawPath, !rawPath.isEmpty else { return nil }
    let expanded: String
    if rawPath == "~" {
        expanded = homeDirectory
    } else if rawPath.hasPrefix("~/") {
        expanded = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(String(rawPath.dropFirst(2)))
            .path
    } else {
        expanded = rawPath
    }
    return URL(fileURLWithPath: expanded).standardizedFileURL.path
}
