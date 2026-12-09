import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

/// 办公文档多格式转换引擎（Word .docx / PPT .pptx / ODT .odt / RTF / HTML / Markdown / TXT / PDF）
enum DocumentConverter {

    // MARK: - 公开转换入口

    static func convert(
        sourceURL: URL,
        outputURL: URL,
        options: ConvertOptions,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) throws -> ConvertResult {
        onProgress(0.03, "正在载入源文档...")

        let (document, tempFileToClean) = try loadAsPDFDocument(from: sourceURL)
        defer {
            if let temp = tempFileToClean {
                try? FileManager.default.removeItem(at: temp)
            }
        }

        let totalPages = document.pageCount
        guard totalPages > 0 else {
            throw PDFToolError.unsupportedMergeFile(sourceURL.lastPathComponent)
        }

        // 解析需要转换的页码列表（1-based）
        let pageNumbers: [Int]
        let trimmedRange = options.pageRangeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRange.isEmpty {
            pageNumbers = Array(1...totalPages)
        } else {
            let segments = try PageRangeParser.parse(trimmedRange, totalPages: totalPages)
            pageNumbers = segments.flatMap(\.pages)
        }

        // PDF 输出快捷路径
        if options.targetFormat == .pdf {
            return try exportToPDF(
                document: document,
                pageNumbers: pageNumbers,
                outputURL: outputURL,
                onProgress: onProgress
            )
        }

        // 逐页提取所需内容（文字段落 / OCR / 高清图片）
        let needsText = (options.contentMode == .editableText) || !options.targetFormat.supportsContentMode
        let alwaysNeedsImage = (options.contentMode == .preserveLayout && options.targetFormat.supportsContentMode)
        let fallbackImageIfNoText = (options.targetFormat == .docx || options.targetFormat == .pptx || options.targetFormat == .odt || options.targetFormat == .html)

        var extractedPages: [ExtractedPage] = []
        extractedPages.reserveCapacity(pageNumbers.count)
        var ocrCount = 0

        for (idx, pageNum) in pageNumbers.enumerated() {
            let item = try autoreleasepool { () -> ExtractedPage in
                let fraction = 0.05 + 0.72 * (Double(idx) / Double(max(1, pageNumbers.count)))
                onProgress(fraction, "正在解析第 \(pageNum) 页（\(idx + 1)/\(pageNumbers.count)）...")

                guard let page = document.page(at: pageNum - 1) else {
                    throw PDFToolError.exportFailed("读取第 \(pageNum) 页失败")
                }

                let pageSizePt = visualPageSize(of: page)
                var paragraphs: [TextParagraph] = []
                var usedOCR = false

                if needsText {
                    paragraphs = extractTextParagraphs(from: page)
                    if paragraphs.isEmpty && options.enableOCRForScannedPages && options.targetFormat.supportsOCR {
                        onProgress(fraction, "第 \(pageNum) 页无内置文字，正在运行 Vision OCR 识别...")
                        let ocrParagraphs = recognizeTextWithVision(from: page)
                        if !ocrParagraphs.isEmpty {
                            paragraphs = ocrParagraphs
                            usedOCR = true
                        }
                    }
                }

                var jpegData: Data?
                var imagePixelSize: CGSize = .zero
                let shouldRenderImage = alwaysNeedsImage || (fallbackImageIfNoText && paragraphs.isEmpty)
                if shouldRenderImage {
                    let rendered = try renderPageToJPEG(
                        page: page,
                        dpi: CGFloat(options.imageDPI.rawValue),
                        quality: 0.90
                    )
                    jpegData = rendered.data
                    imagePixelSize = rendered.pixelSize
                }

                return ExtractedPage(
                    pageNumber: pageNum,
                    pageSizePt: pageSizePt,
                    paragraphs: paragraphs,
                    jpegData: jpegData,
                    imagePixelSize: imagePixelSize,
                    usedOCR: usedOCR
                )
            }
            if item.usedOCR { ocrCount += 1 }
            extractedPages.append(item)
        }

        let docTitle = sourceURL.deletingPathExtension().lastPathComponent
        onProgress(0.82, "正在生成 \(options.targetFormat.rawValue)（\(options.targetFormat.shortBadge)）...")

        switch options.targetFormat {
        case .docx:
            try buildDOCX(pages: extractedPages, title: docTitle, options: options, outputURL: outputURL)
        case .pptx:
            try buildPPTX(pages: extractedPages, title: docTitle, options: options, outputURL: outputURL)
        case .odt:
            try buildODT(pages: extractedPages, title: docTitle, options: options, outputURL: outputURL)
        case .rtf:
            try buildRTF(pages: extractedPages, outputURL: outputURL)
        case .html:
            try buildHTML(pages: extractedPages, title: docTitle, options: options, outputURL: outputURL)
        case .markdown:
            try buildMarkdown(pages: extractedPages, title: docTitle, outputURL: outputURL)
        case .plainText:
            try buildPlainText(pages: extractedPages, outputURL: outputURL)
        case .pdf:
            break
        }

        onProgress(1.0, "转换完成")
        return ConvertResult(
            outputURL: outputURL,
            format: options.targetFormat,
            processedPageCount: extractedPages.count,
            ocrPageCount: ocrCount
        )
    }

    /// 供 UI 预览源文档（无论是 PDF 还是 Word/RTF/HTML/TXT/图片，都能返回可翻页预览的 PDFDocument）
    static func loadPreviewDocument(from sourceURL: URL) throws -> (document: PDFDocument, tempFile: URL?) {
        try loadAsPDFDocument(from: sourceURL)
    }

    // MARK: - 内部数据结构

    private struct TextParagraph {
        let text: String
        let isHeading: Bool
        let fontSizePt: Double
        let isBold: Bool
    }

    private struct ExtractedPage {
        let pageNumber: Int
        let pageSizePt: CGSize
        let paragraphs: [TextParagraph]
        let jpegData: Data?
        let imagePixelSize: CGSize
        let usedOCR: Bool
    }

    // MARK: - 源文档标准化载入

    private static func loadAsPDFDocument(from sourceURL: URL) throws -> (PDFDocument, URL?) {
        guard let kind = MergeFileKind.detect(for: sourceURL) else {
            throw PDFToolError.unsupportedMergeFile(sourceURL.lastPathComponent)
        }
        if kind == .pdf {
            guard let doc = PDFDocument(url: sourceURL), doc.pageCount > 0 else {
                throw PDFToolError.invalidSourcePDF(sourceURL.lastPathComponent)
            }
            return (doc, nil)
        }

        // 将图片 / DOCX / DOC / RTF / HTML / TXT / MD 统一转换为临时标准 PDFDocument
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdftoolbox_conv_\(UUID().uuidString).pdf")
        _ = try PDFProcessor.mergeFiles(
            sourceURLs: [sourceURL],
            outputURL: tempURL,
            options: MergeOptions(imagePageLayout: .originalSize)
        ) { _, _ in }

        guard let doc = PDFDocument(url: tempURL), doc.pageCount > 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw PDFToolError.unsupportedMergeFile(sourceURL.lastPathComponent)
        }
        return (doc, tempURL)
    }

    private static func exportToPDF(
        document: PDFDocument,
        pageNumbers: [Int],
        outputURL: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) throws -> ConvertResult {
        let outDoc = PDFDocument()
        for (idx, pageNum) in pageNumbers.enumerated() {
            onProgress(Double(idx) / Double(max(1, pageNumbers.count)), "正在导出第 \(pageNum) 页...")
            guard let page = document.page(at: pageNum - 1) else {
                throw PDFToolError.exportFailed("读取第 \(pageNum) 页失败")
            }
            let copied = (page.copy() as? PDFPage) ?? page
            outDoc.insert(copied, at: idx)
        }
        let ok = withExtendedLifetime(document) {
            outDoc.write(to: outputURL)
        }
        guard ok else {
            throw PDFToolError.exportFailed("写入 PDF 失败：\(outputURL.lastPathComponent)")
        }
        onProgress(1.0, "转换完成")
        return ConvertResult(
            outputURL: outputURL,
            format: .pdf,
            processedPageCount: pageNumbers.count,
            ocrPageCount: 0
        )
    }

    // MARK: - 文本提取、Vision OCR 与页面渲染

    private static func visualPageSize(of page: PDFPage) -> CGSize {
        let box = page.bounds(for: .cropBox)
        let rot = ((page.rotation % 360) + 360) % 360
        let swapped = (rot == 90 || rot == 270)
        return CGSize(
            width: max(1.0, swapped ? box.height : box.width),
            height: max(1.0, swapped ? box.width : box.height)
        )
    }

    private static func extractTextParagraphs(from page: PDFPage) -> [TextParagraph] {
        var rawLines: [(text: String, fontSize: Double, isBold: Bool)] = []

        if let attr = page.attributedString, attr.length > 0 {
            let fullString = attr.string as NSString
            var searchLoc = 0
            while searchLoc < fullString.length {
                let lineRange = fullString.lineRange(for: NSRange(location: searchLoc, length: 0))
                let rawLine = fullString.substring(with: lineRange)
                let cleaned = sanitizeXMLText(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)

                if !cleaned.isEmpty {
                    var fontSize = 11.0
                    var isBold = false
                    // 取该行第一个有效非空白字符的字体属性
                    let subStr = rawLine as NSString
                    var firstNonWSOffset = 0
                    while firstNonWSOffset < subStr.length {
                        let ch = subStr.character(at: firstNonWSOffset)
                        if ch > 32 { break }
                        firstNonWSOffset += 1
                    }
                    let probeIndex = min(lineRange.location + firstNonWSOffset, max(0, attr.length - 1))
                    if let font = attr.attribute(.font, at: probeIndex, effectiveRange: nil) as? NSFont {
                        fontSize = Double(font.pointSize)
                        let traits = NSFontManager.shared.traits(of: font)
                        isBold = traits.contains(.boldFontMask)
                            || font.fontName.lowercased().contains("bold")
                            || font.fontName.lowercased().contains("medium")
                    }
                    rawLines.append((cleaned, fontSize, isBold))
                }
                searchLoc = NSMaxRange(lineRange)
            }
        } else if let plain = page.string {
            for line in plain.components(separatedBy: .newlines) {
                let cleaned = sanitizeXMLText(line).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    rawLines.append((cleaned, 11.0, false))
                }
            }
        }

        guard !rawLines.isEmpty else { return [] }

        let sortedSizes = rawLines.map(\.fontSize).sorted()
        let medianSize = sortedSizes[sortedSizes.count / 2]

        return rawLines.map { item in
            let heading = (item.fontSize >= max(15.0, medianSize * 1.25) || (item.isBold && item.fontSize >= medianSize * 1.12))
                && item.text.count <= 80
            return TextParagraph(
                text: item.text,
                isHeading: heading,
                fontSizePt: max(8.0, min(36.0, item.fontSize)),
                isBold: item.isBold || heading
            )
        }
    }

    private static func recognizeTextWithVision(from page: PDFPage) -> [TextParagraph] {
        guard let cgImage = PDFDeskewEngine.renderPageForAnalysis(page, maxDimension: 1800) else {
            return []
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        var observations: [VNRecognizedTextObservation] = []

        do {
            try handler.perform([request])
            observations = request.results ?? []
        } catch {
            // 受限环境下自动回退 CPU 推理
            let cpuReq = VNRecognizeTextRequest()
            cpuReq.recognitionLevel = .accurate
            cpuReq.usesLanguageCorrection = true
            cpuReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            if #available(macOS 14.0, *) {
                if let devices = try? cpuReq.supportedComputeStageDevices,
                   let cpu = devices[.main]?.first(where: {
                    if case .cpu = $0 { return true }
                    return false
                   }) {
                    cpuReq.setComputeDevice(cpu, for: .main)
                }
            }
            if (try? handler.perform([cpuReq])) != nil {
                observations = cpuReq.results ?? []
            }
        }

        // 按从上到下（y 降序）、从左到右（x 升序）排序文本行
        let sorted = observations.sorted { a, b in
            if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.012 {
                return a.boundingBox.midY > b.boundingBox.midY
            }
            return a.boundingBox.minX < b.boundingBox.minX
        }

        var paragraphs: [TextParagraph] = []
        let heights = sorted.map { Double($0.boundingBox.height) }.sorted()
        let medianH = heights.isEmpty ? 0.02 : heights[heights.count / 2]

        for obs in sorted {
            guard let top = obs.topCandidates(1).first, top.confidence >= 0.35 else { continue }
            let text = sanitizeXMLText(top.string).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let h = Double(obs.boundingBox.height)
            let isHeading = h >= medianH * 1.35 && text.count <= 60
            paragraphs.append(
                TextParagraph(
                    text: text,
                    isHeading: isHeading,
                    fontSizePt: isHeading ? 16.0 : 11.0,
                    isBold: isHeading
                )
            )
        }
        return paragraphs
    }

    private static func renderPageToJPEG(
        page: PDFPage,
        dpi: CGFloat,
        quality: Double
    ) throws -> (data: Data, pixelSize: CGSize) {
        let sizePt = visualPageSize(of: page)
        let rawScale = dpi / 72.0
        // 限制最大边不超过 3200px，兼顾高清与文件体积/内存
        let maxSide: CGFloat = 3200
        let scale = min(rawScale, maxSide / max(sizePt.width, sizePt.height))
        let pixW = max(1, Int((sizePt.width * scale).rounded()))
        let pixH = max(1, Int((sizePt.height * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixW,
            height: pixH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw PDFToolError.exportFailed("无法创建页面渲染上下文")
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pixW, height: pixH))
        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        guard let cgImage = ctx.makeImage() else {
            throw PDFToolError.exportFailed("页面栅格化失败")
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw PDFToolError.exportFailed("无法编码 JPEG 图像")
        }

        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw PDFToolError.exportFailed("写入 JPEG 图像数据失败")
        }

        return (mutableData as Data, CGSize(width: pixW, height: pixH))
    }

    // MARK: - 1. 生成标准 Word (.docx)

    private static func buildDOCX(
        pages: [ExtractedPage],
        title: String,
        options: ConvertOptions,
        outputURL: URL
    ) throws {
        var zip = ZipWriter()

        var relEntries: [String] = [
            "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/>"
        ]
        var bodyXML = ""
        var nextRelId = 2
        var nextDocPrId = 1

        // A4 可用内容区（pt）：宽 595 - 2*60 = 475pt，高 842 - 2*60 = 722pt
        let maxContentWpt: Double = 475.0
        let maxContentHpt: Double = 700.0

        for (pageIdx, page) in pages.enumerated() {
            if pageIdx > 0 {
                bodyXML += "<w:p><w:r><w:br w:type=\"page\"/></w:r></w:p>\n"
            }

            let useImageForPage = (options.contentMode == .preserveLayout) || page.paragraphs.isEmpty

            if useImageForPage, let imgData = page.jpegData {
                let relId = "rId\(nextRelId)"
                nextRelId += 1
                let imgName = "page\(pageIdx + 1).jpg"
                zip.addEntry(path: "word/media/\(imgName)", data: imgData, compress: false)
                relEntries.append(
                    "<Relationship Id=\"\(relId)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"media/\(imgName)\"/>"
                )

                let ratio = Double(page.pageSizePt.width) / max(1.0, Double(page.pageSizePt.height))
                var targetWpt = min(maxContentWpt, Double(page.pageSizePt.width))
                var targetHpt = targetWpt / max(0.1, ratio)
                if targetHpt > maxContentHpt {
                    targetHpt = maxContentHpt
                    targetWpt = targetHpt * ratio
                }
                let cx = Int64((targetWpt * 12700.0).rounded())
                let cy = Int64((targetHpt * 12700.0).rounded())
                let docPrId = nextDocPrId
                nextDocPrId += 1

                bodyXML += """
                <w:p>
                  <w:pPr><w:jc w:val="center"/><w:spacing w:before="0" w:after="0"/></w:pPr>
                  <w:r>
                    <w:drawing>
                      <wp:inline distT="0" distB="0" distL="0" distR="0">
                        <wp:extent cx="\(cx)" cy="\(cy)"/>
                        <wp:effectExtent l="0" t="0" r="0" b="0"/>
                        <wp:docPr id="\(docPrId)" name="Page \(page.pageNumber)"/>
                        <wp:cNvGraphicFramePr>
                          <a:graphicFrameLocks xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" noChangeAspect="1"/>
                        </wp:cNvGraphicFramePr>
                        <a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
                          <a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture">
                            <pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">
                              <pic:nvPicPr>
                                <pic:cNvPr id="\(docPrId)" name="\(imgName)"/>
                                <pic:cNvPicPr/>
                              </pic:nvPicPr>
                              <pic:blipFill>
                                <a:blip r:embed="\(relId)"/>
                                <a:stretch><a:fillRect/></a:stretch>
                              </pic:blipFill>
                              <pic:spPr>
                                <a:xfrm><a:off x="0" y="0"/><a:ext cx="\(cx)" cy="\(cy)"/></a:xfrm>
                                <a:prstGeom prst="rect"><a:avLst/></a:prstGeom>
                              </pic:spPr>
                            </pic:pic>
                          </a:graphicData>
                        </a:graphic>
                      </wp:inline>
                    </w:drawing>
                  </w:r>
                </w:p>
                """
            } else if !page.paragraphs.isEmpty {
                for para in page.paragraphs {
                    let halfPts = max(16, min(72, Int((para.fontSizePt * 2.0).rounded())))
                    let styleTag = para.isHeading ? "<w:pStyle w:val=\"Heading1\"/>" : ""
                    let boldTag = para.isBold ? "<w:b/><w:bCs/>" : ""
                    let escaped = xmlEscape(para.text)
                    bodyXML += """
                    <w:p>
                      <w:pPr>\(styleTag)<w:spacing w:after="\(para.isHeading ? 140 : 100)" w:line="276" w:lineRule="auto"/></w:pPr>
                      <w:r>
                        <w:rPr>
                          <w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="PingFang SC" w:cs="PingFang SC"/>
                          \(boldTag)
                          <w:sz w:val="\(halfPts)"/>
                          <w:szCs w:val="\(halfPts)"/>
                        </w:rPr>
                        <w:t xml:space="preserve">\(escaped)</w:t>
                      </w:r>
                    </w:p>
                    """
                }
            } else {
                bodyXML += "<w:p><w:r><w:t></w:t></w:r></w:p>\n"
            }
        }

        let contentTypesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Default Extension="jpg" ContentType="image/jpeg"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
          <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
          <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
        </Types>
        """

        let rootRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
        </Relationships>
        """

        let docRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          \(relEntries.joined(separator: "\n  "))
        </Relationships>
        """

        let stylesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:docDefaults>
            <w:rPrDefault>
              <w:rPr>
                <w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="PingFang SC" w:cs="PingFang SC"/>
                <w:sz w:val="22"/>
                <w:szCs w:val="22"/>
              </w:rPr>
            </w:rPrDefault>
          </w:docDefaults>
          <w:style w:type="paragraph" w:default="1" w:styleId="Normal">
            <w:name w:val="Normal"/>
            <w:qFormat/>
          </w:style>
          <w:style w:type="paragraph" w:styleId="Heading1">
            <w:name w:val="heading 1"/>
            <w:basedOn w:val="Normal"/>
            <w:qFormat/>
            <w:pPr><w:keepNext/><w:spacing w:before="200" w:after="120"/></w:pPr>
            <w:rPr><w:b/><w:bCs/><w:sz w:val="32"/><w:szCs w:val="32"/></w:rPr>
          </w:style>
        </w:styles>
        """

        let documentXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
                    xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
                    xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing">
          <w:body>
            \(bodyXML)
            <w:sectPr>
              <w:pgSz w:w="11906" w:h="16838"/>
              <w:pgMar w:top="1134" w:right="1134" w:bottom="1134" w:left="1134" w:header="708" w:footer="708" w:gutter="0"/>
            </w:sectPr>
          </w:body>
        </w:document>
        """

        let corePropsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
                           xmlns:dc="http://purl.org/dc/elements/1.1/">
          <dc:title>\(xmlEscape(title))</dc:title>
          <dc:creator>PDF 工坊</dc:creator>
        </cp:coreProperties>
        """

        zip.addTextEntry(path: "[Content_Types].xml", text: contentTypesXML)
        zip.addTextEntry(path: "_rels/.rels", text: rootRelsXML)
        zip.addTextEntry(path: "docProps/core.xml", text: corePropsXML)
        zip.addTextEntry(path: "word/_rels/document.xml.rels", text: docRelsXML)
        zip.addTextEntry(path: "word/styles.xml", text: stylesXML)
        zip.addTextEntry(path: "word/document.xml", text: documentXML)

        try zip.write(to: outputURL)
    }

    // MARK: - 2. 生成标准 PowerPoint (.pptx)

    private static func buildPPTX(
        pages: [ExtractedPage],
        title: String,
        options: ConvertOptions,
        outputURL: URL
    ) throws {
        var zip = ZipWriter()

        // 计算幻灯片画布尺寸（EMU，1 inch = 914400 EMU，1 pt = 12700 EMU）
        let slideSizeEMU: (cx: Int64, cy: Int64)
        switch options.slideAspectRatio {
        case .widescreen16x9:
            slideSizeEMU = (12_192_000, 6_858_000) // 13.333" x 7.5"
        case .standard4x3:
            slideSizeEMU = (9_144_000, 6_858_000)  // 10" x 7.5"
        case .autoFromDocument:
            let firstSize = pages.first?.pageSizePt ?? CGSize(width: 960, height: 540)
            let ratio = Double(firstSize.width) / max(1.0, Double(firstSize.height))
            if ratio >= 1.0 {
                // 横版：固定宽 13.333"（12192000 EMU），高按文档原比例
                let cx: Int64 = 12_192_000
                let cy = max(4_572_000, min(12_192_000, Int64((Double(cx) / ratio).rounded())))
                slideSizeEMU = (cx, cy)
            } else {
                // 竖版：固定高 10"（9144000 EMU），宽按文档原比例
                let cy: Int64 = 9_144_000
                let cx = max(4_572_000, min(9_144_000, Int64((Double(cy) * ratio).rounded())))
                slideSizeEMU = (cx, cy)
            }
        }

        var slideOverrides: [String] = []
        var presRels: [String] = [
            "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster\" Target=\"slideMasters/slideMaster1.xml\"/>"
        ]
        var sldIdEntries: [String] = []

        for (idx, page) in pages.enumerated() {
            let slideNum = idx + 1
            let slideRelId = "rId\(slideNum + 1)"
            let slideId = 256 + idx

            slideOverrides.append(
                "<Override PartName=\"/ppt/slides/slide\(slideNum).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>"
            )
            presRels.append(
                "<Relationship Id=\"\(slideRelId)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide\" Target=\"slides/slide\(slideNum).xml\"/>"
            )
            sldIdEntries.append("<p:sldId id=\"\(slideId)\" r:id=\"\(slideRelId)\"/>")

            var slideRels: [String] = [
                "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout\" Target=\"../slideLayouts/slideLayout1.xml\"/>"
            ]

            let shapesXML: String
            let useImage = (options.contentMode == .preserveLayout) || page.paragraphs.isEmpty

            if useImage, let imgData = page.jpegData {
                let imgName = "slide\(slideNum).jpg"
                zip.addEntry(path: "ppt/media/\(imgName)", data: imgData, compress: false)
                slideRels.append(
                    "<Relationship Id=\"rId2\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"../media/\(imgName)\"/>"
                )

                // 按画布等比居中铺满
                let imgRatio = Double(page.pageSizePt.width) / max(1.0, Double(page.pageSizePt.height))
                let canvasRatio = Double(slideSizeEMU.cx) / max(1.0, Double(slideSizeEMU.cy))
                let drawCX: Int64
                let drawCY: Int64
                if imgRatio >= canvasRatio {
                    drawCX = slideSizeEMU.cx
                    drawCY = Int64((Double(drawCX) / max(0.1, imgRatio)).rounded())
                } else {
                    drawCY = slideSizeEMU.cy
                    drawCX = Int64((Double(drawCY) * imgRatio).rounded())
                }
                let offX = (slideSizeEMU.cx - drawCX) / 2
                let offY = (slideSizeEMU.cy - drawCY) / 2

                shapesXML = """
                <p:pic>
                  <p:nvPicPr>
                    <p:cNvPr id="2" name="Page \(page.pageNumber)"/>
                    <p:cNvPicPr><a:picLocks noChangeAspect="1"/></p:cNvPicPr>
                    <p:nvPr/>
                  </p:nvPicPr>
                  <p:blipFill>
                    <a:blip r:embed="rId2"/>
                    <a:stretch><a:fillRect/></a:stretch>
                  </p:blipFill>
                  <p:spPr>
                    <a:xfrm><a:off x="\(offX)" y="\(offY)"/><a:ext cx="\(drawCX)" cy="\(drawCY)"/></a:xfrm>
                    <a:prstGeom prst="rect"><a:avLst/></a:prstGeom>
                  </p:spPr>
                </p:pic>
                """
            } else {
                // 可编辑文本框模式：自动分离标题与正文段落
                let marginX = slideSizeEMU.cx / 16
                let contentW = slideSizeEMU.cx - marginX * 2

                let titlePara = page.paragraphs.first(where: \.isHeading) ?? page.paragraphs.first
                let bodyParas: [TextParagraph]
                if let first = page.paragraphs.first, first.text == titlePara?.text {
                    bodyParas = Array(page.paragraphs.dropFirst())
                } else {
                    bodyParas = page.paragraphs
                }

                var boxes = ""
                var nextShapeId = 2

                if let titleText = titlePara?.text, !titleText.isEmpty {
                    let titleH = slideSizeEMU.cy / 7
                    boxes += makePPTTextBoxXML(
                        id: nextShapeId,
                        name: "Title",
                        x: marginX,
                        y: slideSizeEMU.cy / 18,
                        cx: contentW,
                        cy: titleH,
                        paragraphs: [TextParagraph(text: titleText, isHeading: true, fontSizePt: 26, isBold: true)]
                    )
                    nextShapeId += 1
                }

                if !bodyParas.isEmpty {
                    let bodyY = slideSizeEMU.cy / 5
                    let bodyH = slideSizeEMU.cy - bodyY - (slideSizeEMU.cy / 18)
                    let normalizedBody = bodyParas.map {
                        TextParagraph(
                            text: $0.text,
                            isHeading: $0.isHeading,
                            fontSizePt: max(14.0, min(22.0, $0.fontSizePt * 1.25)),
                            isBold: $0.isBold
                        )
                    }
                    boxes += makePPTTextBoxXML(
                        id: nextShapeId,
                        name: "Body",
                        x: marginX,
                        y: bodyY,
                        cx: contentW,
                        cy: bodyH,
                        paragraphs: normalizedBody
                    )
                }
                shapesXML = boxes
            }

            let slideXML = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                   xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
                   xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
              <p:cSld>
                <p:bg>
                  <p:bgPr>
                    <a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill>
                    <a:effectLst/>
                  </p:bgPr>
                </p:bg>
                <p:spTree>
                  <p:nvGrpSpPr>
                    <p:cNvPr id="1" name=""/>
                    <p:cNvGrpSpPr/>
                    <p:nvPr/>
                  </p:nvGrpSpPr>
                  <p:grpSpPr>
                    <a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm>
                  </p:grpSpPr>
                  \(shapesXML)
                </p:spTree>
              </p:cSld>
              <p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>
            </p:sld>
            """

            let slideRelsXML = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
              \(slideRels.joined(separator: "\n  "))
            </Relationships>
            """

            zip.addTextEntry(path: "ppt/slides/slide\(slideNum).xml", text: slideXML)
            zip.addTextEntry(path: "ppt/slides/_rels/slide\(slideNum).xml.rels", text: slideRelsXML)
        }

        let contentTypesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Default Extension="jpg" ContentType="image/jpeg"/>
          <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>
          <Override PartName="/ppt/slideMasters/slideMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"/>
          <Override PartName="/ppt/slideLayouts/slideLayout1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/>
          <Override PartName="/ppt/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/>
          <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
          \(slideOverrides.joined(separator: "\n  "))
        </Types>
        """

        let rootRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
        </Relationships>
        """

        let presentationXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:presentation xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
                        xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
          <p:sldMasterIdLst>
            <p:sldMasterId id="2147483648" r:id="rId1"/>
          </p:sldMasterIdLst>
          <p:sldIdLst>
            \(sldIdEntries.joined(separator: "\n    "))
          </p:sldIdLst>
          <p:sldSz cx="\(slideSizeEMU.cx)" cy="\(slideSizeEMU.cy)"/>
          <p:notesSz cx="6858000" cy="9144000"/>
        </p:presentation>
        """

        let presentationRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          \(presRels.joined(separator: "\n  "))
        </Relationships>
        """

        let slideMasterXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sldMaster xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                     xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
                     xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
          <p:cSld>
            <p:bg>
              <p:bgRef idx="1001"><a:schemeClr val="bg1"/></p:bgRef>
            </p:bg>
            <p:spTree>
              <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
              <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
            </p:spTree>
          </p:cSld>
          <p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>
          <p:sldLayoutIdLst>
            <p:sldLayoutId id="2147483649" r:id="rId1"/>
          </p:sldLayoutIdLst>
        </p:sldMaster>
        """

        let slideMasterRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme" Target="../theme/theme1.xml"/>
        </Relationships>
        """

        let slideLayoutXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sldLayout xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                     xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
                     xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"
                     type="blank" preserve="1">
          <p:cSld name="Blank">
            <p:spTree>
              <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
              <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
            </p:spTree>
          </p:cSld>
          <p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>
        </p:sldLayout>
        """

        let slideLayoutRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" Target="../slideMasters/slideMaster1.xml"/>
        </Relationships>
        """

        let themeXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Office Theme">
          <a:themeElements>
            <a:clrScheme name="Office">
              <a:dk1><a:sysClr val="windowText" lastClr="000000"/></a:dk1>
              <a:lt1><a:sysClr val="window" lastClr="FFFFFF"/></a:lt1>
              <a:dk2><a:srgbClr val="1F497D"/></a:dk2>
              <a:lt2><a:srgbClr val="EEECE1"/></a:lt2>
              <a:accent1><a:srgbClr val="4F81BD"/></a:accent1>
              <a:accent2><a:srgbClr val="C0504D"/></a:accent2>
              <a:accent3><a:srgbClr val="9BBB59"/></a:accent3>
              <a:accent4><a:srgbClr val="8064A2"/></a:accent4>
              <a:accent5><a:srgbClr val="4BACC6"/></a:accent5>
              <a:accent6><a:srgbClr val="F79646"/></a:accent6>
              <a:hlink><a:srgbClr val="0000FF"/></a:hlink>
              <a:folHlink><a:srgbClr val="800080"/></a:folHlink>
            </a:clrScheme>
            <a:fontScheme name="Office">
              <a:majorFont><a:latin typeface="Calibri"/><a:ea typeface="PingFang SC"/><a:cs typeface=""/></a:majorFont>
              <a:minorFont><a:latin typeface="Calibri"/><a:ea typeface="PingFang SC"/><a:cs typeface=""/></a:minorFont>
            </a:fontScheme>
            <a:fmtScheme name="Office">
              <a:fillStyleLst>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
              </a:fillStyleLst>
              <a:lnStyleLst>
                <a:ln w="9525"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>
                <a:ln w="25400"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>
                <a:ln w="38100"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>
              </a:lnStyleLst>
              <a:effectStyleLst>
                <a:effectStyle><a:effectLst/></a:effectStyle>
                <a:effectStyle><a:effectLst/></a:effectStyle>
                <a:effectStyle><a:effectLst/></a:effectStyle>
              </a:effectStyleLst>
              <a:bgFillStyleLst>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
              </a:bgFillStyleLst>
            </a:fmtScheme>
          </a:themeElements>
        </a:theme>
        """

        let corePropsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
                           xmlns:dc="http://purl.org/dc/elements/1.1/">
          <dc:title>\(xmlEscape(title))</dc:title>
          <dc:creator>PDF 工坊</dc:creator>
        </cp:coreProperties>
        """

        zip.addTextEntry(path: "[Content_Types].xml", text: contentTypesXML)
        zip.addTextEntry(path: "_rels/.rels", text: rootRelsXML)
        zip.addTextEntry(path: "docProps/core.xml", text: corePropsXML)
        zip.addTextEntry(path: "ppt/presentation.xml", text: presentationXML)
        zip.addTextEntry(path: "ppt/_rels/presentation.xml.rels", text: presentationRelsXML)
        zip.addTextEntry(path: "ppt/slideMasters/slideMaster1.xml", text: slideMasterXML)
        zip.addTextEntry(path: "ppt/slideMasters/_rels/slideMaster1.xml.rels", text: slideMasterRelsXML)
        zip.addTextEntry(path: "ppt/slideLayouts/slideLayout1.xml", text: slideLayoutXML)
        zip.addTextEntry(path: "ppt/slideLayouts/_rels/slideLayout1.xml.rels", text: slideLayoutRelsXML)
        zip.addTextEntry(path: "ppt/theme/theme1.xml", text: themeXML)

        try zip.write(to: outputURL)
    }

    private static func makePPTTextBoxXML(
        id: Int,
        name: String,
        x: Int64,
        y: Int64,
        cx: Int64,
        cy: Int64,
        paragraphs: [TextParagraph]
    ) -> String {
        var pXML = ""
        for para in paragraphs {
            let szHundredths = max(1000, min(4400, Int((para.fontSizePt * 100.0).rounded())))
            let boldAttr = para.isBold ? " b=\"1\"" : ""
            pXML += """
            <a:p>
              <a:pPr algn="l"><a:spcAft><a:spcPts val="600"/></a:spcAft></a:pPr>
              <a:r>
                <a:rPr lang="zh-CN" sz="\(szHundredths)"\(boldAttr) dirty="0">
                  <a:solidFill><a:srgbClr val="1F2328"/></a:solidFill>
                  <a:latin typeface="Calibri"/>
                  <a:ea typeface="PingFang SC"/>
                </a:rPr>
                <a:t>\(xmlEscape(para.text))</a:t>
              </a:r>
            </a:p>
            """
        }

        return """
        <p:sp>
          <p:nvSpPr>
            <p:cNvPr id="\(id)" name="\(xmlEscape(name))"/>
            <p:cNvSpPr txBox="1"/>
            <p:nvPr/>
          </p:nvSpPr>
          <p:spPr>
            <a:xfrm><a:off x="\(x)" y="\(y)"/><a:ext cx="\(cx)" cy="\(cy)"/></a:xfrm>
            <a:prstGeom prst="rect"><a:avLst/></a:prstGeom>
            <a:noFill/>
          </p:spPr>
          <p:txBody>
            <a:bodyPr wrap="square" rtlCol="0"><a:normAutofit/></a:bodyPr>
            <a:lstStyle/>
            \(pXML)
          </p:txBody>
        </p:sp>
        """
    }

    // MARK: - 3. 生成 OpenDocument Text (.odt)

    private static func buildODT(
        pages: [ExtractedPage],
        title: String,
        options: ConvertOptions,
        outputURL: URL
    ) throws {
        var zip = ZipWriter()
        // ODF 规范要求 mimetype 必须是归档第一个条目且采用 STORE 无压缩
        zip.addTextEntry(path: "mimetype", text: "application/vnd.oasis.opendocument.text", compress: false)

        var manifestEntries: [String] = [
            "<manifest:file-entry manifest:full-path=\"/\" manifest:media-type=\"application/vnd.oasis.opendocument.text\"/>",
            "<manifest:file-entry manifest:full-path=\"content.xml\" manifest:media-type=\"text/xml\"/>",
            "<manifest:file-entry manifest:full-path=\"styles.xml\" manifest:media-type=\"text/xml\"/>"
        ]

        var bodyXML = ""
        let maxWcm = 16.5
        let maxHcm = 24.5

        for (idx, page) in pages.enumerated() {
            let needBreak = idx > 0
            let useImage = (options.contentMode == .preserveLayout) || page.paragraphs.isEmpty

            if useImage, let imgData = page.jpegData {
                let imgPath = "Pictures/page\(idx + 1).jpg"
                zip.addEntry(path: imgPath, data: imgData, compress: false)
                manifestEntries.append(
                    "<manifest:file-entry manifest:full-path=\"\(imgPath)\" manifest:media-type=\"image/jpeg\"/>"
                )

                let ratio = Double(page.pageSizePt.width) / max(1.0, Double(page.pageSizePt.height))
                var wCm = min(maxWcm, Double(page.pageSizePt.width) * 2.54 / 72.0)
                var hCm = wCm / max(0.1, ratio)
                if hCm > maxHcm {
                    hCm = maxHcm
                    wCm = hCm * ratio
                }
                let pStyle = needBreak ? "PBreak" : "PNormal"
                bodyXML += """
                <text:p text:style-name="\(pStyle)">
                  <draw:frame draw:name="Page\(page.pageNumber)" text:anchor-type="as-char" svg:width="\(String(format: "%.2fcm", wCm))" svg:height="\(String(format: "%.2fcm", hCm))">
                    <draw:image xlink:href="\(imgPath)" xlink:type="simple" xlink:show="embed" xlink:actuate="onLoad"/>
                  </draw:frame>
                </text:p>
                """
            } else if !page.paragraphs.isEmpty {
                for (pIdx, para) in page.paragraphs.enumerated() {
                    let isFirstOnNewPage = needBreak && pIdx == 0
                    if para.isHeading {
                        let hStyle = isFirstOnNewPage ? "H1Break" : "H1"
                        bodyXML += "<text:h text:style-name=\"\(hStyle)\" text:outline-level=\"1\">\(xmlEscape(para.text))</text:h>\n"
                    } else {
                        let pStyle = isFirstOnNewPage ? "PBreak" : "PNormal"
                        bodyXML += "<text:p text:style-name=\"\(pStyle)\">\(xmlEscape(para.text))</text:p>\n"
                    }
                }
            } else {
                let pStyle = needBreak ? "PBreak" : "PNormal"
                bodyXML += "<text:p text:style-name=\"\(pStyle)\"/>\n"
            }
        }

        let stylesXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-styles xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                                xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0"
                                xmlns:fo="urn:oasis:names:tc:opendocument:xmlns:xsl-fo-compatible:1.0"
                                office:version="1.2">
          <office:automatic-styles>
            <style:page-layout style:name="pm1">
              <style:page-layout-properties fo:page-width="21cm" fo:page-height="29.7cm" fo:margin-top="2cm" fo:margin-bottom="2cm" fo:margin-left="2cm" fo:margin-right="2cm"/>
            </style:page-layout>
          </office:automatic-styles>
          <office:master-styles>
            <style:master-page style:name="Standard" style:page-layout-name="pm1"/>
          </office:master-styles>
        </office:document-styles>
        """

        let contentXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                                 xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0"
                                 xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"
                                 xmlns:draw="urn:oasis:names:tc:opendocument:xmlns:drawing:1.0"
                                 xmlns:svg="urn:oasis:names:tc:opendocument:xmlns:svg-compatible:1.0"
                                 xmlns:xlink="http://www.w3.org/1999/xlink"
                                 xmlns:fo="urn:oasis:names:tc:opendocument:xmlns:xsl-fo-compatible:1.0"
                                 office:version="1.2">
          <office:automatic-styles>
            <style:style style:name="PNormal" style:family="paragraph">
              <style:paragraph-properties fo:margin-bottom="0.2cm" fo:line-height="135%"/>
              <style:text-properties fo:font-size="11pt" style:font-name-asian="PingFang SC"/>
            </style:style>
            <style:style style:name="PBreak" style:family="paragraph">
              <style:paragraph-properties fo:break-before="page" fo:margin-bottom="0.2cm" fo:line-height="135%"/>
              <style:text-properties fo:font-size="11pt" style:font-name-asian="PingFang SC"/>
            </style:style>
            <style:style style:name="H1" style:family="paragraph">
              <style:paragraph-properties fo:margin-top="0.3cm" fo:margin-bottom="0.25cm"/>
              <style:text-properties fo:font-size="16pt" fo:font-weight="bold" style:font-name-asian="PingFang SC"/>
            </style:style>
            <style:style style:name="H1Break" style:family="paragraph">
              <style:paragraph-properties fo:break-before="page" fo:margin-top="0.3cm" fo:margin-bottom="0.25cm"/>
              <style:text-properties fo:font-size="16pt" fo:font-weight="bold" style:font-name-asian="PingFang SC"/>
            </style:style>
          </office:automatic-styles>
          <office:body>
            <office:text>
              \(bodyXML)
            </office:text>
          </office:body>
        </office:document-content>
        """

        let manifestXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2">
          \(manifestEntries.joined(separator: "\n  "))
        </manifest:manifest>
        """

        _ = title
        zip.addTextEntry(path: "styles.xml", text: stylesXML)
        zip.addTextEntry(path: "content.xml", text: contentXML)
        zip.addTextEntry(path: "META-INF/manifest.xml", text: manifestXML)

        try zip.write(to: outputURL)
    }

    // MARK: - 4. 生成 RTF 富文本 (.rtf)

    private static func buildRTF(pages: [ExtractedPage], outputURL: URL) throws {
        let combined = NSMutableAttributedString()
        let bodyFont = NSFont(name: "PingFang SC", size: 11.5) ?? NSFont.systemFont(ofSize: 11.5)
        let headingFont = NSFont(name: "PingFang SC Semibold", size: 16) ?? NSFont.boldSystemFont(ofSize: 16)

        for (idx, page) in pages.enumerated() {
            if idx > 0 {
                // 标准分页符 U+000C
                combined.append(NSAttributedString(string: "\u{000C}"))
            }

            if page.paragraphs.isEmpty {
                let placeholder = NSAttributedString(
                    string: "（第 \(page.pageNumber) 页为纯图像页，建议使用 Word/PPT 保真模式或开启扫描 OCR）\n",
                    attributes: [.font: bodyFont, .foregroundColor: NSColor.darkGray]
                )
                combined.append(placeholder)
            } else {
                for para in page.paragraphs {
                    let style = NSMutableParagraphStyle()
                    style.lineSpacing = 4
                    style.paragraphSpacing = para.isHeading ? 10 : 6
                    let font = para.isHeading ? headingFont : bodyFont
                    let line = NSAttributedString(
                        string: para.text + "\n",
                        attributes: [
                            .font: font,
                            .foregroundColor: NSColor.black,
                            .paragraphStyle: style
                        ]
                    )
                    combined.append(line)
                }
            }
        }

        let rtfData = try combined.data(
            from: NSRange(location: 0, length: combined.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        try rtfData.write(to: outputURL, options: .atomic)
    }

    // MARK: - 5. 生成单文件自包含 HTML (.html)

    private static func buildHTML(
        pages: [ExtractedPage],
        title: String,
        options: ConvertOptions,
        outputURL: URL
    ) throws {
        var sections = ""

        for page in pages {
            let useImage = (options.contentMode == .preserveLayout) || page.paragraphs.isEmpty
            sections += "<section class=\"page\">\n"
            sections += "  <div class=\"page-meta\">第 \(page.pageNumber) 页</div>\n"

            if useImage, let imgData = page.jpegData {
                let b64 = imgData.base64EncodedString()
                sections += "  <img class=\"page-img\" src=\"data:image/jpeg;base64,\(b64)\" alt=\"第 \(page.pageNumber) 页\"/>\n"
            } else if !page.paragraphs.isEmpty {
                for para in page.paragraphs {
                    let escaped = xmlEscape(para.text)
                    if para.isHeading {
                        sections += "  <h2>\(escaped)</h2>\n"
                    } else {
                        sections += "  <p>\(escaped)</p>\n"
                    }
                }
            } else {
                sections += "  <p class=\"empty\">（空白页）</p>\n"
            }
            sections += "</section>\n"
        }

        let html = """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
          <meta charset="UTF-8">
          <meta name="viewport" content="width=device-width, initial-scale=1.0">
          <title>\(xmlEscape(title))</title>
          <style>
            body {
              margin: 0;
              padding: 28px 16px;
              background: #f3f4f6;
              color: #1f2328;
              font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Microsoft YaHei", sans-serif;
              line-height: 1.7;
            }
            .page {
              max-width: 820px;
              margin: 0 auto 24px auto;
              padding: 36px 42px;
              background: #ffffff;
              border-radius: 8px;
              box-shadow: 0 2px 10px rgba(0,0,0,0.06);
              page-break-after: always;
            }
            .page-meta {
              font-size: 12px;
              color: #8c959f;
              margin-bottom: 14px;
              border-bottom: 1px solid #eaeef2;
              padding-bottom: 6px;
            }
            h2 { font-size: 1.28em; margin: 14px 0 8px 0; }
            p { margin: 0 0 10px 0; white-space: pre-wrap; }
            .page-img { width: 100%; height: auto; display: block; border: 1px solid #eee; }
            .empty { color: #8c959f; font-style: italic; }
            @media print {
              body { background: #fff; padding: 0; }
              .page { box-shadow: none; margin: 0; padding: 16px; border-radius: 0; }
            }
          </style>
        </head>
        <body>
        \(sections)
        </body>
        </html>
        """

        try html.write(to: outputURL, atomically: true, encoding: .utf8)
    }

    // MARK: - 6. 生成 Markdown (.md)

    private static func buildMarkdown(
        pages: [ExtractedPage],
        title: String,
        outputURL: URL
    ) throws {
        var lines: [String] = ["# \(title)", ""]
        for (idx, page) in pages.enumerated() {
            if pages.count > 1 {
                if idx > 0 { lines.append("---") }
                lines.append("## 第 \(page.pageNumber) 页")
                lines.append("")
            }
            if page.paragraphs.isEmpty {
                lines.append("_（第 \(page.pageNumber) 页未检测到文字内容）_")
                lines.append("")
            } else {
                for para in page.paragraphs {
                    if para.isHeading {
                        lines.append("### \(para.text)")
                    } else {
                        lines.append(para.text)
                    }
                    lines.append("")
                }
            }
        }
        try lines.joined(separator: "\n").write(to: outputURL, atomically: true, encoding: .utf8)
    }

    // MARK: - 7. 生成纯文本 (.txt)

    private static func buildPlainText(pages: [ExtractedPage], outputURL: URL) throws {
        var sections: [String] = []
        for page in pages {
            var block = ""
            if pages.count > 1 {
                block += "========== 第 \(page.pageNumber) 页 ==========\n"
            }
            if page.paragraphs.isEmpty {
                block += "（本页未检测到文字内容）"
            } else {
                block += page.paragraphs.map(\.text).joined(separator: "\n")
            }
            sections.append(block)
        }
        try sections.joined(separator: "\n\n").write(to: outputURL, atomically: true, encoding: .utf8)
    }

    // MARK: - XML 安全清洗与转义

    /// 规范化 PDF 连字/康熙部首并过滤 XML 1.0 非法控制字符，防止 Word/PPT/ODT 打开报错或搜索不到文字
    private static func sanitizeXMLText(_ text: String) -> String {
        let normalized = text.precomposedStringWithCompatibilityMapping
        var result = ""
        result.reserveCapacity(normalized.count)
        for scalar in normalized.unicodeScalars {
            let v = scalar.value
            let isValidXML10 = (v == 0x09 || v == 0x0A || v == 0x0D)
                || (v >= 0x20 && v <= 0xD7FF)
                || (v >= 0xE000 && v <= 0xFFFD)
                || (v >= 0x10000 && v <= 0x10FFFF)
            if isValidXML10 {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func xmlEscape(_ text: String) -> String {
        sanitizeXMLText(text)
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
