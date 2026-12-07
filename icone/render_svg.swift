// Draws an SVG into a square PNG (used by build.zsh for the app icon).
// Usage: swift render_svg.swift <in.svg> <out.png> <size in px>
// macOS reads SVG natively from macOS 14 on.
import AppKit

let args = CommandLine.arguments
guard args.count == 4, let n = Int(args[3]),
      let img = NSImage(contentsOf: URL(fileURLWithPath: args[1])) else {
    print("usage: swift render_svg.swift <in.svg> <out.png> <size>"); exit(1)
}
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n,
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current!.imageInterpolation = .high
img.draw(in: NSRect(x: 0, y: 0, width: n, height: n))
NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
