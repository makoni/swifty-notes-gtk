import Foundation
import Markdown

/// Parses markdown unless it is nested so deeply that walking it would
/// overflow the stack.
///
/// swift-markdown, its HTML formatter and our own walkers all recurse once per
/// level. A line of twenty thousand `>` is a valid note, and it used to take
/// the app down with whatever text was not saved.
enum MarkdownDocumentParser {
    /// Levels of the syntax tree; each quote is one, each list item two.
    static let maximumDepth = 200

    /// `nil` when the document is nested too deeply.
    static func document(parsing source: String) -> Document? {
        isTooDeep(source) ? nil : Document(parsing: source)
    }

    private static func isTooDeep(_ source: String) -> Bool {
        // Cheap and far above the real depth: ordinary notes stop here.
        let bound = depthBound(of: source)
        guard bound > maximumDepth else { return false }
        guard bound <= measurableDepth else { return true }
        // A long table full of `**bold**` comes this far too, so look at the
        // tree itself, on a stack that can hold it.
        return onLargeStack { depth(of: Document(parsing: source)) > maximumDepth } ?? true
    }

    /// What ``largeStackSize`` is known to hold, with room to spare.
    private static let measurableDepth = 40000
    private static let largeStackSize = 1 << 30

    private static func depth(of root: any Markup) -> Int {
        var deepest = 0
        var pending: [(any Markup, Int)] = [(root, 0)]
        while let (node, depth) = pending.popLast() {
            deepest = max(deepest, depth)
            for child in node.children {
                pending.append((child, depth + 1))
            }
        }
        return deepest
    }

    /// An upper bound: the most container markers one line opens, plus every
    /// character of one paragraph that could open an inline span.
    private static func depthBound(of source: String) -> Int {
        var containers = 0
        var inline = 0
        var deepestInline = 0
        source.utf8.withContiguousStorageIfAvailable { bytes in
            var index = 0
            while index < bytes.count {
                var lineEnd = index
                while lineEnd < bytes.count, bytes[lineEnd] != UInt8(ascii: "\n") { lineEnd += 1 }
                let (markers, isBlank) = lineContainers(bytes[index ..< lineEnd])
                containers = max(containers, markers)
                if isBlank { inline = 0 }
                for byte in bytes[index ..< lineEnd] {
                    switch byte {
                    case UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "~"), UInt8(ascii: "["): inline += 1
                    default: break
                    }
                }
                deepestInline = max(deepestInline, inline)
                index = lineEnd + 1
            }
        }
        return containers * 2 + deepestInline
    }

    /// How many quotes and list items the start of a line can be inside of:
    /// the markers it spells out, and one per column of indentation, which is
    /// how it continues items opened above.
    private static func lineContainers(_ line: Slice<UnsafeBufferPointer<UInt8>>) -> (count: Int, isBlank: Bool) {
        func isBlankByte(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r")
        }
        var markers = 0
        var columns = 0
        var index = line.startIndex
        while index < line.endIndex {
            let byte = line[index]
            if isBlankByte(byte) {
                columns += byte == UInt8(ascii: "\t") ? 4 : 1
                index += 1
                continue
            }
            if byte == UInt8(ascii: ">") {
                markers += 1
                index += 1
                continue
            }
            var end = index
            if byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "*") {
                end += 1
            } else {
                while end < line.endIndex, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(line[end]) { end += 1 }
                guard end > index, end < line.endIndex,
                      line[end] == UInt8(ascii: ".") || line[end] == UInt8(ascii: ")") else { break }
                end += 1
            }
            guard end == line.endIndex || isBlankByte(line[end]) else { break }
            markers += 1
            index = end
        }
        // Without a marker the indentation is an indented code block, or
        // continues items whose own lines were counted.
        return (markers > 0 ? markers + columns / 2 : 0, index == line.endIndex && markers == 0)
    }

    /// Runs `body` on a thread with ``largeStackSize`` of stack and waits for
    /// it. `nil` when the thread could not be started.
    private static func onLargeStack(_ body: @escaping () -> Bool) -> Bool? {
        final class Work {
            let body: () -> Bool
            var result = false
            init(_ body: @escaping () -> Bool) { self.body = body }
        }
        let work = Work(body)
        var attributes = pthread_attr_t()
        guard pthread_attr_init(&attributes) == 0 else { return nil }
        defer { pthread_attr_destroy(&attributes) }
        guard pthread_attr_setstacksize(&attributes, largeStackSize) == 0 else { return nil }

        let argument = Unmanaged.passRetained(work)
        #if canImport(Darwin)
        var thread: pthread_t?
        let status = pthread_create(&thread, &attributes, { raw in
            let work = Unmanaged<Work>.fromOpaque(raw).takeUnretainedValue()
            work.result = work.body()
            return nil
        }, argument.toOpaque())
        #else
        var thread = pthread_t()
        let status = pthread_create(&thread, &attributes, { raw in
            guard let raw else { return nil }
            let work = Unmanaged<Work>.fromOpaque(raw).takeUnretainedValue()
            work.result = work.body()
            return nil
        }, argument.toOpaque())
        #endif
        defer { argument.release() }
        guard status == 0 else { return nil }
        #if canImport(Darwin)
        guard let thread else { return nil }
        #endif
        pthread_join(thread, nil)
        return work.result
    }
}
