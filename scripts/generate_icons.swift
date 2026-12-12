#!/usr/bin/env swift
import AppKit
import CoreGraphics
import CoreText
import Foundation

/// Generates Apple-compliant macOS Input Method menu-bar icons & App `.icns`:
/// 1. `<outDir>/SmartPinyinIcon.tiff`     + `SmartPinyinIcon@2x.pdf`   (Input method brand icon: filled keycap "智" + AI sparkle)
/// 2. `<outDir>/SmartPinyinZhIcon.tiff`                                (Status bar Chinese mode: filled keycap "中")
/// 3. `<outDir>/SmartPinyinEnIcon.tiff`   + `SmartPinyinEnIcon@2x.pdf` (Status bar English mode: outlined keycap "En")
/// 4. `<outDir>/SmartPinyin.icns`         (full multi-resolution color app icon)
/// 5. Optional preview image if `--preview <path>` is passed.

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: generate_icons.swift <output_dir> [--preview <preview.png>]\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
var previewPath: String? = nil
if args.count >= 4 && args[2] == "--preview" {
    previewPath = args[3]
}

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

/// Draw a 4-point AI sparkle star into a CGMutablePath centered at `(cx, cy)`.
func appendSparkle(to path: CGMutablePath, cx: CGFloat, cy: CGFloat, r: CGFloat, ir: CGFloat) {
    path.move(to: CGPoint(x: cx, y: cy + r))
    path.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx + ir, y: cy + ir))
    path.addQuadCurve(to: CGPoint(x: cx, y: cy - r), control: CGPoint(x: cx + ir, y: cy - ir))
    path.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx - ir, y: cy - ir))
    path.addQuadCurve(to: CGPoint(x: cx, y: cy + r), control: CGPoint(x: cx - ir, y: cy + ir))
    path.closeSubpath()
}

/// Draw a 4-point AI sparkle star directly in a CGContext.
func addSparklePath(to ctx: CGContext, cx: CGFloat, cy: CGFloat, r: CGFloat, ir: CGFloat) {
    let p = CGMutablePath()
    appendSparkle(to: p, cx: cx, cy: cy, r: r, ir: ir)
    ctx.addPath(p)
}

/// Draw a monochrome template rounded keycap Menu Bar icon with a knocked-out CJK glyph
/// and optional top-right AI sparkle using pure even-odd vector paths.
func drawCJKMenuBarTemplateIcon(
    in ctx: CGContext,
    size: CGFloat,
    character: String,
    fontSize: CGFloat,
    offsetX: CGFloat,
    offsetY: CGFloat,
    includeSparkle: Bool
) {
    ctx.saveGState()
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)

    let scale = size / 16.0
    let pad = 1.0 * scale
    let boxSize = size - pad * 2.0
    let cornerRadius = 3.2 * scale
    let rect = CGRect(x: pad, y: pad, width: boxSize, height: boxSize)

    let compound = CGMutablePath()
    compound.addRoundedRect(in: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius)

    let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, fontSize * scale, nil)
    var unichar = (character as NSString).character(at: 0)
    var glyph: CGGlyph = 0
    if CTFontGetGlyphsForCharacters(font, &unichar, &glyph, 1),
       let glyphPath = CTFontCreatePathForGlyph(font, glyph, nil) {
        let bounds = glyphPath.boundingBoxOfPath
        let dx = (size - bounds.width) / 2.0 - bounds.origin.x + offsetX * scale
        let dy = (size - bounds.height) / 2.0 - bounds.origin.y + offsetY * scale
        let transform = CGAffineTransform(translationX: dx, y: dy)
        compound.addPath(glyphPath, transform: transform)
    }

    if includeSparkle {
        appendSparkle(
            to: compound,
            cx: size - 3.30 * scale,
            cy: size - 3.25 * scale,
            r: 2.05 * scale,
            ir: 0.42 * scale
        )
    }

    ctx.addPath(compound)
    ctx.setFillColor(CGColor(colorSpace: srgb, components: [0, 0, 0, 1])!)
    ctx.fillPath(using: .evenOdd)
    ctx.restoreGState()
}

/// Brand icon for the unified SmartChinesePinyin macOS input method ("智" + AI sparkle).
func drawMenuBarTemplateIcon(in ctx: CGContext, size: CGFloat) {
    drawCJKMenuBarTemplateIcon(
        in: ctx,
        size: size,
        character: "智",
        fontSize: 9.4,
        offsetX: -0.45,
        offsetY: -0.15,
        includeSparkle: true
    )
}

/// Live menu-bar status item icon for Chinese mode (solid rounded keycap "中").
func drawChineseModeMenuBarTemplateIcon(in ctx: CGContext, size: CGFloat) {
    drawCJKMenuBarTemplateIcon(
        in: ctx,
        size: size,
        character: "中",
        fontSize: 10.0,
        offsetX: 0.0,
        offsetY: -0.10,
        includeSparkle: false
    )
}

/// Draw the monochrome template Menu Bar icon for English mode.
/// Design: Hollow outlined rounded keycap with crisp bold "En" inside — unmistakable contrast vs solid "中" keycap.
func drawEnglishMenuBarTemplateIcon(in ctx: CGContext, size: CGFloat) {
    ctx.saveGState()
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)

    let scale = size / 16.0
    let pad = 1.0 * scale
    let boxSize = size - pad * 2.0
    let strokeW = 1.25 * scale
    let outerRect = CGRect(x: pad, y: pad, width: boxSize, height: boxSize)
    let innerRect = outerRect.insetBy(dx: strokeW, dy: strokeW)

    // 1. Hollow rounded keycap border via even-odd fill (zero stroke-clipping variance between PDF and TIFF)
    let framePath = CGMutablePath()
    framePath.addRoundedRect(in: outerRect, cornerWidth: 3.2 * scale, cornerHeight: 3.2 * scale)
    framePath.addRoundedRect(in: innerRect, cornerWidth: 2.0 * scale, cornerHeight: 2.0 * scale)
    ctx.addPath(framePath)
    ctx.setFillColor(CGColor(colorSpace: srgb, components: [0, 0, 0, 1])!)
    ctx.fillPath(using: .evenOdd)

    // 2. Crisp "En" glyph outlines centered inside the hollow keycap
    let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 7.6 * scale, nil)
    let chars: [UniChar] = Array("En".utf16)
    var glyphs = [CGGlyph](repeating: 0, count: chars.count)
    var advances = [CGSize](repeating: .zero, count: chars.count)
    if CTFontGetGlyphsForCharacters(font, chars, &glyphs, chars.count) {
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
        let textPath = CGMutablePath()
        var penX: CGFloat = 0
        for i in 0..<glyphs.count {
            if let gp = CTFontCreatePathForGlyph(font, glyphs[i], nil) {
                textPath.addPath(gp, transform: CGAffineTransform(translationX: penX, y: 0))
            }
            penX += advances[i].width - (i == 0 ? 0.35 * scale : 0)
        }
        let bounds = textPath.boundingBoxOfPath
        let dx = (size - bounds.width) / 2.0 - bounds.origin.x
        let dy = (size - bounds.height) / 2.0 - bounds.origin.y
        var xform = CGAffineTransform(translationX: dx, y: dy)
        if let centered = textPath.copy(using: &xform) {
            ctx.addPath(centered)
            ctx.setFillColor(CGColor(colorSpace: srgb, components: [0, 0, 0, 1])!)
            ctx.fillPath()
        }
    }

    ctx.restoreGState()
}

/// Draw the full-color macOS App Icon (`SmartPinyin.icns`) inside `size x size`.
func drawColorAppIcon(in ctx: CGContext, size: CGFloat) {
    ctx.saveGState()
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)

    let pad = size * 0.085
    let inner = size - pad * 2
    let radius = inner * 0.225
    let rect = CGRect(x: pad, y: pad, width: inner, height: inner)
    let clipPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Soft drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -size * 0.02),
        blur: size * 0.04,
        color: CGColor(colorSpace: srgb, components: [0.05, 0.12, 0.28, 0.28])
    )
    ctx.addPath(clipPath)
    ctx.setFillColor(CGColor(colorSpace: srgb, components: [0.10, 0.45, 0.98, 1])!)
    ctx.fillPath()
    ctx.restoreGState()

    // Gradient background (Sogou-inspired vibrant blue -> warm orange accent glow)
    ctx.saveGState()
    ctx.addPath(clipPath)
    ctx.clip()

    let gradColors = [
        CGColor(colorSpace: srgb, components: [0.08, 0.42, 0.98, 1.0])!,
        CGColor(colorSpace: srgb, components: [0.18, 0.56, 1.00, 1.0])!,
        CGColor(colorSpace: srgb, components: [0.98, 0.42, 0.18, 1.0])!,
    ] as CFArray
    let locs: [CGFloat] = [0.0, 0.58, 1.0]
    let gradient = CGGradient(colorsSpace: srgb, colors: gradColors, locations: locs)!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: rect.minX, y: rect.maxY),
        end: CGPoint(x: rect.maxX, y: rect.minY),
        options: []
    )

    // Subtle top specular highlight
    let highlightColors = [
        CGColor(colorSpace: srgb, components: [1, 1, 1, 0.24])!,
        CGColor(colorSpace: srgb, components: [1, 1, 1, 0.0])!,
    ] as CFArray
    let hlGrad = CGGradient(colorsSpace: srgb, colors: highlightColors, locations: [0, 1])!
    ctx.drawLinearGradient(
        hlGrad,
        start: CGPoint(x: rect.midX, y: rect.maxY),
        end: CGPoint(x: rect.midX, y: rect.midY),
        options: []
    )
    ctx.restoreGState()

    // Crisp white "智" character
    let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, inner * 0.56, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.white
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "智", attributes: attrs))
    let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
    let drawX = rect.minX + (inner - bounds.width) / 2.0 - bounds.origin.x - inner * 0.02
    let drawY = rect.minY + (inner - bounds.height) / 2.0 - bounds.origin.y - inner * 0.01

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -size * 0.012),
        blur: size * 0.025,
        color: CGColor(colorSpace: srgb, components: [0, 0, 0, 0.22])
    )
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: drawX, y: drawY)
    CTLineDraw(line, ctx)
    ctx.restoreGState()

    // Gleaming AI sparkle star at upper-right
    ctx.saveGState()
    ctx.setFillColor(CGColor(colorSpace: srgb, components: [1.0, 0.96, 0.78, 0.98])!)
    addSparklePath(
        to: ctx,
        cx: rect.maxX - inner * 0.19,
        cy: rect.maxY - inner * 0.19,
        r: inner * 0.125,
        ir: inner * 0.028
    )
    ctx.fillPath()
    ctx.restoreGState()

    ctx.restoreGState()
}

func renderPNG(width: Int, height: Int, dpi: Int, to url: URL, draw: (CGContext) -> Void) throws {
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: srgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"])
    }
    ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
    draw(ctx)
    guard let img = ctx.makeImage() else {
        throw NSError(domain: "IconGen", code: 2)
    }
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw NSError(domain: "IconGen", code: 3)
    }
    let props: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi,
        kCGImagePropertyDPIHeight: dpi,
    ]
    CGImageDestinationAddImage(dest, img, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "IconGen", code: 4)
    }
}

func runTool(_ executable: String, _ arguments: [String]) throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = arguments
    try proc.run()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        throw NSError(domain: "IconGen", code: Int(proc.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "\(executable) failed with exit \(proc.terminationStatus)"])
    }
}

// 1. Generate 1x (16x16 @ 72dpi) and 2x (32x32 @ 144dpi) PNGs, then combine via Apple `tiffutil -cathidpicheck`
let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("smartpinyin_icons_\(UUID().uuidString)")
try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

let icon1x = tmpDir.appendingPathComponent("SmartPinyinIcon.png")
let icon2x = tmpDir.appendingPathComponent("SmartPinyinIcon@2x.png")
try renderPNG(width: 16, height: 16, dpi: 72, to: icon1x) { drawMenuBarTemplateIcon(in: $0, size: 16) }
try renderPNG(width: 32, height: 32, dpi: 144, to: icon2x) { drawMenuBarTemplateIcon(in: $0, size: 32) }

let tiffOut = outDir.appendingPathComponent("SmartPinyinIcon.tiff")
try runTool("/usr/bin/tiffutil", ["-cathidpicheck", icon1x.path, icon2x.path, "-out", tiffOut.path])

// 1a. Generate Chinese mode HiDPI template TIFF (`SmartPinyinZhIcon.tiff`) for live NSStatusItem
let zhIcon1x = tmpDir.appendingPathComponent("SmartPinyinZhIcon.png")
let zhIcon2x = tmpDir.appendingPathComponent("SmartPinyinZhIcon@2x.png")
try renderPNG(width: 16, height: 16, dpi: 72, to: zhIcon1x) { drawChineseModeMenuBarTemplateIcon(in: $0, size: 16) }
try renderPNG(width: 32, height: 32, dpi: 144, to: zhIcon2x) { drawChineseModeMenuBarTemplateIcon(in: $0, size: 32) }

let zhTiffOut = outDir.appendingPathComponent("SmartPinyinZhIcon.tiff")
try runTool("/usr/bin/tiffutil", ["-cathidpicheck", zhIcon1x.path, zhIcon2x.path, "-out", zhTiffOut.path])

// 1b. Generate English mode HiDPI template TIFF (`SmartPinyinEnIcon.tiff`)
let enIcon1x = tmpDir.appendingPathComponent("SmartPinyinEnIcon.png")
let enIcon2x = tmpDir.appendingPathComponent("SmartPinyinEnIcon@2x.png")
try renderPNG(width: 16, height: 16, dpi: 72, to: enIcon1x) { drawEnglishMenuBarTemplateIcon(in: $0, size: 16) }
try renderPNG(width: 32, height: 32, dpi: 144, to: enIcon2x) { drawEnglishMenuBarTemplateIcon(in: $0, size: 32) }

let enTiffOut = outDir.appendingPathComponent("SmartPinyinEnIcon.tiff")
try runTool("/usr/bin/tiffutil", ["-cathidpicheck", enIcon1x.path, enIcon2x.path, "-out", enTiffOut.path])

// 2. Generate crisp vector PDF (`SmartPinyinIcon@2x.pdf`, 18x18pt template canvas)
let pdfOut = outDir.appendingPathComponent("SmartPinyinIcon@2x.pdf")
var mediaBox = CGRect(x: 0, y: 0, width: 18, height: 18)
if let pdfCtx = CGContext(pdfOut as CFURL, mediaBox: &mediaBox, nil) {
    pdfCtx.beginPDFPage(nil)
    pdfCtx.translateBy(x: 1, y: 1)
    drawMenuBarTemplateIcon(in: pdfCtx, size: 16)
    pdfCtx.endPDFPage()
    pdfCtx.closePDF()
}

// 2b. Generate crisp vector PDF for English mode (`SmartPinyinEnIcon@2x.pdf`, 18x18pt template canvas)
let enPdfOut = outDir.appendingPathComponent("SmartPinyinEnIcon@2x.pdf")
var enMediaBox = CGRect(x: 0, y: 0, width: 18, height: 18)
if let pdfCtx = CGContext(enPdfOut as CFURL, mediaBox: &enMediaBox, nil) {
    pdfCtx.beginPDFPage(nil)
    pdfCtx.translateBy(x: 1, y: 1)
    drawEnglishMenuBarTemplateIcon(in: pdfCtx, size: 16)
    pdfCtx.endPDFPage()
    pdfCtx.closePDF()
}
// 3. Generate full macOS `.icns` app icon (`SmartPinyin.icns`) directly from PNG chunks
let icnsChunks: [(tag: String, px: Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
]
var icnsBody = Data()
for (tag, px) in icnsChunks {
    let pngURL = tmpDir.appendingPathComponent("icns_\(px).png")
    try renderPNG(width: px, height: px, dpi: 72, to: pngURL) { drawColorAppIcon(in: $0, size: CGFloat(px)) }
    let pngData = try Data(contentsOf: pngURL)
    let chunkLen = UInt32(8 + pngData.count).bigEndian
    icnsBody.append(contentsOf: tag.utf8)
    withUnsafeBytes(of: chunkLen) { icnsBody.append(contentsOf: $0) }
    icnsBody.append(pngData)
}
var icnsFile = Data("icns".utf8)
let totalLen = UInt32(8 + icnsBody.count).bigEndian
withUnsafeBytes(of: totalLen) { icnsFile.append(contentsOf: $0) }
icnsFile.append(icnsBody)
let icnsOut = outDir.appendingPathComponent("SmartPinyin.icns")
try icnsFile.write(to: icnsOut)

// 4. Optional preview sheet showing Light Menu Bar, Dark Menu Bar, and App Icon side by side
if let previewPath {
    let previewURL = URL(fileURLWithPath: previewPath)
    try renderPNG(width: 640, height: 240, dpi: 144, to: previewURL) { ctx in
        // Background
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [0.95, 0.96, 0.98, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 240))

        // Left: App Icon (160x160)
        ctx.saveGState()
        ctx.translateBy(x: 34, y: 40)
        drawColorAppIcon(in: ctx, size: 160)
        ctx.restoreGState()

        // Top-right: Simulated Light macOS Menu Bar
        let lightBar = CGRect(x: 230, y: 132, width: 376, height: 64)
        ctx.addPath(CGPath(roundedRect: lightBar, cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [1, 1, 1, 0.96])!)
        ctx.fillPath()
        ctx.saveGState()
        ctx.translateBy(x: 262, y: 148)
        drawMenuBarTemplateIcon(in: ctx, size: 32)
        ctx.restoreGState()

        // Label on light bar
        let lightLabel = CTLineCreateWithAttributedString(NSAttributedString(
            string: "Light Menu Bar · SmartChinesePinyin",
            attributes: [.font: CTFontCreateWithName("SFProText-Medium" as CFString, 15, nil), .foregroundColor: NSColor.black]
        ))
        ctx.textPosition = CGPoint(x: 312, y: 158)
        CTLineDraw(lightLabel, ctx)

        // Bottom-right: Simulated Dark macOS Menu Bar (template inverted to crisp white!)
        let darkBar = CGRect(x: 230, y: 44, width: 376, height: 64)
        ctx.addPath(CGPath(roundedRect: darkBar, cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [0.12, 0.13, 0.16, 1.0])!)
        ctx.fillPath()

        // Render template icon into an alpha mask and tint crisp white for dark bar preview
        if let maskCtx = CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
            space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            drawMenuBarTemplateIcon(in: maskCtx, size: 32)
            if let maskImg = maskCtx.makeImage() {
                ctx.saveGState()
                let targetRect = CGRect(x: 262, y: 60, width: 32, height: 32)
                ctx.clip(to: targetRect, mask: maskImg)
                ctx.setFillColor(CGColor(colorSpace: srgb, components: [1, 1, 1, 0.95])!)
                ctx.fill(targetRect)
                ctx.restoreGState()
            }
        }
        let darkLabel = CTLineCreateWithAttributedString(NSAttributedString(
            string: "Dark Menu Bar  · SmartChinesePinyin",
            attributes: [.font: CTFontCreateWithName("SFProText-Medium" as CFString, 15, nil), .foregroundColor: NSColor.white]
        ))
        ctx.textPosition = CGPoint(x: 312, y: 70)
        CTLineDraw(darkLabel, ctx)
    }
}

print("✅ Generated icons in \(outDir.path): SmartPinyinIcon.tiff, SmartPinyinZhIcon.tiff, SmartPinyinEnIcon.tiff, SmartPinyinIcon@2x.pdf, SmartPinyinEnIcon@2x.pdf, SmartPinyin.icns")
