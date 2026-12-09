import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// 拆分模式
enum SplitMode: String, CaseIterable, Identifiable, Sendable {
    case singlePages = "按单页拆分"
    case pageRanges = "按页码范围"
    case fixedChunk = "按固定页数均分"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .singlePages:
            return "每一页导出为一个独立文件（支持 PDF / PNG / JPG / TIFF）"
        case .pageRanges:
            return "指定页码范围，如 1-3, 5, 8-10"
        case .fixedChunk:
            return "每 N 页自动拆分为一个 PDF 文件"
        }
    }
}

/// 按页码范围拆分时的输出组织方式
enum RangeOutputGrouping: String, CaseIterable, Identifiable, Sendable {
    case perRangePDF = "每个范围合并为一个 PDF"
    case singlePageFiles = "所选页面逐页生成单页文件"

    var id: String { rawValue }
}

/// 单页输出文件格式
enum SinglePageFormat: String, CaseIterable, Identifiable, Sendable {
    case pdf = "PDF"
    case png = "PNG"
    case jpeg = "JPEG"
    case tiff = "TIFF"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .pdf: return "pdf"
        case .png: return "png"
        case .jpeg: return "jpg"
        case .tiff: return "tiff"
        }
    }

    var displayDescription: String {
        switch self {
        case .pdf: return "PDF（矢量无损）"
        case .png: return "PNG（无损高清图）"
        case .jpeg: return "JPG（体积小）"
        case .tiff: return "TIFF（印刷高保真）"
        }
    }

    var isImageFormat: Bool {
        self != .pdf
    }

    var utType: UTType {
        switch self {
        case .pdf: return .pdf
        case .png: return .png
        case .jpeg: return .jpeg
        case .tiff: return .tiff
        }
    }
}

/// 图片导出清晰度（DPI）
enum ExportDPI: Int, CaseIterable, Identifiable, Sendable {
    case dpi72 = 72
    case dpi150 = 150
    case dpi200 = 200
    case dpi300 = 300

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .dpi72: return "72 DPI（轻量预览）"
        case .dpi150: return "150 DPI（标准清晰）"
        case .dpi200: return "200 DPI（推荐高清）"
        case .dpi300: return "300 DPI（打印级）"
        }
    }
}

/// 拆分配置
struct SplitOptions: Sendable {
    var mode: SplitMode = .singlePages
    var rangeText: String = ""
    var rangeGrouping: RangeOutputGrouping = .perRangePDF
    var chunkSize: Int = 2
    var singlePageFormat: SinglePageFormat = .pdf
    var dpi: ExportDPI = .dpi200
    var jpegQuality: Double = 0.90
    var filenamePrefix: String = ""
    var createSubfolder: Bool = true

    /// 当前配置是否生成单页文件（决定是否显示单页格式选项）
    var outputsSinglePageFiles: Bool {
        switch mode {
        case .singlePages:
            return true
        case .pageRanges:
            return rangeGrouping == .singlePageFiles
        case .fixedChunk:
            return false
        }
    }
}

/// 合并时图片的页面排版模式
enum ImageMergePageLayout: String, CaseIterable, Identifiable, Sendable {
    case originalSize = "按图片原尺寸（保留 DPI）"
    case fitA4 = "统一适配 A4 页面（自动方向）"

    var id: String { rawValue }
}

/// 合并配置
struct MergeOptions: Sendable {
    var imagePageLayout: ImageMergePageLayout = .originalSize
}

// MARK: - 智能方向识别与旋转纠偏模型

/// 任意小数角度旋转时的页面边缘处理模式
enum RotationEdgeMode: String, CaseIterable, Identifiable, Sendable {
    case keepPageSize = "保持原页尺寸（白底填充）"
    case fitContent = "微缩适配（完整保留四角）"

    var id: String { rawValue }
}

/// 方向与偏斜角检测来源
enum PageAngleDetectionMethod: String, Sendable, Equatable {
    case none = "未检测"
    case pdfTextVector = "矢量文字方向"
    case visionOCR = "Vision 文本行识别"
    case documentContour = "纸张边框检测"
    case projectionProfile = "投影轮廓分析"
    case manual = "手动调整"
}

/// 单页旋转纠偏状态（所有角度均为视觉顺时针方向）
struct PageRotationAdjustment: Identifiable, Equatable, Sendable {
    let pageIndex: Int
    /// 90° 倍数顺时针旋转（0 / 90 / 180 / 270）
    var quarterTurns: Int = 0
    /// 精细偏斜角顺时针微调（单位：度，如 -2.3° 表示逆时针转 2.3°）
    var fineAngle: Double = 0.0
    /// 置信度（0.0 ~ 1.0）
    var confidence: Double = 1.0
    var method: PageAngleDetectionMethod = .none
    var note: String = ""

    var id: Int { pageIndex }

    var normalizedQuarterTurns: Int {
        ((quarterTurns % 360) + 360) % 360
    }

    var totalClockwiseDegrees: Double {
        Double(normalizedQuarterTurns) + fineAngle
    }

    var hasFineAngle: Bool {
        abs(fineAngle) >= 0.05
    }

    var hasAdjustment: Bool {
        normalizedQuarterTurns != 0 || hasFineAngle
    }

    var isLosslessQuarterOnly: Bool {
        normalizedQuarterTurns != 0 && !hasFineAngle
    }

    var isLowConfidence: Bool {
        method != .none && method != .manual && confidence < 0.5
    }

    var badgeText: String {
        let q = normalizedQuarterTurns
        let hasFine = hasFineAngle
        if q == 0 && !hasFine {
            return method == .none ? "未检测" : "正常"
        }
        let fineStr = String(format: "%+.1f°", fineAngle)
        if q != 0 && hasFine {
            return "+\(q)° / \(fineStr)"
        } else if q != 0 {
            return "+\(q)°"
        } else {
            return fineStr
        }
    }
}

/// 智能纠偏检测与导出选项
struct DeskewOptions: Sendable {
    /// 是否自动检测 0° / 90° / 180° / 270° 大方向
    var detectQuarterTurns: Bool = true
    /// 是否自动检测小角度扫歪偏斜
    var detectFineSkew: Bool = true
    /// 自定义最大检测/微调角度范围（正负对称，例如 15 表示 ±15°）
    var maxSkewAngle: Double = 15.0
    /// 防抖阈值：小于该角度视为已水平
    var minSkewThreshold: Double = 0.3
    /// 任意角度旋转时的页面边缘处理方式
    var edgeMode: RotationEdgeMode = .keepPageSize
}

/// 纠偏导出结果
struct RotateExportResult: Sendable {
    let outputURL: URL
    let totalPageCount: Int
    let adjustedPageCount: Int
    let losslessPageCount: Int
    let fineAnglePageCount: Int
}

// MARK: - 办公文档格式转换模型

/// 目标导出格式（覆盖 Word、PPT 与通用办公软件兼容格式）
enum DocumentExportFormat: String, CaseIterable, Identifiable, Sendable {
    case docx = "Word 文档"
    case pptx = "PPT 演示文稿"
    case odt = "ODT 开放文档"
    case rtf = "RTF 富文本"
    case html = "HTML 网页文档"
    case markdown = "Markdown"
    case plainText = "纯文本"
    case pdf = "PDF 文档"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .docx: return "docx"
        case .pptx: return "pptx"
        case .odt: return "odt"
        case .rtf: return "rtf"
        case .html: return "html"
        case .markdown: return "md"
        case .plainText: return "txt"
        case .pdf: return "pdf"
        }
    }

    var shortBadge: String {
        ".\(fileExtension)"
    }

    var systemImage: String {
        switch self {
        case .docx: return "doc.text.fill"
        case .pptx: return "play.rectangle.fill"
        case .odt: return "doc.richtext.fill"
        case .rtf: return "text.alignleft"
        case .html: return "globe"
        case .markdown: return "number"
        case .plainText: return "doc.plaintext"
        case .pdf: return "doc.fill"
        }
    }

    var compatibilityHint: String {
        switch self {
        case .docx:
            return "通用 OOXML 标准，兼容 Microsoft Word、WPS、Apple Pages、LibreOffice"
        case .pptx:
            return "通用演示文稿标准，兼容 PowerPoint、WPS 演示、Apple Keynote、LibreOffice"
        case .odt:
            return "ISO 开放办公文档标准，兼容 LibreOffice、WPS、Microsoft Word、Google Docs"
        case .rtf:
            return "全平台经典富文本格式，兼容 macOS 文本编辑、Word、WPS、Pages"
        case .html:
            return "单文件自包含网页，兼容任意浏览器、Word、WPS 及邮件客户端"
        case .markdown:
            return "通用结构化文本，适合导入 Notion、Obsidian、飞书、语雀、Typora"
        case .plainText:
            return "轻量 UTF-8 纯文本（带页码分隔），所有设备均可直接查看"
        case .pdf:
            return "跨平台固定版式标准，支持将 Word/图片/文档转换为 PDF"
        }
    }

    var utType: UTType {
        switch self {
        case .docx:
            return UTType(filenameExtension: "docx") ?? .data
        case .pptx:
            return UTType(filenameExtension: "pptx") ?? .data
        case .odt:
            return UTType(filenameExtension: "odt") ?? .data
        case .rtf:
            return .rtf
        case .html:
            return .html
        case .markdown:
            return UTType(filenameExtension: "md") ?? .plainText
        case .plainText:
            return .plainText
        case .pdf:
            return .pdf
        }
    }

    /// 是否支持「可编辑内容 / 原版样式保真」两种模式切换
    var supportsContentMode: Bool {
        switch self {
        case .docx, .pptx, .odt, .html:
            return true
        case .rtf, .markdown, .plainText, .pdf:
            return false
        }
    }

    /// 默认推荐的内容转换模式
    var defaultContentMode: ConvertContentMode {
        switch self {
        case .pptx:
            return .preserveLayout
        default:
            return .editableText
        }
    }

    /// 是否支持对无文字扫描页启用 Vision OCR 提取文字
    var supportsOCR: Bool {
        switch self {
        case .pdf:
            return false
        default:
            return true
        }
    }
}

/// 办公格式导出内容模式
enum ConvertContentMode: String, CaseIterable, Identifiable, Sendable {
    case editableText = "可编辑内容（提取文字排版）"
    case preserveLayout = "原版样式保真（高清整页嵌入）"

    var id: String { rawValue }

    var detail: String {
        switch self {
        case .editableText:
            return "提取文本与段落供办公软件直接编辑；无文字扫描页可自动 OCR 或嵌入原图"
        case .preserveLayout:
            return "将每页高清渲染后嵌入文档/幻灯片，100% 保留复杂图表、表格与原排版"
        }
    }
}

/// PPT 幻灯片画布比例
enum PPTSlideAspectRatio: String, CaseIterable, Identifiable, Sendable {
    case autoFromDocument = "自适应文档页面比例"
    case widescreen16x9 = "标准 16:9 宽屏"
    case standard4x3 = "传统 4:3 标准"

    var id: String { rawValue }
}

/// 文档转换配置
struct ConvertOptions: Sendable {
    var targetFormat: DocumentExportFormat = .docx
    var contentMode: ConvertContentMode = .editableText
    var slideAspectRatio: PPTSlideAspectRatio = .autoFromDocument
    var imageDPI: ExportDPI = .dpi200
    var enableOCRForScannedPages: Bool = true
    var pageRangeText: String = ""
}

/// 文档转换结果
struct ConvertResult: Sendable {
    let outputURL: URL
    let format: DocumentExportFormat
    let processedPageCount: Int
    let ocrPageCount: Int
}

/// 合并支持的文件大类
enum MergeFileKind: String, Sendable, Hashable {
    case pdf
    case image
    case plainText
    case richDocument

    static let pdfExtensions: Set<String> = ["pdf"]
    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "heic", "heif", "bmp", "gif", "webp"
    ]
    static let plainTextExtensions: Set<String> = [
        "txt", "md", "markdown", "csv", "json", "xml", "log", "yaml", "yml"
    ]
    static let richDocumentExtensions: Set<String> = [
        "rtf", "rtfd", "html", "htm", "doc", "docx"
    ]

    static func detect(for url: URL) -> MergeFileKind? {
        let ext = url.pathExtension.lowercased()
        if pdfExtensions.contains(ext) { return .pdf }
        if imageExtensions.contains(ext) { return .image }
        if plainTextExtensions.contains(ext) { return .plainText }
        if richDocumentExtensions.contains(ext) { return .richDocument }
        return nil
    }

    static var supportedUTTypes: [UTType] {
        var types: [UTType] = [
            .pdf, .png, .jpeg, .tiff, .heic, .bmp, .gif, .webP,
            .plainText, .rtf, .rtfd, .html, .json, .xml, .commaSeparatedText
        ]
        for ext in ["md", "markdown", "doc", "docx", "heif", "log", "yaml", "yml"] {
            if let ut = UTType(filenameExtension: ext), !types.contains(ut) {
                types.append(ut)
            }
        }
        return types
    }

    var badgeText: String {
        switch self {
        case .pdf: return "PDF"
        case .image: return "图片"
        case .plainText: return "文本"
        case .richDocument: return "文档"
        }
    }
}

/// 合并列表中的文件条目（支持 PDF、图片、文本、富文本文档）
struct MergeInputItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let fileName: String
    let fileExtension: String
    let kind: MergeFileKind
    /// 已知页数（PDF / 图片可准确获取；文档排版前为 nil，显示“自动分页”）
    let knownPageCount: Int?
    let fileSize: Int64

    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var formatLabel: String {
        let upper = fileExtension.uppercased()
        return upper.isEmpty ? kind.badgeText : upper
    }

    var pageCountDescription: String {
        if let count = knownPageCount {
            return "\(count) 页"
        }
        return "自动分页"
    }

    static func from(url: URL) -> MergeInputItem? {
        guard let kind = MergeFileKind.detect(for: url) else {
            return nil
        }

        let ext = url.pathExtension.lowercased()
        var knownPages: Int?

        switch kind {
        case .pdf:
            guard let doc = PDFDocument(url: url), doc.pageCount > 0 else {
                return nil
            }
            knownPages = doc.pageCount

        case .image:
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return nil
            }
            let count = CGImageSourceGetCount(source)
            guard count > 0 else { return nil }
            knownPages = count

        case .plainText, .richDocument:
            guard FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }
            knownPages = nil
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        return MergeInputItem(
            url: url,
            fileName: url.lastPathComponent,
            fileExtension: ext,
            kind: kind,
            knownPageCount: knownPages,
            fileSize: size
        )
    }
}

/// 页码范围解析结果（1-based 闭区间）
struct PageRangeSegment: Equatable, Sendable {
    let start: Int
    let end: Int

    var pages: [Int] {
        Array(start...end)
    }

    var label: String {
        start == end ? "\(start)" : "\(start)-\(end)"
    }
}

/// 业务错误定义
enum PDFToolError: LocalizedError {
    case invalidSourcePDF(String)
    case unsupportedMergeFile(String)
    case emptyPageRange
    case invalidPageRangeSyntax(String)
    case pageOutOfBounds(page: Int, total: Int)
    case invalidChunkSize
    case emptyMergeList
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidSourcePDF(let name):
            return "无法打开或解析 PDF 文件：\(name)"
        case .unsupportedMergeFile(let name):
            return "无法解析或不支持的文件格式：\(name)"
        case .emptyPageRange:
            return "请输入需要拆分的页码范围（例如：1-3, 5, 8-10）"
        case .invalidPageRangeSyntax(let token):
            return "页码范围格式无效：「\(token)」，请使用数字或起止范围（如 1-3, 5）"
        case .pageOutOfBounds(let page, let total):
            return "页码 \(page) 超出总页数范围（共 \(total) 页）"
        case .invalidChunkSize:
            return "每份页数必须大于或等于 1"
        case .emptyMergeList:
            return "请至少添加 2 个文件，或添加 1 个非 PDF 文件进行转换合并"
        case .exportFailed(let detail):
            return "导出失败：\(detail)"
        }
    }
}

/// 页码范围解析器（支持中英文逗号、分号、空格分隔，支持单页与起止范围）
enum PageRangeParser {
    static func parse(_ input: String, totalPages: Int) throws -> [PageRangeSegment] {
        let normalized = input
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "；", with: ",")
            .replacingOccurrences(of: ";", with: ",")
            .replacingOccurrences(of: "、", with: ",")
            .replacingOccurrences(of: "～", with: "-")
            .replacingOccurrences(of: "~", with: "-")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "–", with: "-")

        let tokens = normalized
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !tokens.isEmpty else {
            throw PDFToolError.emptyPageRange
        }

        var segments: [PageRangeSegment] = []
        for token in tokens {
            if token.contains("-") {
                let parts = token.split(separator: "-", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2,
                      let start = Int(parts[0]),
                      let end = Int(parts[1]),
                      start >= 1,
                      end >= start else {
                    throw PDFToolError.invalidPageRangeSyntax(token)
                }
                guard start <= totalPages else {
                    throw PDFToolError.pageOutOfBounds(page: start, total: totalPages)
                }
                guard end <= totalPages else {
                    throw PDFToolError.pageOutOfBounds(page: end, total: totalPages)
                }
                segments.append(PageRangeSegment(start: start, end: end))
            } else {
                guard let page = Int(token), page >= 1 else {
                    throw PDFToolError.invalidPageRangeSyntax(token)
                }
                guard page <= totalPages else {
                    throw PDFToolError.pageOutOfBounds(page: page, total: totalPages)
                }
                segments.append(PageRangeSegment(start: page, end: page))
            }
        }
        return segments
    }
}
