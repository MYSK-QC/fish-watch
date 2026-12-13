import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PhotoPreparation {
    static let maxOriginalBytes = 25 * 1024 * 1024
    static let maxOriginalPixels = 80_000_000

    static func prepare(file: URL) throws -> Data {
        let error = ChatError(message: "无法读取这张照片，请选择一张静态图片。")
        let resource = try file.resourceValues(forKeys: [.fileSizeKey])
        guard let length = resource.fileSize else { throw error }
        guard (1...maxOriginalBytes).contains(length) else { throw ChatError(message: "照片原件须小于 25 MB。") }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(file as CFURL, options),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxOriginalPixels / height else { throw error }

        for maxPixel in [OutgoingPhoto.maxPixel, 1080, 800] {
            let imageOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel
            ] as CFDictionary
            guard let sourceImage = CGImageSourceCreateThumbnailAtIndex(source, 0, imageOptions),
                  let color = CGColorSpace(name: CGColorSpace.sRGB),
                  let canvas = CGContext(data: nil, width: sourceImage.width, height: sourceImage.height,
                                         bitsPerComponent: 8, bytesPerRow: 0, space: color,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw error }
            let rect = CGRect(x: 0, y: 0, width: CGFloat(sourceImage.width), height: CGFloat(sourceImage.height))
            canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            canvas.fill(rect)
            canvas.draw(sourceImage, in: rect)
            guard let pixels = canvas.makeImage() else { throw error }
            // Encode fresh pixels rather than copying any original EXIF/GPS/etc.
            for quality in [0.82, 0.65, 0.48] {
                let output = NSMutableData()
                guard let jpeg = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
                else { throw error }
                CGImageDestinationAddImage(jpeg, pixels,
                                          [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                if CGImageDestinationFinalize(jpeg) {
                    let data = output as Data
                    if OutgoingPhoto.validJPEG(data) { return data }
                }
            }
        }
        throw ChatError(message: "照片压缩后仍太大，请换一张。")
    }
}
