extension String {
    /// The GtkTextBuffer offset of `index` in this string.
    ///
    /// GtkTextIter offsets count Unicode scalars (gunichars), NOT Swift
    /// Characters: 👍🏽, 🇷🇺 and "e\u{301}" are one Character each but two
    /// scalars, so `distance(from:to:)` drifts after any of them.
    func textBufferOffset(of index: String.Index) -> Int {
        unicodeScalars.distance(from: startIndex, to: index)
    }

    /// The index for a GtkTextBuffer offset (in Unicode scalars), clamped
    /// to `0...unicodeScalars.count`. Inverse of ``textBufferOffset(of:)``.
    func index(atTextBufferOffset offset: Int) -> String.Index {
        let scalars = unicodeScalars
        return scalars.index(scalars.startIndex, offsetBy: max(0, offset), limitedBy: scalars.endIndex)
            ?? scalars.endIndex
    }
}

extension String {
    /// The Character offset that a GtkTextBuffer offset (Unicode scalars)
    /// falls in, clamped to `0...count`. An offset inside a Character —
    /// between 👍 and 🏽 — rounds down to that Character's start, the
    /// way Swift's Character-based index APIs round a scalar index.
    func characterOffset(atTextBufferOffset offset: Int) -> Int {
        distance(from: startIndex, to: index(atTextBufferOffset: offset))
    }

    /// The GtkTextBuffer offset (Unicode scalars) of a Character offset,
    /// clamped to `0...count`. Inverse of
    /// ``characterOffset(atTextBufferOffset:)``.
    func textBufferOffset(ofCharacterOffset offset: Int) -> Int {
        textBufferOffset(of: index(startIndex, offsetBy: max(0, offset), limitedBy: endIndex) ?? endIndex)
    }

    /// A GtkTextBuffer range (Unicode scalars) as Character offsets, for
    /// the transforms that count Characters (list continuation,
    /// formatting, table scaffolds).
    func characterRange(forTextBufferRange range: Range<Int>) -> Range<Int> {
        let lower = characterOffset(atTextBufferOffset: range.lowerBound)
        return lower ..< max(lower, characterOffset(atTextBufferOffset: range.upperBound))
    }

    /// A Character range as GtkTextBuffer offsets (Unicode scalars).
    func textBufferRange(forCharacterRange range: Range<Int>) -> Range<Int> {
        let lower = textBufferOffset(ofCharacterOffset: range.lowerBound)
        return lower ..< max(lower, textBufferOffset(ofCharacterOffset: range.upperBound))
    }
}
