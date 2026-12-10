import AppKit
import CoreGraphics
import Foundation

// Generates macOS, iOS, and tvOS Asset Catalog icons from the canonical `AppIcon` / `RotaryDial`
// geometry and `XDialBrandPalette` defined in `apple/macos/Sources/BrandIcons.swift`.

@main
struct GenIcons {
    static func main() throws {
        guard CommandLine.arguments.count >= 2 else {
            fputs("usage: gen_icons <repo-root>\n", stderr)
            exit(2)
        }

        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fm = FileManager.default

        let xcodeInfoJSON = """
        {
          "info" : {
            "author" : "xcode",
            "version" : 1
          }
        }
        """

        // 1. macOS Assets.xcassets/AppIcon.appiconset
        let macAssets = root.appendingPathComponent("apple/macos/Resources/Assets.xcassets", isDirectory: true)
        let macAppIcon = macAssets.appendingPathComponent("AppIcon.appiconset", isDirectory: true)
        try? fm.removeItem(at: macAppIcon)
        try fm.createDirectory(at: macAppIcon, withIntermediateDirectories: true)
        try Data(xcodeInfoJSON.utf8).write(to: macAssets.appendingPathComponent("Contents.json"))

        let macSizes = [16, 32, 128, 256, 512]
        var macEntries: [String] = []
        for sz in macSizes {
            let f1 = "icon_\(sz)x\(sz).png"
            let f2 = "icon_\(sz)x\(sz)@2x.png"
            try writeMacPNG(AppIcon.primary(size: CGFloat(sz), connected: true), pixels: sz, to: macAppIcon.appendingPathComponent(f1))
            try writeMacPNG(AppIcon.primary(size: CGFloat(sz * 2), connected: true), pixels: sz * 2, to: macAppIcon.appendingPathComponent(f2))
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

        // 1b. macOS SettingsDockAssets.xcassets/SettingsDockIcon.appiconset (static gear-badged Dock carrier icon)
        let dockAssets = root.appendingPathComponent("apple/macos/Resources/SettingsDockAssets.xcassets", isDirectory: true)
        let dockAppIcon = dockAssets.appendingPathComponent("SettingsDockIcon.appiconset", isDirectory: true)
        try? fm.removeItem(at: dockAppIcon)
        try fm.createDirectory(at: dockAppIcon, withIntermediateDirectories: true)
        try Data(xcodeInfoJSON.utf8).write(to: dockAssets.appendingPathComponent("Contents.json"))

        var dockEntries: [String] = []
        for sz in macSizes {
            let f1 = "dock_\(sz)x\(sz).png"
            let f2 = "dock_\(sz)x\(sz)@2x.png"
            try writeMacPNG(AppIcon.dock(size: CGFloat(sz), connected: true), pixels: sz, to: dockAppIcon.appendingPathComponent(f1))
            try writeMacPNG(AppIcon.dock(size: CGFloat(sz * 2), connected: true), pixels: sz * 2, to: dockAppIcon.appendingPathComponent(f2))
            dockEntries.append("{\"filename\":\"\(f1)\",\"idiom\":\"mac\",\"scale\":\"1x\",\"size\":\"\(sz)x\(sz)\"}")
            dockEntries.append("{\"filename\":\"\(f2)\",\"idiom\":\"mac\",\"scale\":\"2x\",\"size\":\"\(sz)x\(sz)\"}")
        }
        let dockContents = """
        {
          "images" : [
            \(dockEntries.joined(separator: ",\n    "))
          ],
          "info" : { "author" : "xcode", "version" : 1 }
        }
        """
        try Data(dockContents.utf8).write(to: dockAppIcon.appendingPathComponent("Contents.json"))

        // 2. iOS Assets.xcassets/AppIcon.appiconset (1024x1024 opaque full-bleed)
        let iosAssets = root.appendingPathComponent("apple/ios/Resources/Assets.xcassets", isDirectory: true)
        let iosAppIcon = iosAssets.appendingPathComponent("AppIcon.appiconset", isDirectory: true)
        try? fm.removeItem(at: iosAppIcon)
        try fm.createDirectory(at: iosAppIcon, withIntermediateDirectories: true)
        try Data(xcodeInfoJSON.utf8).write(to: iosAssets.appendingPathComponent("Contents.json"))

        try writeCanvasPNG(
            width: 1024,
            height: 1024,
            hasAlpha: false,
            to: iosAppIcon.appendingPathComponent("AppIcon-1024.png")
        ) { rect in
            AppIcon.drawDial(
                in: centeredDialRect(in: rect, side: rect.width * AppIcon.dialGridRatio),
                connected: true
            )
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

        // 3. tvOS Brand Assets (2-layer parallax App Icon.imagestack + Top Shelf Image.imageset)
        let tvAssets = root.appendingPathComponent("apple/tvos/Resources/Assets.xcassets", isDirectory: true)
        let tvBrandDir = tvAssets.appendingPathComponent("App Icon & Top Shelf Image.brandassets", isDirectory: true)
        try? fm.removeItem(at: tvBrandDir)

        let tvStackDir = tvBrandDir.appendingPathComponent("App Icon.imagestack", isDirectory: true)
        let tvContentLayerDir = tvStackDir.appendingPathComponent("Content.imagestacklayer", isDirectory: true)
        let tvContentImagesDir = tvContentLayerDir.appendingPathComponent("Content.imageset", isDirectory: true)
        let tvBackLayerDir = tvStackDir.appendingPathComponent("Back.imagestacklayer", isDirectory: true)
        let tvBackImagesDir = tvBackLayerDir.appendingPathComponent("Content.imageset", isDirectory: true)
        let tvTopShelfDir = tvBrandDir.appendingPathComponent("Top Shelf Image.imageset", isDirectory: true)

        try fm.createDirectory(at: tvContentImagesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: tvBackImagesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: tvTopShelfDir, withIntermediateDirectories: true)

        try Data(xcodeInfoJSON.utf8).write(to: tvAssets.appendingPathComponent("Contents.json"))
        try Data(xcodeInfoJSON.utf8).write(to: tvContentLayerDir.appendingPathComponent("Contents.json"))
        try Data(xcodeInfoJSON.utf8).write(to: tvBackLayerDir.appendingPathComponent("Contents.json"))

        let tvBrandContents = """
        {
          "assets" : [
            {
              "filename" : "App Icon.imagestack",
              "idiom" : "tv",
              "role" : "primary-app-icon",
              "size" : "400x240"
            },
            {
              "filename" : "Top Shelf Image.imageset",
              "idiom" : "tv",
              "role" : "top-shelf-image",
              "size" : "1920x720"
            }
          ],
          "info" : {
            "author" : "xcode",
            "version" : 1
          }
        }
        """
        try Data(tvBrandContents.utf8).write(to: tvBrandDir.appendingPathComponent("Contents.json"))

        let tvStackContents = """
        {
          "info" : {
            "author" : "xcode",
            "version" : 1
          },
          "layers" : [
            {
              "filename" : "Content.imagestacklayer"
            },
            {
              "filename" : "Back.imagestacklayer"
            }
          ]
        }
        """
        try Data(tvStackContents.utf8).write(to: tvStackDir.appendingPathComponent("Contents.json"))

        for scale in [1, 2] {
            let w = 400 * scale
            let h = 240 * scale
            try writeCanvasPNG(
                width: w,
                height: h,
                hasAlpha: false,
                to: tvBackImagesDir.appendingPathComponent("back-\(w)x\(h).png")
            ) { _ in }
            try writeCanvasPNG(
                width: w,
                height: h,
                hasAlpha: true,
                to: tvContentImagesDir.appendingPathComponent("appicon-\(w)x\(h).png")
            ) { rect in
                AppIcon.drawDial(
                    in: centeredDialRect(in: rect, side: rect.height * 0.78),
                    connected: true
                )
            }
        }

        let tvContentImagesContents = """
        {
          "images" : [
            { "filename" : "appicon-400x240.png", "idiom" : "tv", "scale" : "1x" },
            { "filename" : "appicon-800x480.png", "idiom" : "tv", "scale" : "2x" }
          ],
          "info" : { "author" : "xcode", "version" : 1 }
        }
        """
        try Data(tvContentImagesContents.utf8).write(to: tvContentImagesDir.appendingPathComponent("Contents.json"))

        let tvBackImagesContents = """
        {
          "images" : [
            { "filename" : "back-400x240.png", "idiom" : "tv", "scale" : "1x" },
            { "filename" : "back-800x480.png", "idiom" : "tv", "scale" : "2x" }
          ],
          "info" : { "author" : "xcode", "version" : 1 }
        }
        """
        try Data(tvBackImagesContents.utf8).write(to: tvBackImagesDir.appendingPathComponent("Contents.json"))

        for scale in [1, 2] {
            let w = 1920 * scale
            let h = 720 * scale
            try writeCanvasPNG(
                width: w,
                height: h,
                hasAlpha: false,
                to: tvTopShelfDir.appendingPathComponent("topshelf-\(w)x\(h).png")
            ) { rect in
                AppIcon.drawDial(
                    in: centeredDialRect(in: rect, side: CGFloat(460 * scale)),
                    connected: true
                )
            }
        }

        let tvTopShelfContents = """
        {
          "images" : [
            { "filename" : "topshelf-1920x720.png", "idiom" : "tv", "scale" : "1x" },
            { "filename" : "topshelf-3840x1440.png", "idiom" : "tv", "scale" : "2x" }
          ],
          "info" : { "author" : "xcode", "version" : 1 }
        }
        """
        try Data(tvTopShelfContents.utf8).write(to: tvTopShelfDir.appendingPathComponent("Contents.json"))
    }

    private static func writeMacPNG(_ image: NSImage, pixels: Int, to url: URL) throws {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw CocoaError(.fileWriteUnknown)
        }

        bitmap.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.shouldAntialias = true
        context.imageInterpolation = .high
        image.draw(
            in: NSRect(x: 0, y: 0, width: pixels, height: pixels),
            from: NSRect(origin: .zero, size: image.size),
            operation: .copy,
            fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()

        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: .atomic)
    }

    private static func writeCanvasPNG(
        width: Int,
        height: Int,
        hasAlpha: Bool,
        to url: URL,
        draw: (NSRect) -> Void
    ) throws {
        let alphaInfo: CGImageAlphaInfo = hasAlpha ? .premultipliedLast : .noneSkipLast
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let cgContext = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: srgb,
                  bitmapInfo: alphaInfo.rawValue
              ) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let context = NSGraphicsContext(cgContext: cgContext, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.shouldAntialias = true
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        if !hasAlpha {
            AppIcon.drawTile(in: rect, cornerRadius: 0)
        }
        draw(rect)
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = cgContext.makeImage(),
              let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private static func centeredDialRect(in rect: NSRect, side: CGFloat) -> NSRect {
        NSRect(
            x: rect.midX - side / 2,
            y: rect.midY - side / 2,
            width: side,
            height: side
        )
    }
}
