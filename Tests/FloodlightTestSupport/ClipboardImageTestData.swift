import Foundation

/// Fixed PNG-shaped payloads for clipboard image tests. The store treats these
/// as opaque bytes; capture and restore tests that need a real bitmap generate
/// one themselves.
package enum ClipboardImageTestData {
    package static let png = Data(repeating: 0xAB, count: 64)
    package static let tiff = Data(repeating: 0xCD, count: 80)
    package static let thumbnail = Data(repeating: 0xEF, count: 32)

    /// SHA-256 of `png`, computed independently of the production hasher.
    package static let pngSHA256 =
        "ec65c8798ecf95902413c40f7b9e6d4b0068885f5f324aba1f9ba1c8e14aea61"

    /// Where `ClipboardSearch` materializes a captured image for Quick Look
    /// unless a preview directory is injected.
    ///
    /// Spelled out rather than asked of the production builder: what the tests
    /// pin is that the path does not move, and deriving it from the code under
    /// test would pin nothing. One independent spelling, though — not one per
    /// suite.
    package static func previewURL(entryID: String, pathExtension: String = "png") -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("FloodlightClipboardPreviews", isDirectory: true)
            .appendingPathComponent("\(entryID).\(pathExtension)")
    }

    /// A small PNG with valid chunk structure and CRCs whose `IHDR` header
    /// advertises arbitrary pixel dimensions without allocating a matching
    /// bitmap. Used to verify header-only pixel-limit enforcement.
    package static func oversizedPNG(width: UInt32, height: UInt32) -> Data {
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        var ihdr = Data()
        ihdr.append(bigEndianBytes(width))
        ihdr.append(bigEndianBytes(height))
        ihdr.append(contentsOf: [0x08, 0x06, 0x00, 0x00, 0x00])
        appendChunk(type: [0x49, 0x48, 0x44, 0x52], payload: ihdr, to: &png)

        let idat = Data([0x78, 0x01, 0x63, 0x60, 0x00, 0x00, 0x00, 0x02, 0x00, 0x01])
        appendChunk(type: [0x49, 0x44, 0x41, 0x54], payload: idat, to: &png)

        appendChunk(type: [0x49, 0x45, 0x4E, 0x44], payload: Data(), to: &png)
        return png
    }

    private static func appendChunk(type: [UInt8], payload: Data, to output: inout Data) {
        output.append(bigEndianBytes(UInt32(payload.count)))
        var body = Data(type)
        body.append(payload)
        output.append(body)
        output.append(bigEndianBytes(crc32(body)))
    }

    private static func bigEndianBytes(_ value: UInt32) -> Data {
        var bigEndian = value.bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data($0) }
    }

    private static func crc32(_ bytes: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
