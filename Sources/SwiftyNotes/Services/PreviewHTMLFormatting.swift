import Foundation
import Markdown

/// Formats markdown into the HTML that `HTMLSubsetParser` reads.
///
/// swift-markdown's `HTMLFormatter` writes text, inline code and code blocks
/// into the HTML as they are, without escaping them. The parser would then read
/// any tag inside them as markup: a fenced `html` block lost every `<p>`,
/// `<a>`, `<h2>`… and showed only the text between them, and `` `<strong>` ``
/// or `&lt;strong&gt;` turned bold. So the document's text is escaped before
/// it is formatted, and the parser decodes it back
/// (``decodingHTMLEntities(_:)``). Raw HTML the note writes itself is left
/// alone: it is meant to be markup.
enum PreviewHTMLFormatting {
    static func html(for markdown: String) -> String {
        let document = Document(parsing: markdown)
        // Text can hold `&`, `<` or `>` only if the source does: an entity or
        // a backslash escape spells them too.
        guard markdown.unicodeScalars.contains(where: { $0 == "&" || $0 == "<" || $0 == ">" }) else {
            return HTMLFormatter.format(document)
        }
        var escaper = HTMLTextEscaper()
        return HTMLFormatter.format(escaper.visit(document) ?? document)
    }
}

private struct HTMLTextEscaper: MarkupRewriter {
    mutating func visitText(_ text: Text) -> Markup? {
        var text = text
        text.string = htmlEscapedText(text.string)
        return text
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) -> Markup? {
        var inlineCode = inlineCode
        inlineCode.code = htmlEscapedText(inlineCode.code)
        return inlineCode
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) -> Markup? {
        var codeBlock = codeBlock
        codeBlock.code = htmlEscapedText(codeBlock.code)
        return codeBlock
    }
}

/// Escapes text for HTML element content, one code point at a time: `<`
/// followed by a combining mark (U+0338, how "≮" decomposes) is a single
/// `Character`, which character-wise replacement would miss.
func htmlEscapedText(_ text: String) -> String {
    var result = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        switch scalar {
        case "&": result.append(contentsOf: "&amp;".unicodeScalars)
        case "<": result.append(contentsOf: "&lt;".unicodeScalars)
        case ">": result.append(contentsOf: "&gt;".unicodeScalars)
        default: result.append(scalar)
        }
    }
    return String(result)
}

/// Decodes the entities `htmlEscapedText(_:)` writes, plus `&quot;`, `&apos;`
/// and numeric references, which raw HTML in a note uses as well. Anything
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
