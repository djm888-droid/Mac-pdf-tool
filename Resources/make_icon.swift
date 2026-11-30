import AppKit
import CoreGraphics
import Foundation

// 直接生成标准 macOS .icns 应用图标文件（内嵌各尺寸 PNG 块，不依赖 iconutil）
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift make_icon.swift <output_icns_path>\n", stderr)
    exit(1)
}

let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)

let specs: [(chunkType: String, size: Int)] = [
    ("icp4", 16),
    ("ic11", 32),
    ("icp5", 32),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024),
]

func renderIconPNG(pixelSize: Int) -> Data? {
    let s = CGFloat(pixelSize)
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { return nil }

    let inset = s * 0.08
    let bgRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = bgRect.width * 0.225
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // 红橙渐变背景
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()
    let colors = [
        CGColor(colorSpace: colorSpace, components: [0.94, 0.26, 0.24, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.78, 0.13, 0.20, 1.0])!,
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: s * 0.2, y: s * 0.95),
            end: CGPoint(x: s * 0.8, y: s * 0.05),
            options: []
        )
    }
    ctx.restoreGState()

    // 后层纸张（表示多页/合并）
    let backDocRect = CGRect(x: s * 0.27, y: s * 0.22, width: s * 0.42, height: s * 0.54)
    let backPath = CGPath(roundedRect: backDocRect, cornerWidth: s * 0.04, cornerHeight: s * 0.04, transform: nil)
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 0.42])!)
    ctx.addPath(backPath)
    ctx.fillPath()

    // 前层主文档卡片
    let frontDocRect = CGRect(x: s * 0.34, y: s * 0.27, width: s * 0.42, height: s * 0.54)
    let frontPath = CGPath(roundedRect: frontDocRect, cornerWidth: s * 0.04, cornerHeight: s * 0.04, transform: nil)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.02),
        blur: s * 0.05,
        color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.28])!
    )
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 0.96])!)
    ctx.addPath(frontPath)
    ctx.fillPath()
    ctx.restoreGState()

    // 红色标签块
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.86, 0.22, 0.22, 0.85])!)
    let badgeRect = CGRect(
        x: frontDocRect.minX + s * 0.055,
        y: frontDocRect.maxY - s * 0.145,
        width: s * 0.18,
        height: s * 0.07
    )
    ctx.addPath(CGPath(roundedRect: badgeRect, cornerWidth: s * 0.02, cornerHeight: s * 0.02, transform: nil))
    ctx.fillPath()

    // 模拟文本横线
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.25, 0.25, 0.28, 0.22])!)
    for i in 0..<3 {
        let lineY = frontDocRect.maxY - s * (0.24 + CGFloat(i) * 0.075)
        let lineW = i == 2 ? s * 0.21 : s * 0.30
        let lineRect = CGRect(x: frontDocRect.minX + s * 0.055, y: lineY, width: lineW, height: s * 0.032)
        ctx.addPath(CGPath(roundedRect: lineRect, cornerWidth: s * 0.015, cornerHeight: s * 0.015, transform: nil))
        ctx.fillPath()
    }

    // 虚线分割线（象征 PDF 拆分）
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.88, 0.22, 0.22, 0.9])!)
    ctx.setLineWidth(max(1.5, s * 0.016))
    ctx.setLineDash(phase: 0, lengths: [s * 0.035, s * 0.025])
    ctx.move(to: CGPoint(x: frontDocRect.minX + s * 0.03, y: frontDocRect.minY + s * 0.14))
    ctx.addLine(to: CGPoint(x: frontDocRect.maxX - s * 0.03, y: frontDocRect.minY + s * 0.14))
    ctx.strokePath()
    ctx.restoreGState()

    guard let cgImage = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .png, properties: [:])
}

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var big = value.bigEndian
    withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
}

var body = Data()
var cache: [Int: Data] = [:]

for spec in specs {
    let pngData: Data
    if let cached = cache[spec.size] {
        pngData = cached
    } else if let rendered = renderIconPNG(pixelSize: spec.size) {
        cache[spec.size] = rendered
        pngData = rendered
    } else {
        continue
    }

    body.append(contentsOf: spec.chunkType.utf8)
    appendUInt32BE(UInt32(8 + pngData.count), to: &body)
    body.append(pngData)
}

var icnsData = Data()
icnsData.append(contentsOf: "icns".utf8)
appendUInt32BE(UInt32(8 + body.count), to: &icnsData)
icnsData.append(body)

try icnsData.write(to: outputURL)
print("Generated \(outputURL.path) (\(icnsData.count) bytes)")
