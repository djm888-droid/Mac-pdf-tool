import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// 拆分操作结果
struct SplitResult: Sendable {
    let outputDirectory: URL
    let generatedFiles: [URL]
    let totalPagesExported: Int
}

/// 合并操作结果
struct MergeResult: Sendable {
    let outputURL: URL
    let sourceFileCount: Int
    let totalPageCount: Int
}

/// PDF 核心处理引擎（拆分 / 多格式合并 / 高清渲染）
enum PDFProcessor {

    private static let a4PortraitSize = CGSize(width: 595.28, height: 841.89)
    private static let a4LandscapeSize = CGSize(width: 841.89, height: 595.28)

    // MARK: - 拆分 PDF

    static func splitPDF(
        sourceURL: URL,
        outputDirectory: URL,
        options: SplitOptions,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) throws -> SplitResult {
        guard let document = PDFDocument(url: sourceURL), document.pageCount > 0 else {
            throw PDFToolError.invalidSourcePDF(sourceURL.lastPathComponent)
        }

        let totalPages = document.pageCount
        let baseName = sanitizePrefix(
            options.filenamePrefix.isEmpty
                ? sourceURL.deletingPathExtension().lastPathComponent
                : options.filenamePrefix
        )

        let targetDir: URL
        if options.createSubfolder {
            targetDir = try makeUniqueSubdirectory(in: outputDirectory, baseName: "\(baseName)_拆分")
        } else {
            targetDir = outputDirectory
        }

        let digitWidth = max(2, String(totalPages).count)
        var generatedFiles: [URL] = []

        switch options.mode {
        case .singlePages:
            let pageNumbers = Array(1...totalPages)
            generatedFiles = try exportSinglePages(
                document: document,
                pageNumbers: pageNumbers,
                baseName: baseName,
                digitWidth: digitWidth,
                format: options.singlePageFormat,
                dpi: CGFloat(options.dpi.rawValue),
                jpegQuality: options.jpegQuality,
                targetDir: targetDir,
                onProgress: onProgress
            )
            return SplitResult(
                outputDirectory: targetDir,
                generatedFiles: generatedFiles,
                totalPagesExported: pageNumbers.count
            )

        case .pageRanges:
            let segments = try PageRangeParser.parse(options.rangeText, totalPages: totalPages)

            if options.rangeGrouping == .singlePageFiles {
                var pageNumbers: [Int] = []
                for segment in segments {
                    pageNumbers.append(contentsOf: segment.pages)
                }
                generatedFiles = try exportSinglePages(
                    document: document,
                    pageNumbers: pageNumbers,
                    baseName: baseName,
                    digitWidth: digitWidth,
                    format: options.singlePageFormat,
                    dpi: CGFloat(options.dpi.rawValue),
                    jpegQuality: options.jpegQuality,
                    targetDir: targetDir,
                    onProgress: onProgress
                )
                return SplitResult(
                    outputDirectory: targetDir,
                    generatedFiles: generatedFiles,
                    totalPagesExported: pageNumbers.count
                )
            } else {
                var exportedPages = 0
                let totalSegments = segments.count
                for (index, segment) in segments.enumerated() {
                    try autoreleasepool {
                        onProgress(
                            Double(index) / Double(max(1, totalSegments)),
                            "正在生成第 \(index + 1)/\(totalSegments) 份（第 \(segment.label) 页）..."
                        )
                        let fileName = "\(baseName)_第\(segment.label)页.pdf"
                        let destURL = uniqueFileURL(in: targetDir, fileName: fileName)
                        try exportPDFSubset(document: document, pageNumbers: segment.pages, to: destURL)
                        generatedFiles.append(destURL)
                        exportedPages += segment.pages.count
                    }
                }
                onProgress(1.0, "拆分完成")
                return SplitResult(
                    outputDirectory: targetDir,
                    generatedFiles: generatedFiles,
                    totalPagesExported: exportedPages
                )
            }

        case .fixedChunk:
            guard options.chunkSize >= 1 else {
                throw PDFToolError.invalidChunkSize
            }
            var chunks: [PageRangeSegment] = []
            var start = 1
            while start <= totalPages {
                let end = min(start + options.chunkSize - 1, totalPages)
                chunks.append(PageRangeSegment(start: start, end: end))
                start = end + 1
            }

            let partWidth = max(2, String(chunks.count).count)
            for (index, chunk) in chunks.enumerated() {
                try autoreleasepool {
                    onProgress(
                        Double(index) / Double(max(1, chunks.count)),
                        "正在生成第 \(index + 1)/\(chunks.count) 份（第 \(chunk.label) 页）..."
                    )
                    let partNumber = String(format: "%0*d", partWidth, index + 1)
                    let fileName = "\(baseName)_part\(partNumber)_p\(chunk.label).pdf"
                    let destURL = uniqueFileURL(in: targetDir, fileName: fileName)
                    try exportPDFSubset(document: document, pageNumbers: chunk.pages, to: destURL)
                    generatedFiles.append(destURL)
                }
            }
            onProgress(1.0, "拆分完成")
            return SplitResult(
                outputDirectory: targetDir,
                generatedFiles: generatedFiles,
                totalPagesExported: totalPages
            )
        }
    }

    // MARK: - 多格式合并为 PDF

    static func mergeFiles(
        sourceURLs: [URL],
        outputURL: URL,
        options: MergeOptions = MergeOptions(),
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) throws -> MergeResult {
        guard !sourceURLs.isEmpty else {
            throw PDFToolError.emptyMergeList
        }
        if sourceURLs.count == 1, MergeFileKind.detect(for: sourceURLs[0]) == .pdf {
            throw PDFToolError.emptyMergeList
        }

        let mergedDocument = PDFDocument()
        // 保留所有源 PDFDocument 引用直至最终写入落盘，防止底层 CGPDFDocument 提前释放导致字体或内容流丢失
        var retainedDocuments: [PDFDocument] = []
        var insertedPages = 0
        let totalFiles = sourceURLs.count

        for (fileIndex, url) in sourceURLs.enumerated() {
            onProgress(
                Double(fileIndex) / Double(totalFiles),
                "正在处理（\(fileIndex + 1)/\(totalFiles)）：\(url.lastPathComponent)"
            )

            guard let kind = MergeFileKind.detect(for: url) else {
                throw PDFToolError.unsupportedMergeFile(url.lastPathComponent)
            }

            let sourceDoc: PDFDocument
            switch kind {
            case .pdf:
                guard let doc = PDFDocument(url: url), doc.pageCount > 0 else {
                    throw PDFToolError.invalidSourcePDF(url.lastPathComponent)
                }
                sourceDoc = doc
            case .image:
                sourceDoc = try convertImageFileToPDFDocument(from: url, layout: options.imagePageLayout)
            case .plainText:
                sourceDoc = try convertPlainTextFileToPDFDocument(from: url)
            case .richDocument:
                sourceDoc = try convertRichDocumentFileToPDFDocument(from: url)
            }

            retainedDocuments.append(sourceDoc)
            for pageIndex in 0..<sourceDoc.pageCount {
                if let page = sourceDoc.page(at: pageIndex) {
                    let copiedPage = (page.copy() as? PDFPage) ?? page
                    mergedDocument.insert(copiedPage, at: insertedPages)
                    insertedPages += 1
                }
            }
        }

        guard insertedPages > 0 else {
            throw PDFToolError.exportFailed("未能生成任何有效页面")
        }

        onProgress(0.95, "正在写入合并后的 PDF 文件...")
        let writeOK = withExtendedLifetime(retainedDocuments) {
            mergedDocument.write(to: outputURL)
        }
        guard writeOK else {
            throw PDFToolError.exportFailed("无法写入目标文件：\(outputURL.lastPathComponent)")
        }
        onProgress(1.0, "合并完成")

        return MergeResult(
            outputURL: outputURL,
            sourceFileCount: totalFiles,
            totalPageCount: insertedPages
        )
    }

    // MARK: - 缩略图渲染（用于 UI 预览）

    static func renderThumbnail(from document: PDFDocument, pageIndex: Int, maxSize: CGSize) -> NSImage? {
        guard pageIndex >= 0, pageIndex < document.pageCount,
              let page = document.page(at: pageIndex) else {
            return nil
        }
        return page.thumbnail(of: maxSize, for: .cropBox)
    }

    static func renderMergeThumbnail(for item: MergeInputItem, maxSize: CGSize) -> NSImage? {
        switch item.kind {
        case .pdf:
            guard let doc = PDFDocument(url: item.url) else { return nil }
            return renderThumbnail(from: doc, pageIndex: 0, maxSize: maxSize)

        case .image:
            guard let source = CGImageSourceCreateWithURL(item.url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(max(maxSize.width, maxSize.height) * 2)
            ]
            guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            return NSImage(cgImage: cgThumb, size: NSSize(width: cgThumb.width, height: cgThumb.height))

        case .plainText, .richDocument:
            return NSWorkspace.shared.icon(forFile: item.url.path)
        }
    }

    // MARK: - 各类文件转 PDFDocument

    /// 将图片文件（支持单帧 PNG/JPG/HEIC/WebP/BMP/GIF 以及多页 TIFF）转为 PDFDocument
    private static func convertImageFileToPDFDocument(
        from url: URL,
        layout: ImageMergePageLayout
    ) throws -> PDFDocument {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw PDFToolError.unsupportedMergeFile(url.lastPathComponent)
        }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else {
            throw PDFToolError.unsupportedMergeFile(url.lastPathComponent)
        }

        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw PDFToolError.exportFailed("无法创建图片 PDF 渲染上下文")
        }

        for index in 0..<frameCount {
            try autoreleasepool {
                guard let rawImage = CGImageSourceCreateImageAtIndex(source, index, nil) else {
                    throw PDFToolError.exportFailed("读取图片第 \(index + 1) 帧失败：\(url.lastPathComponent)")
                }

                let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                let rawOrientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
                let orientation = CGImagePropertyOrientation(rawValue: rawOrientation) ?? .up

                let cgImage = orientImageUp(rawImage, orientation: orientation)

                let rawDpiX = (props?[kCGImagePropertyDPIWidth] as? Double) ?? 72.0
                let rawDpiY = (props?[kCGImagePropertyDPIHeight] as? Double) ?? rawDpiX
                let isSwappedAxis = orientation == .left || orientation == .leftMirrored
                    || orientation == .right || orientation == .rightMirrored
                let dpiX = max(36.0, isSwappedAxis ? rawDpiY : rawDpiX)
                let dpiY = max(36.0, isSwappedAxis ? rawDpiX : rawDpiY)

                let naturalWidthPt = max(1.0, CGFloat(cgImage.width) * 72.0 / CGFloat(dpiX))
                let naturalHeightPt = max(1.0, CGFloat(cgImage.height) * 72.0 / CGFloat(dpiY))

                let pageSize: CGSize
                let drawRect: CGRect

                switch layout {
                case .originalSize:
                    pageSize = CGSize(width: naturalWidthPt, height: naturalHeightPt)
                    drawRect = CGRect(origin: .zero, size: pageSize)

                case .fitA4:
                    let isLandscape = naturalWidthPt > naturalHeightPt
                    pageSize = isLandscape ? a4LandscapeSize : a4PortraitSize
                    let margin: CGFloat = 24
                    let availW = pageSize.width - margin * 2
                    let availH = pageSize.height - margin * 2
                    let scale = min(availW / naturalWidthPt, availH / naturalHeightPt)
                    let drawW = naturalWidthPt * scale
                    let drawH = naturalHeightPt * scale
                    drawRect = CGRect(
                        x: (pageSize.width - drawW) / 2.0,
                        y: (pageSize.height - drawH) / 2.0,
                        width: drawW,
                        height: drawH
                    )
                }

                var mediaBox = CGRect(origin: .zero, size: pageSize)
                let boxData = Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size)
                let pageInfo = [kCGPDFContextMediaBox: boxData] as CFDictionary

                ctx.beginPDFPage(pageInfo)
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(mediaBox)
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: drawRect)
                ctx.endPDFPage()
            }
        }

        ctx.closePDF()

        guard let doc = PDFDocument(data: pdfData as Data), doc.pageCount > 0 else {
            throw PDFToolError.exportFailed("图片转换 PDF 失败：\(url.lastPathComponent)")
        }
        return doc
    }

    /// 校正带有 EXIF 方向标记的 CGImage 为标准正向
    private static func orientImageUp(_ image: CGImage, orientation: CGImagePropertyOrientation) -> CGImage {
        guard orientation != .up else { return image }

        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let swapped = orientation == .left || orientation == .leftMirrored
            || orientation == .right || orientation == .rightMirrored
        let outW = Int(swapped ? h : w)
        let outH = Int(swapped ? w : h)

        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }

        var transform = CGAffineTransform.identity
        switch orientation {
        case .up:
            break
        case .upMirrored:
            transform = transform.translatedBy(x: w, y: 0).scaledBy(x: -1, y: 1)
        case .down:
            transform = transform.translatedBy(x: w, y: h).rotated(by: .pi)
        case .downMirrored:
            transform = transform.translatedBy(x: 0, y: h).scaledBy(x: 1, y: -1)
        case .leftMirrored:
            transform = transform.translatedBy(x: h, y: w).scaledBy(x: -1, y: 1).rotated(by: -.pi / 2)
        case .right:
            transform = transform.translatedBy(x: 0, y: w).rotated(by: -.pi / 2)
        case .rightMirrored:
            transform = transform.scaledBy(x: -1, y: 1).rotated(by: .pi / 2)
        case .left:
            transform = transform.translatedBy(x: h, y: 0).rotated(by: .pi / 2)
        @unknown default:
            break
        }

        ctx.concatenate(transform)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    /// 将纯文本/Markdown/JSON/CSV 文件分页渲染为矢量 PDFDocument
    private static func convertPlainTextFileToPDFDocument(from url: URL) throws -> PDFDocument {
        let content = try readTextWithEncodingFallback(from: url)
        let font = NSFont(name: "PingFang SC", size: 11) ?? NSFont.systemFont(ofSize: 11)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 4.5
        paragraphStyle.paragraphSpacing = 6

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black,
            .paragraphStyle: paragraphStyle
        ]
        let attributed = NSAttributedString(string: content.isEmpty ? " " : content, attributes: attrs)
        return try paginateAttributedStringToPDFDocument(attributed)
    }

    /// 将 RTF / RTFD / HTML / DOC / DOCX 文件通过 macOS 原生排版加载并分页渲染为矢量 PDFDocument
    private static func convertRichDocumentFileToPDFDocument(from url: URL) throws -> PDFDocument {
        let ext = url.pathExtension.lowercased()
        let options: [NSAttributedString.DocumentReadingOptionKey: Any]
        switch ext {
        case "rtf":
            options = [.documentType: NSAttributedString.DocumentType.rtf]
        case "rtfd":
            options = [.documentType: NSAttributedString.DocumentType.rtfd]
        case "html", "htm":
            options = [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue
            ]
        case "doc":
            options = [.documentType: NSAttributedString.DocumentType.docFormat]
        case "docx":
            options = [.documentType: NSAttributedString.DocumentType.officeOpenXML]
        default:
            options = [:]
        }

        let attributed: NSAttributedString
        do {
            attributed = try runOnMainSync {
                try NSAttributedString(url: url, options: options, documentAttributes: nil)
            }
        } catch {
            // 若 HTML 的 WebKit XPC 服务在受限环境不可用，自动降级为进程内 HTML 排版解析
            if ext == "html" || ext == "htm" {
                attributed = try fallbackParseHTML(from: url)
            } else {
                throw error
            }
        }

        let nonEmpty = attributed.length > 0
            ? attributed
            : NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 11)])
        return try paginateAttributedStringToPDFDocument(nonEmpty)
    }

    /// 进程内 HTML 兜底解析（提取正文并保留基本分段与标题层次）
    private static func fallbackParseHTML(from url: URL) throws -> NSAttributedString {
        var html = try readTextWithEncodingFallback(from: url)
        // 移除 script / style 块
        html = html.replacingOccurrences(of: "(?is)<(script|style)[^>]*>.*?</\\1>", with: "", options: .regularExpression)
        // 块级结束标签与换行标签转为换行符
        html = html.replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        html = html.replacingOccurrences(of: "(?i)</(p|div|h1|h2|h3|h4|h5|h6|li|tr|section|article)>", with: "\n\n", options: .regularExpression)
        // 去除剩余 HTML 标签
        html = html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        // 常见 HTML 实体解码
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'")
        ]
        for (entity, replacement) in entities {
            html = html.replacingOccurrences(of: entity, with: replacement)
        }
        // 折叠多余空行
        html = html.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let font = NSFont(name: "PingFang SC", size: 11.5) ?? NSFont.systemFont(ofSize: 11.5)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 4.5
        paragraphStyle.paragraphSpacing = 6
        return NSAttributedString(
            string: html.isEmpty ? " " : html,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.black,
                .paragraphStyle: paragraphStyle
            ]
        )
    }

    private static func readTextWithEncodingFallback(from url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let encodings: [String.Encoding] = [
            .utf8,
            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))),
            .utf16,
            .unicode,
            .isoLatin1
        ]
        for encoding in encodings {
            if let text = String(data: data, encoding: encoding) {
                return text
            }
        }
        throw PDFToolError.unsupportedMergeFile(url.lastPathComponent)
    }

    /// 使用 CoreText CTFramesetter 将 NSAttributedString 按 A4 页面自动分页绘制为矢量 PDFDocument
    private static func paginateAttributedStringToPDFDocument(_ attributedString: NSAttributedString) throws -> PDFDocument {
        let pageSize = a4PortraitSize
        let marginX: CGFloat = 48
        let marginY: CGFloat = 52
        let textRect = CGRect(
            x: marginX,
            y: marginY,
            width: pageSize.width - marginX * 2,
            height: pageSize.height - marginY * 2
        )

        let pdfData = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw PDFToolError.exportFailed("无法创建文档 PDF 渲染上下文")
        }

        let framesetter = CTFramesetterCreateWithAttributedString(attributedString as CFAttributedString)
        let totalLength = attributedString.length
        var currentIndex = 0
        let framePath = CGPath(rect: textRect, transform: nil)

        while currentIndex < totalLength {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(mediaBox)

            let frame = CTFramesetterCreateFrame(
                framesetter,
                CFRange(location: currentIndex, length: 0),
                framePath,
                nil
            )
            CTFrameDraw(frame, ctx)
            ctx.endPDFPage()

            let visibleRange = CTFrameGetVisibleStringRange(frame)
            if visibleRange.length <= 0 {
                break
            }
            currentIndex += visibleRange.length
        }

        ctx.closePDF()

        guard let doc = PDFDocument(data: pdfData as Data), doc.pageCount > 0 else {
            throw PDFToolError.exportFailed("文档分页生成 PDF 失败")
        }
        return doc
    }

    private static func runOnMainSync<T>(_ work: () throws -> T) throws -> T {
        if Thread.isMainThread {
            return try work()
        }
        var result: Result<T, Error>!
        DispatchQueue.main.sync {
            result = Result { try work() }
        }
        return try result.get()
    }

    // MARK: - 内部拆分导出实现

    private static func exportSinglePages(
        document: PDFDocument,
        pageNumbers: [Int],
        baseName: String,
        digitWidth: Int,
        format: SinglePageFormat,
        dpi: CGFloat,
        jpegQuality: Double,
        targetDir: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) throws -> [URL] {
        var files: [URL] = []
        let total = pageNumbers.count

        for (index, pageNumber) in pageNumbers.enumerated() {
            try autoreleasepool {
                onProgress(
                    Double(index) / Double(max(1, total)),
                    "正在导出第 \(pageNumber) 页（\(index + 1)/\(total)）为 \(format.rawValue)..."
                )
                let paddedPage = String(format: "%0*d", digitWidth, pageNumber)
                let fileName = "\(baseName)_p\(paddedPage).\(format.fileExtension)"
                let destURL = uniqueFileURL(in: targetDir, fileName: fileName)

                guard let page = document.page(at: pageNumber - 1) else {
                    throw PDFToolError.exportFailed("读取第 \(pageNumber) 页失败")
                }

                switch format {
                case .pdf:
                    let singleDoc = PDFDocument()
                    let copiedPage = (page.copy() as? PDFPage) ?? page
                    singleDoc.insert(copiedPage, at: 0)
                    guard singleDoc.write(to: destURL) else {
                        throw PDFToolError.exportFailed("写入 \(destURL.lastPathComponent) 失败")
                    }
                case .png, .jpeg, .tiff:
                    try renderPageToImageFile(
                        page: page,
                        format: format,
                        dpi: dpi,
                        jpegQuality: jpegQuality,
                        destinationURL: destURL
                    )
                }
                files.append(destURL)
            }
        }

        onProgress(1.0, "导出完成")
        return files
    }

    private static func exportPDFSubset(
        document: PDFDocument,
        pageNumbers: [Int],
        to destinationURL: URL
    ) throws {
        let subsetDoc = PDFDocument()
        for (idx, pageNumber) in pageNumbers.enumerated() {
            guard let page = document.page(at: pageNumber - 1) else {
                throw PDFToolError.exportFailed("读取第 \(pageNumber) 页失败")
            }
            let copiedPage = (page.copy() as? PDFPage) ?? page
            subsetDoc.insert(copiedPage, at: idx)
        }
        guard subsetDoc.write(to: destinationURL) else {
            throw PDFToolError.exportFailed("写入 \(destinationURL.lastPathComponent) 失败")
        }
    }

    private static func renderPageToImageFile(
        page: PDFPage,
        format: SinglePageFormat,
        dpi: CGFloat,
        jpegQuality: Double,
        destinationURL: URL
    ) throws {
        let box = page.bounds(for: .cropBox)
        let rotation = ((page.rotation % 360) + 360) % 360
        let isRotated90 = (rotation == 90 || rotation == 270)
        let pageWidth = max(1, isRotated90 ? box.height : box.width)
        let pageHeight = max(1, isRotated90 ? box.width : box.height)

        let scale = dpi / 72.0
        let pixelWidth = max(1, Int((pageWidth * scale).rounded()))
        let pixelHeight = max(1, Int((pageHeight * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw PDFToolError.exportFailed("无法创建图像渲染上下文")
        }

        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        context.interpolationQuality = .high
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)

        context.saveGState()
        context.scaleBy(x: scale, y: scale)
        let transform = page.transform(for: .cropBox)
        context.concatenate(transform)
        page.draw(with: .cropBox, to: context)
        context.restoreGState()

        guard let cgImage = context.makeImage() else {
            throw PDFToolError.exportFailed("页面栅格化失败")
        }

        let utTypeIdentifier = format.utType.identifier as CFString
        guard let destination = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            utTypeIdentifier,
            1,
            nil
        ) else {
            throw PDFToolError.exportFailed("无法创建图片文件：\(destinationURL.lastPathComponent)")
        }

        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]

        if format == .jpeg {
            properties[kCGImageDestinationLossyCompressionQuality] = jpegQuality
        } else if format == .tiff {
            properties[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFCompression: 5
            ]
        }

        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw PDFToolError.exportFailed("写入图片失败：\(destinationURL.lastPathComponent)")
        }
    }

    // MARK: - 文件名与目录辅助

    private static func sanitizePrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalidChars = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = trimmed.components(separatedBy: invalidChars).joined(separator: "_")
        return cleaned.isEmpty ? "output" : cleaned
    }

    private static func makeUniqueSubdirectory(in parent: URL, baseName: String) throws -> URL {
        let fm = FileManager.default
        var candidate = parent.appendingPathComponent(baseName, isDirectory: true)
        var counter = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent("\(baseName)_\(counter)", isDirectory: true)
            counter += 1
        }
        try fm.createDirectory(at: candidate, withIntermediateDirectories: true)
        return candidate
    }

    private static func uniqueFileURL(in directory: URL, fileName: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(fileName)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        var counter = 2
        while fm.fileExists(atPath: candidate.path) {
            let newName = ext.isEmpty ? "\(stem)_\(counter)" : "\(stem)_\(counter).\(ext)"
            candidate = directory.appendingPathComponent(newName)
            counter += 1
        }
        return candidate
    }
}
