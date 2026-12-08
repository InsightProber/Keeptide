import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An image as it is sent to a cloud model. It is drawn again from its pixels on this Mac, so nothing of its file goes
/// with it, such as where or when a photo was taken. It is scaled to no more than the long edge a model reads closely,
/// and not sent when that would take it below a third of its size, as for a long screenshot, whose text would then be
/// too small to read. It is no larger in bytes than both providers take, going as PNG while that fits, which keeps a
/// screenshot's small text sharp, and otherwise as JPEG, at a smaller size if need be.
struct SentImage: Sendable {
    /// The longest edge an image is sent with, in pixels.
    static let longestEdge = 2_048
    /// The most bytes an image is sent as: in base64, a third longer, 4 MB, which both providers take, however they
    /// count it.
    static let mostBytes = 3_000_000
    /// The most an image is scaled down to fit the longest edge: a very tall or wide one, such as a long screenshot,
    /// scaled more would have text too small to read.
    static let leastScale = 1.0 / 3
    /// The shortest long edge an image is made smaller to, to fit in its bytes.
    private static let smallestEdge = 16

    enum Failure: Error, Equatable {
        /// It couldn't be drawn or encoded, or made small enough.
        case notEncoded
        /// Scaled to the longest edge a model reads closely, its text would be too small to read.
        case wouldBeUnreadable
    }

    let data: Data
    let mediaType: String
    /// Its size in pixels, as sent.
    let width: Int
    let height: Int

    /// `image` as it is sent. Throws `Failure` for one that can't be, and `CancellationError` once its task is
    /// cancelled.
    init(_ image: CGImage, longestEdge: Int = SentImage.longestEdge, mostBytes: Int = SentImage.mostBytes) throws {
        let longest = max(image.width, image.height)
        var scale = longest > longestEdge ? Double(longestEdge) / Double(longest) : 1
        guard scale >= Self.leastScale else { throw Failure.wouldBeUnreadable }
        var size = Self.size(of: image, scale: scale)
        // An image with nothing transparent goes without an alpha channel, which would only make it larger.
        let isOpaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        if let drawn = Self.draw(image, width: size.width, height: size.height, opaque: isOpaque),
           let png = Self.encode(drawn, as: .png), png.count <= mostBytes {
            (data, mediaType, width, height) = (png, "image/png", size.width, size.height)
            return
        }
        while true {
            try Task.checkCancellation()
            guard let drawn = Self.draw(image, width: size.width, height: size.height, opaque: true),
                  let jpeg = Self.encode(drawn, as: .jpeg) else { throw Failure.notEncoded }
            if jpeg.count <= mostBytes {
                (data, mediaType, width, height) = (jpeg, "image/jpeg", size.width, size.height)
                return
            }
            guard max(size.width, size.height) > Self.smallestEdge else { throw Failure.notEncoded }
            // Bytes go with the number of pixels: smaller by about the root of what it is over, and then some.
            scale *= (Double(mostBytes) / Double(jpeg.count)).squareRoot() * 0.9
            size = Self.size(of: image, scale: scale)
        }
    }

    private static func size(of image: CGImage, scale: Double) -> (width: Int, height: Int) {
        (max(1, Int((Double(image.width) * scale).rounded())), max(1, Int((Double(image.height) * scale).rounded())))
    }

    /// `image` drawn again at `width` by `height` in sRGB: on white when `opaque`, as a JPEG has no transparency.
    private static func draw(_ image: CGImage, width: Int, height: Int, opaque: Bool) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space,
                                      bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast
                                                   : CGImageAlphaInfo.premultipliedLast).rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.interpolationQuality = .high
        if opaque {
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(rect)
        }
        context.draw(image, in: rect)
        return context.makeImage()
    }

    /// `image` encoded as `type`, without the properties a file may carry; a JPEG at a quality that keeps text clear.
    private static func encode(_ image: CGImage, as type: UTType) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.9] : [:]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
