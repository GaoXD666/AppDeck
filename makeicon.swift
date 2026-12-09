import AppKit

func makeIcon(pixel: Int) -> Data? {
    let s = CGFloat(pixel)
    let image = NSImage(size: NSSize(width: s, height: s))
    image.lockFocus()

    let bgRect = NSRect(origin: .zero, size: NSSize(width: s, height: s)).insetBy(dx: s * 0.06, dy: s * 0.06)
    let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: s * 0.22, yRadius: s * 0.22)
    NSColor(calibratedRed: 0.05, green: 0.48, blue: 0.91, alpha: 1.0).setFill()
    bgPath.fill()

    let inset = s * 0.185
    let gap = s * 0.042
    let cell = (bgRect.width - inset * 2 - gap * 2) / 3

    for row in 0..<3 {
        for col in 0..<3 {
            let x = bgRect.minX + inset + CGFloat(col) * (cell + gap)
            let y = bgRect.maxY - inset - cell - CGFloat(row) * (cell + gap)
            let r = NSRect(x: x, y: y, width: cell, height: cell)
            let p = NSBezierPath(roundedRect: r, xRadius: cell * 0.25, yRadius: cell * 0.25)
            NSColor.white.withAlphaComponent(0.94).setFill()
            p.fill()
        }
    }

    image.unlockFocus()

    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return nil }
    return png
}

let base = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let fm = FileManager.default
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

let iconset = (base as NSString).appendingPathComponent("AppDeck.iconset")
try? fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)

for (name, px) in specs {
    if let data = makeIcon(pixel: px) {
        let path = (iconset as NSString).appendingPathComponent(name)
        try? data.write(to: URL(fileURLWithPath: path))
    }
}
print("iconset ready at \(iconset)")
