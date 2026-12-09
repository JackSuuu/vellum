import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func color(_ hex: Int, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}
let tile = CGRect(x: 104, y: 104, width: 816, height: 816)
let outline = CGPath(roundedRect: tile, cornerWidth: 192, cornerHeight: 192, transform: nil)
ctx.saveGState(); ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 32, color: color(0x1B1437, 0.35))
ctx.addPath(outline); ctx.setFillColor(color(0x40325E)); ctx.fillPath(); ctx.restoreGState()
ctx.saveGState(); ctx.addPath(outline); ctx.clip()
let gradient = CGGradient(colorsSpace: space, colors: [color(0x211C44), color(0x493768), color(0x746BC4)] as CFArray, locations: [0, 0.53, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 245, y: 150), end: CGPoint(x: 770, y: 900), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.restoreGState()
ctx.addPath(outline); ctx.setStrokeColor(color(0xE1D9FF, 0.36)); ctx.setLineWidth(3); ctx.strokePath()

// Two flowing strokes suggest a V and refraction, without depicting a notebook or pen.
let echo = CGMutablePath()
echo.move(to: CGPoint(x: 290, y: 610)); echo.addCurve(to: CGPoint(x: 543, y: 354), control1: CGPoint(x: 409, y: 612), control2: CGPoint(x: 436, y: 351))
echo.addCurve(to: CGPoint(x: 724, y: 569), control1: CGPoint(x: 620, y: 354), control2: CGPoint(x: 667, y: 484))
ctx.addPath(echo); ctx.setLineCap(.round); ctx.setLineWidth(32); ctx.setStrokeColor(color(0xB09CEF, 0.54)); ctx.strokePath()
let face = CGMutablePath()
face.move(to: CGPoint(x: 276, y: 684)); face.addCurve(to: CGPoint(x: 516, y: 376), control1: CGPoint(x: 383, y: 684), control2: CGPoint(x: 411, y: 376))
face.addCurve(to: CGPoint(x: 753, y: 681), control1: CGPoint(x: 607, y: 376), control2: CGPoint(x: 643, y: 681))
ctx.addPath(face); ctx.setLineWidth(58); ctx.setStrokeColor(color(0xEEE9FF)); ctx.strokePath()
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
if !CGImageDestinationFinalize(dst) { exit(1) }
