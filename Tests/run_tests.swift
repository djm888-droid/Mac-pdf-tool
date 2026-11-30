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

            print("\n🎉 所有拆分与多格式合并测试全部通过！")
        } catch {
            fputs("❌ 测试异常：\(error)\n", stderr)
            exit(1)
        }
    }
}
