import AppKit
import FloodlightEngine
import Foundation

@MainActor
enum ClipboardImageCapture {
    static let thumbnailPointSize = 64
    static let thumbnailScale = 2

    struct Payload {
        let png: Data?
        let tiff: Data?
        let width: Int
        let height: Int
        let thumbnailPNGData: Data
        let displayName: String
    }

    static func payload(from observer: any PasteboardObserving) -> Payload? {
        let png = Self.capped(observer.pngData())
        let tiff = Self.capped(observer.tiffData())
        guard let primary = png ?? tiff else { return nil }
        guard let decoded = decode(primary) else { return nil }
        return Payload(
            png: png,
            tiff: tiff,
            width: decoded.width,
            height: decoded.height,
            thumbnailPNGData: decoded.thumbnailPNGData,
            displayName: displayName(
                bundleID: observer.frontmostApplicationBundleIdentifier,
                hasPNG: png != nil
            )
        )
    }

    private static func capped(_ data: Data?) -> Data? {
        guard let data, !data.isEmpty, data.count <= ClipboardHistoryStore.maxImageByteCount else {
            return nil
        }
        return data
    }

    private static func displayName(bundleID: String?, hasPNG: Bool) -> String {
        if bundleID == "com.apple.screencapture" {
            return "Screenshot"
        }
        return hasPNG ? "PNG Image" : "TIFF Image"
    }

    private static func decode(_ data: Data) -> (width: Int, height: Int, thumbnailPNGData: Data)? {
        let pixelSize = thumbnailPointSize * thumbnailScale
        guard let decoded = ClipboardImageDecoder.decodeThumbnail(
            from: data,
            maxPixelSize: pixelSize
        ) else {
            return nil
        }
        guard let thumbnailPNGData = thumbnailPNGData(from: decoded.cgImage) else { return nil }
        return (decoded.pixelSize.width, decoded.pixelSize.height, thumbnailPNGData)
    }

    private static func thumbnailPNGData(from cgImage: CGImage) -> Data? {
        let pixelSize = thumbnailPointSize * thumbnailScale
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: pixelSize,
                  height: pixelSize,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return nil
        }

        context.interpolationQuality = .high
        context.clear(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))

        let sourceWidth = CGFloat(cgImage.width)
        let sourceHeight = CGFloat(cgImage.height)
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }

        let canvasSize = CGFloat(pixelSize)
        let scale = min(canvasSize / sourceWidth, canvasSize / sourceHeight)
        let drawWidth = sourceWidth * scale
        let drawHeight = sourceHeight * scale
        let drawRect = CGRect(
            x: (canvasSize - drawWidth) / 2,
            y: (canvasSize - drawHeight) / 2,
            width: drawWidth,
            height: drawHeight
        )
        context.draw(cgImage, in: drawRect)

        guard let outputImage = context.makeImage() else { return nil }
        let representation = NSBitmapImageRep(cgImage: outputImage)
        representation.size = NSSize(width: thumbnailPointSize, height: thumbnailPointSize)
        return representation.representation(using: .png, properties: [:])
    }
}
