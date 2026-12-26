#!/usr/bin/env swift
import AppKit

func color(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
    NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha).cgColor
}

func render(_ size: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    func gradient(_ colors: [CGColor]) -> CGGradient {
        CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    }
    func fill(_ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        ctx.drawLinearGradient(gradient(colors), start: from, end: to,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }
    func shadow(_ shape: CGPath, _ opacity: CGFloat, _ offset: CGFloat, _ blur: CGFloat) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -offset * CGFloat(size) / 1024), blur: blur * CGFloat(size) / 1024,
                      color: color(0x001425, opacity))
        ctx.setFillColor(color(0x05213F))
        ctx.addPath(shape)
        ctx.fillPath()
        ctx.restoreGState()
    }
    let bounds = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tile = CGPath(roundedRect: bounds, cornerWidth: 187, cornerHeight: 187, transform: nil)
    shadow(tile, 0.33, 13, 25)
    fill(tile, [color(0x047C91), color(0x073965), color(0x061937)],
         from: CGPoint(x: 260, y: 924), to: CGPoint(x: 760, y: 100))
    ctx.addPath(tile)
    ctx.clip()
    let glow = CGPoint(x: 790, y: 200)
    ctx.drawRadialGradient(gradient([color(0x008FB0, 0.74), color(0x046EBA, 0)]),
                           startCenter: glow, startRadius: 0, endCenter: glow, endRadius: 510, options: [])
    ctx.setLineWidth(6)
    ctx.setStrokeColor(color(0xADF9FF, 0.25))
    ctx.addPath(tile)
    ctx.strokePath()

    let center = CGPoint(x: 458, y: 564)
    func circle(_ r: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2*r, height: 2*r), transform: nil)
    }
    let stem = CGMutablePath()
    stem.move(to: CGPoint(x: 624, y: 398))
    stem.addLine(to: CGPoint(x: 760, y: 262))
    let handle = stem.copy(strokingWithWidth: 91, lineCap: .round, lineJoin: .round, miterLimit: 1)
    shadow(handle, 0.53, 15, 19)
    fill(handle, [color(0x62CCDF), color(0xE5FFFF), color(0xFFFFFF)],
         from: CGPoint(x: 651, y: 302), to: CGPoint(x: 728, y: 379))
    let lens = circle(258)
    shadow(lens, 0.56, 18, 25)
    fill(lens, [color(0xFFFFFF), color(0xE7FFFF), color(0x89DAEB)],
         from: CGPoint(x: 345, y: 802), to: CGPoint(x: 600, y: 330))
    fill(circle(210), [color(0x032344), color(0x075F75)],
         from: CGPoint(x: 340, y: 766), to: CGPoint(x: 556, y: 390))

    func arc(_ start: CGFloat, _ end: CGFloat, _ colors: [CGColor]) {
        let path = CGMutablePath()
        path.addArc(center: center, radius: 134, startAngle: start * .pi / 180,
                    endAngle: end * .pi / 180, clockwise: false)
        let segment = path.copy(strokingWithWidth: 79, lineCap: .butt, lineJoin: .round, miterLimit: 1)
        fill(segment, colors, from: CGPoint(x: 360, y: 720), to: CGPoint(x: 552, y: 404))
    }
    arc(96, 311, [color(0xA8FFE5), color(0x31F3CB), color(0x00CEBD)])
    arc(-37, 19, [color(0x34C8FF), color(0x3D95FF)])
    arc(31, 84, [color(0x65E7FF), color(0x19C7EF)])
    ctx.setFillColor(color(0xDBFFFF))
    ctx.addPath(circle(26))
    ctx.fillPath()
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift create-icon.swift <output.icns>\n", stderr)
    exit(2)
}
let output = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
func chunk(_ type: String, _ data: Data) -> Data {
    let length = UInt32(data.count + 8).bigEndian
    return Data(type.utf8) + withUnsafeBytes(of: length) { Data($0) } + data
}
var images = Data()
for (size, regular, retina) in [(16, "icp4", "ic11"), (32, "icp5", "ic12"), (128, "ic07", "ic13"),
                                (256, "ic08", "ic14"), (512, "ic09", "ic10")] {
    images.append(chunk(regular, render(size)))
    images.append(chunk(retina, render(size * 2)))
}
try chunk("icns", images).write(to: output, options: .atomic)
