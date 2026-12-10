import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output_png_path>\n", stderr)
    exit(1)
}

let outputPath = CommandLine.arguments[1]
let size = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    exit(1)
}

let rect = CGRect(x: 0, y: 0, width: size, height: size)
let pad: CGFloat = 92
let cardRect = rect.insetBy(dx: pad, dy: pad)
let cornerRadius: CGFloat = 190

// Rounded squircle clipping
let bgPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
ctx.saveGState()
ctx.addPath(bgPath)
ctx.clip()

// Deep CleanMyMac-inspired cosmic gradient background
let bgColors = [
    CGColor(red: 0.14, green: 0.12, blue: 0.28, alpha: 1.0),
    CGColor(red: 0.08, green: 0.10, blue: 0.20, alpha: 1.0),
    CGColor(red: 0.05, green: 0.06, blue: 0.12, alpha: 1.0)
] as CFArray
if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: cardRect.minX, y: cardRect.maxY),
        end: CGPoint(x: cardRect.maxX, y: cardRect.minY),
        options: []
    )
}

// Subtle magenta/cyan ambient glows
let pinkGlow = [
    CGColor(red: 1.0, green: 0.30, blue: 0.58, alpha: 0.35),
    CGColor(red: 1.0, green: 0.30, blue: 0.58, alpha: 0.0)
] as CFArray
if let g1 = CGGradient(colorsSpace: colorSpace, colors: pinkGlow, locations: [0, 1]) {
    ctx.drawRadialGradient(g1, startCenter: CGPoint(x: 310, y: 740), startRadius: 0, endCenter: CGPoint(x: 310, y: 740), endRadius: 420, options: [.drawsBeforeStartLocation])
}

let cyanGlow = [
    CGColor(red: 0.16, green: 0.84, blue: 0.96, alpha: 0.32),
    CGColor(red: 0.16, green: 0.84, blue: 0.96, alpha: 0.0)
] as CFArray
if let g2 = CGGradient(colorsSpace: colorSpace, colors: cyanGlow, locations: [0, 1]) {
    ctx.drawRadialGradient(g2, startCenter: CGPoint(x: 730, y: 290), startRadius: 0, endCenter: CGPoint(x: 730, y: 290), endRadius: 420, options: [.drawsBeforeStartLocation])
}

// Outer subtle track ring
let center = CGPoint(x: 512, y: 512)
let radius: CGFloat = 258
ctx.setLineWidth(54)
ctx.setLineCap(.round)
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.10))
ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.strokePath()

// Luminous gradient arc (3/4 ring)
let arcPath = CGMutablePath()
arcPath.addArc(center: center, radius: radius, startAngle: .pi * 1.25, endAngle: -.pi * 0.20, clockwise: true)
ctx.saveGState()
ctx.addPath(arcPath.copy(strokingWithWidth: 54, lineCap: .round, lineJoin: .round, miterLimit: 10))
ctx.clip()
let ringColors = [
    CGColor(red: 1.0, green: 0.30, blue: 0.56, alpha: 1.0),
    CGColor(red: 0.56, green: 0.38, blue: 1.0, alpha: 1.0),
    CGColor(red: 0.16, green: 0.85, blue: 0.92, alpha: 1.0)
] as CFArray
if let ringGrad = CGGradient(colorsSpace: colorSpace, colors: ringColors, locations: [0.0, 0.5, 1.0]) {
    ctx.drawLinearGradient(
        ringGrad,
        start: CGPoint(x: 240, y: 760),
        end: CGPoint(x: 780, y: 260),
        options: []
    )
}
ctx.restoreGState()

// Crisp center ECG pulse line
let pulse = CGMutablePath()
pulse.move(to: CGPoint(x: 325, y: 512))
pulse.addLine(to: CGPoint(x: 410, y: 512))
pulse.addLine(to: CGPoint(x: 452, y: 632))
pulse.addLine(to: CGPoint(x: 525, y: 374))
pulse.addLine(to: CGPoint(x: 582, y: 556))
pulse.addLine(to: CGPoint(x: 622, y: 512))
pulse.addLine(to: CGPoint(x: 700, y: 512))

ctx.setShadow(offset: .zero, blur: 24, color: CGColor(red: 0.36, green: 0.88, blue: 1.0, alpha: 0.75))
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
ctx.setLineWidth(38)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.addPath(pulse)
ctx.strokePath()

ctx.restoreGState()

// Crisp glass rim border
ctx.setShadow(offset: .zero, blur: 0, color: nil)
ctx.addPath(bgPath)
ctx.setLineWidth(6)
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
ctx.strokePath()

guard let cgImage = ctx.makeImage() else { exit(1) }
let rep = NSBitmapImageRep(cgImage: cgImage)
guard let pngData = rep.representation(using: .png, properties: [:]) else { exit(1) }
try pngData.write(to: URL(fileURLWithPath: outputPath))
print("Generated icon PNG at \(outputPath)")
