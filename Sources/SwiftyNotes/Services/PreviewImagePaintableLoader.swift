import Adwaita
import Foundation

@MainActor
enum PreviewImagePaintableLoader {
    static func loadImage(
        at localURL: URL,
        into picture: Picture,
        preferredHeight: Int? = nil,
        constrainWidthToAspectRatio: Bool = false,
        completion: (@MainActor () -> Void)? = nil,
    ) {
        // NB: the earlier `Task { @MainActor in await Texture.load(...) }`
        // path never ran under GLib's main loop — GTK apps can't drain
        // Swift's DispatchQueue.main. Decode synchronously instead.
        // `Texture.loadSynchronously(from:)` goes through GdkPixbuf so we
        // pick up any raster format the host registered (PNG, JPEG, WebP,
        // GIF, TIFF, BMP). SVG/SVGZ still takes the filename path — GTK
        // rasterizes it lazily via the `GFile` side of the Picture.
        guard isLoadableFile(localURL), hasReasonableDimensions(localURL) else {
            completion?()
            return
        }
        let ext = localURL.pathExtension.lowercased()
        let isSVG = (ext == "svg" || ext == "svgz")
        let filesystemPath = localURL.path(percentEncoded: false)

        if !isSVG, let texture = try? Texture.loadSynchronously(from: localURL) {
            picture.setPaintable(texture)
        } else {
            picture.setFilename(filesystemPath)
        }

        applyPreferredSizing(
            to: picture,
            preferredHeight: preferredHeight,
            constrainWidthToAspectRatio: constrainWidthToAspectRatio,
            svgURL: isSVG ? localURL : nil,
        )
        completion?()
    }

    /// Whether the file can be read to its end. A device such as `/dev/zero`
    /// has none, and neither GdkPixbuf nor GTK sets a limit of its own; a pipe
    /// would block the main thread until somebody writes to it.
    static func isLoadableFile(_ localURL: URL) -> Bool {
        let path = localURL.resolvingSymlinksInPath().path(percentEncoded: false)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return true }
        return attributes[.type] as? FileAttributeType == .typeRegular
            && (attributes[.size] as? NSNumber)?.int64Value ?? 0 <= maximumFileSize
    }

    private static let maximumFileSize: Int64 = 256 << 20

    /// Whether the decoded picture fits in memory comfortably. A file of a few
    /// hundred kilobytes can hold one that takes gigabytes. `true` when the
    /// size cannot be told from the start of the file.
    static func hasReasonableDimensions(_ localURL: URL, animated: Bool = false) -> Bool {
        let width: Double
        let height: Double
        let ext = localURL.pathExtension.lowercased()
        if ext == "svg" || ext == "svgz" {
            guard let declared = declaredSVGDimensions(of: localURL) else { return true }
            (width, height) = declared
        } else {
            guard let size = ImageHeader.pixelSize(of: localURL) else { return true }
            (width, height) = (Double(size.width), Double(size.height))
        }
        return width * height <= (animated ? maximumAnimatedPixelCount : maximumPixelCount)
    }

    /// Four bytes each once decoded. Photos of today's cameras stay below.
    private static let maximumPixelCount = 120_000_000.0
    /// An animation draws all of them again for every frame.
    private static let maximumAnimatedPixelCount = 16_000_000.0
    /// Wider than any real badge; GTK counts sizes in `Int32`.
    private static let maximumScaledWidth = 10000.0

    static func scaledWidth(
        intrinsicWidth: Double,
        intrinsicHeight: Double,
        preferredHeight: Int,
    ) -> Int? {
        guard intrinsicWidth > 0, intrinsicHeight > 0, preferredHeight > 0 else {
            return nil
        }
        let width = Double(preferredHeight) * intrinsicWidth / intrinsicHeight
        guard width.isFinite else { return nil }
        return max(Int(min(width, maximumScaledWidth).rounded()), 1)
    }
}

extension PreviewImagePaintableLoader {
    /// Far beyond any drawing, and small enough for the layout arithmetic.
    private static let maximumSVGDimension = 100_000.0

    /// Parses `width` / `height` attributes from the first 4 KB of an SVG
    /// file. Returns `nil` for non-SVG paths or when either attribute is
    /// missing or absurdly large. Used as a layout fallback when GTK's built-in SVG loader
    /// reports the wrong intrinsic size (some glycin / pixbuf loader
    /// versions return a square default ignoring the `width`/`height`
    /// attributes even when both are present).
    static func svgDimensions(from localURL: URL) -> (width: Double, height: Double)? {
        guard let declared = declaredSVGDimensions(of: localURL),
              declared.width <= maximumSVGDimension, declared.height <= maximumSVGDimension
        else {
            return nil
        }
        return declared
    }

    private static func declaredSVGDimensions(of localURL: URL) -> (width: Double, height: Double)? {
        let ext = localURL.pathExtension.lowercased()
        guard ext == "svg" || ext == "svgz",
              isLoadableFile(localURL),
              let handle = try? FileHandle(forReadingFrom: localURL),
              let data = try? handle.read(upToCount: 4096),
              case let content = String(decoding: data, as: UTF8.self),
              let width = extractSVGDimension(named: "width", from: content),
              let height = extractSVGDimension(named: "height", from: content)
        else {
            return nil
        }
        return (width, height)
    }
}

private extension PreviewImagePaintableLoader {
    static func applyPreferredSizing(
        to picture: Picture,
        preferredHeight: Int?,
        constrainWidthToAspectRatio: Bool,
        svgURL: URL?,
    ) {
        guard let preferredHeight, preferredHeight > 0 else { return }
        guard constrainWidthToAspectRatio else {
            picture.setSizeRequest(width: -1, height: preferredHeight)
            return
        }

        if let svgURL,
           let dimensions = svgDimensions(from: svgURL),
           let width = scaledWidth(
               intrinsicWidth: dimensions.width,
               intrinsicHeight: dimensions.height,
               preferredHeight: preferredHeight,
           )
        {
            picture.setSizeRequest(width: width, height: preferredHeight)
            return
        }

        if let size = picture.intrinsicSize,
           let width = scaledWidth(
               intrinsicWidth: Double(size.width),
               intrinsicHeight: Double(size.height),
               preferredHeight: preferredHeight,
           )
        {
            picture.setSizeRequest(width: width, height: preferredHeight)
            return
        }

        picture.setSizeRequest(width: -1, height: preferredHeight)
    }

    static func extractSVGDimension(named name: String, from content: String) -> Double? {
        let pattern = #"\b\#(name)\s*=\s*"([0-9]+(?:\.[0-9]+)?)(?:px)?""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                  in: content,
                  range: NSRange(content.startIndex..., in: content),
              ),
              let valueRange = Range(match.range(at: 1), in: content)
        else {
            return nil
        }
        return Double(content[valueRange])
    }
}
