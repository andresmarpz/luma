import AppKit

let path = ".build/Luma.iconset"
try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
for size in [16,32,128,256,512] {
    for factor in 1...2 {
        let n = size*factor
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n,
                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let scale = CGFloat(n)/1024
        NSGraphicsContext.current!.cgContext.scaleBy(x: scale, y: scale)
        let base = NSBezierPath(roundedRect: NSRect(x: 74,y: 74,width: 876,height: 876), xRadius: 201,yRadius: 201)
        NSGradient(starting: .init(white: 0.22, alpha: 1), ending: .init(white: 0.045,alpha: 1))!.draw(in: base, angle: -75)
        for i in 0..<6 {
            let blade = NSBezierPath()
            blade.move(to: NSPoint(x: 650,y: 512))
            blade.line(to: NSPoint(x: 781,y: 282))
            blade.appendArc(withCenter: NSPoint(x: 512,y: 512), radius: 354, startAngle: -40, endAngle: 17)
            blade.close()
            var t = AffineTransform()
            t.translate(x: 512,y: 512)
            t.rotate(byDegrees: CGFloat(60*i))
            t.translate(x: -512,y: -512)
            blade.transform(using: t)
            NSColor(calibratedHue: 0.43, saturation: 0.40, brightness: 0.98-CGFloat(i)*0.083, alpha: 1).setFill()
            blade.fill()
        }
        NSGraphicsContext.current = nil
        let suffix = factor == 1 ? "" : "@2x"
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath:"\(path)/icon_\(size)x\(size)\(suffix).png"))
    }
}