import AppKit
import CoreGraphics
import Foundation

func drawDialIcon(
    size: Int,
    width: Int? = nil,
    height: Int? = nil,
    rounded: Bool = true,
    drawBackground: Bool = true,
    drawDots: Bool = true
) -> Data? {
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
    if rounded {
        let corner = minDim * 0.225
        let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
        ctx.addPath(path)
        ctx.clip()
    }

    if drawBackground {
        let colors = [
            CGColor(srgbRed: 0.07, green: 0.13, blue: 0.26, alpha: 1.0),
            CGColor(srgbRed: 0.11, green: 0.36, blue: 0.68, alpha: 1.0),
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: CGFloat(h)),
                end: CGPoint(x: CGFloat(w), y: 0),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
    }

    if drawDots {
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

// 2. iOS Assets.xcassets/AppIcon.appiconset (full-bleed opaque 1024x1024 per Apple HIG)
let iosAppIcon = root.appendingPathComponent("apple/ios/Resources/Assets.xcassets/AppIcon.appiconset")
try fm.createDirectory(at: iosAppIcon, withIntermediateDirectories: true)
if let png = drawDialIcon(size: 1024, rounded: false) {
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

// 3. tvOS Assets.xcassets (valid 2-layer parallax Brand Assets with opaque Back layer)
let tvAssets = root.appendingPathComponent("apple/tvos/Resources/Assets.xcassets")
let tvBrandDir = tvAssets.appendingPathComponent("App Icon & Top Shelf Image.brandassets")
let tvStackDir = tvBrandDir.appendingPathComponent("App Icon.imagestack")
let tvFrontLayerDir = tvStackDir.appendingPathComponent("Front.imagestacklayer")
let tvFrontContentDir = tvFrontLayerDir.appendingPathComponent("Content.imageset")
let tvBackLayerDir = tvStackDir.appendingPathComponent("Back.imagestacklayer")
let tvBackContentDir = tvBackLayerDir.appendingPathComponent("Content.imageset")

try fm.createDirectory(at: tvFrontContentDir, withIntermediateDirectories: true)
try fm.createDirectory(at: tvBackContentDir, withIntermediateDirectories: true)

let xcodeInfoJSON = """
{
  "info" : { "author" : "xcode", "version" : 1 }
}
"""
try Data(xcodeInfoJSON.utf8).write(to: tvAssets.appendingPathComponent("Contents.json"))
try Data(xcodeInfoJSON.utf8).write(to: tvFrontLayerDir.appendingPathComponent("Contents.json"))
try Data(xcodeInfoJSON.utf8).write(to: tvBackLayerDir.appendingPathComponent("Contents.json"))

let tvBrandContents = """
{
  "assets" : [
    {
      "filename" : "App Icon.imagestack",
      "idiom" : "tv",
      "role" : "primary-app-icon",
      "size" : "400x240"
    }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
"""
try Data(tvBrandContents.utf8).write(to: tvBrandDir.appendingPathComponent("Contents.json"))

let tvStackContents = """
{
  "info" : { "author" : "xcode", "version" : 1 },
  "layers" : [
    { "filename" : "Front.imagestacklayer" },
    { "filename" : "Back.imagestacklayer" }
  ]
}
"""
try Data(tvStackContents.utf8).write(to: tvStackDir.appendingPathComponent("Contents.json"))

if let front1x = drawDialIcon(size: 400, width: 400, height: 240, rounded: false, drawBackground: false, drawDots: true) {
    try front1x.write(to: tvFrontContentDir.appendingPathComponent("front-400x240.png"))
}
if let front2x = drawDialIcon(size: 800, width: 800, height: 480, rounded: false, drawBackground: false, drawDots: true) {
    try front2x.write(to: tvFrontContentDir.appendingPathComponent("front-800x480.png"))
}
let tvFrontImagesContents = """
{
  "images" : [
    { "filename" : "front-400x240.png", "idiom" : "tv", "scale" : "1x" },
    { "filename" : "front-800x480.png", "idiom" : "tv", "scale" : "2x" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
"""
try Data(tvFrontImagesContents.utf8).write(to: tvFrontContentDir.appendingPathComponent("Contents.json"))

if let back1x = drawDialIcon(size: 400, width: 400, height: 240, rounded: false, drawBackground: true, drawDots: false) {
    try back1x.write(to: tvBackContentDir.appendingPathComponent("icon-400x240.png"))
}
if let back2x = drawDialIcon(size: 800, width: 800, height: 480, rounded: false, drawBackground: true, drawDots: false) {
    try back2x.write(to: tvBackContentDir.appendingPathComponent("icon-800x480.png"))
}
let tvBackImagesContents = """
{
  "images" : [
    { "filename" : "icon-400x240.png", "idiom" : "tv", "scale" : "1x" },
    { "filename" : "icon-800x480.png", "idiom" : "tv", "scale" : "2x" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
"""
try Data(tvBackImagesContents.utf8).write(to: tvBackContentDir.appendingPathComponent("Contents.json"))
