import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
enum PhotoPreparationSmoke {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("synthetic.jpg")
        let canvas = CGContext(data: nil, width: 1900, height: 950, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        canvas.setFillColor(red: 0.4, green: 0.2, blue: 0.7, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 1900, height: 950))
        let writer = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        let metadata: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.23, kCGImagePropertyGPSLongitude: 4.56]
        ]
        CGImageDestinationAddImage(writer, canvas.makeImage()!, metadata as CFDictionary)
        precondition(CGImageDestinationFinalize(writer))
        let original = CGImageSourceCreateWithURL(file as CFURL, nil)!
        let originalProps = CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as! [CFString: Any]
        precondition(originalProps[kCGImagePropertyOrientation] as? Int == 6)
        precondition(originalProps[kCGImagePropertyGPSDictionary] != nil)
        let prepared = try PhotoPreparation.prepare(file: file)
        precondition(OutgoingPhoto.validJPEG(prepared))
        let source = CGImageSourceCreateWithData(prepared as CFData, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
        let width = props[kCGImagePropertyPixelWidth] as! Int
        let height = props[kCGImagePropertyPixelHeight] as! Int
        precondition(width < height && height <= OutgoingPhoto.maxPixel)
        precondition(props[kCGImagePropertyGPSDictionary] == nil)
        precondition(props[kCGImagePropertyOrientation] == nil || props[kCGImagePropertyOrientation] as? Int == 1)
        let broken = folder.appendingPathComponent("broken.jpg")
        try Data([1, 2, 3]).write(to: broken)
        precondition((try? PhotoPreparation.prepare(file: broken)) == nil)
        print("outgoing photo orientation, byte bound and metadata removal smoke passed")
    }
}
