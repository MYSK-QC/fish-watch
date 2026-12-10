import Foundation
import ImageIO
import UniformTypeIdentifiers

enum FishImageCodec {
    static func decode(_ bytes: Data, asset: ImageAttachment.Asset, maxPixels: Int) -> CGImage? {
        guard bytes.count == asset.bytes,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source), type as String == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              (props[kCGImagePropertyPixelWidth] as? Int) == asset.width,
              (props[kCGImagePropertyPixelHeight] as? Int) == asset.height else { return nil }
        guard maxPixels > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return image
    }
}
