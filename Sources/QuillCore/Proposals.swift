import Foundation

public struct ProposedFile: Equatable, Sendable, Identifiable, Codable {
    public var id: UUID
    public var relativePath: String
    public var content: String

    public init(id: UUID = UUID(), relativePath: String, content: String) {
        self.id = id
        self.relativePath = relativePath
        self.content = content
    }
}

public func safeRelativeMarkdownPath(_ raw: String) -> String? {
    var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while path.hasPrefix("./") { path = String(path.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines) }
    guard !path.hasPrefix("/"), !path.hasPrefix("~"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
    var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.allSatisfy({ part in
        let bare = part.trimmingCharacters(in: .whitespaces)
        return !bare.isEmpty && !bare.hasPrefix(".")
    }) else { return nil }
    let name = parts[parts.count - 1]
    switch (name as NSString).pathExtension.lowercased() {
    case "md": break
    case "" where !name.hasSuffix("."): parts[parts.count - 1] = name + ".md"
    default: return nil
    }
    return parts.joined(separator: "/")
}
