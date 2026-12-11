// Renders an SVG to all iconset PNG sizes in one invocation.
// Usage: swift render-icon.swift <in.svg> <out.iconset>
import AppKit

let args = CommandLine.arguments
guard args.count == 3, let img = NSImage(contentsOf: URL(fileURLWithPath: args[1])) else {
    fputs("usage: render-icon <in.svg> <out.iconset>\n", stderr)
    exit(1)
}

let dir = URL(fileURLWithPath: args[2])
for size in [16, 32, 128, 256, 512] {
    for (suffix, px) in [("", size), ("@2x", size * 2)] {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        let out = dir.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try rep.representation(using: .png, properties: [:])!.write(to: out)
    }
}
