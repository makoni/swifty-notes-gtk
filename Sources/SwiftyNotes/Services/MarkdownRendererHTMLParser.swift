import Adwaita
import Foundation
import Markdown

struct HTMLSubsetParser {
    let supportedTags: Set<String> = [
        "a", "aside", "blockquote", "br", "code", "del", "em", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "img", "input", "li", "ol", "p", "pre", "span", "strong", "table", "tbody", "td",
        "th", "thead", "tr", "ul",
    ]

    func parse(_ text: String) -> [HTMLNode] {
        // Code points, not Characters: a combining mark or a zero-width joiner
        // right after a tag forms one Character with its `>`.
        let html = text.unicodeScalars
        let root = HTMLNode.element(name: "root", attributes: [:])
        var stack: [HTMLNode] = [root]
        // Raw HTML nests without the Markdown parser's knowledge. Deeper
        // elements become siblings: everything that walks the tree recurses.
        let maximumDepth = MarkdownDocumentParser.maximumDepth * 2
        var index = html.startIndex
        // The next `>`, looked up again only once it is passed: text full of
        // `<` would otherwise be searched to its end for each of them.
        var nextClose = html.firstIndex(of: ">")

        while index < html.endIndex {
            if html[index] == "<" {
                if let close = nextClose, close < index {
                    nextClose = html[index...].firstIndex(of: ">")
                }
                if let close = nextClose, startsSupportedTag(html[index ... close]) {
                    let end = html.index(after: close)
                    let token = String(html[index ..< end])
                    if let tag = parseTag(token) {
                        switch tag.kind {
                        case .opening:
                            let node = HTMLNode.element(name: tag.name, attributes: tag.attributes)
                            stack[stack.count - 1].append(node)
                            if !tag.selfClosing, stack.count < maximumDepth {
                                stack.append(node)
                            }
                        case .closing:
                            if let matchedIndex = stack.lastIndex(where: { $0.name == tag.name }) {
                                stack.removeSubrange((matchedIndex + 1) ..< stack.count)
                                stack.removeLast()
                            }
                        }
                        index = end
                        continue
                    }
                }

                stack[stack.count - 1].append(.text("<"))
                index = html.index(after: index)
                continue
            }

            let nextTag = html[index...].firstIndex(of: "<") ?? html.endIndex
            // `PreviewHTMLFormatter` escapes text, inline code and code blocks; the
            // builder reads text nodes as plain text.
            let text = decodingHTMLEntities(String(html[index ..< nextTag]))
            if !text.isEmpty {
                stack[stack.count - 1].append(.text(text))
            }
            index = nextTag
        }

        return root.children
    }

    /// A cheap look at the name, before the token is copied and parsed. `token`
    /// can be long: it runs to the next `>`, wherever that is.
    private func startsSupportedTag(_ token: Substring.UnicodeScalarView) -> Bool {
        var rest = token.dropFirst().drop(while: \.properties.isWhitespace)
        if rest.first == "/" {
            rest = rest.dropFirst().drop(while: \.properties.isWhitespace)
        }
        // One character more than the longest name.
        let name = rest.prefix(11).prefix { !$0.properties.isWhitespace && $0 != "/" && $0 != ">" }
        guard supportedTags.contains(String(name).lowercased()) else { return false }
        rest = rest[name.endIndex...]
        guard rest.first == "/" else { return true }
        return rest.dropFirst().drop(while: \.properties.isWhitespace).first == ">"
    }

    func parseTag(_ token: String) -> ParsedTag? {
        guard token.first == "<", token.last == ">" else { return nil }
        var content = String(token.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, !content.hasPrefix("!") else { return nil }

        let kind: ParsedTag.Kind
        if content.hasPrefix("/") {
            kind = .closing
            content.removeFirst()
            content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            kind = .opening
        }

        var selfClosing = false
        if content.hasSuffix("/") {
            selfClosing = true
            content.removeLast()
            content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let parts = content.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let rawName = parts.first else { return nil }
        let name = rawName.lowercased()
        guard supportedTags.contains(name) else { return nil }

        let attributes = parts.count > 1 ? parseAttributes(String(parts[1])) : [:]
        return .init(name: name, attributes: attributes, kind: kind, selfClosing: selfClosing || name == "img" || name == "hr" || name == "br" || name == "input")
    }

    private static let attributePattern = try? NSRegularExpression(
        pattern: #"""
        ([A-Za-z_:][A-Za-z0-9:._-]*)
        (?:="([^"]*)")?
        """#,
        options: [.allowCommentsAndWhitespace],
    )

    func parseAttributes(_ input: String) -> [String: String] {
        guard let regex = Self.attributePattern else { return [:] }

        let range = NSRange(input.startIndex ..< input.endIndex, in: input)
        var attributes: [String: String] = [:]
        regex.enumerateMatches(in: input, options: [], range: range) { match, _, _ in
            guard let match,
                  let keyRange = Range(match.range(at: 1), in: input) else { return }
            let key = String(input[keyRange]).lowercased()
            let value = if let valueRange = Range(match.range(at: 2), in: input) {
                decodingHTMLEntities(String(input[valueRange]))
            } else {
                ""
            }
            attributes[key] = value
        }
        return attributes
    }
}

struct ParsedTag {
    enum Kind {
        case opening
        case closing
    }

    let name: String
    let attributes: [String: String]
    let kind: Kind
    let selfClosing: Bool
}

final class HTMLNode {
    enum Kind {
        case text(String)
        case element(name: String, attributes: [String: String], children: [HTMLNode])
    }

    var kind: Kind

    init(kind: Kind) {
        self.kind = kind
    }

    static func text(_ text: String) -> HTMLNode {
        HTMLNode(kind: .text(text))
    }

    static func element(name: String, attributes: [String: String]) -> HTMLNode {
        HTMLNode(kind: .element(name: name, attributes: attributes, children: []))
    }

    var name: String? {
        switch kind {
        case .text:
            nil
        case let .element(name, _, _):
            name
        }
    }

    var attributes: [String: String] {
        switch kind {
        case .text:
            [:]
        case let .element(_, attributes, _):
            attributes
        }
    }

    var children: [HTMLNode] {
        switch kind {
        case .text:
            []
        case let .element(_, _, children):
            children
        }
    }

    func append(_ child: HTMLNode) {
        guard case .element(let name, let attributes, var children) = kind else { return }
        // Let go of the stored array first, or every append would copy it.
        kind = .text("")
        children.append(child)
        kind = .element(name: name, attributes: attributes, children: children)
    }
}

/// Decodes the entities ``PreviewHTMLFormatter`` writes for text, code and
/// attribute values (`&amp;`, `&lt;`, `&gt;`, `&quot;`), plus `&apos;` and numeric references, which raw HTML in a note uses as well. Anything
/// else — another named entity, a malformed or out-of-range reference — stays
/// as written.
func decodingHTMLEntities(_ text: String) -> String {
    let scalars = Array(text.unicodeScalars)
    guard scalars.contains("&") else { return text }

    var result = String.UnicodeScalarView()
    var index = 0
    while index < scalars.count {
        guard scalars[index] == "&",
              let (decoded, length) = entity(in: scalars, at: index)
        else {
            result.append(scalars[index])
            index += 1
            continue
        }
        result.append(decoded)
        index += length
    }
    return String(result)
}

/// The scalar an entity starting at `start` stands for, and the entity's length
/// (`&` through `;`).
private func entity(in scalars: [Unicode.Scalar], at start: Int) -> (Unicode.Scalar, Int)? {
    // `&#x10FFFF;` is the longest reference decoded here.
    let limit = min(scalars.count, start + 10)
    guard let end = (start + 1 ..< limit).first(where: { scalars[$0] == ";" }) else { return nil }
    let name = String(String.UnicodeScalarView(scalars[start + 1 ..< end]))
    let length = end - start + 1

    switch name {
    case "amp": return ("&", length)
    case "lt": return ("<", length)
    case "gt": return (">", length)
    case "quot": return ("\"", length)
    case "apos": return ("'", length)
    default: break
    }

    guard name.hasPrefix("#") else { return nil }
    var digits = name.dropFirst()
    var radix = 10
    if digits.first == "x" || digits.first == "X" {
        digits = digits.dropFirst()
        radix = 16
    }
    // `UInt32(_:radix:)` takes a leading sign, which a reference has not.
    guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
    let value = UInt32(digits, radix: radix)
    // NUL would end the label's markup, which GTK reads as a C string.
    guard let value, value != 0, let scalar = Unicode.Scalar(value) else { return nil }
    return (scalar, length)
}
