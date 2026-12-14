import AppKit

func icon(pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)!
    let context = NSGraphicsContext.current!.cgContext
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)

    func panel(_ rect: NSRect, radius: CGFloat, top: NSColor, bottom: NSColor) {
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        context.saveGState()
        // Core Graphics shadow distances are in device pixels.
        context.setShadow(offset: CGSize(width: 0, height: -16 * scale), blur: 32 * scale,
                          color: NSColor.black.withAlphaComponent(0.27).cgColor)
        bottom.setFill()
        path.fill()
        context.restoreGState()
        NSGradient(starting: top, ending: bottom)!.draw(in: path, angle: -65)
    }

    let ink = NSColor(srgbRed: 0.19, green: 0.17, blue: 0.75, alpha: 1)
    panel(NSRect(x: 100, y: 100, width: 824, height: 824), radius: 186,
          top: NSColor(srgbRed: 0.27, green: 0.49, blue: 1, alpha: 1), bottom: ink)
    panel(NSRect(x: 196, y: 368, width: 496, height: 404), radius: 80,
          top: NSColor(srgbRed: 0.57, green: 1, blue: 0.96, alpha: 1),
          bottom: NSColor(srgbRed: 0.04, green: 0.72, blue: 0.91, alpha: 1))
    if pixels >= 64 {
        ink.withAlphaComponent(0.65).setFill()
        for x in [254, 308, 362] {
            NSBezierPath(ovalIn: NSRect(x: x, y: 695, width: 34, height: 34)).fill()
        }
    }
    panel(NSRect(x: 332, y: 252, width: 496, height: 404), radius: 80,
          top: .white, bottom: NSColor(srgbRed: 0.89, green: 0.94, blue: 1, alpha: 1))

    let tab = NSBezierPath()
    tab.lineWidth = 58
    tab.lineCapStyle = .round
    tab.lineJoinStyle = .round
    tab.move(to: NSPoint(x: 422, y: 454))
    tab.line(to: NSPoint(x: 616, y: 454))
    tab.move(to: NSPoint(x: 538, y: 550))
    tab.line(to: NSPoint(x: 634, y: 454))
    tab.line(to: NSPoint(x: 538, y: 358))
    tab.move(to: NSPoint(x: 738, y: 358))
    tab.line(to: NSPoint(x: 738, y: 550))
    ink.setStroke()
    tab.stroke()
    return bitmap.representation(using: .png, properties: [:])!
}

let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for size in [16, 32, 128, 256, 512] {
    for density in [1, 2] {
        let suffix = density == 2 ? "@2x" : ""
        let name = "icon_\(size)x\(size)\(suffix).png"
        try icon(pixels: size * density).write(to: iconset.appendingPathComponent(name))
    }
}
