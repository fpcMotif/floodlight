import CoreGraphics
import Foundation
import ImageIO

/// Header-only pixel validation and bounded ImageIO downsampling for clipboard
/// images. Runs without `@MainActor` so both capture and background inspector
/// decodes share one ceiling before allocating any pixel buffer.
enum ClipboardImageDecoder {
    static let maxPixelDimension = 16_384
    static let maxTotalPixels = 64_000_000

    struct PixelSize: Sendable {
        let width: Int
        let height: Int
    }

    struct DecodedThumbnail: Sendable {
        let pixelSize: PixelSize
        let cgImage: CGImage
    }

    /// Reads image dimensions from metadata without decoding pixels, rejecting
    /// missing, non-positive, or oversized bounds before allocation.
    static func validatedPixelSize(from source: CGImageSource) -> PixelSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
              as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0,
              height > 0,
              width <= maxPixelDimension,
              height <= maxPixelDimension,
              width * height <= maxTotalPixels
        else {
            return nil
        }

        // `CGImageSourceCreateThumbnailAtIndex` with transform enabled bakes
        // EXIF orientation into the output pixels; orientations 5-8 rotate 90
        // degrees, so swap width and height to match the rendered orientation.
        let orientation = properties[kCGImagePropertyOrientation] as? Int
        if let orientation, (5...8).contains(orientation) {
            return PixelSize(width: height, height: width)
        }
        return PixelSize(width: width, height: height)
    }

    /// Validates header dimensions and decodes a downsampled `CGImage` bounded
    /// to `maxPixelSize` on its longest edge.
    static func decodeThumbnail(from data: Data, maxPixelSize: Int) -> DecodedThumbnail? {
        guard !data.isEmpty, maxPixelSize > 0 else { return nil }

        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            sourceOptions as CFDictionary
        ) else {
            return nil
        }

        guard let pixelSize = validatedPixelSize(from: source) else { return nil }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions as CFDictionary
        ) else {
            return nil
        }

        return DecodedThumbnail(pixelSize: pixelSize, cgImage: cgImage)
    }
}
