import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - 2D 版面重建数据结构

/// 富文本样式片段（对应 Word 中的一个 Run）
struct StyledTextRun {
    var text: String
    var fontName: String
    var fontSizePt: Double
    var isBold: Bool
    var isItalic: Bool
    var isUnderline: Bool
    var isSuperscript: Bool
    var colorHex: String
    var linkURL: String?
}

/// 段落内的自定义制表位
struct LayoutTabStop {
    enum Alignment: String {
        case left
        case right
    }
    /// 相对于页面左边缘的 X 坐标（单位：pt）
    var positionPt: Double
    var alignment: Alignment
}

/// 重建后的文档段落
struct ReconstructedParagraph {
    var runs: [StyledTextRun]
    var isHeading: Bool
    var headingLevel: Int
    /// 段落相对页面左边缘的左起点（pt）
    var leftXPt: Double
    /// 若为列表项，首行列表符号起点（pt），正文从 leftXPt 开始形成悬挂缩进
    var markerLeftXPt: Double?
    var spacingBeforePt: Double
    var spacingAfterPt: Double
    var lineSpacingMultiple: Double
    var tabStops: [LayoutTabStop]
    var hasBottomRule: Bool
    var hasTopRule: Bool
    var alignment: ParagraphAlignment

    enum ParagraphAlignment: String {
        case left
        case center
        case right
    }

    var plainText: String {
        runs.map(\.text).joined()
    }
}

/// 提取的页面图形/Logo（支持位图和矢量绘图区域）
struct ExtractedGraphic {
    let rectPt: CGRect // 视觉左上角坐标系（pt）
    let pngData: Data
    let pixelSize: CGSize
    /// true 表示与同水平带文字并排或位于角标区域，适合用浮动锚点定位；false 表示独立占行可内联插入
    let preferFloatingAnchor: Bool
}

/// 页面元素（按视觉从上到下排序）
enum PageBodyElement {
    case paragraph(ReconstructedParagraph)
    case inlineGraphic(ExtractedGraphic)
    case horizontalRule(leftXPt: Double, widthPt: Double, colorHex: String)
}

/// 单页完整的 2D 版面分析结果
struct AnalyzedPDFPageLayout {
    let pageNumber: Int
    let pageSizePt: CGSize
    let marginLeftPt: Double
    let marginRightPt: Double
    let marginTopPt: Double
    let marginBottomPt: Double
    let bodyElements: [PageBodyElement]
    let floatingGraphics: [ExtractedGraphic]
    let footerParagraphs: [ReconstructedParagraph]
    let footerHasTopRule: Bool
    let headerParagraphs: [ReconstructedParagraph]

    var hasAnyText: Bool {
        let bodyHasText = bodyElements.contains {
            if case .paragraph(let p) = $0 { return !p.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
        }
        return bodyHasText || !footerParagraphs.isEmpty || !headerParagraphs.isEmpty
    }

    var allTextParagraphs: [ReconstructedParagraph] {
        var list: [ReconstructedParagraph] = headerParagraphs
        for elem in bodyElements {
            if case .paragraph(let p) = elem { list.append(p) }
        }
        list.append(contentsOf: footerParagraphs)
        return list
    }
}

// MARK: - 2D 几何版面与图文重建分析器

enum PDFLayoutAnalyzer {

    private struct CharGlyph {
        let char: String
        let rect: CGRect // 视觉左上角坐标 (x, y, w, h)
        let fontName: String
        let fontSize: Double
        let isBold: Bool
        let isItalic: Bool
        let isUnderline: Bool
        let isSuperscriptAttr: Bool
        let colorHex: String
        let linkURL: String?
    }

    private struct VisualLine {
        var glyphs: [CharGlyph]
        var rect: CGRect
        var baselineMidY: Double
        var dominantFontSize: Double
        var isRightSideBlock: Bool = false
    }

    private struct LineSegment {
        var runs: [StyledTextRun]
        var rect: CGRect
        var startGapFromPrevPt: Double
    }

    // MARK: - 公开分析入口

    static func analyze(page: PDFPage, pageNumber: Int) -> AnalyzedPDFPageLayout {
        let pageSize = visualPageSize(of: page)
        let pageW = Double(pageSize.width)
        let pageH = Double(pageSize.height)

        // 1. 提取页面可点击链接注解
        let linkAnnotations = extractLinkAnnotations(from: page, pageSize: pageSize)

        // 2. 提取带完整几何坐标和样式的字符流
        let allGlyphs = extractGlyphs(from: page, pageSize: pageSize, linkAnnotations: linkAnnotations)

        // 3. 检测页面中的非文字图形区域（同时捕获内嵌图片、矢量 Logo、水平分隔线）
        let graphicScan = detectNonTextGraphicsAndRules(
            page: page,
            pageSize: pageSize,
            glyphs: allGlyphs
        )

        // 4. 过滤掉被吸纳进图形/Logo 内部的小段文字（如绿色 Logo 块内的 "markt-consult"），避免图文重复
        let graphicRects = graphicScan.graphics.map(\.rectPt)
        let bodyGlyphs = allGlyphs.filter { glyph in
            let center = CGPoint(x: glyph.rect.midX, y: glyph.rect.midY)
            for gRect in graphicRects {
                if gRect.insetBy(dx: -2, dy: -2).contains(center) {
                    return false
                }
            }
            return true
        }

        // 5. 按视觉 Y 坐标聚类成水平行，同行按 X 从左到右排序
        var visualLines = groupGlyphsIntoLines(bodyGlyphs)

        // 6. 识别横跨页底/页顶的分隔线与页脚/页眉区域
        let footerCutoffY = findFooterCutoffY(
            lines: visualLines,
            rules: graphicScan.horizontalRules,
            pageHeight: pageH
        )
        let headerCutoffY = findHeaderCutoffY(
            lines: visualLines,
            rules: graphicScan.horizontalRules,
            pageHeight: pageH
        )

        var headerLines: [VisualLine] = []
        var footerLines: [VisualLine] = []
        var mainLines: [VisualLine] = []

        for line in visualLines {
            if let hCut = headerCutoffY, Double(line.rect.maxY) <= hCut {
                headerLines.append(line)
            } else if let fCut = footerCutoffY, Double(line.rect.minY) >= fCut {
                footerLines.append(line)
            } else {
                mainLines.append(line)
            }
        }

        // 检查页脚是否有顶部横线
        let footerHasTopRule: Bool
        if let fCut = footerCutoffY {
            footerHasTopRule = graphicScan.horizontalRules.contains { rule in
                abs(Double(rule.rect.midY) - fCut) <= 14.0 && Double(rule.rect.width) >= pageW * 0.35
            }
        } else {
            footerHasTopRule = false
        }

        // 计算正文真实左/右边界，供缩进、换行合并判断使用
        let bodyLeftMargin = estimateBodyLeftMargin(lines: mainLines, pageWidth: pageW)
        let bodyMaxRight = estimateBodyMaxRight(lines: mainLines, pageWidth: pageW, marginLeft: bodyLeftMargin)
        let marginRight = max(36.0, min(90.0, pageW - bodyMaxRight))
        let marginTop = max(36.0, min(85.0, (mainLines.first.map { Double($0.rect.minY) } ?? 56.0) * 0.72))
        let marginBottom = footerCutoffY != nil ? 42.0 : 54.0

        // 7. 将视觉行重建为段落（含自然段智能合并、悬挂缩进列表、自定义 Tab 位、局部样式）
        let bodyParagraphsWithY = reconstructParagraphs(
            from: mainLines,
            marginLeft: bodyLeftMargin,
            bodyMaxRight: bodyMaxRight
        )

        let footerParagraphs = reconstructFooterOrHeaderParagraphs(
            from: footerLines,
            marginLeft: bodyLeftMargin,
            pageWidth: pageW,
            marginRight: marginRight
        )

        let headerParagraphs = reconstructFooterOrHeaderParagraphs(
            from: headerLines,
            marginLeft: bodyLeftMargin,
            pageWidth: pageW,
            marginRight: marginRight
        )

        // 8. 区分“浮动定位图形（如右上角 Logo）”与“内联图形（独立占行的图表照片）”
        var floatingGraphics: [ExtractedGraphic] = []
        var inlineGraphics: [(y: Double, graphic: ExtractedGraphic)] = []

        for g in graphicScan.graphics {
            let gMinY = Double(g.rectPt.minY)
            let gMaxY = Double(g.rectPt.maxY)
            let overlapsTextVertically = mainLines.contains { line in
                let lMinY = Double(line.rect.minY)
                let lMaxY = Double(line.rect.maxY)
                return min(gMaxY, lMaxY) - max(gMinY, lMinY) > 2.0
            }
            let isCornerLogo = Double(g.rectPt.width) < pageW * 0.55 && (gMinY < pageH * 0.25 || gMaxY > pageH * 0.80)

            if overlapsTextVertically || isCornerLogo {
                floatingGraphics.append(
                    ExtractedGraphic(
                        rectPt: g.rectPt,
                        pngData: g.pngData,
                        pixelSize: g.pixelSize,
                        preferFloatingAnchor: true
                    )
                )
            } else {
                inlineGraphics.append((
                    y: gMinY,
                    graphic: ExtractedGraphic(
                        rectPt: g.rectPt,
                        pngData: g.pngData,
                        pixelSize: g.pixelSize,
                        preferFloatingAnchor: false
                    )
                ))
            }
        }

        // 正文区独立水平分隔线（不含页脚上方已归为页脚边框的那条）
        var bodyRules: [(y: Double, rule: HorizontalRuleCandidate)] = []
        for rule in graphicScan.horizontalRules {
            let rY = Double(rule.rect.midY)
            if let fCut = footerCutoffY, abs(rY - fCut) <= 14.0 {
                continue
            }
            if let hCut = headerCutoffY, abs(rY - hCut) <= 14.0 {
                continue
            }
            bodyRules.append((y: rY, rule: rule))
        }

        // 9. 按 Y 坐标合并正文段落、内联图形与水平分隔线
        enum SortableItem {
            case para(y: Double, ReconstructedParagraph)
            case graphic(y: Double, ExtractedGraphic)
            case rule(y: Double, HorizontalRuleCandidate)

            var yPos: Double {
                switch self {
                case .para(let y, _): return y
                case .graphic(let y, _): return y
                case .rule(let y, _): return y
                }
            }
        }

        var sortable: [SortableItem] = bodyParagraphsWithY.map { .para(y: $0.y, $0.paragraph) }
        sortable.append(contentsOf: inlineGraphics.map { .graphic(y: $0.y, $0.graphic) })
        sortable.append(contentsOf: bodyRules.map { .rule(y: $0.y, $0.rule) })
        sortable.sort { $0.yPos < $1.yPos }

        let bodyElements: [PageBodyElement] = sortable.map { item in
            switch item {
            case .para(_, let p):
                return .paragraph(p)
            case .graphic(_, let g):
                return .inlineGraphic(g)
            case .rule(_, let r):
                return .horizontalRule(leftXPt: Double(r.rect.minX), widthPt: Double(r.rect.width), colorHex: r.colorHex)
            }
        }

        visualLines.removeAll()
        return AnalyzedPDFPageLayout(
            pageNumber: pageNumber,
            pageSizePt: pageSize,
            marginLeftPt: bodyLeftMargin,
            marginRightPt: marginRight,
            marginTopPt: marginTop,
            marginBottomPt: marginBottom,
            bodyElements: bodyElements,
            floatingGraphics: floatingGraphics,
            footerParagraphs: footerParagraphs,
            footerHasTopRule: footerHasTopRule,
            headerParagraphs: headerParagraphs
        )
    }

    // MARK: - 坐标转换与链接/字符提取

    private static func visualPageSize(of page: PDFPage) -> CGSize {
        let box = page.bounds(for: .cropBox)
        let rot = ((page.rotation % 360) + 360) % 360
        let swapped = (rot == 90 || rot == 270)
        return CGSize(
            width: max(1.0, swapped ? box.height : box.width),
            height: max(1.0, swapped ? box.width : box.height)
        )
    }

    private static func toVisualRect(_ pdfRect: CGRect, pageTransform: CGAffineTransform, pageHeight: CGFloat) -> CGRect {
        let cgRect = pdfRect.applying(pageTransform)
        return CGRect(
            x: cgRect.minX,
            y: pageHeight - cgRect.maxY,
            width: max(0, cgRect.width),
            height: max(0, cgRect.height)
        )
    }

    private struct LinkAnnotationArea {
        let rect: CGRect
        let urlString: String
    }

    private static func extractLinkAnnotations(from page: PDFPage, pageSize: CGSize) -> [LinkAnnotationArea] {
        let transform = page.transform(for: .cropBox)
        var areas: [LinkAnnotationArea] = []

        for ann in page.annotations {
            guard let url = ann.url else { continue }
            let vis = toVisualRect(ann.bounds, pageTransform: transform, pageHeight: pageSize.height)
            if vis.width > 1 && vis.height > 1 {
                areas.append(LinkAnnotationArea(rect: vis, urlString: url.absoluteString))
            }
        }
        return areas
    }

    private static func extractGlyphs(
        from page: PDFPage,
        pageSize: CGSize,
        linkAnnotations: [LinkAnnotationArea]
    ) -> [CharGlyph] {
        guard let attrStr = page.attributedString, attrStr.length > 0 else {
            return []
        }

        let transform = page.transform(for: .cropBox)
        let nsStr = attrStr.string as NSString
        let length = nsStr.length
        var glyphs: [CharGlyph] = []
        glyphs.reserveCapacity(length)

        for i in 0..<length {
            let codeUnit = nsStr.character(at: i)
            // 换行符与控制符跳过（通过真实 2D 坐标重建行）
            if codeUnit == 10 || codeUnit == 13 || codeUnit < 32 {
                continue
            }

            // 处理 UTF-16 代理对（如 emoji 或生僻字）
            var charLen = 1
            if CFStringIsSurrogateHighCharacter(codeUnit), i + 1 < length {
                let low = nsStr.character(at: i + 1)
                if CFStringIsSurrogateLowCharacter(low) {
                    charLen = 2
                }
            }
            if CFStringIsSurrogateLowCharacter(codeUnit), i > 0 {
                let prev = nsStr.character(at: i - 1)
                if CFStringIsSurrogateHighCharacter(prev) {
                    continue
                }
            }

            let rawSub = nsStr.substring(with: NSRange(location: i, length: charLen))
            let charStr = sanitizeCharString(rawSub)
            if charStr.isEmpty { continue }

            let pdfBounds: CGRect
            if let selBounds = page.selection(for: NSRange(location: i, length: charLen))?.bounds(for: page),
               !selBounds.isEmpty {
                pdfBounds = selBounds
            } else {
                pdfBounds = page.characterBounds(at: i)
            }
            var visRect = toVisualRect(pdfBounds, pageTransform: transform, pageHeight: pageSize.height)

            // 空格有时返回宽度极小或为 0，仅在合理范围内保留其坐标用于单词间隔
            if visRect.isNull || visRect.isInfinite { continue }
            if visRect.minX < -20 || visRect.minX > pageSize.width + 20 || visRect.minY < -20 || visRect.minY > pageSize.height + 20 {
                continue
            }

            let attrs = attrStr.attributes(at: i, effectiveRange: nil)
            let font = attrs[.font] as? NSFont
            let fontSize = Double(font?.pointSize ?? 11.0)
            let fontName = font?.familyName ?? font?.fontName ?? "Calibri"

            var isBold = false
            var isItalic = false
            if let font {
                let traits = NSFontManager.shared.traits(of: font)
                isBold = traits.contains(.boldFontMask)
                isItalic = traits.contains(.italicFontMask)
                let lowerName = font.fontName.lowercased()
                if lowerName.contains("bold") || lowerName.contains("semibold") || lowerName.contains("heavy") || lowerName.contains("black") {
                    isBold = true
                }
                if lowerName.contains("italic") || lowerName.contains("oblique") {
                    isItalic = true
                }
            }

            let underlineVal = (attrs[.underlineStyle] as? Int) ?? 0
            let isUnderline = underlineVal != 0
            let supVal = (attrs[.superscript] as? Int) ?? 0
            let baseOffset = (attrs[.baselineOffset] as? Double) ?? 0.0
            let isSup = supVal > 0 || baseOffset > 0.5

            let colorHex = hexColor(from: attrs[.foregroundColor] as? NSColor)

            var linkURL: String?
            if let linkObj = attrs[.link] {
                if let url = linkObj as? URL {
                    linkURL = url.absoluteString
                } else if let str = linkObj as? String {
                    linkURL = str
                }
            }
            if linkURL == nil && !linkAnnotations.isEmpty {
                let center = CGPoint(x: visRect.midX, y: visRect.midY)
                if let hit = linkAnnotations.first(where: { $0.rect.insetBy(dx: -1.5, dy: -2.0).contains(center) }) {
                    linkURL = hit.urlString
                }
            }

            // 修复部分空格字符 boundingBox 高度为 0 的情况
            if visRect.height < 1.0 && charStr == " " {
                visRect.size.height = CGFloat(fontSize)
            }

            glyphs.append(
                CharGlyph(
                    char: charStr,
                    rect: visRect,
                    fontName: fontName,
                    fontSize: max(6.0, min(60.0, fontSize)),
                    isBold: isBold,
                    isItalic: isItalic,
                    isUnderline: isUnderline || (linkURL != nil && colorHex != "000000"),
                    isSuperscriptAttr: isSup,
                    colorHex: colorHex,
                    linkURL: linkURL
                )
            )
        }

        return glyphs
    }

    // MARK: - 视觉行聚类

    private static func groupGlyphsIntoLines(_ glyphs: [CharGlyph]) -> [VisualLine] {
        // 过滤掉无坐标宽度的空白字符（行内空格改由相邻字符坐标间距还原，更精准）
        let visibleGlyphs = glyphs.filter { g in
            !(g.char.trimmingCharacters(in: .whitespaces).isEmpty) && g.rect.width > 0.1 && g.rect.height > 0.1
        }
        guard !visibleGlyphs.isEmpty else { return [] }

        // 先按垂直中心排序
        let sorted = visibleGlyphs.sorted {
            if abs($0.rect.midY - $1.rect.midY) > 1.0 {
                return $0.rect.midY < $1.rect.midY
            }
            return $0.rect.minX < $1.rect.minX
        }

        var rawLines: [[CharGlyph]] = []
        var lineMidYs: [Double] = []
        var lineHeights: [Double] = []

        for g in sorted {
            let gMidY = Double(g.rect.midY)
            let gH = max(Double(g.rect.height), g.fontSize * 0.75)

            var matchedIdx: Int?
            var bestDist = Double.greatestFiniteMagnitude
            for idx in (max(0, rawLines.count - 8))..<rawLines.count {
                let dist = abs(gMidY - lineMidYs[idx])
                let tol = max(lineHeights[idx], gH) * 0.58
                if dist <= tol && dist < bestDist {
                    bestDist = dist
                    matchedIdx = idx
                }
            }

            if let idx = matchedIdx {
                rawLines[idx].append(g)
                // 更新基线估计（主要采信正常高度字符，防止上标 "th" 把整行中心拉偏）
                if gH >= lineHeights[idx] * 0.78 {
                    let count = Double(rawLines[idx].count)
                    lineMidYs[idx] = (lineMidYs[idx] * (count - 1) + gMidY) / count
                    lineHeights[idx] = max(lineHeights[idx], gH)
                }
            } else {
                rawLines.append([g])
                lineMidYs.append(gMidY)
                lineHeights.append(gH)
            }
        }

        var lines: [VisualLine] = rawLines.compactMap { group in
            let xSorted = group.sorted { $0.rect.minX < $1.rect.minX }
            guard let first = xSorted.first else { return nil }
            var unionRect = first.rect
            var sizeFreq: [Double: Int] = [:]
            var normalMidYs: [Double] = []
            let maxSize = xSorted.map(\.fontSize).max() ?? 11.0

            for g in xSorted {
                unionRect = unionRect.union(g.rect)
                let rounded = (g.fontSize * 2.0).rounded() / 2.0
                sizeFreq[rounded, default: 0] += 1
                if g.fontSize >= maxSize * 0.80 {
                    normalMidYs.append(Double(g.rect.midY))
                }
            }
            let dominantSize = sizeFreq.max(by: { $0.value < $1.value })?.key ?? first.fontSize
            let baseMidY = normalMidYs.isEmpty
                ? Double(unionRect.midY)
                : (normalMidYs.reduce(0, +) / Double(normalMidYs.count))

            return VisualLine(
                glyphs: xSorted,
                rect: unionRect,
                baselineMidY: baseMidY,
                dominantFontSize: dominantSize
            )
        }

        lines.sort { $0.rect.minY < $1.rect.minY }
        return lines
    }

    // MARK: - 非文字图形 / Logo / 横线检测

    private struct HorizontalRuleCandidate {
        let rect: CGRect
        let colorHex: String
    }

    private struct GraphicScanResult {
        let graphics: [ExtractedGraphic]
        let horizontalRules: [HorizontalRuleCandidate]
    }

    private static func detectNonTextGraphicsAndRules(
        page: PDFPage,
        pageSize: CGSize,
        glyphs: [CharGlyph]
    ) -> GraphicScanResult {
        let pageW = Int(pageSize.width.rounded())
        let pageH = Int(pageSize.height.rounded())
        guard pageW >= 20, pageH >= 20 else {
            return GraphicScanResult(graphics: [], horizontalRules: [])
        }

        // 在 1pt = 1px (72 DPI) 分辨率下做非文字区域快速聚类（非常快，< 5ms）
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 255, count: pageW * pageH * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: pageW,
            height: pageH,
            bitsPerComponent: 8,
            bytesPerRow: pageW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return GraphicScanResult(graphics: [], horizontalRules: [])
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pageW, height: pageH))
        ctx.interpolationQuality = .high
        page.draw(with: .cropBox, to: ctx)

        // 把已知文字区域从位图副本中擦白（留少量容差避免抗锯齿边和文字下划线干扰）
        var mask = [UInt8](repeating: 0, count: pageW * pageH)
        for y in 0..<pageH {
            let rowOffset = y * pageW * 4
            for x in 0..<pageW {
                let p = rowOffset + x * 4
                let r = pixels[p]
                let g = pixels[p + 1]
                let b = pixels[p + 2]
                if r < 244 || g < 244 || b < 244 {
                    mask[y * pageW + x] = 1
                }
            }
        }

        // 擦除文字字符框（垂直向下多擦 2pt 避免字符自带下划线误判为图形）
        for g in glyphs {
            if g.char.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let x0 = max(0, Int(floor(g.rect.minX)) - 2)
            let x1 = min(pageW - 1, Int(ceil(g.rect.maxX)) + 2)
            let y0 = max(0, Int(floor(g.rect.minY)) - 2)
            let y1 = min(pageH - 1, Int(ceil(g.rect.maxY)) + 3)
            if x0 <= x1 && y0 <= y1 {
                for y in y0...y1 {
                    let base = y * pageW
                    for x in x0...x1 {
                        mask[base + x] = 0
                    }
                }
            }
        }

        // 先检测细长的水平分隔线（避免被膨胀操作和附近元素合并）
        var rules: [HorizontalRuleCandidate] = []
        var visitedForRules = [Bool](repeating: false, count: pageW * pageH)
        for y in 0..<pageH {
            for x in 0..<pageW {
                let idx = y * pageW + x
                if mask[idx] == 1 && !visitedForRules[idx] {
                    // 快速水平扫描判断是否是细长横线（高度 <= 4px 且宽度 >= 80px）
                    var minX = x, maxX = x, minY = y, maxY = y
                    var queue = [idx]
                    visitedForRules[idx] = true
                    var head = 0
                    var count = 0
                    while head < queue.count {
                        let cur = queue[head]
                        head += 1
                        count += 1
                        let cy = cur / pageW
                        let cx = cur % pageW
                        minX = min(minX, cx); maxX = max(maxX, cx)
                        minY = min(minY, cy); maxY = max(maxY, cy)
                        if maxY - minY > 5 && head > 40 { break } // 非细线，中止细线检查

                        for dy in -1...1 {
                            for dx in -1...1 {
                                let nx = cx + dx, ny = cy + dy
                                if nx >= 0 && nx < pageW && ny >= 0 && ny < pageH {
                                    let nIdx = ny * pageW + nx
                                    if mask[nIdx] == 1 && !visitedForRules[nIdx] {
                                        visitedForRules[nIdx] = true
                                        queue.append(nIdx)
                                    }
                                }
                            }
                        }
                    }

                    let bw = maxX - minX + 1
                    let bh = maxY - minY + 1
                    if bh <= 4 && bw >= 80 && count <= bw * bh {
                        // 采样中间像素颜色
                        let sampleY = (minY + maxY) / 2
                        let sampleX = (minX + maxX) / 2
                        let p = (sampleY * pageW + sampleX) * 4
                        let hex = String(format: "%02X%02X%02X", pixels[p], pixels[p + 1], pixels[p + 2])
                        rules.append(
                            HorizontalRuleCandidate(
                                rect: CGRect(x: minX, y: minY, width: bw, height: bh),
                                colorHex: hex
                            )
                        )
                        // 从掩码中清除已识别的分隔线，不进入图片聚类
                        for cIdx in queue { mask[cIdx] = 0 }
                    }
                }
            }
        }

        // 对剩余非文字非分隔线像素做 9pt 膨胀（使例如由分散小方块组成的 Logo 合并为整体图形框）
        let dilateRadius = 9
        var dilated = [UInt8](repeating: 0, count: pageW * pageH)
        // 可分离两步膨胀（先横向再纵向），速度 O(W*H)
        var horiz = [UInt8](repeating: 0, count: pageW * pageH)
        for y in 0..<pageH {
            var lastActive = -999
            let rowBase = y * pageW
            for x in 0..<pageW {
                if mask[rowBase + x] == 1 { lastActive = x }
                if x - lastActive <= dilateRadius { horiz[rowBase + x] = 1 }
            }
            lastActive = 999999
            for x in stride(from: pageW - 1, through: 0, by: -1) {
                if mask[rowBase + x] == 1 { lastActive = x }
                if lastActive - x <= dilateRadius { horiz[rowBase + x] = 1 }
            }
        }
        for x in 0..<pageW {
            var lastActive = -999
            for y in 0..<pageH {
                if horiz[y * pageW + x] == 1 { lastActive = y }
                if y - lastActive <= dilateRadius { dilated[y * pageW + x] = 1 }
            }
            lastActive = 999999
            for y in stride(from: pageH - 1, through: 0, by: -1) {
                if horiz[y * pageW + x] == 1 { lastActive = y }
                if lastActive - y <= dilateRadius { dilated[y * pageW + x] = 1 }
            }
        }

        // 在膨胀图上提取连通域并回缩到真实非白像素紧密包围盒
        var visited = [Bool](repeating: false, count: pageW * pageH)
        var graphicRects: [CGRect] = []

        for y in 0..<pageH {
            for x in 0..<pageW {
                let startIdx = y * pageW + x
                guard dilated[startIdx] == 1 && !visited[startIdx] else { continue }

                var queue = [startIdx]
                visited[startIdx] = true
                var head = 0
                var tightMinX = pageW, tightMaxX = -1, tightMinY = pageH, tightMaxY = -1
                var rawPixelCount = 0

                while head < queue.count {
                    let cur = queue[head]
                    head += 1
                    let cy = cur / pageW
                    let cx = cur % pageW
                    if mask[cur] == 1 {
                        rawPixelCount += 1
                        tightMinX = min(tightMinX, cx); tightMaxX = max(tightMaxX, cx)
                        tightMinY = min(tightMinY, cy); tightMaxY = max(tightMaxY, cy)
                    }

                    let neighbors = [
                        (cx - 1, cy), (cx + 1, cy), (cx, cy - 1), (cx, cy + 1)
                    ]
                    for (nx, ny) in neighbors {
                        if nx >= 0 && nx < pageW && ny >= 0 && ny < pageH {
                            let nIdx = ny * pageW + nx
                            if dilated[nIdx] == 1 && !visited[nIdx] {
                                visited[nIdx] = true
                                queue.append(nIdx)
                            }
                        }
                    }
                }

                guard rawPixelCount >= 80, tightMaxX >= tightMinX, tightMaxY >= tightMinY else { continue }
                let w = CGFloat(tightMaxX - tightMinX + 1)
                let h = CGFloat(tightMaxY - tightMinY + 1)
                // 过滤极小点缀或整页边框
                if w < 18 && h < 18 { continue }
                if w > CGFloat(pageW) * 0.90 && h > CGFloat(pageH) * 0.90 { continue }

                // 略微留 2pt 呼吸边，避免贴边裁剪
                let padded = CGRect(
                    x: max(0, CGFloat(tightMinX) - 2),
                    y: max(0, CGFloat(tightMinY) - 2),
                    width: min(pageSize.width - max(0, CGFloat(tightMinX) - 2), w + 4),
                    height: min(pageSize.height - max(0, CGFloat(tightMinY) - 2), h + 4)
                )
                graphicRects.append(padded)
            }
        }

        // 将检测到的图形区域以 300 DPI 高清裁剪导出为 PNG
        var extracted: [ExtractedGraphic] = []
        for rect in graphicRects {
            if let rendered = renderCroppedPNG(from: page, pageSize: pageSize, cropVisualRect: rect, dpi: 300.0) {
                extracted.append(
                    ExtractedGraphic(
                        rectPt: rect,
                        pngData: rendered.data,
                        pixelSize: rendered.pixelSize,
                        preferFloatingAnchor: false
                    )
                )
            }
        }

        return GraphicScanResult(graphics: extracted, horizontalRules: rules)
    }

    private static func renderCroppedPNG(
        from page: PDFPage,
        pageSize: CGSize,
        cropVisualRect: CGRect,
        dpi: CGFloat
    ) -> (data: Data, pixelSize: CGSize)? {
        let scale = min(dpi / 72.0, 2400.0 / max(cropVisualRect.width, cropVisualRect.height, 1.0))
        let pixW = max(1, Int((cropVisualRect.width * scale).rounded()))
        let pixH = max(1, Int((cropVisualRect.height * scale).rounded()))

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
            return nil
        }

        // 透明或白底？使用透明背景以便放在 Word 任意页面上不遮挡周围（Logo 内部本身有底色）
        ctx.clear(CGRect(x: 0, y: 0, width: pixW, height: pixH))
        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // 把视觉左上角 cropVisualRect 映射到 CGContext（底部原点）
        let cgCropMinY = pageSize.height - cropVisualRect.maxY
        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -cropVisualRect.minX, y: -cgCropMinY)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        guard let cgImage = ctx.makeImage() else { return nil }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            outData as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }

        return (outData as Data, CGSize(width: pixW, height: pixH))
    }

    // MARK: - 页眉与页脚界定

    private static func findFooterCutoffY(
        lines: [VisualLine],
        rules: [HorizontalRuleCandidate],
        pageHeight: Double
    ) -> Double? {
        let minFooterY = pageHeight * 0.82

        // 1. 优先看底部 18% 区域是否有横贯的分隔线
        if let rule = rules
            .filter({ Double($0.rect.midY) >= minFooterY && Double($0.rect.width) >= 180.0 })
            .sorted(by: { $0.rect.midY < $1.rect.midY })
            .first {
            return Double(rule.rect.minY) - 2.0
        }

        // 2. 没有分隔线时（如第 1 页底部的灰色联系信息块），检查底部 16% 区域是否存在小号灰色文字且与上方有明显留白
        let bottomLines = lines.filter { Double($0.rect.minY) >= pageHeight * 0.84 }
        guard !bottomLines.isEmpty else { return nil }

        let allFooterStyle = bottomLines.allSatisfy { line in
            let maxFont = line.glyphs.map(\.fontSize).max() ?? 11.0
            let hasGray = line.glyphs.allSatisfy { $0.colorHex != "000000" }
            let looksLikePageNum = linePlainText(line).range(of: #"\b\d+\s*(of|/)\s*\d+\b"#, options: .regularExpression) != nil
            return (maxFont <= 9.5 && hasGray) || looksLikePageNum
        }
        guard allFooterStyle else { return nil }

        // 确认和正文最后一行之间有足够垂直间距（>= 24pt）
        if let firstBottom = bottomLines.first,
           let aboveLine = lines.last(where: { Double($0.rect.maxY) < Double(firstBottom.rect.minY) - 2.0 }) {
            let gap = Double(firstBottom.rect.minY) - Double(aboveLine.rect.maxY)
            if gap >= 22.0 {
                return Double(firstBottom.rect.minY) - 2.0
            }
        }
        return nil
    }

    private static func findHeaderCutoffY(
        lines: [VisualLine],
        rules: [HorizontalRuleCandidate],
        pageHeight: Double
    ) -> Double? {
        let maxHeaderY = pageHeight * 0.11
        if let rule = rules
            .filter({ Double($0.rect.midY) <= maxHeaderY && Double($0.rect.width) >= 180.0 })
            .sorted(by: { $0.rect.midY > $1.rect.midY })
            .first {
            return Double(rule.rect.maxY) + 2.0
        }
        return nil
    }

    // MARK: - 边距估计

    private static func estimateBodyLeftMargin(lines: [VisualLine], pageWidth: Double) -> Double {
        let leftCandidates = lines
            .map { Double($0.rect.minX) }
            .filter { $0 >= 24.0 && $0 < pageWidth * 0.45 }
        guard !leftCandidates.isEmpty else { return 56.0 }

        // 分桶找最靠左的主流起始 X
        var buckets: [Int: [Double]] = [:]
        for x in leftCandidates {
            let key = Int((x / 6.0).rounded()) * 6
            buckets[key, default: []].append(x)
        }
        let sortedBuckets = buckets.sorted { $0.key < $1.key }
        if let primary = sortedBuckets.first(where: { $0.value.count >= 2 }) ?? sortedBuckets.first {
            return max(32.0, min(120.0, primary.value.reduce(0, +) / Double(primary.value.count)))
        }
        return 56.0
    }

    private static func estimateBodyMaxRight(lines: [VisualLine], pageWidth: Double, marginLeft: Double) -> Double {
        let rightValues = lines
            .map { Double($0.rect.maxX) }
            .filter { $0 > marginLeft + 150.0 && $0 <= pageWidth - 20.0 }
        guard let maxR = rightValues.max() else {
            return pageWidth - marginLeft
        }
        return maxR
    }

    // MARK: - 视觉行 -> 段落重建（核心逻辑：局部样式、自然段合并、悬挂缩进、制表位）

    private static func reconstructParagraphs(
        from lines: [VisualLine],
        marginLeft: Double,
        bodyMaxRight: Double
    ) -> [(y: Double, paragraph: ReconstructedParagraph)] {
        guard !lines.isEmpty else { return [] }

        // 先将每一行拆分为带 Tab 间隔的片段并生成 StyledTextRun
        struct ParsedLine {
            let line: VisualLine
            let segments: [LineSegment]
            let marker: ListMarkerInfo?
            let contentStartX: Double
            let isHeadingLike: Bool
            let plainText: String
        }

        let allSizes = lines.map(\.dominantFontSize).sorted()
        let medianFontSize = allSizes[allSizes.count / 2]

        var parsedLines: [ParsedLine] = []
        for line in lines {
            let segments = splitLineIntoTabSegments(line)
            let combinedText = segments.map { $0.runs.map(\.text).joined() }.joined(separator: "\t")
            let marker = detectListMarker(in: segments.first?.runs.map(\.text).joined() ?? "", line: line)
            let contentStartX = marker?.contentStartX ?? Double(line.rect.minX)

            let allBold = segments.allSatisfy { seg in seg.runs.allSatisfy(\.isBold) }
            let trimmed = combinedText.trimmingCharacters(in: .whitespacesAndNewlines)
            let isHeading = (line.dominantFontSize >= max(14.5, medianFontSize * 1.25) || (allBold && trimmed.count <= 60 && trimmed.hasSuffix(":")))
                && marker == nil
                && segments.count == 1

            parsedLines.append(
                ParsedLine(
                    line: line,
                    segments: segments,
                    marker: marker,
                    contentStartX: contentStartX,
                    isHeadingLike: isHeading,
                    plainText: combinedText
                )
            )
        }

        // 将连续且属于同一自然段的视觉行合并
        var result: [(y: Double, paragraph: ReconstructedParagraph)] = []
        var i = 0

        while i < parsedLines.count {
            let first = parsedLines[i]
            var group = [first]

            while i + 1 < parsedLines.count {
                let prev = group.last!
                let next = parsedLines[i + 1]
                if shouldMergeLines(
                    prevLine: prev.line,
                    prevSegments: prev.segments,
                    prevIsHeading: prev.isHeadingLike,
                    prevMarker: prev.marker,
                    prevContentStartX: prev.contentStartX,
                    nextLine: next.line,
                    nextSegments: next.segments,
                    nextIsHeading: next.isHeadingLike,
                    nextMarker: next.marker,
                    bodyMaxRight: bodyMaxRight
                ) {
                    group.append(next)
                    i += 1
                } else {
                    break
                }
            }

            // 计算段前空白（相对上一组底部）
            let prevBottomY: Double? = result.last.map { _ in
                Double(parsedLines[i - group.count].line.rect.maxY)
            }
            let currTopY = Double(first.line.rect.minY)
            let spacingBefore: Double
            if let pBot = prevBottomY {
                let rawGap = max(0.0, currTopY - pBot)
                // 正常单倍行距约 2-4pt，超出部分体现为真实段间距
                spacingBefore = max(0.0, rawGap - first.line.dominantFontSize * 0.25)
            } else {
                spacingBefore = max(0.0, currTopY - 56.0)
            }

            // 计算行距倍数（如果有多行）
            var lineSpacingMult = 1.15
            if group.count >= 2 {
                var pitchSum = 0.0
                for k in 1..<group.count {
                    pitchSum += (group[k].line.baselineMidY - group[k - 1].line.baselineMidY)
                }
                let avgPitch = pitchSum / Double(group.count - 1)
                let naturalPitch = first.line.dominantFontSize * 1.2
                if naturalPitch > 0 {
                    lineSpacingMult = max(1.0, min(1.6, (avgPitch / naturalPitch) * 1.08))
                }
            }

            // 拼接组内全部 Runs（支持行内制表位 Tab 与续行自动空格连接）
            var combinedRuns: [StyledTextRun] = []
            var tabStops: [LayoutTabStop] = []

            for (lineIdx, item) in group.enumerated() {
                if lineIdx > 0 {
                    // 续行衔接：英文/数字间自动补空格，中文前后不加多余空格
                    if let lastCh = combinedRuns.last?.text.last,
                       let firstCh = item.segments.first?.runs.first?.text.first,
                       needsSpaceBetween(lastCh, firstCh) {
                        appendRun(
                            StyledTextRun(
                                text: " ",
                                fontName: combinedRuns.last!.fontName,
                                fontSizePt: combinedRuns.last!.fontSizePt,
                                isBold: false,
                                isItalic: false,
                                isUnderline: false,
                                isSuperscript: false,
                                colorHex: combinedRuns.last!.colorHex,
                                linkURL: nil
                            ),
                            into: &combinedRuns
                        )
                    }
                }

                for (segIdx, seg) in item.segments.enumerated() {
                    if segIdx > 0 {
                        let tabX = Double(seg.rect.minX)
                        tabStops.append(LayoutTabStop(positionPt: tabX, alignment: .left))
                        let refRun = seg.runs.first ?? combinedRuns.last
                        appendRun(
                            StyledTextRun(
                                text: "\t",
                                fontName: refRun?.fontName ?? "Calibri",
                                fontSizePt: refRun?.fontSizePt ?? first.line.dominantFontSize,
                                isBold: false,
                                isItalic: false,
                                isUnderline: false,
                                isSuperscript: false,
                                colorHex: refRun?.colorHex ?? "000000",
                                linkURL: nil
                            ),
                            into: &combinedRuns
                        )
                    }

                    var segRuns = seg.runs
                    // 若是列表项首段，在列表符号后插入制表符确保悬挂缩进精准对齐
                    if lineIdx == 0 && segIdx == 0, let m = first.marker {
                        segRuns = insertTabAfterListMarker(runs: segRuns, markerCharCount: m.markerLength)
                    }
                    for r in segRuns {
                        appendRun(r, into: &combinedRuns)
                    }
                }
            }

            let headingLevel: Int
            if first.line.dominantFontSize >= medianFontSize * 1.6 {
                headingLevel = 1
            } else if first.isHeadingLike {
                headingLevel = 2
            } else {
                headingLevel = 0
            }

            let paragraph = ReconstructedParagraph(
                runs: combinedRuns,
                isHeading: first.isHeadingLike,
                headingLevel: headingLevel,
                leftXPt: first.contentStartX,
                markerLeftXPt: first.marker?.markerLeftX,
                spacingBeforePt: min(85.0, spacingBefore),
                spacingAfterPt: 2.0,
                lineSpacingMultiple: lineSpacingMult,
                tabStops: tabStops,
                hasBottomRule: false,
                hasTopRule: false,
                alignment: .left
            )

            result.append((y: Double(first.line.rect.minY), paragraph: paragraph))
            i += 1
        }

        return result
    }

    private static func reconstructFooterOrHeaderParagraphs(
        from lines: [VisualLine],
        marginLeft: Double,
        pageWidth: Double,
        marginRight: Double
    ) -> [ReconstructedParagraph] {
        var paragraphs: [ReconstructedParagraph] = []
        let rightTabPos = pageWidth - marginRight

        for line in lines {
            let segments = splitLineIntoTabSegments(line)
            var runs: [StyledTextRun] = []
            var tabStops: [LayoutTabStop] = []

            for (idx, seg) in segments.enumerated() {
                if idx > 0 {
                    let segRightDist = abs(Double(seg.rect.maxX) - rightTabPos)
                    let isRightAligned = segRightDist <= 30.0 && idx == segments.count - 1
                    tabStops.append(
                        LayoutTabStop(
                            positionPt: isRightAligned ? rightTabPos : Double(seg.rect.minX),
                            alignment: isRightAligned ? .right : .left
                        )
                    )
                    let ref = seg.runs.first ?? runs.last
                    appendRun(
                        StyledTextRun(
                            text: "\t",
                            fontName: ref?.fontName ?? "Calibri",
                            fontSizePt: ref?.fontSizePt ?? line.dominantFontSize,
                            isBold: false,
                            isItalic: false,
                            isUnderline: false,
                            isSuperscript: false,
                            colorHex: ref?.colorHex ?? "666666",
                            linkURL: nil
                        ),
                        into: &runs
                    )
                }
                for r in seg.runs {
                    appendRun(r, into: &runs)
                }
            }

            paragraphs.append(
                ReconstructedParagraph(
                    runs: runs,
                    isHeading: false,
                    headingLevel: 0,
                    leftXPt: Double(line.rect.minX),
                    markerLeftXPt: nil,
                    spacingBeforePt: 0,
                    spacingAfterPt: 1.5,
                    lineSpacingMultiple: 1.1,
                    tabStops: tabStops,
                    hasBottomRule: false,
                    hasTopRule: false,
                    alignment: .left
                )
            )
        }
        return paragraphs
    }

    // MARK: - 行内切片（Tab 间隔检测 + 空格还原 + 样式聚合）

    private static func splitLineIntoTabSegments(_ line: VisualLine) -> [LineSegment] {
        let glyphs = line.glyphs
        guard let first = glyphs.first else { return [] }

        let tabGapThreshold = max(18.0, line.dominantFontSize * 2.2)

        var groups: [[CharGlyph]] = [[first]]
        var gaps: [Double] = [0.0]

        for idx in 1..<glyphs.count {
            let prev = glyphs[idx - 1]
            let curr = glyphs[idx]
            let gap = Double(curr.rect.minX - prev.rect.maxX)
            if gap >= tabGapThreshold {
                groups.append([curr])
                gaps.append(gap)
            } else {
                groups[groups.count - 1].append(curr)
            }
        }

        return zip(groups, gaps).map { group, gap in
            var runs: [StyledTextRun] = []
            var segRect = group[0].rect

            for (idx, g) in group.enumerated() {
                segRect = segRect.union(g.rect)
                if idx > 0 {
                    let prev = group[idx - 1]
                    let charGap = Double(g.rect.minX - prev.rect.maxX)
                    let refSize = min(prev.fontSize, g.fontSize)
                    // 正常英文字距在 ~0-1.5pt，词间距约 >= fontSize * 0.19
                    if charGap >= max(1.6, refSize * 0.19) {
                        appendRun(
                            StyledTextRun(
                                text: " ",
                                fontName: prev.fontName,
                                fontSizePt: prev.fontSize,
                                isBold: prev.isBold && g.isBold,
                                isItalic: prev.isItalic && g.isItalic,
                                isUnderline: prev.isUnderline && g.isUnderline,
                                isSuperscript: false,
                                colorHex: prev.colorHex,
                                linkURL: (prev.linkURL == g.linkURL) ? prev.linkURL : nil
                            ),
                            into: &runs
                        )
                    }
                }

                // 判断上标（如 December 8th 中的 th）：带 superscript/baselineOffset 属性，或同正常行内明显缩小的字符
                let isInlineSmallToken = g.fontSize <= line.dominantFontSize * 0.76
                    && (line.glyphs.contains { $0.fontSize >= line.dominantFontSize * 0.90 })
                let isGeometricSup = isInlineSmallToken && (
                    Double(g.rect.midY) <= line.baselineMidY - line.dominantFontSize * 0.08
                    || g.fontSize <= line.dominantFontSize * 0.72
                )
                let isSup = g.isSuperscriptAttr || isGeometricSup

                appendRun(
                    StyledTextRun(
                        text: g.char,
                        fontName: g.fontName,
                        fontSizePt: isSup ? line.dominantFontSize : g.fontSize,
                        isBold: g.isBold,
                        isItalic: g.isItalic,
                        isUnderline: g.isUnderline,
                        isSuperscript: isSup,
                        colorHex: g.colorHex,
                        linkURL: g.linkURL
                    ),
                    into: &runs
                )
            }

            return LineSegment(runs: runs, rect: segRect, startGapFromPrevPt: gap)
        }
    }

    // MARK: - 列表符号与自然段合并判断

    private struct ListMarkerInfo {
        let markerLength: Int
        let markerLeftX: Double
        let contentStartX: Double
    }

    private static func detectListMarker(in text: String, line: VisualLine) -> ListMarkerInfo? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let firstScalar = trimmed.unicodeScalars.first else { return nil }

        let bulletChars: Set<UnicodeScalar> = ["•", "◦", "▪", "▫", "‣", "⁃", "−", "–", "-", "*", "●", "○", "■", "□", "➢", "➤", "✓"]
        if bulletChars.contains(firstScalar) {
            // 需紧跟空格或非标点正文
            if trimmed.count >= 2 {
                let secondIdx = trimmed.index(after: trimmed.startIndex)
                let afterMarker = trimmed[secondIdx...]
                if afterMarker.first == " " || (firstScalar == "•" || firstScalar == "−" || firstScalar == "–") {
                    let markerX = Double(line.glyphs.first?.rect.minX ?? line.rect.minX)
                    // 寻找第一个非列表符号、非空格字符的真实 X 坐标
                    let contentGlyph = line.glyphs.dropFirst().first { !$0.char.trimmingCharacters(in: .whitespaces).isEmpty }
                    let contentX = Double(contentGlyph?.rect.minX ?? CGFloat(markerX + 14.0))
                    return ListMarkerInfo(
                        markerLength: 1,
                        markerLeftX: markerX,
                        contentStartX: max(markerX + 8.0, contentX)
                    )
                }
            }
        }

        // 数字编号列表（如 "1. "、"2) "）
        if let range = trimmed.range(of: #"^\d{1,2}[.)]\s+"#, options: .regularExpression) {
            let markerLen = trimmed.distance(from: trimmed.startIndex, to: range.upperBound) - 1
            let markerX = Double(line.glyphs.first?.rect.minX ?? line.rect.minX)
            let nonSpaceGlyphs = line.glyphs.filter { !$0.char.trimmingCharacters(in: .whitespaces).isEmpty }
            let contentX: Double
            if nonSpaceGlyphs.count > markerLen {
                contentX = Double(nonSpaceGlyphs[markerLen].rect.minX)
            } else {
                contentX = markerX + 18.0
            }
            return ListMarkerInfo(
                markerLength: markerLen,
                markerLeftX: markerX,
                contentStartX: max(markerX + 10.0, contentX)
            )
        }

        return nil
    }

    private static func insertTabAfterListMarker(runs: [StyledTextRun], markerCharCount: Int) -> [StyledTextRun] {
        var remaining = markerCharCount
        var result: [StyledTextRun] = []
        var inserted = false

        for run in runs {
            if inserted {
                result.append(run)
                continue
            }
            if run.text.count <= remaining {
                remaining -= run.text.count
                result.append(run)
                if remaining == 0 {
                    var tabRun = run
                    tabRun.text = "\t"
                    tabRun.isUnderline = false
                    result.append(tabRun)
                    inserted = true
                }
            } else {
                let splitIdx = run.text.index(run.text.startIndex, offsetBy: remaining)
                var prefixRun = run
                prefixRun.text = String(run.text[..<splitIdx])
                result.append(prefixRun)

                var tabRun = run
                tabRun.text = "\t"
                tabRun.isUnderline = false
                result.append(tabRun)

                let restText = String(run.text[splitIdx...]).replacingOccurrences(of: #"^\s+"#, with: "", options: .regularExpression)
                if !restText.isEmpty {
                    var restRun = run
                    restRun.text = restText
                    result.append(restRun)
                }
                inserted = true
            }
        }
        return result
    }

    private static func shouldMergeLines(
        prevLine: VisualLine,
        prevSegments: [LineSegment],
        prevIsHeading: Bool,
        prevMarker: ListMarkerInfo?,
        prevContentStartX: Double,
        nextLine: VisualLine,
        nextSegments: [LineSegment],
        nextIsHeading: Bool,
        nextMarker: ListMarkerInfo?,
        bodyMaxRight: Double
    ) -> Bool {
        // 多列 / Tab 分隔行不合并
        guard prevSegments.count == 1 && nextSegments.count == 1 else { return false }
        // 标题行或新列表项不往上合并
        guard !prevIsHeading && !nextIsHeading && nextMarker == nil else { return false }
        // 字号需基本一致
        guard abs(prevLine.dominantFontSize - nextLine.dominantFontSize) <= 1.5 else { return false }

        // 垂直间距须为紧密行距（非段间距）
        let vGap = Double(nextLine.rect.minY - prevLine.rect.maxY)
        let maxTightGap = max(6.0, prevLine.dominantFontSize * 0.65)
        guard vGap >= -2.0 && vGap <= maxTightGap else { return false }

        // 左对齐须匹配：要么同左起，要么续行对齐上面列表的正文起点
        let expectedLeft = prevMarker != nil ? prevContentStartX : Double(prevLine.rect.minX)
        guard abs(Double(nextLine.rect.minX) - expectedLeft) <= 6.5 else { return false }

        // 经典排版回绕判断：下一行第一个词放在上一行末尾是否会超出正文右边界
        let nextFirstWord = nextSegments[0].runs.map(\.text).joined()
            .split(whereSeparator: \.isWhitespace)
            .first
            .map(String.init) ?? ""
        let approxWordWidth = Double(nextFirstWord.count) * nextLine.dominantFontSize * 0.48
        let wouldOverflowPrevLine = (Double(prevLine.rect.maxX) + prevLine.dominantFontSize * 0.35 + approxWordWidth) >= (bodyMaxRight - 18.0)

        let prevText = prevSegments[0].runs.map(\.text).joined().trimmingCharacters(in: .whitespaces)
        let endsWithTerminalPunct = prevText.last.map { ".!?。！？:".contains($0) } ?? false
        let prevIsLong = Double(prevLine.rect.maxX) >= bodyMaxRight - 85.0

        return wouldOverflowPrevLine || (prevIsLong && !endsWithTerminalPunct)
    }

    // MARK: - 辅助工具

    private static func appendRun(_ run: StyledTextRun, into runs: inout [StyledTextRun]) {
        guard !run.text.isEmpty else { return }
        if var last = runs.last,
           last.isBold == run.isBold,
           last.isItalic == run.isItalic,
           last.isUnderline == run.isUnderline,
           last.isSuperscript == run.isSuperscript,
           abs(last.fontSizePt - run.fontSizePt) < 0.25,
           last.colorHex == run.colorHex,
           last.linkURL == run.linkURL,
           last.fontName == run.fontName {
            last.text += run.text
            runs[runs.count - 1] = last
        } else {
            runs.append(run)
        }
    }

    private static func needsSpaceBetween(_ a: Character, _ b: Character) -> Bool {
        if a.isWhitespace || b.isWhitespace { return false }
        let isASCIILeft = a.isASCII && (a.isLetter || a.isNumber || ",.;:?!)]".contains(a))
        let isASCIIRight = b.isASCII && (b.isLetter || b.isNumber || "([\"'".contains(b))
        return isASCIILeft && isASCIIRight
    }

    private static func linePlainText(_ line: VisualLine) -> String {
        line.glyphs.map(\.char).joined()
    }

    private static func hexColor(from nsColor: NSColor?) -> String {
        guard let color = nsColor?.usingColorSpace(.sRGB) else {
            return "000000"
        }
        let r = Int((max(0, min(1, color.redComponent)) * 255).rounded())
        let g = Int((max(0, min(1, color.greenComponent)) * 255).rounded())
        let b = Int((max(0, min(1, color.blueComponent)) * 255).rounded())
        return String(format: "%02X%02X%02X", r, g, b)
    }

    private static func sanitizeCharString(_ text: String) -> String {
        let normalized = text.precomposedStringWithCompatibilityMapping
        var result = ""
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
}
