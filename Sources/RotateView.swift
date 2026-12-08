import AppKit
import Combine
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class RotateViewModel: ObservableObject {
    @Published var sourceURL: URL?
    @Published var document: PDFDocument?
    @Published var pageCount: Int = 0
    @Published var fileSizeText: String = ""

    @Published var adjustments: [PageRotationAdjustment] = []
    @Published var selectedPageIndex: Int = 0
    @Published var currentPreviewImage: NSImage?
    @Published var pageThumbnails: [Int: NSImage] = [:]

    @Published var options = DeskewOptions()
    @Published var showGuideGrid: Bool = true
    @Published var isDropTargeted: Bool = false

    @Published var isAnalyzing: Bool = false
    @Published var isExporting: Bool = false
    @Published var progress: Double = 0
    @Published var statusMessage: String = ""
    @Published var lastExportResult: RotateExportResult?
    @Published var errorMessage: String?
    @Published var infoBanner: String?

    var isBusy: Bool { isAnalyzing || isExporting }

    var currentAdjustment: PageRotationAdjustment {
        guard selectedPageIndex >= 0, selectedPageIndex < adjustments.count else {
            return PageRotationAdjustment(pageIndex: 0)
        }
        return adjustments[selectedPageIndex]
    }

    var adjustedPageCount: Int {
        adjustments.filter(\.hasAdjustment).count
    }

    var losslessPageCount: Int {
        adjustments.filter(\.isLosslessQuarterOnly).count
    }

    var fineAnglePageCount: Int {
        adjustments.filter(\.hasFineAngle).count
    }

    var lowConfidencePageCount: Int {
        adjustments.filter(\.isLowConfidence).count
    }

    var summaryText: String {
        guard sourceURL != nil, pageCount > 0 else {
            return "请先选择或拖入需要自动纠偏/旋转的 PDF 文件"
        }
        if adjustedPageCount == 0 {
            return "共 \(pageCount) 页，当前暂无待旋转页面（可点击「一键自动识别」或手动调节）"
        }
        var detail = "共 \(pageCount) 页，\(adjustedPageCount) 页待旋转"
        var parts: [String] = []
        if losslessPageCount > 0 { parts.append("\(losslessPageCount) 页无损 90° 倍数") }
        if fineAnglePageCount > 0 { parts.append("\(fineAnglePageCount) 页精细角度纠偏") }
        if !parts.isEmpty {
            detail += "（" + parts.joined(separator: "，") + "）"
        }
        return detail
    }

    // MARK: - 文件加载与预览

    func pickSourcePDF() {
        let panel = NSOpenPanel()
        panel.title = "选择要自动识别方向或纠偏的 PDF 文件"
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            loadSourcePDF(url: url)
        }
    }

    func loadSourcePDF(url: URL) {
        guard let doc = PDFDocument(url: url), doc.pageCount > 0 else {
            errorMessage = "无法读取所选文件，请确认它是有效的 PDF 文档。"
            return
        }
        sourceURL = url
        document = doc
        pageCount = doc.pageCount
        selectedPageIndex = 0
        adjustments = (0..<doc.pageCount).map { PageRotationAdjustment(pageIndex: $0) }
        pageThumbnails = [:]

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        fileSizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)

        errorMessage = nil
        lastExportResult = nil
        infoBanner = nil
        refreshCurrentPreview()
        preloadThumbnails(for: url, count: doc.pageCount)
    }

    func clearSource() {
        sourceURL = nil
        document = nil
        pageCount = 0
        fileSizeText = ""
        adjustments = []
        selectedPageIndex = 0
        currentPreviewImage = nil
        pageThumbnails = [:]
        errorMessage = nil
        lastExportResult = nil
        infoBanner = nil
    }

    func selectPage(_ index: Int) {
        guard index >= 0, index < pageCount else { return }
        selectedPageIndex = index
        refreshCurrentPreview()
    }

    func stepPage(by delta: Int) {
        selectPage(selectedPageIndex + delta)
    }

    func refreshCurrentPreview() {
        guard let document, selectedPageIndex >= 0, selectedPageIndex < document.pageCount else {
            currentPreviewImage = nil
            return
        }
        currentPreviewImage = PDFProcessor.renderThumbnail(
            from: document,
            pageIndex: selectedPageIndex,
            maxSize: CGSize(width: 720, height: 960)
        )
    }

    private func preloadThumbnails(for url: URL, count: Int) {
        let maxPreload = min(count, 120)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let doc = PDFDocument(url: url) else { return }
            for idx in 0..<maxPreload {
                autoreleasepool {
                    if let thumb = PDFProcessor.renderThumbnail(
                        from: doc,
                        pageIndex: idx,
                        maxSize: CGSize(width: 64, height: 86)
                    ) {
                        DispatchQueue.main.async {
                            guard self?.sourceURL == url else { return }
                            self?.pageThumbnails[idx] = thumb
                        }
                    }
                }
            }
        }
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: URL.self) }) else {
            return false
        }
        _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
            guard let url, url.pathExtension.lowercased() == "pdf" else { return }
            DispatchQueue.main.async {
                self?.loadSourcePDF(url: url)
            }
        }
        return true
    }

    // MARK: - 自定义角度范围与单页/全局微调

    func setMaxSkewAngle(_ newValue: Double) {
        let clamped = max(1.0, min(45.0, newValue.rounded()))
        options.maxSkewAngle = clamped
        // 同步将已有页面的精细角度钳制在自定义范围内
        for i in adjustments.indices {
            if abs(adjustments[i].fineAngle) > clamped {
                adjustments[i].fineAngle = adjustments[i].fineAngle > 0 ? clamped : -clamped
            }
        }
    }

    func rotateCurrentQuarter(by deltaDegrees: Int) {
        guard selectedPageIndex >= 0, selectedPageIndex < adjustments.count else { return }
        let next = ((adjustments[selectedPageIndex].quarterTurns + deltaDegrees) % 360 + 360) % 360
        adjustments[selectedPageIndex].quarterTurns = next
        adjustments[selectedPageIndex].method = .manual
        adjustments[selectedPageIndex].confidence = 1.0
        adjustments[selectedPageIndex].note = "已手动调整本页角度"
        lastExportResult = nil
        infoBanner = nil
    }

    func setCurrentFineAngle(_ angle: Double) {
        guard selectedPageIndex >= 0, selectedPageIndex < adjustments.count else { return }
        let limit = options.maxSkewAngle
        let clamped = max(-limit, min(limit, angle))
        let rounded = (clamped * 10.0).rounded() / 10.0
        adjustments[selectedPageIndex].fineAngle = abs(rounded) < 0.05 ? 0.0 : rounded
        adjustments[selectedPageIndex].method = .manual
        adjustments[selectedPageIndex].confidence = 1.0
        adjustments[selectedPageIndex].note = "已手动调整本页精细角度"
        lastExportResult = nil
        infoBanner = nil
    }

    func nudgeCurrentFineAngle(by delta: Double) {
        setCurrentFineAngle(currentAdjustment.fineAngle + delta)
    }

    func resetCurrentPage() {
        guard selectedPageIndex >= 0, selectedPageIndex < adjustments.count else { return }
        adjustments[selectedPageIndex] = PageRotationAdjustment(
            pageIndex: selectedPageIndex,
            quarterTurns: 0,
            fineAngle: 0,
            confidence: 1.0,
            method: .manual,
            note: "已重置本页"
        )
        lastExportResult = nil
        infoBanner = nil
    }

    /// 将当前页的旋转设置（大方向 + 精细偏斜角）一键应用到全部页面
    func applyCurrentAdjustmentToAllPages() {
        guard !adjustments.isEmpty else { return }
        let source = currentAdjustment
        for i in adjustments.indices {
            adjustments[i].quarterTurns = source.normalizedQuarterTurns
            adjustments[i].fineAngle = source.fineAngle
            adjustments[i].confidence = 1.0
            adjustments[i].method = .manual
            adjustments[i].note = "已统一应用第 \(selectedPageIndex + 1) 页的角度设置"
        }
        lastExportResult = nil
        let desc = source.hasAdjustment ? source.badgeText : "0°（原方向）"
        infoBanner = "已将当前页角度（\(desc)）应用到全部 \(adjustments.count) 页"
    }

    func resetAllPages() {
        for i in adjustments.indices {
            adjustments[i] = PageRotationAdjustment(pageIndex: i)
        }
        lastExportResult = nil
        infoBanner = "已重置全部页面角度"
    }

    // MARK: - 自动识别

    func analyzeAllPages() {
        guard let sourceURL, !isBusy else { return }
        guard options.detectQuarterTurns || options.detectFineSkew else {
            errorMessage = "请至少开启「大方向识别」或「精细偏斜纠偏」中的一项。"
            return
        }

        let currentOptions = options
        isAnalyzing = true
        progress = 0
        statusMessage = "准备分析全部页面..."
        errorMessage = nil
        lastExportResult = nil
        infoBanner = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let detected = try PDFDeskewEngine.analyzeDocument(
                    at: sourceURL,
                    options: currentOptions
                ) { value, message in
                    DispatchQueue.main.async {
                        self?.progress = value
                        self?.statusMessage = message
                    }
                }
                DispatchQueue.main.async {
                    self?.isAnalyzing = false
                    self?.adjustments = detected
                    let changed = detected.filter(\.hasAdjustment).count
                    let lowConf = detected.filter(\.isLowConfidence).count
                    if changed == 0 {
                        self?.infoBanner = "检测完成：全部 \(detected.count) 页方向均已正常。"
                    } else if lowConf > 0 {
                        self?.infoBanner = "检测完成：发现 \(changed) 页需要旋转/纠偏（其中 \(lowConf) 页置信度较低，建议抽查确认）。"
                    } else {
                        self?.infoBanner = "检测完成：发现 \(changed) 页需要旋转/纠偏，可在右侧预览核对或直接导出。"
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self?.isAnalyzing = false
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func analyzeCurrentPageOnly() {
        guard let sourceURL, !isBusy else { return }
        guard options.detectQuarterTurns || options.detectFineSkew else {
            errorMessage = "请至少开启「大方向识别」或「精细偏斜纠偏」中的一项。"
            return
        }

        let targetIdx = selectedPageIndex
        let currentOptions = options
        isAnalyzing = true
        progress = 0.2
        statusMessage = "正在识别第 \(targetIdx + 1) 页..."
        errorMessage = nil
        infoBanner = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let doc = PDFDocument(url: sourceURL),
                  let page = doc.page(at: targetIdx) else {
                DispatchQueue.main.async {
                    self?.isAnalyzing = false
                    self?.errorMessage = "读取第 \(targetIdx + 1) 页失败"
                }
                return
            }
            let result = PDFDeskewEngine.analyzePage(page, pageIndex: targetIdx, options: currentOptions)
            DispatchQueue.main.async {
                self?.isAnalyzing = false
                self?.progress = 1.0
                if let count = self?.adjustments.count, targetIdx < count {
                    self?.adjustments[targetIdx] = result
                }
                self?.infoBanner = "第 \(targetIdx + 1) 页识别完成：\(result.note)"
            }
        }
    }

    // MARK: - 导出纠偏后的 PDF

    func startExport() {
        guard let sourceURL, !isBusy else { return }

        let panel = NSSavePanel()
        panel.title = "保存纠偏旋转后的 PDF"
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(stem)_纠偏.pdf"
        panel.directoryURL = sourceURL.deletingLastPathComponent()

        guard panel.runModal() == .OK, let outputURL = panel.url else { return }

        let currentAdjustments = adjustments
        let edgeMode = options.edgeMode
        isExporting = true
        progress = 0
        statusMessage = "准备导出纠偏后的 PDF..."
        errorMessage = nil
        lastExportResult = nil
        infoBanner = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result = try PDFDeskewEngine.exportRotatedPDF(
                    sourceURL: sourceURL,
                    adjustments: currentAdjustments,
                    edgeMode: edgeMode,
                    outputURL: outputURL
                ) { value, message in
                    DispatchQueue.main.async {
                        self?.progress = value
                        self?.statusMessage = message
                    }
                }
                DispatchQueue.main.async {
                    self?.isExporting = false
                    self?.lastExportResult = result
                }
            } catch {
                DispatchQueue.main.async {
                    self?.isExporting = false
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - 水平/垂直参考网格覆盖层

private struct AlignmentGridOverlay: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                let rows = 8
                let cols = 6
                for i in 1..<rows {
                    let y = geo.size.height * CGFloat(i) / CGFloat(rows)
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: geo.size.width, y: y))
                }
                for j in 1..<cols {
                    let x = geo.size.width * CGFloat(j) / CGFloat(cols)
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: geo.size.height))
                }
            }
            .stroke(Color.accentColor.opacity(0.32), style: StrokeStyle(lineWidth: 0.75, dash: [4, 4]))

            // 中心水平主参照线（更醒目，便于核对文字行水平度）
            Path { path in
                let midY = geo.size.height / 2.0
                path.move(to: CGPoint(x: 0, y: midY))
                path.addLine(to: CGPoint(x: geo.size.width, y: midY))
            }
            .stroke(Color.red.opacity(0.42), lineWidth: 1.0)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 主视图

struct RotateView: View {
    @ObservedObject var viewModel: RotateViewModel

    private let quickAngleRanges: [Double] = [5, 15, 30, 45]

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.sourceURL == nil {
                emptyDropZone
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    leftPageListPane
                        .frame(width: 245)

                    Divider()

                    rightWorkspacePane
                }
            }

            Divider()

            bottomActionBar
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .onDrop(of: [.fileURL], isTargeted: $viewModel.isDropTargeted) { providers in
            viewModel.handleDrop(providers: providers)
        }
    }

    // MARK: - 空状态投递区

    private var emptyDropZone: some View {
        VStack(spacing: 14) {
            Image(systemName: "rotate.right.fill")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(viewModel.isDropTargeted ? Color.accentColor : Color.secondary)

            Text("拖入需要自动扶正或纠偏的 PDF 文件")
                .font(.headline)

            VStack(spacing: 4) {
                Text("自动识别页面横置（90°/270°）、倒立（180°）以及扫描歪斜的任意角度")
                Text("支持自定义纠偏角度范围、参考网格线实时预览，以及单页微调与一键应用到全部页")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

            Button("选择 PDF 文件...") {
                viewModel.pickSourcePDF()
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    viewModel.isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: viewModel.isDropTargeted ? 2 : 1.5, dash: [6, 4])
                )
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(
                            viewModel.isDropTargeted
                                ? Color.accentColor.opacity(0.08)
                                : Color(nsColor: .controlBackgroundColor).opacity(0.6)
                        )
                )
        )
    }

    // MARK: - 左侧页面列表

    private var leftPageListPane: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                if let url = viewModel.sourceURL {
                    Text(url.lastPathComponent)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack {
                        Label("\(viewModel.pageCount) 页", systemImage: "doc.on.doc")
                        Spacer()
                        Text(viewModel.fileSizeText)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Button {
                    viewModel.analyzeAllPages()
                } label: {
                    Label("一键自动识别全部页面", systemImage: "wand.and.stars")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isBusy)

                HStack(spacing: 6) {
                    Button("更换 PDF...") {
                        viewModel.pickSourcePDF()
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(viewModel.isBusy)

                    Button("清除") {
                        viewModel.clearSource()
                    }
                    .disabled(viewModel.isBusy)
                }
                .controlSize(.small)
            }
            .padding(12)

            Divider()

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(viewModel.adjustments) { adj in
                        pageListRow(adj)
                    }
                }
                .padding(8)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))
    }

    private func pageListRow(_ adj: PageRotationAdjustment) -> some View {
        let isSelected = adj.pageIndex == viewModel.selectedPageIndex
        return Button {
            viewModel.selectPage(adj.pageIndex)
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.white)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 0.5)
                        )
                    if let thumb = viewModel.pageThumbnails[adj.pageIndex] {
                        Image(nsImage: thumb)
                            .resizable()
                            .scaledToFit()
                            .rotationEffect(.degrees(adj.totalClockwiseDegrees))
                            .padding(2)
                    } else {
                        Image(systemName: "doc")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 30, height: 38)
                .clipped()

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("第 \(adj.pageIndex + 1) 页")
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        if adj.isLowConfidence {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .help("低置信度，建议人工核对")
                        }
                    }

                    Text(adj.badgeText)
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .foregroundStyle(badgeForeground(for: adj))
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(badgeForeground(for: adj).opacity(0.14))
                        )
                }

                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func badgeForeground(for adj: PageRotationAdjustment) -> Color {
        if adj.hasAdjustment {
            return adj.hasFineAngle ? .orange : .blue
        }
        return adj.method == .none ? .secondary : .green
    }

    // MARK: - 右侧预览与控制工作区

    private var rightWorkspacePane: some View {
        HStack(spacing: 0) {
            // 中间实时预览区
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        viewModel.stepPage(by: -1)
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(viewModel.selectedPageIndex <= 0)

                    Text("第 \(viewModel.selectedPageIndex + 1) / \(viewModel.pageCount) 页")
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()

                    Button {
                        viewModel.stepPage(by: 1)
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(viewModel.selectedPageIndex >= viewModel.pageCount - 1)

                    Spacer()

                    Toggle("水平参考线", isOn: $viewModel.showGuideGrid)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                // 带实时旋转与参考线的预览画布
                GeometryReader { geo in
                    let adj = viewModel.currentAdjustment
                    let fitScale = previewScaleFactor(for: adj, edgeMode: viewModel.options.edgeMode)

                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                            )

                        if let img = viewModel.currentPreviewImage {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFit()
                                .scaleEffect(fitScale)
                                .rotationEffect(.degrees(adj.totalClockwiseDegrees))
                                .frame(
                                    maxWidth: max(60, geo.size.width - 36),
                                    maxHeight: max(60, geo.size.height - 36)
                                )
                                .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                                .animation(.easeOut(duration: 0.12), value: adj.totalClockwiseDegrees)
                        } else {
                            ProgressView()
                        }

                        if viewModel.showGuideGrid {
                            AlignmentGridOverlay()
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // 当前页识别状态说明
                HStack(spacing: 6) {
                    Image(systemName: viewModel.currentAdjustment.isLowConfidence ? "exclamationmark.triangle.fill" : "info.circle")
                        .foregroundStyle(viewModel.currentAdjustment.isLowConfidence ? .orange : .secondary)
                    Text(viewModel.currentAdjustment.note.isEmpty ? "尚未检测当前页，可点击识别或手动调节角度" : viewModel.currentAdjustment.note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // 右侧控制面板
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 1. 当前页旋转与精细角度控制
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 6) {
                                Button {
                                    viewModel.rotateCurrentQuarter(by: -90)
                                } label: {
                                    Label("左转 90°", systemImage: "rotate.left")
                                        .frame(maxWidth: .infinity)
                                }

                                Button {
                                    viewModel.rotateCurrentQuarter(by: 90)
                                } label: {
                                    Label("右转 90°", systemImage: "rotate.right")
                                        .frame(maxWidth: .infinity)
                                }
                            }
                            .controlSize(.small)

                            HStack(spacing: 6) {
                                Button {
                                    viewModel.rotateCurrentQuarter(by: 180)
                                } label: {
                                    Text("翻转 180°")
                                        .frame(maxWidth: .infinity)
                                }

                                Button {
                                    viewModel.analyzeCurrentPageOnly()
                                } label: {
                                    Label("识别本页", systemImage: "sparkles")
                                        .frame(maxWidth: .infinity)
                                }
                                .disabled(viewModel.isBusy)
                            }
                            .controlSize(.small)

                            Divider()

                            // 精细角度控制（滑块 + 0.1° 步进微调）
                            HStack {
                                Text("精细纠偏角度")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text(String(format: "%+.1f°", viewModel.currentAdjustment.fineAngle))
                                    .font(.subheadline.bold())
                                    .monospacedDigit()
                                    .foregroundStyle(viewModel.currentAdjustment.hasFineAngle ? Color.accentColor : Color.secondary)
                            }

                            Slider(
                                value: Binding(
                                    get: { viewModel.currentAdjustment.fineAngle },
                                    set: { viewModel.setCurrentFineAngle($0) }
                                ),
                                in: -viewModel.options.maxSkewAngle...viewModel.options.maxSkewAngle,
                                step: 0.1
                            )

                            HStack(spacing: 6) {
                                Button("-1°") { viewModel.nudgeCurrentFineAngle(by: -1.0) }
                                Button("-0.1°") { viewModel.nudgeCurrentFineAngle(by: -0.1) }
                                Spacer()
                                Button("归零") { viewModel.setCurrentFineAngle(0) }
                                    .disabled(!viewModel.currentAdjustment.hasFineAngle)
                                Spacer()
                                Button("+0.1°") { viewModel.nudgeCurrentFineAngle(by: 0.1) }
                                Button("+1°") { viewModel.nudgeCurrentFineAngle(by: 1.0) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)

                            Divider()

                            // 应用到全部页 / 重置操作
                            Button {
                                viewModel.applyCurrentAdjustmentToAllPages()
                            } label: {
                                Label("应用当前角度到全部页", systemImage: "square.stack.3d.down.right")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(viewModel.pageCount < 2 || viewModel.isBusy)

                            HStack(spacing: 6) {
                                Button("重置本页") {
                                    viewModel.resetCurrentPage()
                                }
                                .frame(maxWidth: .infinity)

                                Button("重置全部页") {
                                    viewModel.resetAllPages()
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .controlSize(.small)
                            .disabled(viewModel.isBusy)
                        }
                        .padding(6)
                    } label: {
                        Label("当前页调节（第 \(viewModel.selectedPageIndex + 1) 页）", systemImage: "slider.horizontal.3")
                            .font(.subheadline.bold())
                    }

                    // 2. 自动识别设置 & 自定义角度范围
                    GroupBox {
                        VStack(alignment: .leading, spacing: 9) {
                            Toggle("自动扶正大方向（0°/90°/180°/270°）", isOn: $viewModel.options.detectQuarterTurns)
                                .font(.caption)

                            Toggle("自动纠偏扫描歪斜角度", isOn: $viewModel.options.detectFineSkew)
                                .font(.caption)

                            Divider()

                            // 自定义角度范围
                            HStack {
                                Text("自定义角度范围：")
                                    .font(.caption)
                                Spacer()
                                Stepper(
                                    value: Binding(
                                        get: { viewModel.options.maxSkewAngle },
                                        set: { viewModel.setMaxSkewAngle($0) }
                                    ),
                                    in: 1...45,
                                    step: 1
                                ) {
                                    Text("±\(Int(viewModel.options.maxSkewAngle))°")
                                        .font(.caption.bold())
                                        .monospacedDigit()
                                }
                            }

                            HStack(spacing: 4) {
                                ForEach(quickAngleRanges, id: \.self) { rangeVal in
                                    Button("±\(Int(rangeVal))°") {
                                        viewModel.setMaxSkewAngle(rangeVal)
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(Int(viewModel.options.maxSkewAngle) == Int(rangeVal) ? .accentColor : .secondary)
                                    .controlSize(.mini)
                                    .frame(maxWidth: .infinity)
                                }
                            }

                            Text("同时控制自动检测最大纠偏上限与手动微调滑块范围。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(6)
                    } label: {
                        Label("智能识别与角度范围", systemImage: "angle")
                            .font(.subheadline.bold())
                    }

                    // 3. 导出边缘处理模式
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("边缘模式", selection: $viewModel.options.edgeMode) {
                                ForEach(RotationEdgeMode.allCases) { mode in
                                    Text(mode.rawValue).tag(mode)
                                }
                            }
                            .pickerStyle(.radioGroup)
                            .labelsHidden()
                            .font(.caption)

                            Text("仅旋转 90°/180°/270° 的页面自动无损保存；含小数角度页面采用矢量级变换重绘。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        Label("边缘与画质设置", systemImage: "crop.rotate")
                            .font(.subheadline.bold())
                    }
                }
                .padding(14)
            }
            .frame(width: 285)
        }
    }

    private func previewScaleFactor(for adj: PageRotationAdjustment, edgeMode: RotationEdgeMode) -> CGFloat {
        guard edgeMode == .fitContent, adj.hasFineAngle else { return 1.0 }
        let rad = abs(adj.fineAngle) * .pi / 180.0
        let factor = 1.0 / (cos(rad) + sin(rad))
        return CGFloat(max(0.7, min(1.0, factor)))
    }

    // MARK: - 底部状态与导出栏

    private var bottomActionBar: some View {
        VStack(spacing: 8) {
            if viewModel.isBusy {
                HStack(spacing: 10) {
                    ProgressView(value: viewModel.progress)
                        .progressViewStyle(.linear)
                    Text(viewModel.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if let errorMessage = viewModel.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                }
            } else if let result = viewModel.lastExportResult {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("导出成功！共 \(result.totalPageCount) 页（\(result.adjustedPageCount) 页已纠偏：\(result.losslessPageCount) 页无损、\(result.fineAnglePageCount) 页精细旋转）")
                        .font(.caption)
                    Spacer()
                    Button("打开预览") {
                        NSWorkspace.shared.open(result.outputURL)
                    }
                    .controlSize(.small)
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
                    }
                    .controlSize(.small)
                }
            } else if let infoBanner = viewModel.infoBanner {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(Color.accentColor)
                    Text(infoBanner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }

            HStack {
                Text(viewModel.summaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer()

                Button {
                    viewModel.startExport()
                } label: {
                    Label("保存纠偏后的 PDF...", systemImage: "square.and.arrow.down")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(viewModel.sourceURL == nil || viewModel.isBusy)
            }
        }
    }
}
