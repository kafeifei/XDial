import AppKit
import CoreGraphics
import Foundation

func drawDialIcon(size: Int, width: Int? = nil, height: Int? = nil) -> Data? {
    let w = width ?? size
    let h = height ?? size
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: w,
        pixelsHigh: h,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext

    let rect = CGRect(x: 0, y: 0, width: w, height: h)
    let minDim = CGFloat(min(w, h))
    let corner = minDim * 0.225
    let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
    ctx.addPath(path)
    ctx.clip()

    let colors = [
        CGColor(srgbRed: 0.07, green: 0.13, blue: 0.26, alpha: 1.0),
        CGColor(srgbRed: 0.11, green: 0.36, blue: 0.68, alpha: 1.0),
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: CGFloat(h)),
            end: CGPoint(x: CGFloat(w), y: 0),
            options: []
        )
    }

    // 3x3 crisp dialpad dots symbolizing XDial scenario routing
    let gridSpan = minDim * 0.48
    let dotRadius = minDim * 0.058
    let originX = (CGFloat(w) - gridSpan) / 2.0
    let originY = (CGFloat(h) - gridSpan) / 2.0
    let step = gridSpan / 2.0

    for row in 0..<3 {
        for col in 0..<3 {
            let cx = originX + CGFloat(col) * step
            let cy = originY + CGFloat(row) * step
            let isAccent = (row == 1 && col == 1)
            ctx.setFillColor(
                isAccent
                    ? CGColor(srgbRed: 0.32, green: 0.86, blue: 0.68, alpha: 1.0)
                    : CGColor(srgbRed: 0.96, green: 0.98, blue: 1.0, alpha: 0.94)
            )
            ctx.fillEllipse(in: CGRect(x: cx - dotRadius, y: cy - dotRadius, width: dotRadius * 2, height: dotRadius * 2))
        }
    }

    return rep.representation(using: .png, properties: [:])
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("usage: gen_icons <output-root>\n", stderr)
    exit(1)
}

let root = URL(fileURLWithPath: args[1])
let fm = FileManager.default

// 1. macOS Assets.xcassets/AppIcon.appiconset
let macAppIcon = root.appendingPathComponent("apple/macos/Resources/Assets.xcassets/AppIcon.appiconset")
try? fm.removeItem(at: macAppIcon)
try fm.createDirectory(at: macAppIcon, withIntermediateDirectories: true)
let macSizes = [16, 32, 128, 256, 512]
var macEntries: [String] = []
for sz in macSizes {
    let f1 = "icon_\(sz)x\(sz).png"
    let f2 = "icon_\(sz)x\(sz)@2x.png"
    if let d1 = drawDialIcon(size: sz) {
        try d1.write(to: macAppIcon.appendingPathComponent(f1))
    }
    if let d2 = drawDialIcon(size: sz * 2) {
        try d2.write(to: macAppIcon.appendingPathComponent(f2))
    }
    macEntries.append("{\"filename\":\"\(f1)\",\"idiom\":\"mac\",\"scale\":\"1x\",\"size\":\"\(sz)x\(sz)\"}")
    macEntries.append("{\"filename\":\"\(f2)\",\"idiom\":\"mac\",\"scale\":\"2x\",\"size\":\"\(sz)x\(sz)\"}")
}
let macContents = """
{
  "images" : [
    \(macEntries.joined(separator: ",\n    "))
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
"""
try Data(macContents.utf8).write(to: macAppIcon.appendingPathComponent("Contents.json"))

// 2. iOS Assets.xcassets/AppIcon.appiconset
let iosAppIcon = root.appendingPathComponent("apple/ios/Resources/Assets.xcassets/AppIcon.appiconset")
try fm.createDirectory(at: iosAppIcon, withIntermediateDirectories: true)
if let png = drawDialIcon(size: 1024) {
    try png.write(to: iosAppIcon.appendingPathComponent("AppIcon-1024.png"))
}
let iosContents = """
{
  "images" : [
    {
      "filename" : "AppIcon-1024.png",
      "idiom" : "universal",
      "platform" : "ios",
      "size" : "1024x1024"
    }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
"""
try Data(iosContents.utf8).write(to: iosAppIcon.appendingPathComponent("Contents.json"))

// 3. tvOS Assets.xcassets (minimal valid Brand Assets)
let tvAssets = root.appendingPathComponent("apple/tvos/Resources/Assets.xcassets")
let tvIconDir = tvAssets.appendingPathComponent("App Icon & Top Shelf Image.brandassets/App Icon.imagestack/Back.imagestacklayer/Content.imageset")
try fm.createDirectory(at: tvIconDir, withIntermediateDirectories: true)
if let tvPng = drawDialIcon(size: 400, width: 400, height: 240) {
    try tvPng.write(to: tvIconDir.appendingPathComponent("icon-400x240.png"))
}
if let tvPng2x = drawDialIcon(size: 800, width: 800, height: 480) {
    try tvPng2x.write(to: tvIconDir.appendingPathComponent("icon-800x480.png"))
}
