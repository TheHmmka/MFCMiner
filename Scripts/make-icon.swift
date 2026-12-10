import AppKit

@main
struct IconBuilder {
    @MainActor static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for side in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let suffix = scale == 2 ? "@2x" : ""
                let name = "icon_\(side)x\(side)\(suffix).png"
                try render(side * scale).write(to: output.appendingPathComponent(name))
            }
        }
    }

    @MainActor private static func render(_ pixels: Int) -> Data {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let scale = CGFloat(pixels) / 1024
        graphics.cgContext.scaleBy(x: scale, y: scale)

        let plate = NSBezierPath(roundedRect: NSRect(x: 66, y: 66, width: 892, height: 892),
                                xRadius: 205, yRadius: 205)
        NSGradient(starting: NSColor(srgbRed: 0.13, green: 0.23, blue: 0.23, alpha: 1),
                   ending: NSColor(srgbRed: 0.04, green: 0.08, blue: 0.11, alpha: 1))!
            .draw(in: plate, angle: -72)

        let contacts = NSBezierPath()
        contacts.lineCapStyle = .round
        contacts.lineWidth = 22
        for coordinate in [362.0, 462.0, 562.0, 662.0] {
            contacts.move(to: NSPoint(x: coordinate, y: 286))
            contacts.line(to: NSPoint(x: coordinate, y: 236))
            contacts.move(to: NSPoint(x: coordinate, y: 738))
            contacts.line(to: NSPoint(x: coordinate, y: 788))
            contacts.move(to: NSPoint(x: 286, y: coordinate))
            contacts.line(to: NSPoint(x: 236, y: coordinate))
            contacts.move(to: NSPoint(x: 738, y: coordinate))
            contacts.line(to: NSPoint(x: 788, y: coordinate))
        }
        NSColor(srgbRed: 0.38, green: 0.62, blue: 0.59, alpha: 1).setStroke()
        contacts.stroke()
        let chip = NSBezierPath(roundedRect: NSRect(x: 273, y: 273, width: 478, height: 478),
                               xRadius: 77, yRadius: 77)
        chip.lineWidth = 25
        NSColor(srgbRed: 0.09, green: 0.16, blue: 0.17, alpha: 1).setFill()
        chip.fill()
        chip.stroke()

        let handle = NSBezierPath()
        handle.lineCapStyle = .round
        handle.lineWidth = 66
        handle.move(to: NSPoint(x: 405, y: 379))
        handle.line(to: NSPoint(x: 584, y: 583))
        NSColor(srgbRed: 0.66, green: 0.86, blue: 0.60, alpha: 1).setStroke()
        handle.stroke()
        let head = NSBezierPath()
        head.move(to: NSPoint(x: 411, y: 661))
        head.curve(to: NSPoint(x: 683, y: 498), controlPoint1: NSPoint(x: 545, y: 684),
                   controlPoint2: NSPoint(x: 673, y: 611))
        head.curve(to: NSPoint(x: 565, y: 571), controlPoint1: NSPoint(x: 653, y: 530),
                   controlPoint2: NSPoint(x: 608, y: 557))
        head.curve(to: NSPoint(x: 411, y: 661), controlPoint1: NSPoint(x: 565, y: 613),
                   controlPoint2: NSPoint(x: 481, y: 641))
        head.close()
        NSColor(srgbRed: 0.79, green: 0.98, blue: 0.56, alpha: 1).setFill()
        head.fill()

        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])!
    }
}
