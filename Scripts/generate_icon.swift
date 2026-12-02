import AppKit
import Foundation

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: generate_icon.swift <source_image_path> <output_iconset_dir>\n", stderr)
    exit(1)
}

let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[2])

guard let sourceImage = NSImage(contentsOf: sourceURL) else {
    fputs("Failed to load source image: \(sourceURL.path)\n", stderr)
    exit(1)
}

try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

func renderMacIcon(pixelSize: Int, from image: NSImage) -> Data? {
    let size = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)
    ctx?.imageInterpolation = .high
    NSGraphicsContext.current = ctx

    // Apple macOS icon grid: 824x824 artboard centered inside 1024x1024 (~9.76% inset)
    let inset = size * 0.0976
    let iconRect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let cornerRadius = iconRect.width * 0.2237
    let squirclePath = NSBezierPath(roundedRect: iconRect, xRadius: cornerRadius, yRadius: cornerRadius)

    // Soft macOS Dock/Finder drop shadow
    if pixelSize >= 32 {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        shadow.shadowOffset = NSSize(width: 0, height: -size * 0.014)
        shadow.shadowBlurRadius = size * 0.028
        shadow.set()
        NSColor.black.setFill()
        squirclePath.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    // Clip to squircle and draw artwork
    NSGraphicsContext.saveGraphicsState()
    squirclePath.addClip()
    image.draw(
        in: iconRect,
        from: NSRect(origin: .zero, size: image.size),
        operation: .sourceOver,
        fraction: 1.0
    )

    // Subtle glass rim highlight around the squircle perimeter
    let rimPath = NSBezierPath(
        roundedRect: iconRect.insetBy(dx: max(0.5, size * 0.002), dy: max(0.5, size * 0.002)),
        xRadius: cornerRadius,
        yRadius: cornerRadius
    )
    NSColor.white.withAlphaComponent(0.24).setStroke()
    rimPath.lineWidth = max(1.0, size * 0.004)
    rimPath.stroke()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in specs {
    guard let png = renderMacIcon(pixelSize: px, from: sourceImage) else {
        fputs("Failed to render \(filename)\n", stderr)
        exit(1)
    }
    try png.write(to: iconsetURL.appendingPathComponent(filename))
}
