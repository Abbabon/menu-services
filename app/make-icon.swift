// Renders a module-grid SF Symbol onto a rounded square; usage: swift make-icon.swift <out.iconset>
import AppKit
let out = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
func png(_ px: Int, _ name: String) throws {
    let s = CGFloat(px)
    let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { r in
        let tile = r.insetBy(dx: s * 0.06, dy: s * 0.06)
        let path = NSBezierPath(roundedRect: tile, xRadius: s * 0.22, yRadius: s * 0.22)
        NSGradient(colors: [NSColor(red: 0.10, green: 0.62, blue: 0.62, alpha: 1), NSColor(red: 0.10, green: 0.35, blue: 0.75, alpha: 1)])!.draw(in: path, angle: -90)
        let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.5, weight: .semibold).applying(.init(paletteColors: [.white]))
        let sym = NSImage(systemSymbolName: "square.grid.2x2.fill", accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
        let z = sym.size
        sym.draw(in: NSRect(x: (s - z.width) / 2, y: (s - z.height) / 2, width: z.width, height: z.height))
        return true
    }
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
}
for p in [16, 32, 128, 256, 512] { try png(p, "icon_\(p)x\(p)"); try png(p * 2, "icon_\(p)x\(p)@2x") }
