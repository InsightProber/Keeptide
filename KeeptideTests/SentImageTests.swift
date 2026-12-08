import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Keeptide

/// An image as it goes to a cloud model: redrawn from its pixels on this Mac, no larger on its long edge than a model
/// reads closely nor in bytes than a provider takes, and as PNG while that fits. The images are synthetic.
final class SentImageTests: XCTestCase {
    func testASmallImageGoesAsPNGAtItsOwnSize() throws {
        let sent = try SentImage(Self.image(width: 400, height: 300))
        XCTAssertEqual(sent.mediaType, "image/png")
        XCTAssertEqual([sent.width, sent.height], [400, 300])
        XCTAssertEqual(Self.decodedSize(sent.data), [400, 300])
        XCTAssertEqual(Self.type(of: sent.data), UTType.png.identifier)
    }

    func testALargeImageIsScaledToTheLongestEdgeAModelReadsClosely() throws {
        let wide = try SentImage(Self.image(width: 4_096, height: 1_024))
        XCTAssertEqual([wide.width, wide.height], [2_048, 512])
        XCTAssertEqual(Self.decodedSize(wide.data), [2_048, 512])
        let tall = try SentImage(Self.image(width: 1_000, height: 3_000))
        XCTAssertEqual([tall.width, tall.height], [683, 2_048])
    }

    func testNothingOfAPhotosFileGoesWithIt() throws {
        // A photo's file that says where and when it was taken, and with what.
        let file = try Self.jpegWithMetadata()
        let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
        let original = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertNotNil(original?[kCGImagePropertyGPSDictionary], "The test's photo has a place")
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))

        let sent = try SentImage(image)

        let sentSource = try XCTUnwrap(CGImageSourceCreateWithData(sent.data as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(sentSource, 0, nil) as? [CFString: Any] ?? [:]
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNil(exif?[kCGImagePropertyExifDateTimeOriginal])
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertNil(tiff?[kCGImagePropertyTIFFModel])
        XCTAssertFalse(String(decoding: sent.data, as: UTF8.self).contains("Synthetic Camera"))
    }

    func testAnImageTooLargeAsPNGGoesAsJPEGAndSmallerUntilItFits() throws {
        let noise = Self.noise(width: 600, height: 400)
        let limit = 60_000
        XCTAssertGreaterThan(try SentImage(noise).data.count, limit, "The test's noise fits as PNG")

        let sent = try SentImage(noise, mostBytes: limit)

        XCTAssertEqual(sent.mediaType, "image/jpeg")
        XCTAssertEqual(Self.type(of: sent.data), UTType.jpeg.identifier)
        XCTAssertLessThanOrEqual(sent.data.count, limit)
        XCTAssertEqual(Self.decodedSize(sent.data), [sent.width, sent.height])
        XCTAssertLessThan(sent.width, 600, "Noise doesn't fit as JPEG at its size either")
        XCTAssertEqual(Double(sent.width) / Double(sent.height), 1.5, accuracy: 0.02, "Its shape is kept")
    }

    func testAnImageTooLargeAsPNGButNotAsJPEGKeepsItsSize() throws {
        let noise = Self.noise(width: 600, height: 400)
        let png = try SentImage(noise).data.count
        let jpeg = try XCTUnwrap(Self.jpegSize(of: noise))
        XCTAssertLessThan(jpeg, png)

        let sent = try SentImage(noise, mostBytes: (jpeg + png) / 2)

        XCTAssertEqual(sent.mediaType, "image/jpeg")
        XCTAssertEqual([sent.width, sent.height], [600, 400])
    }

    func testAnImageGoesWithinWhatBothProvidersTakeOnceEncodedForTheRequest() {
        // Base64 is a third longer: within 4 MB, which both providers take, however they count it.
        XCTAssertLessThanOrEqual((SentImage.mostBytes + 2) / 3 * 4, 4_000_000)
    }

    func testAnImageWhoseTextWouldBeTooSmallToReadOnceScaledIsntSent() throws {
        // A long screenshot: scaled to the longest edge, its text would be a fraction of its size.
        XCTAssertThrowsError(try SentImage(Self.image(width: 200, height: 7_000))) { error in
            XCTAssertEqual(error as? SentImage.Failure, .wouldBeUnreadable)
        }
        // Scaled by a third or less, it goes.
        let long = try SentImage(Self.image(width: 700, height: 6_000))
        XCTAssertEqual(long.height, 2_048)
    }

    func testAnOpaqueImageGoesWithoutAnAlphaChannelAndATransparentOneWithIt() throws {
        let opaque = try SentImage(Self.noise(width: 64, height: 64))
        XCTAssertEqual(Self.hasAlpha(opaque.data), false)
        let transparent = try SentImage(Self.image(width: 64, height: 64))
        XCTAssertEqual(Self.hasAlpha(transparent.data), true)
    }

    func testWhatIsTransparentIsWhiteInAJPEG() throws {
        let image = Self.halfTransparentNoise(width: 400, height: 300)
        let png = try SentImage(image)
        XCTAssertEqual(png.mediaType, "image/png")

        let sent = try SentImage(image, mostBytes: png.data.count / 2)

        XCTAssertEqual(sent.mediaType, "image/jpeg")
        let pixel = try XCTUnwrap(Self.pixel(atFraction: CGPoint(x: 0.25, y: 0.5), in: sent.data))
        XCTAssertGreaterThan(pixel.min() ?? 0, 235, "White, not black, where it was transparent: \(pixel)")
    }

    func testAnImageThatCantBeMadeSmallEnoughIsntSent() {
        XCTAssertThrowsError(try SentImage(Self.noise(width: 300, height: 300), mostBytes: 100))
    }

    // MARK: Helpers

    /// Synthetic noise on the right half of an image whose left half is transparent.
    private static func halfTransparentNoise(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(noise(width: width / 2, height: height),
                     in: CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        return context.makeImage()!
    }

    /// The colour of the pixel at a fraction of the image's width and height, from its left and top, as 0 to 255.
    private static func pixel(atFraction point: CGPoint, in data: Data) -> [Int]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            let x = -CGFloat(image.width) * point.x
            let y = -CGFloat(image.height) * (1 - point.y)
            context.draw(image, in: CGRect(x: x, y: y, width: CGFloat(image.width), height: CGFloat(image.height)))
            return true
        }
        return drawn ? bytes.prefix(3).map(Int.init) : nil
    }

    /// Whether the encoded image has an alpha channel, as it decodes.
    private static func hasAlpha(_ data: Data) -> Bool? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    }

    /// A synthetic image of a few coloured bands, which compresses well.
    private static func image(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for band in 0..<4 {
            context.setFillColor(CGColor(red: CGFloat(band) / 4, green: 0.5, blue: 1 - CGFloat(band) / 4, alpha: 1))
            context.fill(CGRect(x: 0, y: band * height / 4, width: width, height: height / 4 + 1))
        }
        return context.makeImage()!
    }

    /// Synthetic noise, which compresses badly, the same each time.
    private static func noise(width: Int, height: Int) -> CGImage {
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for index in stride(from: 0, to: bytes.count, by: 4) {
            for channel in 0..<3 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes[index + channel] = UInt8(truncatingIfNeeded: state >> 56)
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    private static func jpegSize(of image: CGImage) -> Int? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data.length : nil
    }

    /// A JPEG of a synthetic image whose file says where and when it was taken, and with what camera.
    private static func jpegWithMetadata() throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1,
                                                                         nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 31.2, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 121.4, kCGImagePropertyGPSLongitudeRef: "E"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:11:14 09:30:00"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Synthetic Camera"],
        ]
        CGImageDestinationAddImage(destination, image(width: 320, height: 240), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private static func decodedSize(_ data: Data) -> [Int] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return [] }
        return [properties[kCGImagePropertyPixelWidth] as? Int ?? 0, properties[kCGImagePropertyPixelHeight] as? Int ?? 0]
    }

    private static func type(of data: Data) -> String? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType).map { $0 as String }
    }
}
