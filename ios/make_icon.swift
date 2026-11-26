import Foundation
import CoreGraphics
import ImageIO

// Generates ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png (no alpha)
// from ios/AppIcon.png (if present) or assets/app-icon/pdfcraft-1024.png, or a fallback tile.

let fm = FileManager.default
let root = URL(fileURLWithPath: fm.currentDirectoryPath)
let xcassets = root.appendingPathComponent("ios/App/Assets.xcassets")
let iconset = xcassets.appendingPathComponent("AppIcon.appiconset")
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)

try "{\"info\":{\"author\":\"xcode\",\"version\":1}}\n".write(
    to: xcassets.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8
)
try """
{"images":[{"filename":"AppIcon-1024.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}
""".write(to: iconset.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

let customIcon = root.appendingPathComponent("ios/AppIcon.png")
let officialIcon = root.appendingPathComponent("assets/app-icon/pdfcraft-1024.png")
let outURL = iconset.appendingPathComponent("AppIcon-1024.png")

let size = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: space,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
) else { exit(1) }

func readImage(_ url: URL) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

func sample(_ img: CGImage, _ fx: Double, _ fy: Double) -> (Double, Double, Double) {
    let one = CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let w = Double(img.width), h = Double(img.height)
    one.draw(img, in: CGRect(x: -fx * w, y: -(1 - fy) * h, width: w, height: h))
    let p = one.data!.assumingMemoryBound(to: UInt8.self)
    let a = max(Double(p[3]) / 255.0, 0.001)
    return (min(Double(p[0]) / 255.0 / a, 1), min(Double(p[1]) / 255.0 / a, 1), min(Double(p[2]) / 255.0 / a, 1))
}

let (srcURL, plain): (URL?, Bool) = if fm.fileExists(atPath: customIcon.path) {
    (customIcon, true)
} else if fm.fileExists(atPath: officialIcon.path) {
    (officialIcon, false)
} else {
    (nil, false)
}

if let srcURL, let img = readImage(srcURL) {
    let bg = plain ? (1.0, 1.0, 1.0) : sample(img, 0.16, 0.84)
    ctx.setFillColor(red: bg.0, green: bg.1, blue: bg.2, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
    let scale = plain ? 1.0 : 1.242
    let side = Double(size) * scale
    let offset = -(side - Double(size)) / 2
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: offset, y: offset, width: side, height: side))
} else {
    ctx.setFillColor(red: 0.72, green: 0.01, blue: 0.16, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
}

guard let result = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(outURL as CFURL, "public.png" as CFString, 1, nil) else { exit(1) }
CGImageDestinationAddImage(dest, result, nil)
if !CGImageDestinationFinalize(dest) { exit(1) }
print("Generated AppIcon-1024.png from \(srcURL?.path ?? "fallback")")
