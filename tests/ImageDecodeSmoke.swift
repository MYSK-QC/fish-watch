import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

@main
enum ImageDecodeSmoke {
    static func jpeg(width: Int, height: Int) -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.35, green: 0.65, blue: 0.95, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    static func main() {
        let small = jpeg(width: 320, height: 220)
        let thumbnail = ImageAttachment.Asset(bytes: small.count, width: 320, height: 220)
        let preview = FishImageCodec.decode(small, asset: thumbnail, maxPixels: 320)
        precondition(preview?.width == 320 && preview?.height == 220, "thumbnail cannot be decoded")

        let large = jpeg(width: 1440, height: 960)
        let detail = ImageAttachment.Asset(bytes: large.count, width: 1440, height: 960)
        let phone = FishImageCodec.decode(large, asset: detail, maxPixels: 1440)
        let watch = FishImageCodec.decode(large, asset: detail, maxPixels: 960)
        precondition(phone?.width == 1440 && phone?.height == 960, "phone image size")
        precondition(watch?.width == 960 && watch?.height == 640, "watch memory budget")
        precondition(FishImageCodec.decode(large.dropLast(1), asset: detail, maxPixels: 960) == nil, "truncated jpeg")
        let mislabeled = ImageAttachment.Asset(bytes: large.count, width: 960, height: 1440)
        precondition(FishImageCodec.decode(large, asset: mislabeled, maxPixels: 960) == nil, "mislabeled dimensions")
        print("FishWatch JPEG decoder smoke checks passed")
    }
}
