// Generates the app's original waveform glyph at all macOS icon scales.
import AppKit
let dir = URL(fileURLWithPath:CommandLine.arguments[1])
try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
for n in [16,32,128,256,512] {
    for scale in [1,2] {
        let pixels = n*scale
        let rep = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:pixels,pixelsHigh:pixels,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:rep)
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x:CGFloat(pixels)/1024,y:CGFloat(pixels)/1024)
        let bg = NSBezierPath(roundedRect:NSRect(x:88,y:88,width:848,height:848),xRadius:195,yRadius:195)
        NSGradient(starting:NSColor(srgbRed:0.12,green:0.53,blue:0.44,alpha:1),ending:NSColor(srgbRed:0.02,green:0.20,blue:0.18,alpha:1))!.draw(in:bg,angle:-85)
        NSColor.white.withAlphaComponent(0.24).setStroke()
        bg.lineWidth = 5; bg.stroke()
        for (i,h) in [144,332,530,262,405].enumerated() {
            (i == 4 ? NSColor(srgbRed:0.83,green:0.96,blue:0.53,alpha:1) : NSColor(srgbRed:0.96,green:1,blue:0.98,alpha:1)).setFill()
            NSBezierPath(roundedRect:NSRect(x:226+i*121,y:512-h/2,width:88,height:h),xRadius:44,yRadius:44).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let file = "icon_\(n)x\(n)" + (scale==2 ? "@2x" : "") + ".png"
        try rep.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent(file))
    }
}
