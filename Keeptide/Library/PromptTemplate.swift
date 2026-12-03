import Foundation

struct PromptTemplateField: Equatable, Sendable {
    let name: String
}

struct PromptTemplateDiagnostic: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case emptyName
        case invalidName
        case nestedField
        case unclosedField
    }

    let reason: Reason
    let range: NSRange
}

struct PromptTemplateDiagnostics: Error, Equatable, Sendable {
    let items: [PromptTemplateDiagnostic]

    var firstMessage: String? {
        guard let first = items.first else { return nil }
        return switch first.reason {
        case .emptyName:
            "Give this field a name before filling the template."
        case .invalidName:
            "Use letters, numbers, spaces, _ or - in the field name."
        case .nestedField:
            "Close the current field before starting another one."
        case .unclosedField:
            "Close this field with }} before filling the template."
        }
    }
}

enum PromptTemplateRenderError: Error, Equatable, Sendable {
    case missingRequiredValue(String)
}

/// A compiled version-one template. Its segments preserve literals separately from fields, so values are inserted
/// exactly once and can never introduce another field.
struct PromptTemplate: Equatable, Sendable {
    static let syntaxVersion = 1

    private enum Segment: Equatable, Sendable {
        case literal(String)
        case field(String)
    }

    let source: String
    let fields: [PromptTemplateField]
    let fieldSourceRanges: [NSRange]
    private let segments: [Segment]

    init(source: String) throws {
        self.source = source
        var segments: [Segment] = []
        var fields: [PromptTemplateField] = []
        var ranges: [NSRange] = []
        var cursor = source.startIndex
        var literal = ""

        func finishLiteral() {
            guard !literal.isEmpty else { return }
            segments.append(.literal(literal))
            literal = ""
        }

        while cursor < source.endIndex {
            let afterOne = source.index(after: cursor)
            if source[cursor] == "\\", source[afterOne...].hasPrefix("{{") {
                literal += "{{"
                cursor = source.index(afterOne, offsetBy: 2)
                continue
            }
            guard source[cursor...].hasPrefix("{{") else {
                literal.append(source[cursor])
                cursor = afterOne
                continue
            }

            finishLiteral()
            let fieldStart = cursor
            let nameStart = source.index(cursor, offsetBy: 2)
            guard let closing = source[nameStart...].range(of: "}}") else {
                throw PromptTemplateDiagnostics(items: [
                    .init(reason: .unclosedField, range: Self.utf16Range(fieldStart..<source.endIndex, in: source)),
                ])
            }
            if let nested = source[nameStart..<closing.lowerBound].range(of: "{{") {
                throw PromptTemplateDiagnostics(items: [
                    .init(reason: .nestedField,
                          range: Self.utf16Range(fieldStart..<nested.upperBound, in: source)),
                ])
            }
            let afterClosing = closing.upperBound
            let rawName = String(source[nameStart..<closing.lowerBound])
            let name = rawName.trimmingCharacters(in: CharacterSet(charactersIn: " "))
            let wholeRange = Self.utf16Range(fieldStart..<afterClosing, in: source)
            guard !name.isEmpty else {
                throw PromptTemplateDiagnostics(items: [.init(reason: .emptyName, range: wholeRange)])
            }
            guard Self.isValidName(name) else {
                throw PromptTemplateDiagnostics(items: [.init(reason: .invalidName, range: wholeRange)])
            }
            let canonical = fields.first(where: { $0.name == name })?.name ?? name
            if !fields.contains(where: { $0.name == canonical }) {
                fields.append(PromptTemplateField(name: canonical))
            }
            ranges.append(wholeRange)
            segments.append(.field(canonical))
            cursor = afterClosing
        }
        finishLiteral()
        self.fields = fields
        fieldSourceRanges = ranges
        self.segments = segments
    }

    func occurrenceCount(of name: String) -> Int {
        segments.filter { $0 == .field(name) }.count
    }

    /// Ranges point into the displayed string, including repeated fields and multi-code-unit characters.
    func preview(values: [String: String]) -> (text: String, fieldRanges: [NSRange]) {
        var text = ""
        var ranges: [NSRange] = []
        var offset = 0
        for segment in segments {
            let part: String
            switch segment {
            case .literal(let value):
                part = value
            case .field(let name):
                let value = values[name] ?? ""
                part = value.isEmpty ? "{{\(name)}}" : value
                ranges.append(NSRange(location: offset, length: part.utf16.count))
            }
            text += part
            offset += part.utf16.count
        }
        return (text, ranges)
    }

    func render(values: [String: String]) throws -> String {
        var output = ""
        for segment in segments {
            switch segment {
            case .literal(let text):
                output += text
            case .field(let name):
                guard let value = values.first(where: { $0.key == name })?.value,
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw PromptTemplateRenderError.missingRequiredValue(name)
                }
                output += value
            }
        }
        return output
    }

    private static func isValidName(_ name: String) -> Bool {
        for scalar in name.unicodeScalars {
            if scalar == " " { continue }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber:
                continue
            default:
                guard scalar == "_" || scalar == "-" else { return false }
            }
        }
        return true
    }

    private static func utf16Range(_ range: Range<String.Index>, in source: String) -> NSRange {
        NSRange(range, in: source)
    }
}

struct PromptTemplateSnapshot: Equatable, Sendable {
    let ref: ContentRef
    let storeIdentity: StoreIdentity
    let memoFingerprint: Data
    let title: String
    let source: String
    let template: PromptTemplate
    let syntaxVersion: Int
}
