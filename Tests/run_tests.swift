import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

func assertCheck(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("❌ FAILED: \(message)\n", stderr)
        exit(1)
    }
    print("✅ PASS: \(message)")
}

/// 生成一份包含多页（含竖版和横版旋转页）的测试 PDF
func createSamplePDF(at url: URL, pageCount: Int, titlePrefix: String) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 360, height: 504) // 5 x 7 inch (72 DPI)
    guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
        throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建测试 PDF"])
    }

    for i in 1...pageCount {
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1))
        context.fill(mediaBox)

        let hue = CGFloat(i) / CGFloat(pageCount + 1)
        let color = NSColor(calibratedHue: hue, saturation: 0.65, brightness: 0.85, alpha: 1).cgColor
        context.setFillColor(color)
        context.fill(CGRect(x: 36, y: 360, width: 288, height: 96))

        let nsCtx = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let text = "\(titlePrefix) - Page \(i)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 28),
            .foregroundColor: NSColor.black
        ]
        text.draw(at: NSPoint(x: 42, y: 240), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        context.endPDFPage()
    }
    context.closePDF()

    if pageCount >= 3, let doc = PDFDocument(url: url), let page3 = doc.page(at: 2) {
        page3.rotation = 90
        doc.write(to: url)
    }
}

func makeCGImage(width: Int, height: Int, color: CGColor) -> CGImage {
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(color)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()!
}

/// 生成带 EXIF Orientation = 6（右旋 90°）的 JPEG 测试图
func createExifRotatedJPEG(at url: URL, width: Int, height: Int) throws {
    let img = makeCGImage(width: width, height: height, color: CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    let props: [CFString: Any] = [
        kCGImagePropertyOrientation: 6, // .right（宽高显示时互换）
        kCGImagePropertyDPIWidth: 144.0,
        kCGImagePropertyDPIHeight: 144.0
    ]
    CGImageDestinationAddImage(dest, img, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "Test", code: 2)
    }
}

/// 生成 2 帧多页 TIFF 文件
func createMultiPageTIFF(at url: URL) throws {
    let img1 = makeCGImage(width: 400, height: 300, color: CGColor(red: 0.9, green: 0.3, blue: 0.3, alpha: 1))
    let img2 = makeCGImage(width: 300, height: 400, color: CGColor(red: 0.3, green: 0.8, blue: 0.4, alpha: 1))
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 2, nil)!
    CGImageDestinationAddImage(dest, img1, nil)
    CGImageDestinationAddImage(dest, img2, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "Test", code: 3)
    }
}

/// 生成包含 0°/90°/180°/270° 的电子文字 PDF，验证矢量文字方向识别
func createRotatedVectorPDF(at url: URL) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 500, height: 700)
    let ctx = CGContext(url as CFURL, mediaBox: &mediaBox, nil)!
    let rotations = [0, 90, 180, 270]
    for (idx, rot) in rotations.enumerated() {
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(mediaBox)
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 18),
            .foregroundColor: NSColor.black
        ]
        for line in 0..<6 {
            let s = "Vector Page \(idx + 1) Line \(line + 1): Testing automatic orientation detection." as NSString
            s.draw(at: NSPoint(x: 40, y: CGFloat(560 - line * 44)), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        ctx.endPDFPage()
        _ = rot
    }
    ctx.closePDF()

    if let doc = PDFDocument(url: url) {
        for (idx, rot) in rotations.enumerated() {
            doc.page(at: idx)?.rotation = rot
        }
        doc.write(to: url)
    }
}

/// 生成模拟扫描歪斜 PDF（纯图片页面，无矢量文字层）
func createScannedSkewPDF(at url: URL, specs: [(quarterCW: Int, skewCW: Double, tableOnly: Bool)]) throws {
    let pageW: CGFloat = 595
    let pageH: CGFloat = 842
    let scale: CGFloat = 2.0
    let pixW = Int(pageW * scale)
    let pixH = Int(pageH * scale)

    var mediaBox = CGRect(x: 0, y: 0, width: pageW, height: pageH)
    let pdfCtx = CGContext(url as CFURL, mediaBox: &mediaBox, nil)!

    for (idx, spec) in specs.enumerated() {
        let imgCtx = CGContext(
            data: nil,
            width: pixW,
            height: pixH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        imgCtx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        imgCtx.fill(CGRect(x: 0, y: 0, width: pixW, height: pixH))

        imgCtx.saveGState()
        imgCtx.translateBy(x: CGFloat(pixW) / 2.0, y: CGFloat(pixH) / 2.0)
        let totalCW = Double(spec.quarterCW) + spec.skewCW
        imgCtx.rotate(by: CGFloat(-totalCW * .pi / 180.0))
        imgCtx.translateBy(x: -CGFloat(pixW) / 2.0, y: -CGFloat(pixH) / 2.0)

        if spec.tableOnly {
            imgCtx.setStrokeColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
            imgCtx.setLineWidth(4.0)
            for row in 0..<18 {
                let y = CGFloat(240 + row * 68)
                imgCtx.move(to: CGPoint(x: 180, y: y))
                imgCtx.addLine(to: CGPoint(x: CGFloat(pixW) - 180, y: y))
            }
            imgCtx.strokePath()
        } else {
            let nsCtx = NSGraphicsContext(cgContext: imgCtx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            let titleFont = NSFont.boldSystemFont(ofSize: 42)
            let bodyFont = NSFont.systemFont(ofSize: 30)
            ("Scanned Deskew Verification Page \(idx + 1)" as NSString).draw(
                at: NSPoint(x: 140, y: 1380),
                withAttributes: [.font: titleFont, .foregroundColor: NSColor.black]
            )
            let lines = [
                "这是一份用于验证自动方向识别与特殊角度旋转的扫描文档测试页。",
                "系统应当自动识别倒立、横置以及扫描倾斜角度，并精确旋转回水平状态。",
                "The quick brown fox jumps over the lazy dog near the horizontal baseline.",
                "扫描件如果歪斜了若干度，旋转后文字基线应当完全对齐水平参考线。",
                "Second paragraph for reliable line angle estimation and closed-loop verification.",
                "通过文本行与投影轮廓双算法，可以精确计算出零点一度级别的倾斜角。"
            ]
            for (li, line) in lines.enumerated() {
                (line as NSString).draw(
                    at: NSPoint(x: 140, y: CGFloat(1260 - li * 98)),
                    withAttributes: [.font: bodyFont, .foregroundColor: NSColor.black]
                )
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        imgCtx.restoreGState()

        let cgImg = imgCtx.makeImage()!
        pdfCtx.beginPDFPage(nil)
        pdfCtx.draw(cgImg, in: mediaBox)
        pdfCtx.endPDFPage()
    }
    pdfCtx.closePDF()
}

func runShellCheck(_ executable: String, args: [String]) -> (status: Int32, stdout: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        return (process.terminationStatus, output)
    } catch {
        return (-1, error.localizedDescription)
    }
}

/// 模拟生成带矢量Logo、并排标题、局部下划线/加粗/上标/超链接、多级悬挂列表、Tab对齐与页脚横线的商务 PDF
func createComplexBusinessTestPDF(at url: URL) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
    let ctx = CGContext(url as CFURL, mediaBox: &mediaBox, nil)!

    let green = CGColor(red: 0.56, green: 0.72, blue: 0.14, alpha: 1)
    let darkGray = NSColor(calibratedWhite: 0.45, alpha: 1)
    let linkBlue = NSColor(calibratedRed: 0.02, green: 0.39, blue: 0.76, alpha: 1)

    func drawVectorLogo(in ctx: CGContext) {
        ctx.setFillColor(green)
        ctx.fill(CGRect(x: 422, y: 706, width: 112, height: 64))
        // 右侧零散小方块（测试膨胀聚类能否把矢量方块合并为一个整体 Logo）
        ctx.fill(CGRect(x: 537, y: 742, width: 14, height: 6))
        ctx.fill(CGRect(x: 539, y: 726, width: 18, height: 5))
        ctx.fill(CGRect(x: 536, y: 712, width: 10, height: 6))

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        ("markt-" as NSString).draw(at: NSPoint(x: 426, y: 720), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 15), .foregroundColor: NSColor.white])
        ("consult" as NSString).draw(at: NSPoint(x: 426, y: 706), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 15), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
    }

    // 第 1 页
    ctx.beginPDFPage(nil)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(mediaBox)
    drawVectorLogo(in: ctx)

    let ns1 = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ns1

    ("COST REQUEST" as NSString).draw(at: NSPoint(x: 88, y: 695), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 22), .foregroundColor: NSColor.black])
    ("7462.26 CLT Air Conditioner" as NSString).draw(at: NSPoint(x: 88, y: 665), withAttributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.black])
    ("Institut für Strukturforschung" as NSString).draw(at: NSPoint(x: 422, y: 678), withAttributes: [.font: NSFont.systemFont(ofSize: 9.5), .foregroundColor: NSColor.black])
    ("und Marketingberatung GmbH" as NSString).draw(at: NSPoint(x: 422, y: 666), withAttributes: [.font: NSFont.systemFont(ofSize: 9.5), .foregroundColor: NSColor.black])

    ("BACKGROUND:" as NSString).draw(at: NSPoint(x: 88, y: 620), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.black])
    let line1 = "One of our clients is planning to conduct a CLT for portable air conditioners. The product is a" as NSString
    line1.draw(at: NSPoint(x: 88, y: 600), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black])
    let line2Attr = NSMutableAttributedString(string: "relatively large appliance, comparable to: ", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black])
    line2Attr.append(NSAttributedString(string: "PortaSplit AC | Midea", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: linkBlue, .underlineStyle: NSUnderlineStyle.single.rawValue]))
    line2Attr.draw(at: NSPoint(x: 88, y: 585))

    // 局部加粗 + 局部下划线 + 上标
    let sampleAttr = NSMutableAttributedString(string: "Sample size: ", attributes: [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.black])
    sampleAttr.append(NSAttributedString(string: "n=30, deadline December 8", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black]))
    sampleAttr.append(NSAttributedString(string: "th", attributes: [.font: NSFont.systemFont(ofSize: 7.5), .foregroundColor: NSColor.black, .baselineOffset: 4.0]))
    sampleAttr.draw(at: NSPoint(x: 88, y: 545))

    let ulAttr = NSMutableAttributedString(string: "• Intent to purchase within 12–24 months are ", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black])
    ulAttr.append(NSAttributedString(string: "not", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black, .underlineStyle: NSUnderlineStyle.single.rawValue]))
    ulAttr.draw(at: NSPoint(x: 88, y: 515))
    ("required. Conventional AC experience may be useful." as NSString).draw(at: NSPoint(x: 106, y: 500), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black])

    // 二级缩进列表
    ("− Size: approximately 20 sqm" as NSString).draw(at: NSPoint(x: 106, y: 472), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black])

    // 首页底部灰色联系信息页脚
    ("mc markt-consult | Lindley Carrée | D-20097 Hamburg" as NSString).draw(at: NSPoint(x: 88, y: 74), withAttributes: [.font: NSFont.systemFont(ofSize: 8.5), .foregroundColor: darkGray])
    ("Email: info@markt-consult.com | www.markt-consult.com" as NSString).draw(at: NSPoint(x: 88, y: 62), withAttributes: [.font: NSFont.systemFont(ofSize: 8.5), .foregroundColor: darkGray])

    NSGraphicsContext.restoreGraphicsState()
    ctx.endPDFPage()

    // 第 2 页（含 Tab 对齐与页脚横线 + 2 of 2）
    ctx.beginPDFPage(nil)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(mediaBox)
    drawVectorLogo(in: ctx)

    let ns2 = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ns2

    ("TIMING:" as NSString).draw(at: NSPoint(x: 88, y: 650), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.black])
    ("• Fieldwork:" as NSString).draw(at: NSPoint(x: 88, y: 625), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black])
    ("March/April 2027" as NSString).draw(at: NSPoint(x: 348, y: 625), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black])

    // 页脚横线 + 左右对齐页脚
    ctx.setStrokeColor(CGColor(red: 0.55, green: 0.55, blue: 0.55, alpha: 1))
    ctx.setLineWidth(0.8)
    ctx.move(to: CGPoint(x: 88, y: 78))
    ctx.addLine(to: CGPoint(x: 540, y: 78))
    ctx.strokePath()

    ("7462 Cost request 'CLT Air Conditioner' 261207" as NSString).draw(at: NSPoint(x: 88, y: 62), withAttributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: darkGray])
    ("2 of 2" as NSString).draw(at: NSPoint(x: 512, y: 62), withAttributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: darkGray])

    NSGraphicsContext.restoreGraphicsState()
    ctx.endPDFPage()
    ctx.closePDF()

    // 添加第 1 页超链接注解
    if let doc = PDFDocument(url: url), let p1 = doc.page(at: 0) {
        let linkAnn = PDFAnnotation(bounds: CGRect(x: 280, y: 580, width: 140, height: 18), forType: .link, withProperties: nil)
        linkAnn.url = URL(string: "https://www.midea.com")
        p1.addAnnotation(linkAnn)
        doc.write(to: url)
    }
}

/// 生成一份包含清晰中英文标题与多页正文的 PDF 用于测试办公格式转换
func createOfficeConvertSamplePDF(at url: URL) throws {
    let text = """
    项目季度工作汇报

    第一页正文：测试将 PDF 文档转换为 Word、PPT、ODT、RTF、HTML 与 Markdown 等通用办公格式。
    支持 Microsoft Office、WPS、Apple Pages/Keynote 及 LibreOffice 直接打开编辑。
    """
    let titleFont = NSFont(name: "PingFang SC Semibold", size: 20) ?? NSFont.boldSystemFont(ofSize: 20)
    let bodyFont = NSFont(name: "PingFang SC", size: 12) ?? NSFont.systemFont(ofSize: 12)

    var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
    let ctx = CGContext(url as CFURL, mediaBox: &mediaBox, nil)!

    for pageNum in 1...2 {
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(mediaBox)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let heading = (pageNum == 1 ? "项目季度工作汇报" : "第二页数据分析总结") as NSString
        heading.draw(at: NSPoint(x: 56, y: 740), withAttributes: [.font: titleFont, .foregroundColor: NSColor.black])

        let body = (pageNum == 1 ? text : "第二页内容：Hello Office & WPS Compatibility Test 2026.") as NSString
        body.draw(
            in: NSRect(x: 56, y: 480, width: 480, height: 220),
            withAttributes: [.font: bodyFont, .foregroundColor: NSColor.black]
        )
        NSGraphicsContext.restoreGraphicsState()
        ctx.endPDFPage()
    }
    ctx.closePDF()
}

func assertZipValidAndXMLWellFormed(at url: URL, expectedFiles: [String], label: String) {
    let testRes = runShellCheck("/usr/bin/unzip", args: ["-t", url.path])
    assertCheck(testRes.status == 0, "\(label)：ZIP 压缩包完整性通过 unzip -t 校验")

    let listRes = runShellCheck("/usr/bin/unzip", args: ["-Z1", url.path])
    let listed = Set(listRes.stdout.components(separatedBy: .newlines).filter { !$0.isEmpty })
    for expected in expectedFiles {
        assertCheck(listed.contains(expected), "\(label)：包含标准部件 \(expected)")
    }

    // 解压所有 XML 并用 XMLDocument 验证语法严格合规
    let unpackDir = FileManager.default.temporaryDirectory.appendingPathComponent("xmlcheck_\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: unpackDir) }
    _ = runShellCheck("/usr/bin/unzip", args: ["-q", url.path, "-d", unpackDir.path])

    let enumerator = FileManager.default.enumerator(at: unpackDir, includingPropertiesForKeys: nil)
    var xmlCount = 0
    while let fileURL = enumerator?.nextObject() as? URL {
        let ext = fileURL.pathExtension.lowercased()
        if ext == "xml" || ext == "rels" {
            let xmlDoc = try? XMLDocument(contentsOf: fileURL, options: [])
            assertCheck(xmlDoc != nil, "\(label)：XML 语法合法 \(fileURL.lastPathComponent)")
            xmlCount += 1
        }
    }
    assertCheck(xmlCount > 0, "\(label)：已验证 \(xmlCount) 份 XML 文件")
}

func inspectImage(_ url: URL) -> (width: Int, height: Int, uti: String)? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int,
          let h = props[kCGImagePropertyPixelHeight] as? Int,
          let uti = CGImageSourceGetType(src) as String? else {
        return nil
    }
    return (w, h, uti)
}

@main
struct PDFToolboxTests {
    static func main() {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("PDFToolboxTest_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        do {
            try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)

            // 1. 页码范围解析
            let segs = try PageRangeParser.parse("1-2， 4; 5~5", totalPages: 5)
            assertCheck(segs.count == 3, "页码范围解析数量正确")
            assertCheck(segs[0].pages == [1, 2] && segs[1].pages == [4] && segs[2].pages == [5], "页码范围解析值正确")

            var caughtOutOfBounds = false
            do { _ = try PageRangeParser.parse("1-6", totalPages: 5) } catch { caughtOutOfBounds = true }
            assertCheck(caughtOutOfBounds, "超出页数范围正确报错")

            // 创建测试 PDF（5 页）
            let samplePDF = tempRoot.appendingPathComponent("sample.pdf")
            try createSamplePDF(at: samplePDF, pageCount: 5, titlePrefix: "Sample")

            // 2. 单页拆分 -> PDF / PNG / JPEG / TIFF
            var opts = SplitOptions()
            opts.mode = .singlePages
            opts.singlePageFormat = .pdf
            opts.filenamePrefix = "doc"
            let pdfSplitRes = try PDFProcessor.splitPDF(sourceURL: samplePDF, outputDirectory: tempRoot, options: opts) { _, _ in }
            assertCheck(pdfSplitRes.generatedFiles.count == 5, "单页拆分 PDF 生成 5 个文件")

            opts.singlePageFormat = .png
            opts.dpi = .dpi150
            let pngSplitRes = try PDFProcessor.splitPDF(sourceURL: samplePDF, outputDirectory: tempRoot, options: opts) { _, _ in }
            let page1Img = inspectImage(pngSplitRes.generatedFiles[0])
            let page3Img = inspectImage(pngSplitRes.generatedFiles[2])
            assertCheck(page1Img?.width == 750 && page1Img?.height == 1050, "第 1 页 PNG 150 DPI 尺寸 750x1050")
            assertCheck(page3Img?.width == 1050 && page3Img?.height == 750, "第 3 页旋转 90° PNG 尺寸 1050x750")

            opts.singlePageFormat = .jpeg
            opts.dpi = .dpi72
            let jpgSplitRes = try PDFProcessor.splitPDF(sourceURL: samplePDF, outputDirectory: tempRoot, options: opts) { _, _ in }
            assertCheck(inspectImage(jpgSplitRes.generatedFiles[0])?.uti == "public.jpeg", "单页拆分 JPEG 成功")

            opts.singlePageFormat = .tiff
            let tiffSplitRes = try PDFProcessor.splitPDF(sourceURL: samplePDF, outputDirectory: tempRoot, options: opts) { _, _ in }
            assertCheck(inspectImage(tiffSplitRes.generatedFiles[0])?.uti == "public.tiff", "单页拆分 TIFF 成功")

            // 3. 准备多格式合并测试文件：EXIF 旋转 JPEG、多页 TIFF、长中文 TXT、RTF、HTML
            let exifJpg = tempRoot.appendingPathComponent("exif_rotated.jpg")
            try createExifRotatedJPEG(at: exifJpg, width: 600, height: 400) // 原 600x400 + orientation 6 -> 竖向 400x600 @144DPI = 200x300pt

            let multiTiff = tempRoot.appendingPathComponent("multi.tiff")
            try createMultiPageTIFF(at: multiTiff) // 2 帧：横 400x300 + 竖 300x400

            let txtFile = tempRoot.appendingPathComponent("notes.txt")
            let longChineseText = (1...80).map { "第 \($0) 行：测试 PDF 工坊多格式合并功能，中文矢量文本自动分页渲染验证。" }.joined(separator: "\n")
            try longChineseText.write(to: txtFile, atomically: true, encoding: .utf8)

            let rtfFile = tempRoot.appendingPathComponent("styled.rtf")
            let rtfAttr = NSAttributedString(
                string: "RTF 标题：测试富文本合并为 PDF\n第二段正文内容。",
                attributes: [.font: NSFont.boldSystemFont(ofSize: 18)]
            )
            let rtfData = try rtfAttr.data(
                from: NSRange(location: 0, length: rtfAttr.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
            )
            try rtfData.write(to: rtfFile)

            let htmlFile = tempRoot.appendingPathComponent("page.html")
            let html = "<html><meta charset='utf-8'><body><h1>HTML 测试标题</h1><p>这是一段用于合并为 PDF 的网页内容。</p></body></html>"
            try html.write(to: htmlFile, atomically: true, encoding: .utf8)

            let docxFile = tempRoot.appendingPathComponent("word_doc.docx")
            let docxAttr = NSAttributedString(
                string: "DOCX Word 文档测试内容：原生支持合并为 PDF。",
                attributes: [.font: NSFont.systemFont(ofSize: 14)]
            )
            let docxData = try docxAttr.data(
                from: NSRange(location: 0, length: docxAttr.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML]
            )
            try docxData.write(to: docxFile)

            // 验证 MergeInputItem 识别
            assertCheck(MergeInputItem.from(url: multiTiff)?.knownPageCount == 2, "多页 TIFF 正确识别为 2 页")
            assertCheck(MergeInputItem.from(url: txtFile)?.kind == .plainText, "TXT 正确识别为文本类")
            assertCheck(MergeInputItem.from(url: rtfFile)?.kind == .richDocument, "RTF 正确识别为文档类")
            assertCheck(MergeInputItem.from(url: htmlFile)?.kind == .richDocument, "HTML 正确识别为文档类")
            assertCheck(MergeInputItem.from(url: docxFile)?.kind == .richDocument, "DOCX 正确识别为文档类")

            // 4. 混合合并测试（按图片原尺寸模式）：
            //    1 页单页 PDF + 1 张 150 DPI PNG + 1 张 EXIF 旋转 JPG + 2 帧多页 TIFF + 多页 TXT + RTF + HTML + DOCX
            let mixedInputs = [
                pdfSplitRes.generatedFiles[0], // 1 页
                pngSplitRes.generatedFiles[0], // 1 页 (360 x 504 pt)
                exifJpg,                       // 1 页 (200 x 300 pt 竖向)
                multiTiff,                     // 2 页
                txtFile,                       // >= 2 页（80 行中文）
                rtfFile,                       // 1 页
                htmlFile,                      // 1 页
                docxFile                       // 1 页
            ]
            let mixedOutOriginal = tempRoot.appendingPathComponent("mixed_original.pdf")
            let mixedRes = try PDFProcessor.mergeFiles(
                sourceURLs: mixedInputs,
                outputURL: mixedOutOriginal,
                options: MergeOptions(imagePageLayout: .originalSize)
            ) { _, _ in }

            let mergedDoc = PDFDocument(url: mixedOutOriginal)!
            assertCheck(mixedRes.sourceFileCount == 8, "混合合并处理了全部 8 个不同格式文件")
            assertCheck(mergedDoc.pageCount == mixedRes.totalPageCount && mergedDoc.pageCount >= 10, "混合合并总页数正确（实际 \(mergedDoc.pageCount) 页）")

            // 校验 150 DPI PNG 还原为原 360x504 pt 尺寸
            let p2Box = mergedDoc.page(at: 1)!.bounds(for: .mediaBox)
            assertCheck(abs(p2Box.width - 360) < 1 && abs(p2Box.height - 504) < 1, "150 DPI PNG 合并回 PDF 精准还原 360x504pt 尺寸")

            // 校验 EXIF 旋转 JPG 已校正为竖向 200x300 pt
            let p3Box = mergedDoc.page(at: 2)!.bounds(for: .mediaBox)
            assertCheck(abs(p3Box.width - 200) < 1 && abs(p3Box.height - 300) < 1, "EXIF 旋转 JPG 合并时自动校正为竖向 200x300pt")

            // 校验矢量文字可提取（使用 NFKC 兼容正规化，兼容 macOS 字体 CMap 中的康熙部首映射）
            let fullText = (mergedDoc.string ?? "").precomposedStringWithCompatibilityMapping
            assertCheck(fullText.contains("测试 PDF 工坊多格式合并功能"), "TXT 中文内容以矢量文字写入 PDF 且可检索")
            assertCheck(fullText.contains("RTF 标题"), "RTF 富文本内容正确写入 PDF")
            assertCheck(fullText.contains("HTML 测试标题"), "HTML 网页内容正确写入 PDF")
            assertCheck(fullText.contains("DOCX Word 文档测试内容"), "DOCX 文档内容正确写入 PDF")

            // 5. 测试「统一适配 A4 页面」模式（横图自动横版 A4，竖图竖版 A4）
            let fitA4Out = tempRoot.appendingPathComponent("images_a4.pdf")
            let a4Res = try PDFProcessor.mergeFiles(
                sourceURLs: [multiTiff],
                outputURL: fitA4Out,
                options: MergeOptions(imagePageLayout: .fitA4)
            ) { _, _ in }
            let a4Doc = PDFDocument(url: fitA4Out)!
            assertCheck(a4Res.totalPageCount == 2 && a4Doc.pageCount == 2, "单文件多页 TIFF 支持直接转换导出（2 页）")
            let frame1Box = a4Doc.page(at: 0)!.bounds(for: .mediaBox)
            let frame2Box = a4Doc.page(at: 1)!.bounds(for: .mediaBox)
            assertCheck(frame1Box.width > frame1Box.height && abs(frame1Box.width - 841.89) < 1, "横向图片适配 A4 自动采用横向 A4 (842x595pt)")
            assertCheck(frame2Box.height > frame2Box.width && abs(frame2Box.height - 841.89) < 1, "纵向图片适配 A4 自动采用竖向 A4 (595x842pt)")

            // 6. 矢量电子 PDF 四方向识别（0°/90°/180°/270°）与无损导出测试
            let vectorRotPDF = tempRoot.appendingPathComponent("vector_rotated.pdf")
            try createRotatedVectorPDF(at: vectorRotPDF)
            let vectorDetected = try PDFDeskewEngine.analyzeDocument(
                at: vectorRotPDF,
                options: DeskewOptions()
            ) { _, _ in }
            let expectedQuarters = [0, 270, 180, 90]
            assertCheck(
                vectorDetected.map(\.quarterTurns) == expectedQuarters,
                "矢量电子 PDF 四方向识别精准（期望 \(expectedQuarters)，实测 \(vectorDetected.map(\.quarterTurns))）"
            )
            let vectorOut = tempRoot.appendingPathComponent("vector_fixed.pdf")
            let vectorExport = try PDFDeskewEngine.exportRotatedPDF(
                sourceURL: vectorRotPDF,
                adjustments: vectorDetected,
                edgeMode: .keepPageSize,
                outputURL: vectorOut
            ) { _, _ in }
            assertCheck(vectorExport.losslessPageCount == 3 && vectorExport.fineAnglePageCount == 0, "纯 90° 倍数页面走 100% 无损元数据旋转（3 页无损）")
            let vectorReCheck = try PDFDeskewEngine.analyzeDocument(at: vectorOut, options: DeskewOptions()) { _, _ in }
            assertCheck(vectorReCheck.allSatisfy { $0.quarterTurns == 0 && !$0.hasFineAngle }, "闭环验证：无损扶正后的矢量 PDF 再次检测全为 0°")

            // 7. 扫描图像型歪斜 PDF 检测、自定义角度范围与闭环纠偏导出验证
            let scannedSkewPDF = tempRoot.appendingPathComponent("scanned_skew.pdf")
            try createScannedSkewPDF(at: scannedSkewPDF, specs: [
                (0, 3.5, false),   // 顺时针歪 3.5° -> 期望纠偏 -3.5°
                (0, -6.2, false),  // 逆时针歪 6.2° -> 期望纠偏 +6.2°
                (0, 4.5, true)     // 纯表格无文字歪 4.5° -> 期望纠偏 -4.5°
            ])

            var deskewOpts = DeskewOptions()
            deskewOpts.maxSkewAngle = 15.0
            let skewDetected = try PDFDeskewEngine.analyzeDocument(at: scannedSkewPDF, options: deskewOpts) { _, _ in }
            assertCheck(abs(skewDetected[0].fineAngle - (-3.5)) <= 0.4, "扫描页 1 (+3.5° 歪斜) 识别纠偏角为 \(skewDetected[0].fineAngle)°")
            assertCheck(abs(skewDetected[1].fineAngle - 6.2) <= 0.4, "扫描页 2 (-6.2° 歪斜) 识别纠偏角为 \(skewDetected[1].fineAngle)°")
            assertCheck(abs(skewDetected[2].fineAngle - (-4.5)) <= 0.4, "纯表格页 3 (+4.5° 歪斜) 识别纠偏角为 \(skewDetected[2].fineAngle)°")

            // 校验自定义角度范围限制（例如设为 ±5° 时，不超出 ±5°）
            var limitedOpts = DeskewOptions()
            limitedOpts.maxSkewAngle = 5.0
            let limitedDetected = try PDFDeskewEngine.analyzeDocument(at: scannedSkewPDF, options: limitedOpts) { _, _ in }
            assertCheck(limitedDetected.allSatisfy { abs($0.fineAngle) <= 5.0 }, "自定义角度范围 ±5° 严格生效")

            // 导出纠偏后的 PDF 并闭环复检：纠偏后再次检测应当全部回归水平（|fineAngle| <= 0.4°）
            let deskewedOut = tempRoot.appendingPathComponent("scanned_deskewed.pdf")
            let deskewExport = try PDFDeskewEngine.exportRotatedPDF(
                sourceURL: scannedSkewPDF,
                adjustments: skewDetected,
                edgeMode: .fitContent,
                outputURL: deskewedOut
            ) { _, _ in }
            assertCheck(deskewExport.totalPageCount == 3 && deskewExport.fineAnglePageCount == 3, "扫描歪斜 PDF 精细角度导出成功（3 页）")

            let postDeskewCheck = try PDFDeskewEngine.analyzeDocument(at: deskewedOut, options: deskewOpts) { _, _ in }
            assertCheck(
                postDeskewCheck.allSatisfy { abs($0.fineAngle) <= 0.4 },
                "闭环验证：纠偏导出后的 3 页再次检测全部回归水平（残余角 \(postDeskewCheck.map(\.fineAngle))）"
            )

            // 8. 办公文档多格式转换测试（Word / PPT / ODT / RTF / HTML / Markdown / TXT / 跨格式互转）
            let officeSrcPDF = tempRoot.appendingPathComponent("office_source.pdf")
            try createOfficeConvertSamplePDF(at: officeSrcPDF)

            // 8.1 PDF -> Word (.docx) 可编辑模式 + textutil 反向验证
            let docxEditableOut = tempRoot.appendingPathComponent("report_editable.docx")
            var convOpts = ConvertOptions()
            convOpts.targetFormat = .docx
            convOpts.contentMode = .editableText
            let docxRes = try DocumentConverter.convert(sourceURL: officeSrcPDF, outputURL: docxEditableOut, options: convOpts) { _, _ in }
            assertCheck(docxRes.processedPageCount == 2, "PDF 转 Word 可编辑模式处理 2 页")
            assertZipValidAndXMLWellFormed(
                at: docxEditableOut,
                expectedFiles: ["[Content_Types].xml", "_rels/.rels", "word/document.xml", "word/styles.xml", "word/_rels/document.xml.rels"],
                label: "Word(.docx 可编辑)"
            )
            let docxTextutil = runShellCheck("/usr/bin/textutil", args: ["-convert", "txt", "-stdout", docxEditableOut.path])
            let docxExtracted = docxTextutil.stdout.precomposedStringWithCompatibilityMapping
            assertCheck(docxTextutil.status == 0 && docxExtracted.contains("项目季度工作汇报") && docxExtracted.contains("Hello Office"), "macOS 原生 textutil 完整解析生成的 Word (.docx) 中英文内容")

            // 8.2 PDF -> Word (.docx) 原版样式保真模式
            let docxLayoutOut = tempRoot.appendingPathComponent("report_layout.docx")
            convOpts.contentMode = .preserveLayout
            convOpts.imageDPI = .dpi150
            _ = try DocumentConverter.convert(sourceURL: officeSrcPDF, outputURL: docxLayoutOut, options: convOpts) { _, _ in }
            assertZipValidAndXMLWellFormed(
                at: docxLayoutOut,
                expectedFiles: ["word/document.xml", "word/media/media1.jpg", "word/media/media2.jpg"],
                label: "Word(.docx 保真)"
            )

            // 8.3 PDF -> PPT (.pptx) 原版演示保真模式 (16:9)
            let pptxLayoutOut = tempRoot.appendingPathComponent("slides_layout.pptx")
            convOpts.targetFormat = .pptx
            convOpts.contentMode = .preserveLayout
            convOpts.slideAspectRatio = .widescreen16x9
            convOpts.imageDPI = .dpi150
            let pptRes = try DocumentConverter.convert(sourceURL: officeSrcPDF, outputURL: pptxLayoutOut, options: convOpts) { _, _ in }
            assertCheck(pptRes.processedPageCount == 2, "PDF 转 PPT 保真模式生成 2 页幻灯片")
            assertZipValidAndXMLWellFormed(
                at: pptxLayoutOut,
                expectedFiles: [
                    "[Content_Types].xml", "ppt/presentation.xml",
                    "ppt/slideMasters/slideMaster1.xml", "ppt/slideLayouts/slideLayout1.xml",
                    "ppt/theme/theme1.xml", "ppt/slides/slide1.xml", "ppt/slides/slide2.xml",
                    "ppt/media/slide1.jpg", "ppt/media/slide2.jpg"
                ],
                label: "PPT(.pptx 保真)"
            )

            // 8.4 PDF -> PPT (.pptx) 可编辑文本框模式
            let pptxEditableOut = tempRoot.appendingPathComponent("slides_editable.pptx")
            convOpts.contentMode = .editableText
            convOpts.slideAspectRatio = .autoFromDocument
            _ = try DocumentConverter.convert(sourceURL: officeSrcPDF, outputURL: pptxEditableOut, options: convOpts) { _, _ in }
            assertZipValidAndXMLWellFormed(
                at: pptxEditableOut,
                expectedFiles: ["ppt/slides/slide1.xml", "ppt/slides/slide2.xml"],
                label: "PPT(.pptx 可编辑)"
            )
            let slide1Read = runShellCheck("/usr/bin/unzip", args: ["-p", pptxEditableOut.path, "ppt/slides/slide1.xml"]).stdout.precomposedStringWithCompatibilityMapping
            assertCheck(slide1Read.contains("项目季度工作汇报") && slide1Read.contains("txBox=\"1\""), "PPT 可编辑模式包含文本框与中文标题")

            // 8.5 PDF -> ODT (.odt) 开放办公文档 + textutil 反向验证
            let odtOut = tempRoot.appendingPathComponent("report.odt")
            convOpts.targetFormat = .odt
            convOpts.contentMode = .editableText
            _ = try DocumentConverter.convert(sourceURL: officeSrcPDF, outputURL: odtOut, options: convOpts) { _, _ in }
            assertZipValidAndXMLWellFormed(
                at: odtOut,
                expectedFiles: ["mimetype", "META-INF/manifest.xml", "content.xml", "styles.xml"],
                label: "ODT(.odt)"
            )
            let odtTextutil = runShellCheck("/usr/bin/textutil", args: ["-convert", "txt", "-stdout", odtOut.path])
            assertCheck(odtTextutil.status == 0 && odtTextutil.stdout.precomposedStringWithCompatibilityMapping.contains("项目季度工作汇报"), "macOS 原生 textutil 完整解析生成的 ODT (.odt) 文档")

            // 8.6 PDF -> RTF / HTML / Markdown / TXT
            let rtfOut = tempRoot.appendingPathComponent("report.rtf")
            convOpts.targetFormat = .rtf
            _ = try DocumentConverter.convert(sourceURL: officeSrcPDF, outputURL: rtfOut, options: convOpts) { _, _ in }
            let rtfTextutil = runShellCheck("/usr/bin/textutil", args: ["-convert", "txt", "-stdout", rtfOut.path])
            assertCheck(rtfTextutil.status == 0 && rtfTextutil.stdout.precomposedStringWithCompatibilityMapping.contains("项目季度工作汇报"), "RTF 富文本导出并校验通过")

            let htmlOut = tempRoot.appendingPathComponent("report.html")
            convOpts.targetFormat = .html
            convOpts.contentMode = .preserveLayout
            _ = try DocumentConverter.convert(sourceURL: officeSrcPDF, outputURL: htmlOut, options: convOpts) { _, _ in }
            let htmlStr = try String(contentsOf: htmlOut, encoding: .utf8)
            assertCheck(htmlStr.contains("data:image/jpeg;base64,"), "HTML 保真模式生成自包含 Base64 图片页面")

            let mdOut = tempRoot.appendingPathComponent("report.md")
            convOpts.targetFormat = .markdown
            _ = try DocumentConverter.convert(sourceURL: officeSrcPDF, outputURL: mdOut, options: convOpts) { _, _ in }
            let mdStr = (try String(contentsOf: mdOut, encoding: .utf8)).precomposedStringWithCompatibilityMapping
            assertCheck(mdStr.contains("项目季度工作汇报") && mdStr.contains("## 第 2 页"), "Markdown 导出包含多页结构与完整中文")

            let txtOut = tempRoot.appendingPathComponent("report.txt")
            convOpts.targetFormat = .plainText
            convOpts.pageRangeText = "2"
            let txtRes = try DocumentConverter.convert(sourceURL: officeSrcPDF, outputURL: txtOut, options: convOpts) { _, _ in }
            let txtStr = try String(contentsOf: txtOut, encoding: .utf8)
            assertCheck(txtRes.processedPageCount == 1 && txtStr.contains("Hello Office"), "指定页码范围转换纯文本准确生效")

            // 8.7 跨格式互转：Word (.docx) -> PPT (.pptx)
            let docxToPptxOut = tempRoot.appendingPathComponent("from_word.pptx")
            convOpts = ConvertOptions()
            convOpts.targetFormat = .pptx
            convOpts.contentMode = .preserveLayout
            convOpts.imageDPI = .dpi150
            let crossRes = try DocumentConverter.convert(sourceURL: docxEditableOut, outputURL: docxToPptxOut, options: convOpts) { _, _ in }
            assertCheck(crossRes.processedPageCount >= 1, "跨格式互转 Word (.docx) -> PPT (.pptx) 成功")
            assertZipValidAndXMLWellFormed(at: docxToPptxOut, expectedFiles: ["ppt/presentation.xml", "ppt/slides/slide1.xml"], label: "Word转PPT")

            // 8.8 复杂商务版面重建测试（矢量Logo、局部下划线/加粗/上标/超链接、多级悬挂列表、Tab对齐、页脚横线与分离）
            let complexBusinessPDF = tempRoot.appendingPathComponent("business_cost_request.pdf")
            try createComplexBusinessTestPDF(at: complexBusinessPDF)
            let complexDocxOut = tempRoot.appendingPathComponent("business_cost_request.docx")
            var complexOpts = ConvertOptions()
            complexOpts.targetFormat = .docx
            complexOpts.contentMode = .editableText
            let complexRes = try DocumentConverter.convert(sourceURL: complexBusinessPDF, outputURL: complexDocxOut, options: complexOpts) { _, _ in }
            assertCheck(complexRes.processedPageCount == 2, "复杂商务 PDF 转换 2 页 Word 成功")
            assertZipValidAndXMLWellFormed(
                at: complexDocxOut,
                expectedFiles: ["word/document.xml", "word/media/media1.png", "word/footer1.xml", "word/footer2.xml"],
                label: "复杂商务版面 Word(.docx)"
            )
            let docXMLStr = runShellCheck("/usr/bin/unzip", args: ["-p", complexDocxOut.path, "word/document.xml"]).stdout
            let docRelsStr = runShellCheck("/usr/bin/unzip", args: ["-p", complexDocxOut.path, "word/_rels/document.xml.rels"]).stdout
            let footer2Str = runShellCheck("/usr/bin/unzip", args: ["-p", complexDocxOut.path, "word/footer2.xml"]).stdout
            assertCheck(docXMLStr.contains("<wp:anchor"), "右上角矢量 Logo 已提取并采用浮动锚点定位")
            assertCheck(docXMLStr.contains("<w:hyperlink"), "文档内蓝色链接已还原为 Word 可点击超链接")
            assertCheck(docRelsStr.contains("https://www.midea.com"), "Word 关系表中包含真实外链 URL")
            assertCheck(docXMLStr.contains("<w:u w:val=\"single\"/>"), "局部下划线样式（not）已保留")
            assertCheck(docXMLStr.contains("<w:vertAlign w:val=\"superscript\"/>"), "上标样式（8th）已保留")
            assertCheck(docXMLStr.contains("w:hanging="), "多级列表已生成悬挂缩进")
            assertCheck(docXMLStr.contains("<w:tab/>") && docXMLStr.contains("<w:tabs>"), "行内大间距已生成自定义制表位对齐")
            assertCheck(footer2Str.contains("<w:pBdr><w:top") && footer2Str.contains("2 of 2"), "页脚横线与右侧页码已正确归入 Word 页脚部件")
            assertCheck(!docXMLStr.contains("7462 Cost request"), "页脚未串入正文")

            print("\n🎉 所有拆分、多格式合并、智能方向纠偏与办公格式转换测试全部通过！")
        } catch {
            fputs("❌ 测试异常：\(error)\n", stderr)
            exit(1)
        }
    }
}
