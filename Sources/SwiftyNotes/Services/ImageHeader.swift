import Foundation

/// Reads the pixel size of a picture from the first bytes of its file.
///
/// `gdk_pixbuf_get_file_info` would do, but where gdk-pixbuf loads pictures
/// through glycin (2.44) it decodes all of the picture first, which is what
/// asking for the size is meant to avoid.
enum ImageHeader {
    /// `nil` for a format not known here and for a damaged header.
    static func pixelSize(of fileURL: URL) -> (width: Int, height: Int)? {
        // Mapped, so only the pages looked at are read.
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return nil }
        return pixelSize(in: data)
    }

    static func pixelSize(in data: Data) -> (width: Int, height: Int)? {
        let bytes = Reader(data: data)
        if bytes.matches([0x89, 0x50, 0x4E, 0x47], at: 0) {
            return size(bytes.bigEndian(at: 16, count: 4), bytes.bigEndian(at: 20, count: 4))
        }
        if bytes.matches(Array("GIF8".utf8), at: 0) {
            return size(bytes.littleEndian(at: 6, count: 2), bytes.littleEndian(at: 8, count: 2))
        }
        if bytes.matches([0xFF, 0xD8], at: 0) {
            return jpegSize(bytes)
        }
        if bytes.matches(Array("RIFF".utf8), at: 0), bytes.matches(Array("WEBP".utf8), at: 8) {
            return webPSize(bytes)
        }
        if bytes.matches(Array("BM".utf8), at: 0) {
            // A negative height says that the rows go from top to bottom.
            let height = bytes.littleEndian(at: 22, count: 4).map { Int(Int32(truncatingIfNeeded: $0).magnitude) }
            return size(bytes.littleEndian(at: 18, count: 4), height)
        }
        if bytes.matches(Array("ftyp".utf8), at: 4) {
            return heifSize(data, bytes)
        }
        return nil
    }

    private static func jpegSize(_ bytes: Reader) -> (width: Int, height: Int)? {
        var position = 2
        while let prefix = bytes.byte(at: position), let marker = bytes.byte(at: position + 1) {
            guard prefix == 0xFF else { return nil }
            switch marker {
            case 0xFF: // padding
                position += 1
            case 0x01, 0xD0 ... 0xD8: // without a length
                position += 2
            case 0xC0 ... 0xC3, 0xC5 ... 0xC7, 0xC9 ... 0xCB, 0xCD ... 0xCF:
                return size(bytes.bigEndian(at: position + 7, count: 2), bytes.bigEndian(at: position + 5, count: 2))
            default:
                guard let length = bytes.bigEndian(at: position + 2, count: 2), length >= 2 else { return nil }
                position += 2 + length
            }
        }
        return nil
    }

    private static func webPSize(_ bytes: Reader) -> (width: Int, height: Int)? {
        if bytes.matches(Array("VP8X".utf8), at: 12) {
            return size(
                bytes.littleEndian(at: 24, count: 3).map { $0 + 1 },
                bytes.littleEndian(at: 27, count: 3).map { $0 + 1 },
            )
        }
        if bytes.matches(Array("VP8L".utf8), at: 12) {
            guard let packed = bytes.littleEndian(at: 21, count: 4) else { return nil }
            return size(packed & 0x3FFF + 1, packed >> 14 & 0x3FFF + 1)
        }
        if bytes.matches(Array("VP8 ".utf8), at: 12) {
            return size(
                bytes.littleEndian(at: 26, count: 2).map { $0 & 0x3FFF },
                bytes.littleEndian(at: 28, count: 2).map { $0 & 0x3FFF },
            )
        }
        return nil
    }

    /// AVIF and HEIF: the largest of the sizes listed, since a picture may
    /// consist of tiles and have a thumbnail.
    private static func heifSize(_ data: Data, _ bytes: Reader) -> (width: Int, height: Int)? {
        var largest: (width: Int, height: Int)?
        var rest = data.prefix(1 << 20)
        while let name = rest.range(of: Data("ispe".utf8)) {
            let start = name.upperBound - data.startIndex + 4
            if let found = size(bytes.bigEndian(at: start, count: 4), bytes.bigEndian(at: start + 4, count: 4)),
               Double(found.width) * Double(found.height) > Double(largest?.width ?? 0) * Double(largest?.height ?? 0)
            {
                largest = found
            }
            rest = rest[name.upperBound...]
        }
        return largest
    }

    private static func size(_ width: Int?, _ height: Int?) -> (width: Int, height: Int)? {
        guard let width, let height else { return nil }
        return (width, height)
    }

    private struct Reader {
        let data: Data

        func byte(at offset: Int) -> UInt8? {
            offset < data.count ? data[data.startIndex + offset] : nil
        }

        func matches(_ expected: [UInt8], at offset: Int) -> Bool {
            data.dropFirst(offset).starts(with: expected)
        }

        func bigEndian(at offset: Int, count: Int) -> Int? {
            guard offset + count <= data.count else { return nil }
            return (0 ..< count).reduce(0) { $0 << 8 | Int(data[data.startIndex + offset + $1]) }
        }

        func littleEndian(at offset: Int, count: Int) -> Int? {
            guard offset + count <= data.count else { return nil }
            return (0 ..< count).reversed().reduce(0) { $0 << 8 | Int(data[data.startIndex + offset + $1]) }
        }
    }
}
