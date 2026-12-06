// Bucketeer icon rasterizer. Usage:
//   render compose <out.png> <pixels> <layer> [<layer> ...]
//       layer = path.svg[@blur,dy,alpha[,rrggbb]]   (shadow in 1024-canvas units, drawn with CoreGraphics)
//   render sheet <out.png> <width> <height> <item> [<item> ...]
//       item = rect:x,y,w,h,rrggbb | img:path,x,y,size | text:x,y,pt,rrggbb,string
// SVG is rasterized by AppKit (CoreSVG). CoreSVG ignores SVG <filter>, so shadows are added here.
import AppKit

func color(_ hex: String, _ a: CGFloat = 1) -> NSColor {
    let v = UInt32(hex, radix: 16) ?? 0
    return NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: a)
}
func bitmap(_ w: Int, _ h: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let srgb = rep.retagging(with: .sRGB)!
    srgb.size = NSSize(width: w, height: h)
    return srgb
}
func save(_ rep: NSBitmapImageRep, _ path: String) {
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
func load(_ path: String) -> NSImage {
    guard let i = NSImage(contentsOf: URL(fileURLWithPath: path)) else { fatalError("cannot load \(path)") }
    return i
}

let a = CommandLine.arguments
guard a.count >= 5 else { fatalError("usage: see header") }
switch a[1] {
case "compose":
    let n = Int(a[3])!
    let rep = bitmap(n, n)
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    let k = CGFloat(n) / 1024
    for spec in a[4...] {
        let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
        let img = load(parts[0])
        ctx.cgContext.saveGState()
        if parts.count == 2 {
            let s = parts[1].split(separator: ",").map(String.init)
            let c = color(s.count > 3 ? s[3] : "000000", CGFloat(Double(s[2])!))
            ctx.cgContext.setShadow(offset: CGSize(width: 0, height: -CGFloat(Double(s[1])!) * k), blur: CGFloat(Double(s[0])!) * k, color: c.cgColor)
        }
        ctx.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
        img.draw(in: NSRect(x: 0, y: 0, width: n, height: n), from: .zero, operation: .sourceOver, fraction: 1)
        ctx.cgContext.endTransparencyLayer()
        ctx.cgContext.restoreGState()
    }
    NSGraphicsContext.current = nil
    save(rep, a[2])
case "sheet":
    let w = Int(a[3])!, h = Int(a[4])!
    let rep = bitmap(w, h)
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    func flipY(_ y: CGFloat, _ hh: CGFloat) -> CGFloat { CGFloat(h) - y - hh }
    for item in a[5...] {
        let kv = item.split(separator: ":", maxSplits: 1).map(String.init)
        switch kv[0] {
        case "rect":
            let s = kv[1].split(separator: ",").map(String.init)
            let (x, y, ww, hh) = (CGFloat(Double(s[0])!), CGFloat(Double(s[1])!), CGFloat(Double(s[2])!), CGFloat(Double(s[3])!))
            color(s[4]).setFill()
            NSRect(x: x, y: flipY(y, hh), width: ww, height: hh).fill()
        case "img":
            let s = kv[1].split(separator: ",").map(String.init)
            let (x, y, sz) = (CGFloat(Double(s[1])!), CGFloat(Double(s[2])!), CGFloat(Double(s[3])!))
            let img = load(s[0])
            // nearest-neighbour when the drawn size is a whole multiple of the bitmap (1:1 or pixel zoom)
            let pw = img.representations.first?.pixelsWide ?? 0
            ctx.imageInterpolation = (pw > 0 && Int(sz) % pw == 0) ? .none : .high
            img.draw(in: NSRect(x: x, y: flipY(y, sz), width: sz, height: sz), from: .zero, operation: .sourceOver, fraction: 1)
        case "text":
            let s = kv[1].split(separator: ",", maxSplits: 4).map(String.init)
            let (x, y, pt) = (CGFloat(Double(s[0])!), CGFloat(Double(s[1])!), CGFloat(Double(s[2])!))
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: pt, weight: .medium), .foregroundColor: color(s[3])]
            let str = NSAttributedString(string: s[4], attributes: attrs)
            str.draw(at: NSPoint(x: x, y: flipY(y, str.size().height)))
        default: fatalError("unknown item \(item)")
        }
    }
    NSGraphicsContext.current = nil
    save(rep, a[2])
default: fatalError("unknown command")
}
