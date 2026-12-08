import Foundation
import UniformTypeIdentifiers

enum ContentKind: String, Codable, Sendable {
    case text, url, image, file, other

    private static let markdownTypeIdentifiers: Set<String> = [
        "net.daringfireball.markdown",
        "text/markdown",
    ]

    /// The longest text that is one web address, in characters: the longest link Keeptide loads.
    static let longestWebLink = 8_192
    /// The most bytes of plain text read to tell whether it is one web address: the longest one at four bytes a
    /// character.
    static let linkTextByteLimit = 4 * longestWebLink

    /// Classifies a capture from its representation types and, for a capture of text, from `linkText`: the text of the
    /// one plain-text representation `linkTextCandidate` names, where a caller has read it. Text that is one web
    /// address and nothing else is a link, as a link copied with its URL type is. No other payload is read.
    static func classify(typeIdentifiers: [String], hasLocalReference: Bool, linkText: String? = nil) -> ContentKind {
        let lowered = typeIdentifiers.map { $0.lowercased() }
        if hasLocalReference || lowered.contains("public.file-url") { return .file }
        if typeIdentifiers.contains(where: { UTType($0)?.conforms(to: .image) == true }) { return .image }
        if lowered.contains("public.url") { return .url }
        if typeIdentifiers.contains(where: isText) { return linkText.map(isWebLink) == true ? .url : .text }
        return .other
    }

    /// Which of a capture's portable representations holds the text that tells whether it is a link: the first
    /// plain-text one of a capture of one item, when it is small enough to hold a link; nil otherwise. A capture of
    /// several items is never a link.
    static func linkTextCandidate<Entry>(
        _ representations: [Entry], itemCount: Int, place: (Entry) -> Int, type: (Entry) -> String,
        byteCount: (Entry) -> Int64
    ) -> Entry? {
        guard itemCount == 1,
              let first = representations.filter({ ClipboardTextDecoder.isTextType(type($0)) })
                  .min(by: { place($0) < place($1) }),
              byteCount(first) <= Int64(linkTextByteLimit) else { return nil }
        return first
    }

    /// The text of the representation `linkTextCandidate` names, as `classify` reads it, when it is one web address:
    /// nil when it says anything else, or doesn't decode or fit, or the bytes aren't the ones its manifest describes.
    /// The digest is checked last, since most text is no link.
    static func linkText(_ bytes: Data, typeIdentifier: String, byteCount: Int64, digest: Data) -> String? {
        guard Int64(bytes.count) == byteCount,
              let decoded = ClipboardTextDecoder.decodeText(bytes, typeIdentifier: typeIdentifier,
                                                            maximumBytes: linkTextByteLimit),
              !decoded.isTruncated, isWebLink(decoded.text),
              ContentDigest.sha256(bytes) == digest else { return nil }
        return decoded.text
    }

    /// Whether `text`, white space around it aside, is one http or https address with a host and nothing else.
    static func isWebLink(_ text: String) -> Bool {
        webLink(text) != nil
    }

    /// `text`, white space around it aside, read as one http or https address with a host and nothing else: the
    /// address and its parts, or nil. The cheap tests come first, since most text is no link.
    static func webLink(_ text: String) -> (address: String, components: URLComponents)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = trimmed.prefix(8).lowercased()
        guard start.hasPrefix("http://") || start.hasPrefix("https://"),
              // A character takes at least one byte, so only a text of more bytes than the limit is counted.
              trimmed.utf8.count <= longestWebLink || trimmed.count <= longestWebLink,
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
              }),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.host?.isEmpty == false else { return nil }
        return (trimmed, components)
    }

    /// Whether a representation of this type holds text or a link: the rule that makes a capture `.text`.
    static func isText(_ typeIdentifier: String) -> Bool {
        ClipboardTextDecoder.isTextType(typeIdentifier) || UTType(typeIdentifier)?.conforms(to: .text) == true
    }

    /// True only for pasteboard representations that explicitly identify Markdown source.
    /// Visible syntax in plain text is never used to infer a memo's editing kind.
    nonisolated static func isMarkdown(_ typeIdentifier: String) -> Bool {
        markdownTypeIdentifiers.contains(typeIdentifier.lowercased())
    }
}
