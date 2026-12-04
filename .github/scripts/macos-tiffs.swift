import AppKit
import ImageIO

let width = 64
let height = 48
let mode = CommandLine.arguments[1]
let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
var notes: [String] = []

func alphaAt(_ x: Int, _ y: Int) -> Double {
  if x < 8 { return 0 }
  if x < 16 { return 0.5 }
  return 0.25 + 0.75 * Double((x * 3 + y * 5) % 32) / 31
}

func colourAt(_ x: Int, _ y: Int, _ c: Int) -> Double {
  switch c {
  case 0: return Double(x) / Double(width - 1)
  case 1: return Double(y) / Double(height - 1)
  case 2: return Double((x * 5 + y * 3) % 64) / 63
  default: return Double((x + y * 7) % 32) / 31
  }
}

func makeImage(_ space: CGColorSpace, bits: Int = 8, alpha: CGImageAlphaInfo = .none, float: Bool = false, shift: Int = 0) -> CGImage? {
  let colours = space.model == .indexed ? 1 : space.numberOfComponents
  let channels = colours + (alpha == .none ? 0 : 1)
  let bytesPerSample = bits / 8
  var bytes = [UInt8](repeating: 0, count: width * height * channels * bytesPerSample)
  for y in 0..<height {
    for x in 0..<width {
      let a = alpha == .none || alpha == .noneSkipLast ? 1.0 : alphaAt((x + shift) % width, y)
      for c in 0..<channels {
        var v = c == colours ? a : colourAt((x + shift) % width, y, c)
        if c < colours && alpha == .premultipliedLast { v *= a }
        let offset = ((y * width + x) * channels + c) * bytesPerSample
        if float {
          let pattern = Float32(v).bitPattern
          for k in 0..<4 { bytes[offset + k] = UInt8(truncatingIfNeeded: pattern >> (8 * k)) }
        } else if bits == 16 {
          let n = UInt16((v * 65535).rounded())
          bytes[offset] = UInt8(n >> 8)
          bytes[offset + 1] = UInt8(n & 0xFF)
        } else {
          bytes[offset] = UInt8((v * 255).rounded())
        }
      }
    }
  }
  var info = CGBitmapInfo(rawValue: alpha.rawValue)
  if bits == 16 { info.insert(.byteOrder16Big) }
  if float { info.formUnion([.floatComponents, .byteOrder32Little]) }
  guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
  return CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * channels, bytesPerRow: width * channels * bytesPerSample,
                 space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}

func makeBilevel() -> CGImage? {
  let bytesPerRow = (width + 7) / 8
  var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
  for y in 0..<height {
    for x in 0..<width where (x / 4 + y / 3) % 2 == 0 || x == y {
      bytes[y * bytesPerRow + x / 8] |= UInt8(0x80 >> (x % 8))
    }
  }
  guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
  return CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceGray(),
                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}

func encode(_ images: [CGImage], _ type: String, _ properties: [CFString: Any]? = nil) -> Data? {
  let data = NSMutableData()
  guard !images.isEmpty, let destination = CGImageDestinationCreateWithData(data as CFMutableData, type as CFString, images.count, nil) else { return nil }
  for image in images { CGImageDestinationAddImage(destination, image, properties.map { $0 as CFDictionary }) }
  return CGImageDestinationFinalize(destination) ? data as Data : nil
}

let webkitOptions: [CFString: Any] = [
  kCGImageSourceShouldCache: true,
  "kCGImageSourceShouldPreferRGB32" as CFString: true,
  "kCGImageSourceSkipMetadata" as CFString: true,
  "kCGImageSourceCreateUnpremultipliedPNG" as CFString: true,
]

func frames(_ data: Data, thumbnail: Bool) -> [CGImage] {
  guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
  return (0..<CGImageSourceGetCount(source)).compactMap { index -> CGImage? in
    guard thumbnail else { return CGImageSourceCreateImageAtIndex(source, index, webkitOptions as CFDictionary) }
    var options = webkitOptions
    options[kCGImageSourceShouldCacheImmediately] = true
    options[kCGImageSourceCreateThumbnailFromImageAlways] = true
    options[kCGImageSourceThumbnailMaxPixelSize] = max(width, height)
    return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
  }
}

func save(_ name: String, _ data: Data?) {
  guard let data else {
    notes.append("\(name): not written")
    return
  }
  try! data.write(to: out.appendingPathComponent(name))
}

func describe(_ image: CGImage) -> String {
  "\(image.bitsPerComponent) bits per component, \(image.bitsPerPixel) bits per pixel, alpha \(image.alphaInfo.rawValue), bitmap info \(image.bitmapInfo.rawValue), \((image.colorSpace?.name).map { $0 as String } ?? "unnamed colour space")"
}

func leadingPixels(_ image: CGImage) -> String {
  guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let pixels = context.data else { return "no context" }
  context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
  let bytes = pixels.bindMemory(to: UInt8.self, capacity: image.width * image.height * 4)
  let row = { (y: Int) in (0..<min(image.width, 8)).map { x in (0..<4).map { String(format: "%02x", bytes[(y * image.width + x) * 4 + $0]) }.joined() }.joined(separator: " ") }
  return (0..<min(image.height, 2)).map { "row \($0) RGBA \(row($0))" }.joined(separator: ", ")
}

func decoded(_ path: String) -> String {
  let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
  guard let data = FileManager.default.contents(atPath: path), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return "no image source" }
  guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
    return "not decoded, status \(CGImageSourceGetStatusAtIndex(source, 0).rawValue)"
  }
  return "\(image.width)x\(image.height), \(describe(image)), \(leadingPixels(image))"
}

func rendered(_ path: String) -> Data? {
  guard let data = FileManager.default.contents(atPath: path), let source = CGImageSourceCreateWithData(data as CFData, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let pixels = context.data else { return nil }
  context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
  let bytes = pixels.bindMemory(to: UInt8.self, capacity: image.width * image.height * 4)
  let samples = (0..<image.width * image.height * 4).map { i -> UInt8 in
    let alpha = Int(bytes[i | 3])
    return i % 4 == 3 ? bytes[i] : alpha == 0 ? 0 : UInt8(min(255, (Int(bytes[i]) * 255 + alpha / 2) / alpha))
  }
  return Data("P7\nWIDTH \(image.width)\nHEIGHT \(image.height)\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n".utf8) + samples
}

func pasteboardTiff(_ name: String) {
  let board = NSPasteboard.general
  for (index, item) in (board.pasteboardItems ?? []).enumerated() {
    notes.append("\(name), pasteboard item \(index): " + item.types.map { "\($0.rawValue) \(item.data(forType: $0)?.count ?? 0) bytes" }.joined(separator: ", "))
  }
  if board.pasteboardItems?.isEmpty ?? true { notes.append("\(name): pasteboard empty") }
  if let tiff = board.data(forType: .tiff) { save("\(name).tiff", tiff) }
}

func writeAll() {
  let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
  var table: [UInt8] = []
  for k in 0..<256 { table += [UInt8(k), UInt8(255 - k), UInt8((k * 7) % 256)] }
  let images: [(String, CGImage?)] = [
    ("rgb", makeImage(sRGB)),
    ("rgba", makeImage(sRGB, alpha: .last)),
    ("rgba-premultiplied", makeImage(sRGB, alpha: .premultipliedLast)),
    ("grey", makeImage(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!)),
    ("grey-alpha", makeImage(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!, alpha: .last)),
    ("rgba16", makeImage(sRGB, bits: 16, alpha: .last)),
    ("cmyk", makeImage(CGColorSpace(name: CGColorSpace.genericCMYK)!)),
    ("indexed", makeImage(CGColorSpace(indexedBaseSpace: sRGB, last: 255, colorTable: table)!)),
    ("p3-rgba", makeImage(CGColorSpace(name: CGColorSpace.displayP3)!, alpha: .last)),
    ("float-rgba", makeImage(CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, bits: 32, alpha: .last, float: true)),
  ]
  var made: [String: CGImage] = [:]
  for (name, image) in images {
    guard let image else {
      notes.append("\(name): no image")
      continue
    }
    made[name] = image
    notes.append("\(name): \(describe(image))")
  }
  let gifFrames = [made["rgba"], makeImage(sRGB, alpha: .last, shift: 16)].compactMap { $0 }
  let gifProperties: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]]
  let sources: [(String, String, Data?)] = [
    ("jpeg", "jpg", encode([made["rgb"]!], "public.jpeg")),
    ("jpeg-grey", "jpg", encode([made["grey"]!], "public.jpeg")),
    ("jpeg-cmyk", "jpg", encode([made["cmyk"]!], "public.jpeg")),
    ("png-rgb", "png", encode([made["rgb"]!], "public.png")),
    ("png-rgba", "png", encode([made["rgba"]!], "public.png")),
    ("png-grey", "png", encode([made["grey"]!], "public.png")),
    ("png-grey-alpha", "png", made["grey-alpha"].flatMap { encode([$0], "public.png") }),
    ("png-rgba16", "png", made["rgba16"].flatMap { encode([$0], "public.png") }),
    ("png-indexed", "png", made["indexed"].flatMap { encode([$0], "public.png") }),
    ("png-p3", "png", made["p3-rgba"].flatMap { encode([$0], "public.png") }),
    ("gif", "gif", encode(gifFrames, "com.compuserve.gif", gifProperties)),
    ("heic", "heic", encode([made["rgb"]!], "public.heic")),
    ("avif", "avif", encode([made["rgba"]!], "public.avif")),
    ("exr", "exr", made["float-rgba"].flatMap { encode([$0], "com.ilm.openexr-image") }),
  ]
  for (name, ext, data) in sources {
    guard let data else {
      notes.append("source \(name): not encoded")
      continue
    }
    save("source-\(name).\(ext)", data)
    let decoded = frames(data, thumbnail: false)
    notes.append("source \(name): \(decoded.count) frames decoded as WebKit decodes them, " + decoded.map(describe).joined(separator: "; "))
    save("safari-\(name).tiff", encode(decoded, "public.tiff"))
    save("safari-thumbnail-\(name).tiff", encode(frames(data, thumbnail: true), "public.tiff"))
    let image = NSImage(data: data)
    save("nsimage-\(name).tiff", image?.tiffRepresentation)
    if let image {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.writeObjects([image])
      pasteboardTiff("pasteboard-nsimage-\(name)")
    }
  }
  for name in ["rgb", "rgba", "rgba-premultiplied", "grey", "rgba16", "cmyk", "indexed", "float-rgba"] {
    guard let image = made[name] else { continue }
    save("imageio-\(name).tiff", encode([image], "public.tiff"))
    for compression in [1, 5, 7, 8, 32773, 32946] {
      save("imageio-compression\(compression)-\(name).tiff", encode([image], "public.tiff", [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: compression]]))
    }
    let rep = NSBitmapImageRep(cgImage: image)
    notes.append("NSBitmapImageRep of \(name): \(rep.bitsPerSample) bits per sample, \(rep.samplesPerPixel) samples, alpha \(rep.hasAlpha), format \(rep.bitmapFormat.rawValue), \(rep.colorSpaceName.rawValue)")
    save("bitmaprep-\(name).tiff", rep.tiffRepresentation)
    let compressions: [(String, NSBitmapImageRep.TIFFCompression)] = [
      ("none", .none), ("lzw", .lzw), ("packbits", .packBits), ("jpeg", .jpeg), ("next", .next), ("oldjpeg", .oldJPEG), ("ccittfax3", .ccittfax3), ("ccittfax4", .ccittfax4),
    ]
    for (label, compression) in compressions {
      save("bitmaprep-\(label)-\(name).tiff", rep.tiffRepresentation(using: compression, factor: 0.9))
    }
    save("nsimage-cgimage-\(name).tiff", NSImage(cgImage: image, size: NSSize(width: width, height: height)).tiffRepresentation)
  }
  guard let bilevel = makeBilevel() else {
    notes.append("bilevel: no image")
    return
  }
  notes.append("bilevel: \(describe(bilevel))")
  for compression in [1, 2, 3, 4, 32773] {
    save("imageio-compression\(compression)-bilevel.tiff", encode([bilevel], "public.tiff", [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: compression]]))
  }
  let rep = NSBitmapImageRep(cgImage: bilevel)
  let faxCompressions: [(String, NSBitmapImageRep.TIFFCompression)] = [("ccittfax3", .ccittfax3), ("ccittfax4", .ccittfax4)]
  notes.append("NSBitmapImageRep of bilevel: \(rep.bitsPerSample) bits per sample, \(rep.samplesPerPixel) samples, \(rep.colorSpaceName.rawValue)")
  for (label, compression) in faxCompressions {
    save("bitmaprep-\(label)-bilevel.tiff", rep.tiffRepresentation(using: compression, factor: 0))
  }
}

switch mode {
case "write":
  writeAll()
case "pasteboard":
  pasteboardTiff(CommandLine.arguments[3])
case "clear":
  NSPasteboard.general.clearContents()
case "decode":
  for path in CommandLine.arguments.dropFirst(3) {
    notes.append("ImageIO decode of \(URL(fileURLWithPath: path).lastPathComponent): \(decoded(path))")
  }
case "render":
  for path in CommandLine.arguments.dropFirst(3) {
    let name = URL(fileURLWithPath: path).lastPathComponent
    guard let pam = rendered(path) else { fatalError("\(name): not rendered") }
    try! pam.write(to: out.appendingPathComponent("\(name).pam"))
  }
default:
  fatalError("usage: macos-tiffs write|pasteboard|clear|decode|render DIR [NAME|FILE...]")
}
let notesFile = out.appendingPathComponent("notes.txt")
let previous = (try? String(contentsOf: notesFile, encoding: .utf8)) ?? ""
try! (previous + notes.map { $0 + "\n" }.joined()).write(to: notesFile, atomically: true, encoding: .utf8)
