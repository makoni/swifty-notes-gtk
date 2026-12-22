import Foundation

/// Line handling for text that may use Windows line endings.
///
/// Swift reads `\r\n` as one `Character`, so a search for `"\n"` does not find
/// it and the whole text looks like a single line, while the Markdown parser
/// counts its lines correctly.
extension String {
    /// The lines the way the Markdown parser counts them. A `\r` before the
    /// line break stays at the end of its line, so joining with `"\n"` gives
    /// the text back.
    var sourceLines: [String] {
        utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { String(Substring($0)) }
    }

    /// The line break to insert: the one the text already uses.
    var preferredLineBreak: String {
        guard let index = utf8.firstIndex(of: UInt8(ascii: "\n")), index > utf8.startIndex else { return "\n" }
        return utf8[utf8.index(before: index)] == UInt8(ascii: "\r") ? "\r\n" : "\n"
    }

    /// The text with `\n` line breaks only, on the same number of lines.
    var normalizingLineBreaks: String {
        utf8.contains(UInt8(ascii: "\r")) ? replacingOccurrences(of: "\r\n", with: "\n") : self
    }
}

extension Character {
    var isLineBreak: Bool {
        self == "\n" || self == "\r\n"
    }
}
