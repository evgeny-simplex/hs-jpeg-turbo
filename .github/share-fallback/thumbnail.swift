import Foundation
import ImageIO
import UIKit

func downsampleImage(at url: URL, to size: Int64) -> UIImage? {
    autoreleasepool {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            CGImageSourceCreateThumbnailAtIndex(
                    source,
                    0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: String(size) as CFString
                    ] as CFDictionary
                )
            .map { UIImage(cgImage: $0) }
        } else { nil }
    }
}

func imageHasAlpha(_ img: UIImage) -> Bool {
    if let cgImage = img.cgImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        if let context = CGContext(data: nil, width: cgImage.width, height: cgImage.height, bitsPerComponent: 8, bytesPerRow: cgImage.width * 4, space: colorSpace, bitmapInfo: bitmapInfo.rawValue) {
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            if let data = context.data {
                let data = data.assumingMemoryBound(to: UInt8.self)
                let size = cgImage.width * cgImage.height * 4
                var i = 0
                while i < size {
                    if data[i] < 255 { return true }
                    i += 4
                }
            }
        }
    }
    return false
}

func resizeImage(_ image: UIImage, newBounds: CGRect, drawIn: CGRect, hasAlpha: Bool) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1.0
    format.opaque = !hasAlpha
    return UIGraphicsImageRenderer(bounds: newBounds, format: format).image { _ in
        image.draw(in: drawIn)
    }
}

let arguments = CommandLine.arguments
let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
for path in arguments.dropFirst(2) {
    let input = URL(fileURLWithPath: path)
    let name = input.lastPathComponent
    let started = Date()
    guard let image = downsampleImage(at: input, to: 2000) else {
        print("\(name)\tnot loaded")
        continue
    }
    let hasAlpha = imageHasAlpha(image)
    let bounds = CGRect(origin: .zero, size: image.size)
    let img = image.imageOrientation == .up ? image : resizeImage(image, newBounds: bounds, drawIn: bounds, hasAlpha: hasAlpha)
    guard let data = hasAlpha ? img.pngData() : img.jpegData(compressionQuality: 0.85) else {
        print("\(name)\tnot encoded")
        continue
    }
    try data.write(to: output.appendingPathComponent(name))
    print("\(name)\t\(Int(image.size.width))x\(Int(image.size.height))\t\(hasAlpha ? "png" : "jpeg")\t\(data.count)\t\(String(format: "%.1f", Date().timeIntervalSince(started) * 1000))")
}
