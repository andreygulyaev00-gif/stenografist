import AppKit

// Match the printed, three-ink poster. The tilted microphone remains legible at 16 pt.
let icon = NSImage(size: .init(width:1024, height:1024))
icon.lockFocus()
let red = NSColor(srgbRed:0.91, green:0.224, blue:0.088, alpha:1)
let ink = NSColor(srgbRed:0.125, green:0.116, blue:0.106, alpha:1)
let ivory = NSColor(srgbRed:1, green:0.912, blue:0.757, alpha:1)
func fill(_ color:NSColor, _ x:CGFloat, _ y:CGFloat, _ w:CGFloat, _ h:CGFloat, _ r:CGFloat) {
    color.setFill()
    NSBezierPath(roundedRect:NSRect(x:x,y:y,width:w,height:h),xRadius:r,yRadius:r).fill()
}
fill(red, 100,100,824,824,180)
NSBezierPath(roundedRect:NSRect(x:100,y:100,width:824,height:824),xRadius:180,yRadius:180).addClip()
let t = NSAffineTransform()
t.translateX(by:512, yBy:530)
t.rotate(byDegrees: 20)
t.concat()
fill(ink, -45,-650,90,440,0)
fill(ink, -268,-285,536,378,172)
fill(red, -211,-228,422,426,110)
fill(ivory,-174,-182,348,505,159)
for y in stride(from: -70, through: 230, by: 60) {
    let len = CGFloat(y == 230 ? 208 : 264)
    fill(ink,-len/2,CGFloat(y),len,34,17)
}
icon.unlockFocus()
let path = URL(fileURLWithPath:CommandLine.arguments[1])
let set = path.appendingPathComponent("Mic.iconset")
try FileManager.default.createDirectory(at:set, withIntermediateDirectories:true)
for size in [16,32,128,256,512] {
    for scale in [1,2] {
        let n=size*scale
        let image = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:n,pixelsHigh:n,bitsPerSample:8,
                                      samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,
                                      bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:image)
        NSGraphicsContext.current?.imageInterpolation = .high
        icon.draw(in:NSRect(x:0,y:0,width:n,height:n))
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale==1 ? "" : "@2x"
        try image.representation(using:.png,properties:[:])!.write(to:set.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
// An ICNS file uses 4-byte type + big endian length for each PNG representation.
private func element(_ type: String, _ payload: Data) -> Data {
    var length = UInt32(payload.count + 8).bigEndian
    var entry = Data(type.utf8)
    withUnsafeBytes(of: &length) { entry.append(contentsOf: $0) }
    entry.append(payload)
    return entry
}

private var representations = Data()
private let sizes = [
    ("icp4", 16), ("icp5", 32), ("icp6", 64),
    ("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024),
    ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512)
]
for (type, size) in sizes {
    let name = size == 1024 ? "icon_512x512@2x" : size == 64 ? "icon_32x32@2x" : "icon_\(size)x\(size)"
    let png = try Data(contentsOf: set.appendingPathComponent(name + ".png"))
    representations.append(element(type, png))
}
let file = path.appendingPathComponent("Stenografist.icns")
try element("icns", representations).write(to: file, options: .atomic)
guard let image = NSImage(contentsOf: file), image.isValid else { fatalError("Недопустимый формат ICNS") }
