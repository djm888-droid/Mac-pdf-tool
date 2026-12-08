import Accelerate
import AppKit
import CoreGraphics
import Foundation
import PDFKit
import Vision

/// PDF 智能方向识别、任意角度纠偏（Deskew）与导出引擎
enum PDFDeskewEngine {

    // MARK: - 批量分析全部页面

    static func analyzeDocument(
        at sourceURL: URL,
        options: DeskewOptions,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) throws -> [PageRotationAdjustment] {
        guard let document = PDFDocument(url: sourceURL), document.pageCount > 0 else {
            throw PDFToolError.invalidSourcePDF(sourceURL.lastPathComponent)
        }

        let totalPages = document.pageCount
        var results: [PageRotationAdjustment] = []
        results.reserveCapacity(totalPages)

        for index in 0..<totalPages {
            let adjustment = autoreleasepool { () -> PageRotationAdjustment in
                onProgress(
                    Double(index) / Double(totalPages),
                    "正在分析第 \(index + 1) / \(totalPages) 页方向与倾斜度..."
                )
                guard let page = document.page(at: index) else {
                    return PageRotationAdjustment(pageIndex: index)
                }
                return analyzePage(page, pageIndex: index, options: options)
            }
            results.append(adjustment)
        }

        onProgress(1.0, "全部分析完成（共 \(totalPages) 页）")
        return results
    }

    // MARK: - 单页分析（大方向 + 精细偏斜角）

    static func analyzePage(
        _ page: PDFPage,
        pageIndex: Int,
        options: DeskewOptions
    ) -> PageRotationAdjustment {
        let clampedMaxSkew = max(1.0, min(45.0, options.maxSkewAngle))

        // 1. 先尝试快速电子文字向量检测（纯电子生成 PDF 毫秒级完成）
        if let vectorResult = detectVectorTextOrientation(page: page, maxSkew: clampedMaxSkew) {
            let quarter = options.detectQuarterTurns ? vectorResult.quarterTurns : 0
            var fine = options.detectFineSkew ? vectorResult.fineAngle : 0.0
            if abs(fine) < options.minSkewThreshold { fine = 0.0 }
            fine = roundToTenth(clamp(fine, min: -clampedMaxSkew, max: clampedMaxSkew))

            return PageRotationAdjustment(
                pageIndex: pageIndex,
                quarterTurns: quarter,
                fineAngle: fine,
                confidence: vectorResult.confidence,
                method: .pdfTextVector,
                note: makeNote(quarterTurns: quarter, fineAngle: fine, method: .pdfTextVector)
            )
        }

        // 2. 扫描件 / 图片型 / 混合 PDF：渲染分析图后使用 Vision + 投影轮廓分析
        guard let baseImage = renderPageForAnalysis(page, maxDimension: 1500) else {
            return PageRotationAdjustment(
                pageIndex: pageIndex,
                quarterTurns: 0,
                fineAngle: 0,
                confidence: 0,
                method: .none,
                note: "无法渲染该页面进行分析"
            )
        }

        var detectedQuarter = 0
        var quarterConfidence = 0.8
        var bestOCRResult: VisionOCRScore?

        if options.detectQuarterTurns {
            let qResult = detectQuarterTurnsWithVision(image: baseImage)
            detectedQuarter = qResult.quarterTurns
            quarterConfidence = qResult.confidence
            bestOCRResult = qResult.ocrScore
        }

        // 3. 精细偏斜角检测（在已扶正大方向后的图像上进行）
        var fineAngle = 0.0
        var fineMethod: PageAngleDetectionMethod = bestOCRResult != nil ? .visionOCR : .none
        var fineConfidence = quarterConfidence

        if options.detectFineSkew {
            // 如果大方向需旋转，先将分析图按 detectedQuarter 旋正，再测精确小数偏斜
            let orientedImage: CGImage = (detectedQuarter == 0)
                ? baseImage
                : (rotateCGImageClockwise(baseImage, quarterTurns: detectedQuarter) ?? baseImage)

            // 优先使用 Vision 文本行几何拟合（精度最高，~0.1°）
            let observations: [VNRecognizedTextObservation]
            if detectedQuarter == 0, let cached = bestOCRResult?.observations {
                observations = cached
            } else {
                observations = runVisionOCR(on: orientedImage, orientation: .up).observations
            }

            if let textSkew = estimateSkewFromTextObservations(
                observations,
                imageWidth: CGFloat(orientedImage.width),
                imageHeight: CGFloat(orientedImage.height),
                maxSkew: clampedMaxSkew
            ) {
                fineAngle = textSkew.angle
                fineMethod = .visionOCR
                fineConfidence = max(quarterConfidence, textSkew.confidence)
            } else if let contourSkew = estimateSkewFromDocumentContour(
                image: orientedImage,
                maxSkew: clampedMaxSkew
            ) {
                fineAngle = contourSkew.angle
                fineMethod = .documentContour
                fineConfidence = contourSkew.confidence
            } else if let projSkew = estimateSkewFromProjectionProfile(
                image: orientedImage,
                maxSkew: clampedMaxSkew
            ) {
                fineAngle = projSkew.angle
                fineMethod = .projectionProfile
                fineConfidence = projSkew.confidence
            }
        }

        // 4. 防抖阈值与范围钳制
        if abs(fineAngle) < options.minSkewThreshold {
            fineAngle = 0.0
        }
        fineAngle = roundToTenth(clamp(fineAngle, min: -clampedMaxSkew, max: clampedMaxSkew))

        let finalMethod: PageAngleDetectionMethod = (fineMethod == .none && options.detectQuarterTurns)
            ? .visionOCR
            : fineMethod

        return PageRotationAdjustment(
            pageIndex: pageIndex,
            quarterTurns: detectedQuarter,
            fineAngle: fineAngle,
            confidence: fineConfidence,
            method: finalMethod,
            note: makeNote(quarterTurns: detectedQuarter, fineAngle: fineAngle, method: finalMethod)
        )
    }

    // MARK: - 导出纠偏旋转后的 PDF

    static func exportRotatedPDF(
        sourceURL: URL,
        adjustments: [PageRotationAdjustment],
        edgeMode: RotationEdgeMode,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) throws -> RotateExportResult {
        guard let sourceDoc = PDFDocument(url: sourceURL), sourceDoc.pageCount > 0 else {
            throw PDFToolError.invalidSourcePDF(sourceURL.lastPathComponent)
        }

        let adjustmentMap = Dictionary(uniqueKeysWithValues: adjustments.map { ($0.pageIndex, $0) })
        let outputDoc = PDFDocument()
        // 保留所有生成的中间 PDFDocument 直至写入完成
        var retainedDocs: [PDFDocument] = [sourceDoc]

        let totalPages = sourceDoc.pageCount
        var adjustedCount = 0
        var losslessCount = 0
        var fineAngleCount = 0

        for index in 0..<totalPages {
            onProgress(
                Double(index) / Double(totalPages),
                "正在处理第 \(index + 1) / \(totalPages) 页..."
            )

            guard let page = sourceDoc.page(at: index) else {
                throw PDFToolError.exportFailed("无法读取第 \(index + 1) 页")
            }

            let adj = adjustmentMap[index] ?? PageRotationAdjustment(pageIndex: index)
            let quarter = adj.normalizedQuarterTurns
            let fine = adj.hasFineAngle ? adj.fineAngle : 0.0

            if quarter == 0 && fine == 0 {
                // 无需旋转，直接无损拷贝
                let copied = (page.copy() as? PDFPage) ?? page
                outputDoc.insert(copied, at: index)
            } else if fine == 0 {
                // 纯 90°/180°/270°：直接修改元数据 rotation，100% 无损
                let copied = (page.copy() as? PDFPage) ?? page
                copied.rotation = (copied.rotation + quarter) % 360
                outputDoc.insert(copied, at: index)
                adjustedCount += 1
                losslessCount += 1
            } else {
                // 包含特殊任意角度：通过矢量级 PDF CGContext CTM 变换重绘
                let rotatedDoc = try renderFineRotatedPageDocument(
                    page: page,
                    quarterTurns: quarter,
                    fineAngleDegrees: fine,
                    edgeMode: edgeMode
                )
                retainedDocs.append(rotatedDoc)
                guard let rotatedPage = rotatedDoc.page(at: 0) else {
                    throw PDFToolError.exportFailed("第 \(index + 1) 页精细旋转生成失败")
                }
                let copied = (rotatedPage.copy() as? PDFPage) ?? rotatedPage
                outputDoc.insert(copied, at: index)
                adjustedCount += 1
                fineAngleCount += 1
            }
        }

        onProgress(0.95, "正在保存纠偏后的 PDF 文件...")
        let writeOK = withExtendedLifetime(retainedDocs) {
            outputDoc.write(to: outputURL)
        }
        guard writeOK else {
            throw PDFToolError.exportFailed("无法写入目标文件：\(outputURL.lastPathComponent)")
        }

        onProgress(1.0, "导出完成")
        return RotateExportResult(
            outputURL: outputURL,
            totalPageCount: totalPages,
            adjustedPageCount: adjustedCount,
            losslessPageCount: losslessCount,
            fineAnglePageCount: fineAngleCount
        )
    }

    // MARK: - 矢量级任意角度页面重绘

    private static func renderFineRotatedPageDocument(
        page: PDFPage,
        quarterTurns: Int,
        fineAngleDegrees: Double,
        edgeMode: RotationEdgeMode
    ) throws -> PDFDocument {
        // 先在副本上叠加 90° 倍数大方向旋转
        let basePage = (page.copy() as? PDFPage) ?? page
        if quarterTurns != 0 {
            basePage.rotation = (basePage.rotation + quarterTurns) % 360
        }

        let cropBox = basePage.bounds(for: .cropBox)
        let rot = ((basePage.rotation % 360) + 360) % 360
        let isSwapped = (rot == 90 || rot == 270)
        let pageW = max(1.0, isSwapped ? cropBox.height : cropBox.width)
        let pageH = max(1.0, isSwapped ? cropBox.width : cropBox.height)

        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: pageW, height: pageH)
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw PDFToolError.exportFailed("无法创建 PDF 旋转绘制上下文")
        }

        // CoreGraphics Y 轴向上，正弧度为逆时针；视觉顺时针转 fineAngleDegrees 对应 -radians
        let radians = CGFloat(-fineAngleDegrees * .pi / 180.0)
        let absCos = abs(cos(radians))
        let absSin = abs(sin(radians))

        let scale: CGFloat
        switch edgeMode {
        case .keepPageSize:
            scale = 1.0
        case .fitContent:
            let boundW = pageW * absCos + pageH * absSin
            let boundH = pageW * absSin + pageH * absCos
            scale = min(1.0, min(pageW / max(1.0, boundW), pageH / max(1.0, boundH)))
        }

        ctx.beginPDFPage(nil)
        // 纯白背景填充四角空隙
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(mediaBox)

        ctx.saveGState()
        ctx.translateBy(x: pageW / 2.0, y: pageH / 2.0)
        if scale < 1.0 {
            ctx.scaleBy(x: scale, y: scale)
        }
        ctx.rotate(by: radians)
        ctx.translateBy(x: -pageW / 2.0, y: -pageH / 2.0)

        // PDFPage.draw(with:to:) 内部会自动处理 page.rotation 和 cropBox 偏移，不可再重复 concatenate transform
        basePage.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        ctx.endPDFPage()
        ctx.closePDF()

        guard let doc = PDFDocument(data: pdfData as Data), doc.pageCount > 0 else {
            throw PDFToolError.exportFailed("生成旋转后的 PDF 页面失败")
        }
        return doc
    }

    // MARK: - 阶段一（快速路径）：PDF 矢量文字方向检测

    private struct VectorOrientationResult {
        let quarterTurns: Int
        let fineAngle: Double
        let confidence: Double
    }

    private static func detectVectorTextOrientation(
        page: PDFPage,
        maxSkew: Double
    ) -> VectorOrientationResult? {
        guard let rawText = page.string, rawText.count >= 18 else {
            return nil
        }

        let transform = page.transform(for: .cropBox)
        let chars = Array(rawText.utf16)
        let limit = min(chars.count, 500)

        // 按 4 个主方向（0° 右, 270° 下, 180° 左, 90° 上）收集有效字符推进向量
        var buckets: [Int: [Double]] = [0: [], 90: [], 180: [], 270: []]
        var prevCenter: CGPoint?
        var prevSize: CGFloat = 0

        for i in 0..<limit {
            let scalar = chars[i]
            // 跳过空白与控制字符，断行处重置前序点
            if scalar <= 32 || scalar == 0x3000 {
                if scalar == 10 || scalar == 13 {
                    prevCenter = nil
                }
                continue
            }

            let rawBounds = page.characterBounds(at: i)
            if rawBounds.isEmpty || rawBounds.width <= 0 || rawBounds.height <= 0 {
                prevCenter = nil
                continue
            }

            let rect = rawBounds.applying(transform)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let charScale = max(rect.width, rect.height)

            if let prev = prevCenter {
                let dx = center.x - prev.x
                let dy = center.y - prev.y
                let dist = hypot(dx, dy)
                let ref = max(charScale, prevSize, 4.0)

                // 只统计紧邻的同行字符（过滤换行和跨栏跳跃）
                if dist >= ref * 0.25 && dist <= ref * 2.4 {
                    let deg = Double(atan2(dy, dx)) * 180.0 / .pi // [-180, 180]
                    if abs(deg) <= 45 {
                        buckets[0, default: []].append(deg)
                    } else if deg > 45 && deg < 135 {
                        // 文字向上走 -> 页面逆时针转了 90°，需顺时针转 90°
                        buckets[90, default: []].append(deg - 90.0)
                    } else if deg < -45 && deg > -135 {
                        // 文字向下走 -> 页面顺时针转了 90°，需顺时针转 270°
                        buckets[270, default: []].append(deg + 90.0)
                    } else {
                        // 文字向左走 -> 倒立 180°
                        let rel = deg >= 0 ? (deg - 180.0) : (deg + 180.0)
                        buckets[180, default: []].append(rel)
                    }
                }
            }

            prevCenter = center
            prevSize = charScale
        }

        let totalPairs = buckets.values.reduce(0) { $0 + $1.count }
        guard totalPairs >= 12 else { return nil }

        guard let best = buckets.max(by: { $0.value.count < $1.value.count }) else {
            return nil
        }

        let ratio = Double(best.value.count) / Double(totalPairs)
        guard ratio >= 0.78 else { return nil }

        let sortedAngles = best.value.sorted()
        let medianSkew = sortedAngles[sortedAngles.count / 2]

        // 若矢量文字倾角明显异常超过限制，交由 Vision 图像分析进一步确认
        if abs(medianSkew) > maxSkew {
            return nil
        }

        return VectorOrientationResult(
            quarterTurns: best.key,
            fineAngle: medianSkew,
            confidence: min(0.99, ratio)
        )
    }

    // MARK: - 阶段一（扫描/图片路径）：Vision 四方向评分

    private struct VisionOCRScore {
        let quarterTurns: Int
        let score: Double
        let averageConfidence: Double
        let validBlockCount: Int
        let validCharCount: Int
        let observations: [VNRecognizedTextObservation]
    }

    private struct QuarterTurnDetectionResult {
        let quarterTurns: Int
        let confidence: Double
        let ocrScore: VisionOCRScore?
    }

    private static func detectQuarterTurnsWithVision(image: CGImage) -> QuarterTurnDetectionResult {
        // 四个候选方向：quarterTurns 表示将原图顺时针旋转多少度后变为正向
        let candidates: [(quarter: Int, orientation: CGImagePropertyOrientation)] = [
            (0, .up),
            (90, .right),
            (180, .down),
            (270, .left)
        ]

        // 先检测 0°（正向），如高置信度直接早停，大幅提升正常页面速度
        let upScore = runVisionOCR(on: image, orientation: .up)
        if upScore.validBlockCount >= 4 && upScore.validCharCount >= 20 && upScore.averageConfidence >= 0.80 {
            return QuarterTurnDetectionResult(
                quarterTurns: 0,
                confidence: min(0.98, upScore.averageConfidence),
                ocrScore: upScore
            )
        }

        var scores: [VisionOCRScore] = [upScore]
        for candidate in candidates.dropFirst() {
            let result = runVisionOCR(on: image, orientation: candidate.orientation)
            scores.append(
                VisionOCRScore(
                    quarterTurns: candidate.quarter,
                    score: result.score,
                    averageConfidence: result.averageConfidence,
                    validBlockCount: result.validBlockCount,
                    validCharCount: result.validCharCount,
                    observations: result.observations
                )
            )
        }

        guard let best = scores.max(by: { $0.score < $1.score }) else {
            return QuarterTurnDetectionResult(quarterTurns: 0, confidence: 0.2, ocrScore: nil)
        }

        // 若文字信号过弱（如纯风景图、空白页），保守保持 0° 并标低置信度
        if best.score < 3.0 {
            return QuarterTurnDetectionResult(quarterTurns: 0, confidence: 0.25, ocrScore: upScore)
        }

        let sortedScores = scores.map(\.score).sorted(by: >)
        let secondScore = sortedScores.count > 1 ? sortedScores[1] : 0.0
        let dominance = (best.score - secondScore) / max(best.score, 1.0)

        // 如果非 0° 方向并没有明显超过 0°（防止噪声误翻页），保持 0°
        if best.quarterTurns != 0 && best.score < upScore.score * 1.25 {
            return QuarterTurnDetectionResult(
                quarterTurns: 0,
                confidence: max(0.35, upScore.averageConfidence * 0.6),
                ocrScore: upScore
            )
        }

        let confidence = clamp(0.45 + dominance * 0.4 + best.averageConfidence * 0.15, min: 0.25, max: 0.99)
        return QuarterTurnDetectionResult(
            quarterTurns: best.quarterTurns,
            confidence: confidence,
            ocrScore: best
        )
    }

    private static func runVisionOCR(
        on image: CGImage,
        orientation: CGImagePropertyOrientation
    ) -> VisionOCRScore {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.minimumTextHeight = 0.012

        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
        } catch {
            // 若 GPU/ANE 在受限环境不可用，自动回退 CPU 推理
            let cpuRequest = VNRecognizeTextRequest()
            cpuRequest.recognitionLevel = .accurate
            cpuRequest.usesLanguageCorrection = true
            cpuRequest.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            cpuRequest.minimumTextHeight = 0.012
            if #available(macOS 14.0, *) {
                if let devices = try? cpuRequest.supportedComputeStageDevices,
                   let cpuDevice = devices[.main]?.first(where: {
                    if case .cpu = $0 { return true }
                    return false
                }) {
                    cpuRequest.setComputeDevice(cpuDevice, for: .main)
                }
            }
            do {
                try handler.perform([cpuRequest])
                return scoreVisionObservations(
                    cpuRequest.results ?? [],
                    image: image,
                    orientation: orientation
                )
            } catch {
                return VisionOCRScore(
                    quarterTurns: 0,
                    score: 0,
                    averageConfidence: 0,
                    validBlockCount: 0,
                    validCharCount: 0,
                    observations: []
                )
            }
        }

        return scoreVisionObservations(
            request.results ?? [],
            image: image,
            orientation: orientation
        )
    }

    private static func scoreVisionObservations(
        _ observations: [VNRecognizedTextObservation],
        image: CGImage,
        orientation: CGImagePropertyOrientation
    ) -> VisionOCRScore {
        let isSwapped = (orientation == .left || orientation == .right)
        let viewW = CGFloat(isSwapped ? image.height : image.width)
        let viewH = CGFloat(isSwapped ? image.width : image.height)

        var totalScore = 0.0
        var confSum = 0.0
        var validBlocks = 0
        var validChars = 0

        for obs in observations {
            guard let candidate = obs.topCandidates(1).first else { continue }
            let conf = Double(candidate.confidence)
            let cleanedCount = countMeaningfulCharacters(candidate.string)
            guard cleanedCount >= 2, conf >= 0.35 else { continue }

            // 校验在当前方向下该文本框是否呈正常水平展开（而非侧立/倒立误识）
            let dx = (obs.bottomRight.x - obs.bottomLeft.x) * viewW
            let dy = (obs.bottomRight.y - obs.bottomLeft.y) * viewH
            let upX = (obs.topLeft.x - obs.bottomLeft.x) * viewW
            let upY = (obs.topLeft.y - obs.bottomLeft.y) * viewH

            let lineLen = hypot(dx, dy)
            let lineHeight = hypot(upX, upY)
            let aspect = lineLen / max(lineHeight, 1.0)

            // 若文本框底边朝右且顶边朝上，为正向文本；若 Vision 自动倒认了侧立/倒立字，给惩罚
            let isForwardRight = dx > 0 && abs(dx) >= abs(dy)
            let isUpright = upY > 0 && abs(upY) >= abs(upX)
            let orientationBonus: Double = (isForwardRight && isUpright) ? 1.0 : 0.15
            let aspectWeight: Double = aspect >= 1.2 ? 1.0 : 0.4

            totalScore += Double(cleanedCount) * conf * conf * aspectWeight * orientationBonus
            confSum += conf
            validBlocks += 1
            validChars += cleanedCount
        }

        let avgConf = validBlocks > 0 ? (confSum / Double(validBlocks)) : 0.0
        return VisionOCRScore(
            quarterTurns: 0,
            score: totalScore,
            averageConfidence: avgConf,
            validBlockCount: validBlocks,
            validCharCount: validChars,
            observations: observations
        )
    }

    private static func countMeaningfulCharacters(_ text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar)
                || (scalar.value >= 0x4E00 && scalar.value <= 0x9FFF)
                || (scalar.value >= 0x3400 && scalar.value <= 0x4DBF) {
                count += 1
            }
        }
        return count
    }

    // MARK: - 阶段二（算法 1）：Vision 文本行外接框几何拟合

    private struct SkewEstimate {
        let angle: Double // 顺时针纠偏角度（度）
        let confidence: Double
    }

    private static func estimateSkewFromTextObservations(
        _ observations: [VNRecognizedTextObservation],
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        maxSkew: Double
    ) -> SkewEstimate? {
        var samples: [(angle: Double, weight: Double)] = []
        let minLineLength = max(imageWidth, imageHeight) * 0.07

        for obs in observations {
            guard let candidate = obs.topCandidates(1).first,
                  candidate.confidence >= 0.4 else {
                continue
            }

            // 计算底边与顶边在真实像素坐标下的向量（必须乘 W、H，避免非正方形图像角度失真）
            let bdx = (obs.bottomRight.x - obs.bottomLeft.x) * imageWidth
            let bdy = (obs.bottomRight.y - obs.bottomLeft.y) * imageHeight
            let tdx = (obs.topRight.x - obs.topLeft.x) * imageWidth
            let tdy = (obs.topRight.y - obs.topLeft.y) * imageHeight

            let avgDx = (bdx + tdx) * 0.5
            let avgDy = (bdy + tdy) * 0.5
            let lineLen = hypot(avgDx, avgDy)

            let boxH = hypot(
                (obs.topLeft.x - obs.bottomLeft.x) * imageWidth,
                (obs.topLeft.y - obs.bottomLeft.y) * imageHeight
            )
            let aspect = lineLen / max(boxH, 1.0)

            // 仅采信足够长且扁平的文本行，过滤页码、公章、单字噪点
            guard avgDx > 0, lineLen >= minLineLength, aspect >= 2.2 else {
                continue
            }

            // CG / Vision Y 轴向上：dy > 0 表示左低右高，需顺时针转 +deg；dy < 0 表示左高右低，需顺时针转 -deg
            let deg = Double(atan2(avgDy, avgDx)) * 180.0 / .pi
            guard abs(deg) <= maxSkew else { continue }

            let weight = Double(lineLen) * Double(candidate.confidence)
            samples.append((angle: deg, weight: weight))
        }

        guard samples.count >= 2 else { return nil }

        let median = weightedMedian(samples)
        // 检查样本一致性（加权平均绝对偏差），过滤杂乱手写页
        let mad = samples.map { abs($0.angle - median) }.sorted()[samples.count / 2]
        guard mad <= 3.5 else { return nil }

        let conf = clamp(0.70 + min(0.25, Double(samples.count) * 0.03) - mad * 0.05, min: 0.45, max: 0.98)
        return SkewEstimate(angle: median, confidence: conf)
    }

    // MARK: - 阶段二（算法 2）：Vision 纸张边框检测（少文字扫描件兜底）

    private static func estimateSkewFromDocumentContour(
        image: CGImage,
        maxSkew: Double
    ) -> SkewEstimate? {
        let request = VNDetectDocumentSegmentationRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let obs = request.results?.first, obs.confidence >= 0.6 else {
            return nil
        }

        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let tl = CGPoint(x: obs.topLeft.x * w, y: obs.topLeft.y * h)
        let tr = CGPoint(x: obs.topRight.x * w, y: obs.topRight.y * h)
        let bl = CGPoint(x: obs.bottomLeft.x * w, y: obs.bottomLeft.y * h)
        let br = CGPoint(x: obs.bottomRight.x * w, y: obs.bottomRight.y * h)

        var edgeSamples: [(angle: Double, weight: Double)] = []

        // 水平边（上边、下边）
        for (p1, p2) in [(tl, tr), (bl, br)] {
            let dx = p2.x - p1.x
            let dy = p2.y - p1.y
            let len = hypot(dx, dy)
            if dx > 0 && len > w * 0.25 {
                let deg = Double(atan2(dy, dx)) * 180.0 / .pi
                if abs(deg) <= maxSkew {
                    edgeSamples.append((angle: deg, weight: Double(len)))
                }
            }
        }

        // 垂直边（左边、右边）：理想方向为 (0, +1) 即 +90°
        for (p1, p2) in [(bl, tl), (br, tr)] {
            let dx = p2.x - p1.x
            let dy = p2.y - p1.y
            let len = hypot(dx, dy)
            if dy > 0 && len > h * 0.25 {
                let deg = Double(atan2(dy, dx)) * 180.0 / .pi - 90.0
                if abs(deg) <= maxSkew {
                    edgeSamples.append((angle: deg, weight: Double(len)))
                }
            }
        }

        guard !edgeSamples.isEmpty else { return nil }
        let angle = weightedMedian(edgeSamples)
        return SkewEstimate(angle: angle, confidence: Double(obs.confidence) * 0.85)
    }

    // MARK: - 阶段二（算法 3）：水平投影轮廓分析（表格/线条图/模糊件兜底）

    private static func estimateSkewFromProjectionProfile(
        image: CGImage,
        maxSkew: Double
    ) -> SkewEstimate? {
        let targetW = min(560, image.width)
        let scale = Double(targetW) / Double(max(1, image.width))
        let targetH = max(32, Int((Double(image.height) * scale).rounded()))

        // 渲染为 8-bit 灰度缓冲
        var grayPixels = [UInt8](repeating: 255, count: targetW * targetH)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &grayPixels,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        // 计算二值化反色图（深色文字/线条 = 255，白色背景 = 0）
        var sum: Int = 0
        for px in grayPixels { sum += Int(px) }
        let mean = Double(sum) / Double(grayPixels.count)
        let threshold = UInt8(clamp(mean - 25.0, min: 90.0, max: 215.0))

        var inkPixels = [UInt8](repeating: 0, count: targetW * targetH)
        var inkCount = 0
        for i in 0..<grayPixels.count {
            if grayPixels[i] < threshold {
                inkPixels[i] = 255
                inkCount += 1
            }
        }

        // 墨迹过少（空白页）或过满（全黑）不猜测角度
        let inkRatio = Double(inkCount) / Double(grayPixels.count)
        guard inkRatio >= 0.005 && inkRatio <= 0.75 else { return nil }

        var rotatedPixels = [UInt8](repeating: 0, count: targetW * targetH)
        var rowSums = [Double](repeating: 0, count: targetH)
        var rowDiffs = [Double](repeating: 0, count: max(1, targetH - 1))

        /// 计算将图像顺时针旋转 clockwiseDeg 度后的水平投影锐度
        func evaluateSharpness(clockwiseDeg: Double) -> Double {
            // vImageRotate_Planar8 在顶左原点内存布局中，正弧度为逆时针旋转、负弧度为顺时针旋转
            let radians = Float(-clockwiseDeg * .pi / 180.0)
            inkPixels.withUnsafeMutableBytes { srcRaw in
                rotatedPixels.withUnsafeMutableBytes { dstRaw in
                    var srcBuf = vImage_Buffer(
                        data: srcRaw.baseAddress!,
                        height: vImagePixelCount(targetH),
                        width: vImagePixelCount(targetW),
                        rowBytes: targetW
                    )
                    var dstBuf = vImage_Buffer(
                        data: dstRaw.baseAddress!,
                        height: vImagePixelCount(targetH),
                        width: vImagePixelCount(targetW),
                        rowBytes: targetW
                    )
                    vImageRotate_Planar8(&srcBuf, &dstBuf, nil, radians, 0, vImage_Flags(kvImageBackgroundColorFill))
                }
            }

            // 忽略上下边缘 5% 防止旋转边界干扰
            let marginY = max(1, targetH / 20)
            for y in marginY..<(targetH - marginY) {
                let rowStart = y * targetW
                var s = 0
                for x in 0..<targetW {
                    if rotatedPixels[rowStart + x] > 127 {
                        s += 1
                    }
                }
                rowSums[y] = Double(s)
            }

            var sharpness = 0.0
            let validCount = (targetH - marginY) - marginY - 1
            if validCount > 2 {
                for y in marginY..<(targetH - marginY - 1) {
                    let d = rowSums[y + 1] - rowSums[y]
                    rowDiffs[y] = d * d
                }
                vDSP_sveD(Array(rowDiffs[marginY..<(targetH - marginY - 1)]), 1, &sharpness, vDSP_Length(validCount))
            }
            return sharpness
        }

        // 粗搜（1.0° 步长）
        var bestAngle = 0.0
        var bestScore = -1.0
        var zeroScore = 0.0
        let maxInt = Int(maxSkew.rounded(.up))

        for step in -maxInt...maxInt {
            let deg = Double(step)
            if abs(deg) > maxSkew { continue }
            let sc = evaluateSharpness(clockwiseDeg: deg)
            if step == 0 { zeroScore = sc }
            if sc > bestScore {
                bestScore = sc
                bestAngle = deg
            }
        }

        // 精搜（0.1° 步长）
        let fineStart = max(-maxSkew, bestAngle - 1.2)
        let fineEnd = min(maxSkew, bestAngle + 1.2)
        var current = fineStart
        while current <= fineEnd + 0.001 {
            let sc = evaluateSharpness(clockwiseDeg: current)
            if sc > bestScore {
                bestScore = sc
                bestAngle = current
            }
            current += 0.1
        }

        // 如果最佳角度相比 0° 提升极微弱，说明缺乏清晰水平结构，保守返回 0°
        guard zeroScore > 0 else { return nil }
        let gain = (bestScore - zeroScore) / zeroScore
        if abs(bestAngle) >= 0.4 && gain < 0.04 {
            return SkewEstimate(angle: 0.0, confidence: 0.35)
        }

        let conf = clamp(0.45 + min(0.45, gain * 1.2), min: 0.35, max: 0.88)
        return SkewEstimate(angle: bestAngle, confidence: conf)
    }

    // MARK: - 图像渲染与旋转辅助

    static func renderPageForAnalysis(_ page: PDFPage, maxDimension: CGFloat) -> CGImage? {
        let box = page.bounds(for: .cropBox)
        let rot = ((page.rotation % 360) + 360) % 360
        let isSwapped = (rot == 90 || rot == 270)
        let pageW = max(1.0, isSwapped ? box.height : box.width)
        let pageH = max(1.0, isSwapped ? box.width : box.height)

        let scale = min(2.2, maxDimension / max(pageW, pageH))
        let pixelW = max(1, Int((pageW * scale).rounded()))
        let pixelH = max(1, Int((pageH * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        // PDFPage.draw(with:to:) 内部会自动处理 page.rotation 和 cropBox
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        return ctx.makeImage()
    }

    /// 将 CGImage 顺时针旋转 90° / 180° / 270°
    private static func rotateCGImageClockwise(_ image: CGImage, quarterTurns: Int) -> CGImage? {
        let norm = ((quarterTurns % 360) + 360) % 360
        guard norm != 0 else { return image }

        let w = image.width
        let h = image.height
        let outW = (norm == 90 || norm == 270) ? h : w
        let outH = (norm == 90 || norm == 270) ? w : h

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
            return nil
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))

        // CGContext Y 轴向上，顺时针旋转为负弧度
        ctx.translateBy(x: CGFloat(outW) / 2.0, y: CGFloat(outH) / 2.0)
        ctx.rotate(by: CGFloat(-Double(norm) * .pi / 180.0))
        ctx.translateBy(x: -CGFloat(w) / 2.0, y: -CGFloat(h) / 2.0)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        return ctx.makeImage()
    }

    // MARK: - 数学工具

    private static func weightedMedian(_ samples: [(angle: Double, weight: Double)]) -> Double {
        let sorted = samples.sorted { $0.angle < $1.angle }
        let totalWeight = sorted.reduce(0.0) { $0 + $1.weight }
        guard totalWeight > 0 else { return sorted[sorted.count / 2].angle }

        var cumulative = 0.0
        for item in sorted {
            cumulative += item.weight
            if cumulative >= totalWeight * 0.5 {
                return item.angle
            }
        }
        return sorted.last?.angle ?? 0.0
    }

    private static func clamp(_ value: Double, min minVal: Double, max maxVal: Double) -> Double {
        Swift.max(minVal, Swift.min(maxVal, value))
    }

    private static func roundToTenth(_ value: Double) -> Double {
        let rounded = (value * 10.0).rounded() / 10.0
        return abs(rounded) < 0.05 ? 0.0 : rounded
    }

    private static func makeNote(
        quarterTurns: Int,
        fineAngle: Double,
        method: PageAngleDetectionMethod
    ) -> String {
        let q = ((quarterTurns % 360) + 360) % 360
        let hasFine = abs(fineAngle) >= 0.05
        if q == 0 && !hasFine {
            return "页面方向正常（\(method.rawValue)）"
        }
        var parts: [String] = []
        if q != 0 {
            parts.append("顺时针扶正 \(q)°")
        }
        if hasFine {
            let dir = fineAngle > 0 ? "顺时针" : "逆时针"
            parts.append("\(dir)微调 \(String(format: "%.1f°", abs(fineAngle)))")
        }
        return parts.joined(separator: "，") + "（\(method.rawValue)）"
    }
}
