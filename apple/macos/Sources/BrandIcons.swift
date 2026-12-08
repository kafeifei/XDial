import AppKit
import Foundation

/// Fixed brand colors shared by generated assets and the macOS menu bar / Dock icons.
public enum XDialBrandPalette {
    public static let accentLightHex: UInt32 = 0x3F5C69
    public static let accentDarkHex: UInt32 = 0xA2B3BC
    public static let selectionLightHex: UInt32 = 0x46555C
    public static let selectionDarkHex: UInt32 = 0xA9B0B3
    public static let dangerLightHex: UInt32 = 0x884139
    public static let dangerDarkHex: UInt32 = 0xD98C7D
    public static let surfaceLightHex: UInt32 = 0xF8F9F9
    public static let dividerLightHex: UInt32 = 0xA4AFB5

    public static var accent: NSColor { color(accentLightHex) }
    public static var selection: NSColor { color(selectionLightHex) }
    public static var danger: NSColor { color(dangerLightHex) }
    public static var surface: NSColor { color(surfaceLightHex) }
    public static var divider: NSColor { color(dividerLightHex) }

    public static func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

/// 电话拨号盘的几何与基础笔画：转盘、六个指孔、指停器（设计稿 16 网格、y 向下）。
/// 菜单栏状态图标与 App / Dock / iOS / tvOS 图标共用同一份几何常量。
public enum RotaryDial {
    public static let grid: CGFloat = 16
    public static let center = NSPoint(x: 8, y: 8)

    public static let ringRadius: CGFloat = 6.2
    public static let ringWidth: CGFloat = 1.5
    public static let discRadius: CGFloat = 6.6
    public static let holeRadiusOnRing: CGFloat = 1
    public static let holeRadiusOnDisc: CGFloat = 1.15
    public static let idleOpacity: CGFloat = 0.45

    /// 六个指孔按拨号顺序排列（从右上开始逆时针到左下）。
    public static let fingerHoles: [NSPoint] = [
        NSPoint(x: 11.9, y: 5.75),
        NSPoint(x: 9.16, y: 3.65),
        NSPoint(x: 5.75, y: 4.1),
        NSPoint(x: 3.65, y: 6.84),
        NSPoint(x: 4.1, y: 10.25),
        NSPoint(x: 6.84, y: 12.35),
    ]

    public static let fingerStopStart = NSPoint(x: 9.84, y: 9.84)
    public static let fingerStopEnd = NSPoint(x: 12.1, y: 12.1)
    public static let fingerStopWidth: CGFloat = 1.4

    public static func withGrid(
        in rect: NSRect,
        flipped: Bool,
        _ body: () -> Void
    ) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        let scale = min(rect.width, rect.height) / grid
        if flipped {
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: scale, y: scale)
        } else {
            context.translateBy(x: rect.minX, y: rect.maxY)
            context.scaleBy(x: scale, y: -scale)
        }
        body()
        context.restoreGState()
    }

    public static func strokeRing(ink: NSColor) {
        ink.setStroke()
        let ring = circle(at: center, radius: ringRadius)
        ring.lineWidth = ringWidth
        ring.stroke()
    }

    public static func fillHoles(
        ink: NSColor,
        opacity: (Int) -> CGFloat = { _ in 1 }
    ) {
        for (index, hole) in fingerHoles.enumerated() {
            ink.withAlphaComponent(opacity(index)).setFill()
            circle(at: hole, radius: holeRadiusOnRing).fill()
        }
    }

    public static func fillDiscWithCutouts(ink: NSColor) {
        ink.setFill()
        circle(at: center, radius: discRadius).fill()

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSColor.black.setFill()
        NSColor.black.setStroke()
        for hole in fingerHoles {
            circle(at: hole, radius: holeRadiusOnDisc).fill()
        }
        let stop = NSBezierPath()
        stop.lineWidth = fingerStopWidth
        stop.lineCapStyle = .round
        stop.move(to: fingerStopStart)
        stop.line(to: fingerStopEnd)
        stop.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    public static func withGroupOpacity(_ alpha: CGFloat, _ body: () -> Void) {
        guard let context = NSGraphicsContext.current?.cgContext else {
            body()
            return
        }
        context.saveGState()
        context.setAlpha(alpha)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        body()
        context.endTransparencyLayer()
        context.restoreGState()
    }

    public static func circle(at point: NSPoint, radius: CGFloat) -> NSBezierPath {
        NSBezierPath(
            ovalIn: NSRect(
                x: point.x - radius,
                y: point.y - radius,
                width: radius * 2,
                height: radius * 2
            )
        )
    }
}

/// App、Dock、iOS 与 tvOS 图标：石板蓝灰底上的冷灰表面旋转拨号盘。
public enum AppIcon {
    /// macOS 图标网格：1024 画布上 824 的圆角方块，圆角约 22.5%。
    public static let macTileInset: CGFloat = 100 / 1024
    public static let macTileCornerRatio: CGFloat = 185.4 / 824
    public static let dialGridRatio: CGFloat = 0.86

    public static func base(size: CGFloat) -> NSImage {
        primary(size: size, connected: true)
    }

    /// Finder 里 XDial.app 的主图标：圆角底块 + 拨号盘。
    public static func primary(
        size: CGFloat,
        connected: Bool
    ) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()
        NSGraphicsContext.current?.shouldAntialias = true
        let tile = macTileRect(size: size)
        drawTile(in: tile, cornerRadius: tile.width * macTileCornerRatio)
        drawDial(in: dialRect(in: tile), connected: connected)
        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    /// 配置窗口打开时临时出现在 Dock 的运行时图标：拨号盘右下角叠加收敛在底块内的齿轮徽标。
    public static func dock(size: CGFloat, connected: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()
        NSGraphicsContext.current?.shouldAntialias = true
        let tile = macTileRect(size: size)
        drawTile(in: tile, cornerRadius: tile.width * macTileCornerRatio)
        let side = tile.width * 0.78
        drawDial(
            in: NSRect(
                x: tile.midX - side / 2 - tile.width * 0.03,
                y: tile.midY - side / 2 + tile.height * 0.04,
                width: side,
                height: side
            ),
            connected: connected
        )
        drawGearBadge(size: size)
        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    @MainActor
    private static let cachedDockConnectedImage: NSImage = dock(size: 512, connected: true)
    @MainActor
    private static let cachedDockDisconnectedImage: NSImage = dock(size: 512, connected: false)
    @MainActor
    private static var lastAppliedDockConnected: Bool?

    @MainActor
    public static func applyDockState(connected: Bool) {
        guard lastAppliedDockConnected != connected || NSApp?.applicationIconImage == nil else {
            return
        }
        lastAppliedDockConnected = connected
        NSApp?.applicationIconImage = connected ? cachedDockConnectedImage : cachedDockDisconnectedImage
    }

    public static func macTileRect(size: CGFloat) -> NSRect {
        let inset = size * macTileInset
        return NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    }

    public static func dialRect(in tile: NSRect) -> NSRect {
        let side = min(tile.width, tile.height) * dialGridRatio
        return NSRect(
            x: tile.midX - side / 2,
            y: tile.midY - side / 2,
            width: side,
            height: side
        )
    }

    public static func drawTile(in rect: NSRect, cornerRadius: CGFloat) {
        let tile = NSBezierPath(
            roundedRect: rect,
            xRadius: cornerRadius,
            yRadius: cornerRadius
        )
        NSGradient(
            starting: XDialBrandPalette.color(XDialBrandPalette.accentLightHex),
            ending: XDialBrandPalette.color(XDialBrandPalette.selectionLightHex)
        )?.draw(in: tile, angle: -90)
    }

    public static func drawDial(in rect: NSRect, connected: Bool) {
        let ink = XDialBrandPalette.surface

        if connected {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.shadowBlurRadius = rect.width * 0.035
            shadow.shadowOffset = NSSize(width: 0, height: -rect.width * 0.022)
            shadow.set()
            NSColor.black.withAlphaComponent(0.18).setFill()
            RotaryDial.withGrid(in: rect, flipped: false) {
                RotaryDial.circle(
                    at: RotaryDial.center,
                    radius: RotaryDial.discRadius
                ).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        RotaryDial.withGrid(in: rect, flipped: false) {
            if connected {
                RotaryDial.withGroupOpacity(1) {
                    RotaryDial.fillDiscWithCutouts(ink: ink)
                }
            } else {
                RotaryDial.withGroupOpacity(RotaryDial.idleOpacity) {
                    RotaryDial.strokeRing(ink: ink)
                    RotaryDial.fillHoles(ink: ink)
                }
            }
        }
    }

    private static func drawGearBadge(size: CGFloat) {
        let badgeRect = NSRect(
            x: size * 0.60,
            y: size * 0.14,
            width: size * 0.26,
            height: size * 0.26
        )
        let badge = NSBezierPath(ovalIn: badgeRect)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.34)
        shadow.shadowBlurRadius = size * 0.022
        shadow.shadowOffset = NSSize(width: 0, height: -size * 0.012)
        shadow.set()
        XDialBrandPalette.surface.withAlphaComponent(0.98).setFill()
        badge.fill()
        NSGraphicsContext.restoreGraphicsState()

        XDialBrandPalette.divider.setStroke()
        badge.lineWidth = max(1, size * 0.012)
        badge.stroke()

        guard let symbol = NSImage(
            systemSymbolName: "gearshape.fill",
            accessibilityDescription: nil
        ) else {
            return
        }
        let pointConfiguration = NSImage.SymbolConfiguration(
            pointSize: size * 0.15,
            weight: .semibold
        )
        let paletteConfiguration = NSImage.SymbolConfiguration(
            paletteColors: [XDialBrandPalette.accent]
        )
        guard let configured = symbol.withSymbolConfiguration(
            pointConfiguration.applying(paletteConfiguration)
        ) else {
            return
        }
        let gearSide = size * 0.165
        configured.draw(
            in: NSRect(
                x: badgeRect.midX - gearSide / 2,
                y: badgeRect.midY - gearSide / 2,
                width: gearSide,
                height: gearSide
            ),
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high]
        )
    }
}

/// 菜单栏状态图标「电话拨号盘 Rotary」：按目标分辨率矢量重画。
public enum MenuBarStatusIcon {
    public enum ConnectionState: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        case connectedProxyOnly
    }

    public enum Badge: Equatable, Sendable {
        case none
        case update
        case error

        public static func resolve(hasError: Bool, updateAvailable: Bool) -> Badge {
            if hasError { return .error }
            if updateAvailable { return .update }
            return .none
        }
    }

    public enum MenuBarTone: Equatable, Sendable {
        case light
        case dark
    }

    public static let designGrid = RotaryDial.grid
    public static let canvasSize: CGFloat = 20
    public static let animationFramesPerCycle = 12
    public static let animationFrameInterval: Duration = .milliseconds(75)
    public static let pulseMinimumOpacity: CGFloat = 0.25

    public static var fingerHoles: [NSPoint] { RotaryDial.fingerHoles }

    public static func holeOpacity(hole: Int, frame: Int) -> CGFloat {
        let frames = animationFramesPerCycle
        let step = ((frame % frames) + frames) % frames
        var phase = CGFloat(step) / CGFloat(frames)
            - CGFloat(hole) / CGFloat(RotaryDial.fingerHoles.count)
        phase -= phase.rounded(.down)
        let triangle = 1 - abs(2 * phase - 1)
        return pulseMinimumOpacity + (1 - pulseMinimumOpacity) * triangle
    }

    private struct ImageCacheKey: Hashable {
        let connection: ConnectionState
        let badge: Badge
        let menuBarTone: MenuBarTone
        let frame: Int
        let accessibilityDescription: String
    }

    private final class ImageCache: @unchecked Sendable {
        static let shared = ImageCache()
        private let lock = NSLock()
        private var cache: [ImageCacheKey: NSImage] = [:]
        private var order: [ImageCacheKey] = []
        private let maxEntries = 128

        func image(for key: ImageCacheKey, build: () -> NSImage) -> NSImage {
            lock.lock()
            if let existing = cache[key] {
                lock.unlock()
                return existing
            }
            lock.unlock()

            let created = build()

            lock.lock()
            defer { lock.unlock() }
            if let existing = cache[key] {
                return existing
            }
            if order.count >= maxEntries, let oldest = order.first {
                order.removeFirst()
                cache.removeValue(forKey: oldest)
            }
            order.append(key)
            cache[key] = created
            return created
        }
    }

    public static func image(
        connection: ConnectionState,
        badge: Badge,
        menuBarTone: MenuBarTone,
        animationFrame: Int = 0,
        accessibilityDescription: String = "XDial"
    ) -> NSImage {
        let effectiveFrame = connection == .connecting
            ? (((animationFrame % animationFramesPerCycle) + animationFramesPerCycle) % animationFramesPerCycle)
            : 0
        let key = ImageCacheKey(
            connection: connection,
            badge: badge,
            menuBarTone: menuBarTone,
            frame: effectiveFrame,
            accessibilityDescription: accessibilityDescription
        )
        return ImageCache.shared.image(for: key) {
            renderImage(
                connection: connection,
                badge: badge,
                menuBarTone: menuBarTone,
                animationFrame: effectiveFrame,
                accessibilityDescription: accessibilityDescription
            )
        }
    }

    private static func renderImage(
        connection: ConnectionState,
        badge: Badge,
        menuBarTone: MenuBarTone,
        animationFrame: Int,
        accessibilityDescription: String
    ) -> NSImage {
        let isTemplate = badge != .update
        let ink: NSColor = isTemplate
            ? .black
            : (menuBarTone == .dark ? .white : .black)
        let dot = XDialBrandPalette.color(
            menuBarTone == .dark
                ? XDialBrandPalette.dangerDarkHex
                : XDialBrandPalette.dangerLightHex
        )

        let image = NSImage(
            size: NSSize(width: canvasSize, height: canvasSize),
            flipped: true
        ) { rect in
            NSGraphicsContext.current?.shouldAntialias = true
            RotaryDial.withGrid(in: rect, flipped: true) {
                draw(
                    connection: connection,
                    badge: badge,
                    ink: ink,
                    dot: dot,
                    frame: animationFrame
                )
            }
            return true
        }
        image.isTemplate = isTemplate
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static let updateDotCenter = NSPoint(x: 12.9, y: 3.1)
    private static let updateDotRadius: CGFloat = 2.6

    private static func draw(
        connection: ConnectionState,
        badge: Badge,
        ink: NSColor,
        dot: NSColor,
        frame: Int
    ) {
        if badge == .error {
            drawErrorGlyph(ink: ink)
            return
        }

        switch connection {
        case .disconnected:
            RotaryDial.withGroupOpacity(RotaryDial.idleOpacity) {
                RotaryDial.strokeRing(ink: ink)
                RotaryDial.fillHoles(ink: ink)
            }
        case .connecting:
            RotaryDial.strokeRing(ink: ink)
            RotaryDial.fillHoles(ink: ink) { holeOpacity(hole: $0, frame: frame) }
        case .connected:
            RotaryDial.fillDiscWithCutouts(ink: ink)
        case .connectedProxyOnly:
            drawProxyOnlyGlyph(ink: ink)
        }

        if badge == .update {
            dot.setFill()
            RotaryDial.circle(at: updateDotCenter, radius: updateDotRadius).fill()
        }
    }

    private static let proxyOnlyPortCenter = NSPoint(x: 13.4, y: 13.4)
    private static let proxyOnlyPortRadius: CGFloat = 1.9
    private static let proxyOnlyPortGap: CGFloat = 1.2

    private static func drawProxyOnlyGlyph(ink: NSColor) {
        RotaryDial.fillDiscWithCutouts(ink: ink)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSColor.black.setFill()
        RotaryDial.circle(
            at: proxyOnlyPortCenter,
            radius: proxyOnlyPortRadius + proxyOnlyPortGap
        ).fill()
        NSGraphicsContext.restoreGraphicsState()
        ink.setFill()
        RotaryDial.circle(at: proxyOnlyPortCenter, radius: proxyOnlyPortRadius).fill()
    }

    private static func drawErrorGlyph(ink: NSColor) {
        RotaryDial.strokeRing(ink: ink)
        ink.setStroke()
        ink.setFill()
        let bar = NSBezierPath()
        bar.lineWidth = 1.7
        bar.lineCapStyle = .round
        bar.move(to: NSPoint(x: 8, y: 4.6))
        bar.line(to: NSPoint(x: 8, y: 9.2))
        bar.stroke()
        RotaryDial.circle(at: NSPoint(x: 8, y: 11.3), radius: 1.05).fill()
    }
}
