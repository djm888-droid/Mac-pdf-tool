import AppKit
import Combine
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ConvertViewModel: ObservableObject {
    @Published var sourceURL: URL?
    @Published var sourceKind: MergeFileKind?
    @Published var previewDocument: PDFDocument?
    @Published var pageCount: Int = 0
    @Published var fileSizeText: String = ""
    @Published var currentPreviewPage: Int = 0
    @Published var previewImage: NSImage?

    @Published var options = ConvertOptions()
    @Published var isDropTargeted = false

    @Published var isLoadingPreview = false
    @Published var isConverting = false
    @Published var progress: Double = 0
    @Published var statusMessage: String = ""
    @Published var lastResult: ConvertResult?
    @Published var errorMessage: String?

    private var previewTempFile: URL?

    deinit {
        if let temp = previewTempFile {
            try? FileManager.default.removeItem(at: temp)
        }
    }

    var rangeHint: (text: String, isError: Bool)? {
        guard pageCount > 0 else { return nil }
        let trimmed = options.pageRangeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("留空将转换全部 \(pageCount) 页；也可指定范围，如 1-5, 8", false)
        }
        do {
            let segs = try PageRangeParser.parse(trimmed, totalPages: pageCount)
            let count = segs.reduce(0) { $0 + $1.pages.count }
            return ("有效范围：将转换选中的 \(count) 页", false)
        } catch {
            return (error.localizedDescription, true)
        }
    }

    var needsImageDPISetting: Bool {
        switch options.targetFormat {
        case .docx, .pptx, .odt, .html:
            return true
        case .rtf, .markdown, .plainText, .pdf:
            return false
        }
    }

    var showsOCRSetting: Bool {
        guard options.targetFormat.supportsOCR else { return false }
        if options.targetFormat.supportsContentMode {
            return options.contentMode == .editableText
        }
        return true
    }

    var summaryText: String {
        guard sourceURL != nil else {
            return "支持 PDF、Word、RTF、HTML、TXT、Markdown 及图片等源文档"
        }
        let fmt = options.targetFormat
        if fmt.supportsContentMode {
            return "将输出为 \(fmt.rawValue)（\(fmt.shortBadge)）· \(options.contentMode == .editableText ? "可编辑模式" : "原版保真模式")"
        }
        return "将输出为 \(fmt.rawValue)（\(fmt.shortBadge)）"
    }

    // MARK: - 交互逻辑

    func selectTargetFormat(_ format: DocumentExportFormat) {
        options.targetFormat = format
        if format.supportsContentMode {
            options.contentMode = format.defaultContentMode
        }
        lastResult = nil
        errorMessage = nil
    }

    func pickSourceFile() {
        let panel = NSOpenPanel()
        panel.title = "选择要转换格式的文档（PDF / Word / 图片 / 文本等）"
        panel.allowedContentTypes = MergeFileKind.supportedUTTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            loadSourceFile(url: url)
        }
    }

    func loadSourceFile(url: URL) {
        guard let kind = MergeFileKind.detect(for: url) else {
            errorMessage = "暂不支持该文件格式：\(url.lastPathComponent)"
            return
        }

        cleanupPreviewTemp()
        sourceURL = url
        sourceKind = kind
        previewDocument = nil
        previewImage = nil
        pageCount = 0
        currentPreviewPage = 0
        options.pageRangeText = ""
        errorMessage = nil
        lastResult = nil

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        fileSizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)

        // 如果源文档本身就是非 PDF，默认目标若和源扩展名相同可顺手切到常用目标
        if kind != .pdf && url.pathExtension.lowercased() == options.targetFormat.fileExtension {
            options.targetFormat = .pdf
        }

        isLoadingPreview = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let loaded = try DocumentConverter.loadPreviewDocument(from: url)
                let thumb = PDFProcessor.renderThumbnail(
                    from: loaded.document,
                    pageIndex: 0,
                    maxSize: CGSize(width: 480, height: 600)
                )
                DispatchQueue.main.async {
                    guard self?.sourceURL == url else {
                        if let t = loaded.tempFile { try? FileManager.default.removeItem(at: t) }
                        return
                    }
                    self?.previewTempFile = loaded.tempFile
                    self?.previewDocument = loaded.document
                    self?.pageCount = loaded.document.pageCount
                    self?.previewImage = thumb
                    self?.isLoadingPreview = false
                }
            } catch {
                DispatchQueue.main.async {
                    self?.isLoadingPreview = false
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func clearSource() {
        cleanupPreviewTemp()
        sourceURL = nil
        sourceKind = nil
        previewDocument = nil
        previewImage = nil
        pageCount = 0
        fileSizeText = ""
        currentPreviewPage = 0
        options.pageRangeText = ""
        lastResult = nil
        errorMessage = nil
    }

    func changePreviewPage(by delta: Int) {
        let next = currentPreviewPage + delta
        guard next >= 0, next < pageCount, let doc = previewDocument else { return }
        currentPreviewPage = next
        previewImage = PDFProcessor.renderThumbnail(
            from: doc,
            pageIndex: next,
            maxSize: CGSize(width: 480, height: 600)
        )
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: URL.self) }) else {
            return false
        }
        _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
            guard let url, MergeFileKind.detect(for: url) != nil else { return }
            DispatchQueue.main.async {
                self?.loadSourceFile(url: url)
            }
        }
        return true
    }

    func startConvert() {
        guard let sourceURL, !isConverting, !isLoadingPreview else { return }

        let trimmedRange = options.pageRangeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRange.isEmpty && pageCount > 0 {
            do {
                _ = try PageRangeParser.parse(trimmedRange, totalPages: pageCount)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }

        let fmt = options.targetFormat
        let panel = NSSavePanel()
        panel.title = "保存转换后的 \(fmt.rawValue)"
        panel.allowedContentTypes = [fmt.utType]
        panel.canCreateDirectories = true
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(stem).\(fmt.fileExtension)"
        panel.directoryURL = sourceURL.deletingLastPathComponent()

        guard panel.runModal() == .OK, var outputURL = panel.url else { return }
        if outputURL.pathExtension.lowercased() != fmt.fileExtension {
            outputURL = outputURL.appendingPathExtension(fmt.fileExtension)
        }

        let currentOptions = options
        isConverting = true
        progress = 0
        statusMessage = "准备开始转换..."
        errorMessage = nil
        lastResult = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result = try DocumentConverter.convert(
                    sourceURL: sourceURL,
                    outputURL: outputURL,
                    options: currentOptions
                ) { value, message in
                    DispatchQueue.main.async {
                        self?.progress = value
                        self?.statusMessage = message
                    }
                }
                DispatchQueue.main.async {
                    self?.isConverting = false
                    self?.lastResult = result
                }
            } catch {
                DispatchQueue.main.async {
                    self?.isConverting = false
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func cleanupPreviewTemp() {
        if let temp = previewTempFile {
            try? FileManager.default.removeItem(at: temp)
            previewTempFile = nil
        }
    }
}

// MARK: - 视图

struct ConvertView: View {
    @ObservedObject var viewModel: ConvertViewModel

    private let formatColumns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8)
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                leftPreviewPane
                    .frame(width: 270)

                Divider()

                ScrollView {
                    rightSettingsPane
                        .padding(.trailing, 4)
                }
            }
            .padding(16)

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

    // MARK: - 左侧源文档预览

    private var leftPreviewPane: some View {
        VStack(spacing: 12) {
            if let sourceURL = viewModel.sourceURL {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(
                                    viewModel.isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.25),
                                    lineWidth: viewModel.isDropTargeted ? 2 : 1
                                )
                        )

                    if let previewImage = viewModel.previewImage {
                        Image(nsImage: previewImage)
                            .resizable()
                            .scaledToFit()
                            .padding(12)
                            .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                    } else if viewModel.isLoadingPreview {
                        VStack(spacing: 8) {
                            ProgressView()
                            Text("正在生成预览...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if viewModel.pageCount > 0 {
                    HStack(spacing: 12) {
                        Button {
                            viewModel.changePreviewPage(by: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .disabled(viewModel.currentPreviewPage <= 0)

                        Text("第 \(viewModel.currentPreviewPage + 1) / \(viewModel.pageCount) 页")
                            .font(.subheadline)
                            .monospacedDigit()
                            .frame(minWidth: 90)

                        Button {
                            viewModel.changePreviewPage(by: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .disabled(viewModel.currentPreviewPage >= viewModel.pageCount - 1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(sourceURL.lastPathComponent)
                        .font(.headline)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    HStack {
                        if viewModel.pageCount > 0 {
                            Label("\(viewModel.pageCount) 页", systemImage: "doc.on.doc")
                        }
                        Spacer()
                        Text(viewModel.fileSizeText)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )

                HStack(spacing: 8) {
                    Button("更换文档...") {
                        viewModel.pickSourceFile()
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(viewModel.isConverting)

                    Button("清除") {
                        viewModel.clearSource()
                    }
                    .disabled(viewModel.isConverting)
                }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(viewModel.isDropTargeted ? Color.accentColor : Color.secondary)

                    Text("拖入需要转换的文档")
                        .font(.headline)

                    Text("支持 PDF、Word、RTF、HTML、TXT、Markdown 及常见图片，一键导出为 Word / PPT 等办公格式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Button("选择文档...") {
                        viewModel.pickSourceFile()
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
                }
                .padding(22)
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
        }
    }

    // MARK: - 右侧目标格式与参数区

    private var rightSettingsPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 1. 目标办公格式网格
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    LazyVGrid(columns: formatColumns, spacing: 8) {
                        ForEach(DocumentExportFormat.allCases) { format in
                            formatCard(format)
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(Color.accentColor)
                            .font(.caption)
                        Text(viewModel.options.targetFormat.compatibilityHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label("选择目标办公格式", systemImage: "square.grid.2x2")
                    .font(.headline)
            }

            // 2. 转换模式与画质配置
            GroupBox {
                VStack(alignment: .leading, spacing: 11) {
                    if viewModel.options.targetFormat.supportsContentMode {
                        Picker("转换模式", selection: $viewModel.options.contentMode) {
                            ForEach(ConvertContentMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.radioGroup)
                        .font(.subheadline)

                        Text(viewModel.options.contentMode.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if viewModel.options.targetFormat == .pptx {
                        Divider()
                        HStack {
                            Text("幻灯片比例：")
                                .font(.subheadline)
                            Picker("", selection: $viewModel.options.slideAspectRatio) {
                                ForEach(PPTSlideAspectRatio.allCases) { ratio in
                                    Text(ratio.rawValue).tag(ratio)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 220)
                        }
                    }

                    if viewModel.showsOCRSetting {
                        if viewModel.options.targetFormat.supportsContentMode {
                            Divider()
                        }
                        Toggle("扫描页 / 纯图页自动启用 Apple Vision OCR 识别文字（中英文）", isOn: $viewModel.options.enableOCRForScannedPages)
                            .font(.subheadline)
                    }

                    if viewModel.needsImageDPISetting {
                        Divider()
                        HStack {
                            Text("页面嵌入清晰度：")
                                .font(.subheadline)
                            Picker("", selection: $viewModel.options.imageDPI) {
                                ForEach(ExportDPI.allCases) { dpi in
                                    Text(dpi.label).tag(dpi)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 220)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label("转换选项", systemImage: "slider.horizontal.3")
                    .font(.headline)
            }

            // 3. 页码范围过滤（可选）
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("页码范围（可选）：")
                            .font(.subheadline)
                        TextField("留空转换全部页，例如：1-5, 8", text: $viewModel.options.pageRangeText)
                            .textFieldStyle(.roundedBorder)
                    }

                    if let hint = viewModel.rangeHint {
                        Text(hint.text)
                            .font(.caption)
                            .foregroundStyle(hint.isError ? .red : .secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label("页面范围", systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
            }
        }
    }

    private func formatTint(for format: DocumentExportFormat) -> Color {
        switch format {
        case .docx: return .blue
        case .pptx: return .orange
        case .odt: return .teal
        case .rtf: return .purple
        case .html: return .indigo
        case .markdown: return .mint
        case .plainText: return .gray
        case .pdf: return .red
        }
    }

    private func formatCard(_ format: DocumentExportFormat) -> some View {
        let isSelected = viewModel.options.targetFormat == format
        let tint = formatTint(for: format)

        return Button {
            viewModel.selectTargetFormat(format)
        } label: {
            VStack(spacing: 5) {
                Image(systemName: format.systemImage)
                    .font(.title3)
                    .foregroundStyle(isSelected ? tint : .secondary)

                Text(format.rawValue)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)

                Text(format.shortBadge)
                    .font(.caption2.monospaced())
                    .foregroundStyle(isSelected ? tint : .secondary)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? tint.opacity(0.13) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? tint : Color.secondary.opacity(0.22), lineWidth: isSelected ? 1.8 : 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 底部状态与导出栏

    private var bottomActionBar: some View {
        VStack(spacing: 8) {
            if viewModel.isConverting {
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
            } else if let result = viewModel.lastResult {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    let ocrNote = result.ocrPageCount > 0 ? "（含 \(result.ocrPageCount) 页 OCR 识别）" : ""
                    Text("转换成功！已导出 \(result.processedPageCount) 页为 \(result.format.rawValue)\(ocrNote)")
                        .font(.caption)
                    Spacer()
                    Button("直接打开") {
                        NSWorkspace.shared.open(result.outputURL)
                    }
                    .controlSize(.small)
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
                    }
                    .controlSize(.small)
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
                    viewModel.startConvert()
                } label: {
                    Label(
                        "转换为 \(viewModel.options.targetFormat.shortBadge) 并保存...",
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(viewModel.sourceURL == nil || viewModel.isConverting || viewModel.isLoadingPreview)
            }
        }
    }
}
