import Foundation

enum AttachmentPathSemantics: Sendable {
    case messagesDatabase(homeDirectory: String)
    case outgoingUserInput
}

func normalizedAttachmentPath(
    _ rawPath: String?,
    semantics: AttachmentPathSemantics
) -> String? {
    guard let rawPath,
          !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return nil
    }

    if let scheme = explicitURLScheme(in: rawPath) {
        guard scheme.caseInsensitiveCompare("file") == .orderedSame,
              hasValidPercentEscapes(rawPath),
              let url = URL(string: rawPath),
              url.isFileURL,
              url.path.hasPrefix("/"),
              url.host == nil || url.host == "" || url.host?.caseInsensitiveCompare("localhost") == .orderedSame else {
            return nil
        }
        return url.standardizedFileURL.path
    }

    switch semantics {
    case .messagesDatabase(let homeDirectory):
        if rawPath == "~" {
            return homeDirectory
        }
        if rawPath.hasPrefix("~/") {
            return URL(fileURLWithPath: homeDirectory)
                .appendingPathComponent(String(rawPath.dropFirst(2)))
                .path
        }
        return URL(fileURLWithPath: rawPath).standardized.path
    case .outgoingUserInput:
        let expanded = (rawPath as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }
}

private func explicitURLScheme(in value: String) -> String? {
    guard let colon = value.firstIndex(of: ":"), colon != value.startIndex else { return nil }
    let candidate = value[..<colon]
    guard let first = candidate.unicodeScalars.first,
          CharacterSet.letters.contains(first) else {
        return nil
    }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+-."))
    guard candidate.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
    return String(candidate)
}

private func hasValidPercentEscapes(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    var index = 0
    while index < bytes.count {
        guard bytes[index] == 0x25 else {
            index += 1
            continue
        }
        guard index + 2 < bytes.count,
              isHexDigit(bytes[index + 1]),
              isHexDigit(bytes[index + 2]) else {
            return false
        }
        index += 3
    }
    return true
}

private func isHexDigit(_ byte: UInt8) -> Bool {
    (0x30...0x39).contains(byte) ||
        (0x41...0x46).contains(byte) ||
        (0x61...0x66).contains(byte)
}
