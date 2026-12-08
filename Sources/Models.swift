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
