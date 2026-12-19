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
