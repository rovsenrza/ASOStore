import ImageIO
import UIKit

/// Where a square crop lands in a picture, and how the crop becomes the PNG the server wants
/// (square, 180 to 4096 px, at most 5 MB). Pure geometry plus one renderer, so it is unit-tested.
nonisolated enum SquareCrop {
    static let minSide = 180
    static let outputSide = 1024
    static let maxBytes = 5 * 1024 * 1024
    static let maxZoom: CGFloat = 5

    /// How far the picture, shown at `zoom` (1 = just covering the square), may be moved from the
    /// centre: the square stays covered.
    static func clamp(_ offset: CGSize, imageSize: CGSize, viewport: CGFloat, zoom: CGFloat) -> CGSize {
        let scale = fillScale(imageSize: imageSize, viewport: viewport) * zoom
        let limitX = max(0, (imageSize.width * scale - viewport) / 2)
        let limitY = max(0, (imageSize.height * scale - viewport) / 2)
        return CGSize(width: min(max(offset.width, -limitX), limitX), height: min(max(offset.height, -limitY), limitY))
    }

    /// Points per image point that make the picture just cover the square viewport.
    static func fillScale(imageSize: CGSize, viewport: CGFloat) -> CGFloat {
        guard min(imageSize.width, imageSize.height) > 0 else { return 1 }
        return viewport / min(imageSize.width, imageSize.height)
    }

    /// The part of the picture inside the viewport, in the picture's own points. `offset` is where the
    /// picture's centre sits relative to the viewport's.
    static func cropRect(imageSize: CGSize, viewport: CGFloat, zoom: CGFloat, offset: CGSize) -> CGRect {
        let scale = fillScale(imageSize: imageSize, viewport: viewport) * zoom
        let side = viewport / scale
        let centre = CGPoint(x: imageSize.width / 2 - offset.width / scale, y: imageSize.height / 2 - offset.height / scale)
        return CGRect(x: centre.x - side / 2, y: centre.y - side / 2, width: side, height: side)
    }

    /// Reads a picked picture upright and no larger than needed. A short side under 180 px is refused.
    /// Runs off the main actor: decoding a 12-megapixel photograph takes a noticeable moment.
    @concurrent static func decode(_ data: Data) async throws -> UIImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw CloneIconError.unreadable }
        guard min(width, height) >= minSide else { throw CloneIconError.tooSmall }
        guard let image = ImagePipeline.downsample(data, maxPixel: min(3000, max(width, height))) else {
            throw CloneIconError.unreadable
        }
        return image
    }

    /// The crop as a square PNG, 1024 px. A PNG over 5 MB (a busy photograph) is drawn again smaller.
    /// Runs off the main actor.
    @concurrent static func render(_ image: UIImage, crop: CGRect) async -> Data? {
        for side in [outputSide, 768, 512] {
            if let data = png(image, crop: crop, side: side), data.count <= maxBytes { return data }
        }
        return nil
    }

    static func png(_ image: UIImage, crop: CGRect, side: Int) -> Data? {
        guard crop.width > 0 else { return nil }
        // 8-bit sRGB, opaque: what the server's PNG check expects (not an extended-range or alpha PNG).
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let factor = CGFloat(side) / crop.width
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            // A picture with transparency lands on white, not black.
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            image.draw(in: CGRect(x: -crop.minX * factor, y: -crop.minY * factor, width: image.size.width * factor, height: image.size.height * factor))
        }
    }
}
