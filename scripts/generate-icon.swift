#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Deterministic macOS squircle icon generator for check-yo-self.
// Renders a 1024x1024 master canvas (obsidian-slate glass squircle with
// luminous emerald/amber posture reticle and minimalist seated posture silhouette),
// exports all required iconset sizes, and compiles packaging/AppIcon.icns via iconutil.

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let outputURL: URL = {
    if CommandLine.arguments.count > 1 {
        return URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    }
    return repoRoot.appendingPathComponent("packaging/AppIcon.icns")
}()

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    return CGColor(colorSpace: cs, components: [r / 255.0, g / 255.0, b / 255.0, a])!
}

func makeSquirclePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    // Smooth superellipse-style continuous rounded rectangle matching macOS icon geometry.
    let minX = rect.minX, maxX = rect.maxX
    let minY = rect.minY, maxY = rect.maxY
    let r = min(radius, min(rect.width, rect.height) * 0.5)
    let k: CGFloat = r * 0.62 // tighter shoulder tension than circular arcs
    let c: CGFloat = r * 0.14

    let p = CGMutablePath()
    p.move(to: CGPoint(x: minX + r, y: minY))
    p.addLine(to: CGPoint(x: maxX - r, y: minY))
    p.addCurve(
        to: CGPoint(x: maxX, y: minY + r),
        control1: CGPoint(x: maxX - k + c, y: minY),
        control2: CGPoint(x: maxX, y: minY + k - c)
    )
    p.addLine(to: CGPoint(x: maxX, y: maxY - r))
    p.addCurve(
        to: CGPoint(x: maxX - r, y: maxY),
        control1: CGPoint(x: maxX, y: maxY - k + c),
        control2: CGPoint(x: maxX - k + c, y: maxY)
    )
    p.addLine(to: CGPoint(x: minX + r, y: maxY))
    p.addCurve(
        to: CGPoint(x: minX, y: maxY - r),
        control1: CGPoint(x: minX + k - c, y: maxY),
        control2: CGPoint(x: minX, y: maxY - k + c)
    )
    p.addLine(to: CGPoint(x: minX, y: minY + r))
    p.addCurve(
        to: CGPoint(x: minX + r, y: minY),
        control1: CGPoint(x: minX, y: minY + k - c),
        control2: CGPoint(x: minX + k - c, y: minY)
    )
    p.closeSubpath()
    return p
}

func drawMasterIcon(size: Int) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    let s = CGFloat(size)
    let scale = s / 1024.0
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    let plateRect = CGRect(x: 100 * scale, y: 100 * scale, width: 824 * scale, height: 824 * scale)
    let squircle = makeSquirclePath(in: plateRect, radius: 196 * scale)
    let center = CGPoint(x: s * 0.5, y: s * 0.5)

    // 1. Soft grounded drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -20 * scale), blur: 40 * scale, color: srgb(0, 0, 0, 0.45))
    ctx.addPath(squircle)
    ctx.setFillColor(srgb(12, 16, 22, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Obsidian-slate gradient plate
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [srgb(29, 36, 48), srgb(16, 21, 29), srgb(10, 13, 19)] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: plateRect.midX, y: plateRect.maxY),
        end: CGPoint(x: plateRect.midX, y: plateRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Subtle cool upper glow for anodized glass depth
    let topGlow = CGGradient(
        colorsSpace: cs,
        colors: [srgb(74, 96, 128, 0.24), srgb(30, 41, 59, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        topGlow,
        startCenter: CGPoint(x: plateRect.midX - 60 * scale, y: plateRect.maxY - 120 * scale),
        startRadius: 0,
        endCenter: CGPoint(x: plateRect.midX - 20 * scale, y: plateRect.maxY - 180 * scale),
        endRadius: 560 * scale,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Subtle ambient emerald/amber warmth behind reticle
    let emeraldWash = CGGradient(
        colorsSpace: cs,
        colors: [srgb(16, 185, 129, 0.14), srgb(16, 185, 129, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        emeraldWash,
        startCenter: CGPoint(x: center.x + 85 * scale, y: center.y + 85 * scale),
        startRadius: 0,
        endCenter: CGPoint(x: center.x + 85 * scale, y: center.y + 85 * scale),
        endRadius: 340 * scale,
        options: []
    )

    let amberWash = CGGradient(
        colorsSpace: cs,
        colors: [srgb(245, 158, 11, 0.13), srgb(245, 158, 11, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        amberWash,
        startCenter: CGPoint(x: center.x - 105 * scale, y: center.y - 100 * scale),
        startRadius: 0,
        endCenter: CGPoint(x: center.x - 105 * scale, y: center.y - 100 * scale),
        endRadius: 300 * scale,
        options: []
    )

    // Faint concentric precision grid ring
    ctx.setStrokeColor(srgb(148, 163, 184, 0.14))
    ctx.setLineWidth(2.5 * scale)
    let innerRingR: CGFloat = 205 * scale
    ctx.strokeEllipse(in: CGRect(
        x: center.x - innerRingR,
        y: center.y - innerRingR,
        width: innerRingR * 2,
        height: innerRingR * 2
    ))

    // Delicate inner glass rim highlight
    let rimGrad = CGGradient(
        colorsSpace: cs,
        colors: [srgb(226, 232, 240, 0.22), srgb(148, 163, 184, 0.07), srgb(255, 255, 255, 0.02)] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    ctx.saveGState()
    let innerRect = plateRect.insetBy(dx: 2.0 * scale, dy: 2.0 * scale)
    ctx.addPath(makeSquirclePath(in: innerRect, radius: 194 * scale))
    ctx.setLineWidth(4.0 * scale)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: plateRect.midX, y: plateRect.maxY),
        end: CGPoint(x: plateRect.midX, y: plateRect.minY),
        options: []
    )
    ctx.restoreGState()

    // 3. Outer posture reticle (subtle slate track + ticks)
    let reticleR: CGFloat = 282 * scale
    ctx.setStrokeColor(srgb(148, 163, 184, 0.20))
    ctx.setLineWidth(18 * scale)
    ctx.setLineCap(.round)
    ctx.strokeEllipse(in: CGRect(
        x: center.x - reticleR,
        y: center.y - reticleR,
        width: reticleR * 2,
        height: reticleR * 2
    ))

    // Cardinal calibration ticks around outer reticle
    ctx.saveGState()
    ctx.setStrokeColor(srgb(226, 232, 240, 0.34))
    ctx.setLineWidth(5.5 * scale)
    ctx.setLineCap(.round)
    for deg in stride(from: 0, to: 360, by: 30) {
        let major = (deg % 90 == 0)
        let rad = CGFloat(deg) * .pi / 180.0
        let r0 = reticleR + (major ? 26 * scale : 24 * scale)
        let r1 = reticleR + (major ? 50 * scale : 36 * scale)
        ctx.move(to: CGPoint(x: center.x + cos(rad) * r0, y: center.y + sin(rad) * r0))
        ctx.addLine(to: CGPoint(x: center.x + cos(rad) * r1, y: center.y + sin(rad) * r1))
    }
    ctx.strokePath()
    ctx.restoreGState()

    // Helper for luminous stroked arc
    func drawGlowArc(startDeg: CGFloat, endDeg: CGFloat, clockwise: Bool, width: CGFloat, color: CGColor, glow: CGColor, glowBlur: CGFloat) {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: glowBlur, color: glow)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.addArc(
            center: center,
            radius: reticleR,
            startAngle: startDeg * .pi / 180.0,
            endAngle: endDeg * .pi / 180.0,
            clockwise: clockwise
        )
        ctx.strokePath()
        ctx.restoreGState()
    }

    // Luminous emerald arc (upright zone: upper-left to right)
    drawGlowArc(
        startDeg: 132,
        endDeg: -16,
        clockwise: true,
        width: 24 * scale,
        color: srgb(52, 211, 153, 0.96),
        glow: srgb(16, 185, 129, 0.65),
        glowBlur: 26 * scale
    )
    // Bright specular core line along emerald arc
    drawGlowArc(
        startDeg: 126,
        endDeg: -10,
        clockwise: true,
        width: 6 * scale,
        color: srgb(209, 250, 229, 0.72),
        glow: srgb(16, 185, 129, 0.0),
        glowBlur: 0
    )

    // Luminous amber proximity arc (caution zone: lower-left)
    drawGlowArc(
        startDeg: -42,
        endDeg: -148,
        clockwise: true,
        width: 24 * scale,
        color: srgb(251, 191, 36, 0.95),
        glow: srgb(245, 158, 11, 0.62),
        glowBlur: 24 * scale
    )
    drawGlowArc(
        startDeg: -48,
        endDeg: -142,
        clockwise: true,
        width: 6 * scale,
        color: srgb(254, 243, 199, 0.72),
        glow: srgb(245, 158, 11, 0.0),
        glowBlur: 0
    )

    // Crisp crown reticle marker dot (emerald)
    let crownPt = CGPoint(x: center.x, y: center.y + reticleR)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 16 * scale, color: srgb(52, 211, 153, 0.85))
    ctx.setFillColor(srgb(236, 253, 245, 0.98))
    ctx.fillEllipse(in: CGRect(x: crownPt.x - 10 * scale, y: crownPt.y - 10 * scale, width: 20 * scale, height: 20 * scale))
    ctx.restoreGState()

    // 4. Minimalist seated posture silhouette (warm ivory-white geometric form)
    // Vertical centerline alignment axis (faint dashed guide)
    ctx.saveGState()
    ctx.setStrokeColor(srgb(226, 232, 240, 0.22))
    ctx.setLineWidth(4 * scale)
    ctx.setLineDash(phase: 0, lengths: [12 * scale, 12 * scale])
    ctx.move(to: CGPoint(x: center.x, y: center.y + 186 * scale))
    ctx.addLine(to: CGPoint(x: center.x, y: center.y - 184 * scale))
    ctx.strokePath()
    ctx.restoreGState()

    // Balanced upright shoulder + torso arc silhouette
    let torso = CGMutablePath()
    torso.move(to: CGPoint(x: center.x - 134 * scale, y: center.y - 142 * scale))
    torso.addCurve(
        to: CGPoint(x: center.x, y: center.y - 2 * scale),
        control1: CGPoint(x: center.x - 130 * scale, y: center.y - 54 * scale),
        control2: CGPoint(x: center.x - 74 * scale, y: center.y - 2 * scale)
    )
    torso.addCurve(
        to: CGPoint(x: center.x + 134 * scale, y: center.y - 142 * scale),
        control1: CGPoint(x: center.x + 74 * scale, y: center.y - 2 * scale),
        control2: CGPoint(x: center.x + 130 * scale, y: center.y - 54 * scale)
    )
    torso.addCurve(
        to: CGPoint(x: center.x - 134 * scale, y: center.y - 142 * scale),
        control1: CGPoint(x: center.x + 74 * scale, y: center.y - 168 * scale),
        control2: CGPoint(x: center.x - 74 * scale, y: center.y - 168 * scale)
    )
    torso.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -4 * scale), blur: 18 * scale, color: srgb(0, 0, 0, 0.35))
    ctx.addPath(torso)
    ctx.clip()
    let bodyGrad = CGGradient(
        colorsSpace: cs,
        colors: [srgb(248, 250, 252, 0.98), srgb(203, 213, 225, 0.90)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        bodyGrad,
        start: CGPoint(x: center.x, y: center.y - 2 * scale),
        end: CGPoint(x: center.x, y: center.y - 168 * scale),
        options: []
    )
    ctx.restoreGState()

    // Subtle seated posture spine accent (emerald pill line centered inside torso)
    ctx.saveGState()
    ctx.setStrokeColor(srgb(16, 185, 129, 0.85))
    ctx.setLineWidth(12 * scale)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: center.x, y: center.y - 46 * scale))
    ctx.addLine(to: CGPoint(x: center.x, y: center.y - 122 * scale))
    ctx.strokePath()
    ctx.restoreGState()

    // Minimalist upright head sphere
    let headR: CGFloat = 68 * scale
    let headCenter = CGPoint(x: center.x, y: center.y + 92 * scale)
    let headRect = CGRect(
        x: headCenter.x - headR,
        y: headCenter.y - headR,
        width: headR * 2,
        height: headR * 2
    )
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -4 * scale), blur: 16 * scale, color: srgb(0, 0, 0, 0.32))
    ctx.addEllipse(in: headRect)
    ctx.clip()
    let headGrad = CGGradient(
        colorsSpace: cs,
        colors: [srgb(255, 255, 255, 1.0), srgb(214, 222, 232, 0.94)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        headGrad,
        startCenter: CGPoint(x: headCenter.x - 18 * scale, y: headCenter.y + 24 * scale),
        startRadius: 0,
        endCenter: headCenter,
        endRadius: headR * 1.15,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    ctx.restoreGState() // end squircle clip
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, pixelSize: Int, to url: URL) throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    guard let resized = ctx.makeImage() else {
        throw NSError(domain: "GenerateIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to resize icon to \(pixelSize)px"])
    }
    let rep = NSBitmapImageRep(cgImage: resized)
    rep.size = NSSize(width: pixelSize, height: pixelSize)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "GenerateIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG for \(pixelSize)px"])
    }
    try data.write(to: url, options: .atomic)
}

do {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("check-yo-self-icon-\(ProcessInfo.processInfo.processIdentifier)")
    let iconsetDir = tmpDir.appendingPathComponent("AppIcon.iconset")
    defer { try? fm.removeItem(at: tmpDir) }

    try fm.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let master = drawMasterIcon(size: 1024)
    let slots: [(String, Int)] = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024),
    ]
    for (name, px) in slots {
        try writePNG(master, pixelSize: px, to: iconsetDir.appendingPathComponent(name))
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    proc.arguments = ["-c", "icns", iconsetDir.path, "-o", outputURL.path]
    let errPipe = Pipe()
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        throw NSError(domain: "GenerateIcon", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "iconutil failed: \(err)"])
    }
    print("Generated icon: \(outputURL.path)")
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
