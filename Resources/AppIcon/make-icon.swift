// Draws the Apollo Mixer icon: a dark macOS tile with three faders and a meter arc.
// Original artwork, with no Universal Audio logos.
// To redraw: swift Resources/AppIcon/make-icon.swift  (writes AppIcon-1024.png next to the script)
// scripts/bundle.sh turns the PNG into AppIcon.icns.
import AppKit

let size: CGFloat = 1024
let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("AppIcon-1024.png")

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

// The tile on the macOS icon grid: 824×824 on a 1024 canvas, corner radius ~185.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

// Shadow under the tile.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.45))
ctx.addPath(tilePath)
ctx.setFillColor(rgb(0x15171C))
ctx.fillPath()
ctx.restoreGState()

// Tile background: a graphite gradient.
ctx.saveGState()
ctx.addPath(tilePath)
ctx.clip()
let background = CGGradient(colorsSpace: space, colors: [rgb(0x2B2F38), rgb(0x121419)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

// Meter arc at the top: from green to amber.
let arcCenter = CGPoint(x: 512, y: 360)
let arcRadius: CGFloat = 430
ctx.setLineWidth(34)
ctx.setLineCap(.round)
let arcStart = CGFloat.pi * 0.80, arcEnd = CGFloat.pi * 0.20
func arc(from t0: CGFloat, to t1: CGFloat, _ color: CGColor, cap: CGLineCap) {
    ctx.setStrokeColor(color)
    ctx.setLineCap(cap)
    ctx.addArc(center: arcCenter, radius: arcRadius, startAngle: arcStart + (arcEnd - arcStart) * t0,
               endAngle: arcStart + (arcEnd - arcStart) * t1, clockwise: true)
    ctx.strokePath()
}
arc(from: 0, to: 1, rgb(0x3A3F4A), cap: .round)      // scale
arc(from: 0.62, to: 0.72, rgb(0xF5B942), cap: .butt) // hot zone
arc(from: 0, to: 0.62, rgb(0x3DDC84), cap: .round)   // level

// Three faders: the slot and the knob at different heights.
let columns: [CGFloat] = [332, 512, 692]
let knobY: [CGFloat] = [520, 640, 430]
let slotBottom: CGFloat = 200, slotTop: CGFloat = 720
for (x, y) in zip(columns, knobY) {
    // Slot.
    let slot = CGRect(x: x - 14, y: slotBottom, width: 28, height: slotTop - slotBottom)
    ctx.addPath(CGPath(roundedRect: slot, cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setFillColor(rgb(0x07080A))
    ctx.fillPath()
    // Level highlight below the knob.
    let level = CGRect(x: x - 6, y: slotBottom + 8, width: 12, height: y - slotBottom - 8)
    ctx.addPath(CGPath(roundedRect: level, cornerWidth: 6, cornerHeight: 6, transform: nil))
    ctx.setFillColor(rgb(0x3DDC84, 0.85))
    ctx.fillPath()
    // Knob.
    let knob = CGRect(x: x - 72, y: y - 40, width: 144, height: 80)
    let knobPath = CGPath(roundedRect: knob, cornerWidth: 20, cornerHeight: 20, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 16, color: rgb(0x000000, 0.6))
    ctx.addPath(knobPath)
    ctx.setFillColor(rgb(0xD9DDE4))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(knobPath)
    ctx.clip()
    let knobShade = CGGradient(colorsSpace: space, colors: [rgb(0xF4F6F9), rgb(0xA9AFBA)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(knobShade, start: CGPoint(x: x, y: y + 40), end: CGPoint(x: x, y: y - 40), options: [])
    ctx.restoreGState()
    // Mark on the knob.
    ctx.setFillColor(rgb(0x1B1E24))
    ctx.fill(CGRect(x: x - 52, y: y - 4, width: 104, height: 8))
}

// Highlight along the top edge of the tile.
ctx.addPath(tilePath)
ctx.setStrokeColor(rgb(0xFFFFFF, 0.08))
ctx.setLineWidth(4)
ctx.strokePath()
ctx.restoreGState()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: out)
print(out.path)
