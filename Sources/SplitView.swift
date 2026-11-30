import AppKit
import Combine
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SplitViewModel: ObservableObject {
    @Published var sourceURL: URL?
    @Published var document: PDFDocument?
    @Published var pageCount: Int = 0
    @Published var fileSizeText: String = ""
    @Published var currentPreviewPage: Int = 0
    @Published var previewImage: NSImage?

    @Published var options = SplitOptions()
    @Published var isDropTargeted = false

    @Published var isProcessing = false
    @Published var progress: Double = 0
    @Published var statusMessage: String = ""
    @Published var lastResult: SplitResult?
    @Published var errorMessage: String?

    var sampleFileName: String {
        let rawPrefix = options.filenamePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = rawPrefix.isEmpty
            ? (sourceURL?.deletingPathExtension().lastPathComponent ?? "文档")
            : rawPrefix

        if options.outputsSinglePageFiles {
            return "\(prefix)_p01.\(options.singlePageFormat.fileExtension)"
        } else if options.mode == .pageRanges {
            return "\(prefix)_第1-3页.pdf"
        } else {
            return "\(prefix)_part01_p1-\(options.chunkSize).pdf"
        }
    }

    var summaryText: String {
        if options.outputsSinglePageFiles {
            let fmt = options.singlePageFormat.isImageFormat
                ? "\(options.singlePageFormat.rawValue) (\(options.dpi.rawValue) DPI)"
                : "单页 PDF"
            return "将输出为 \(fmt) 格式"
        } else {
            return "将输出为多个 PDF 文档"
        }
    }

    var rangePreviewHint: (text: String, isError: Bool)? {
        guard pageCount > 0 else { return nil }
        let trimmed = options.rangeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("提示：当前共 \(pageCount) 页，支持用逗号分隔多个范围，如 1-3, 5", false)
        }
        do {
            let segments = try PageRangeParser.parse(trimmed, totalPages: pageCount)
            let totalSelected = segments.reduce(0) { $0 + $1.pages.count }
            if options.rangeGrouping == .singlePageFiles {
                return ("有效范围：将导出 \(totalSelected) 个单页 \(options.singlePageFormat.rawValue) 文件", false)
            } else {
                return ("有效范围：将导出 \(segments.count) 个 PDF 文件（共 \(totalSelected) 页）", false)
            }
        } catch {
            return (error.localizedDescription, true)
        }
    }

    func pickSourcePDF() {
        let panel = NSOpenPanel()
        panel.title = "选择要拆分的 PDF 文件"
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
        currentPreviewPage = 0
        options.filenamePrefix = url.deletingPathExtension().lastPathComponent
        if options.chunkSize > doc.pageCount {
            options.chunkSize = max(1, min(2, doc.pageCount))
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        fileSizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        errorMessage = nil
        lastResult = nil
        refreshPreviewThumbnail()
    }

    func clearSource() {
        sourceURL = nil
        document = nil
        pageCount = 0
        previewImage = nil
        fileSizeText = ""
        options.filenamePrefix = ""
        lastResult = nil
        errorMessage = nil
    }

    func changePreviewPage(by delta: Int) {
        let next = currentPreviewPage + delta
        guard next >= 0, next < pageCount else { return }
        currentPreviewPage = next
        refreshPreviewThumbnail()
    }

    func refreshPreviewThumbnail() {
        guard let document else {
            previewImage = nil
            return
        }
        previewImage = PDFProcessor.renderThumbnail(
            from: document,
            pageIndex: currentPreviewPage,
            maxSize: CGSize(width: 480, height: 600)
        )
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

    func startSplit() {
        guard let sourceURL else { return }

        if options.mode == .pageRanges {
            do {
                _ = try PageRangeParser.parse(options.rangeText, totalPages: pageCount)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }

        let panel = NSOpenPanel()
        panel.title = "选择拆分结果保存目录"
        panel.prompt = "导出到此处"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = sourceURL.deletingLastPathComponent()

        guard panel.runModal() == .OK, let outputDir = panel.url else { return }

        let currentOptions = options
        isProcessing = true
        progress = 0
        statusMessage = "准备开始拆分..."
        errorMessage = nil
        lastResult = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result = try PDFProcessor.splitPDF(
                    sourceURL: sourceURL,
                    outputDirectory: outputDir,
                    options: currentOptions
                ) { value, message in
                    DispatchQueue.main.async {
                        self?.progress = value
                        self?.statusMessage = message
                    }
                }
                DispatchQueue.main.async {
                    self?.isProcessing = false
                    self?.lastResult = result
                }
            } catch {
                DispatchQueue.main.async {
                    self?.isProcessing = false
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }
}

struct SplitView: View {
    @ObservedObject var viewModel: SplitViewModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                leftPreviewPane
                    .frame(width: 280)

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

    // MARK: - 左侧预览面板

    private var leftPreviewPane: some View {
        VStack(spacing: 12) {
            if let sourceURL = viewModel.sourceURL, viewModel.document != nil {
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
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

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

                VStack(alignment: .leading, spacing: 4) {
                    Text(sourceURL.lastPathComponent)
                        .font(.headline)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    HStack {
                        Label("\(viewModel.pageCount) 页", systemImage: "doc.on.doc")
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
                    Button("更换 PDF...") {
                        viewModel.pickSourcePDF()
                    }
                    .frame(maxWidth: .infinity)

                    Button("清除") {
                        viewModel.clearSource()
                    }
                }
                .controlSize(.regular)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "doc.badge.arrow.up")
                        .font(.system(size: 42, weight: .light))
                        .foregroundStyle(viewModel.isDropTargeted ? Color.accentColor : Color.secondary)

                    Text("拖入 PDF 文件到此处")
                        .font(.headline)

                    Text("或点击下方按钮选择要拆分的 PDF")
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
        }
    }

    // MARK: - 右侧设置面板

    private var rightSettingsPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("拆分模式", selection: $viewModel.options.mode) {
                        ForEach(SplitMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Text(viewModel.options.mode.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if viewModel.options.mode == .pageRanges {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            TextField("输入页码范围，例如：1-3, 5, 8-10", text: $viewModel.options.rangeText)
                                .textFieldStyle(.roundedBorder)

                            Picker("范围输出方式", selection: $viewModel.options.rangeGrouping) {
                                ForEach(RangeOutputGrouping.allCases) { grouping in
                                    Text(grouping.rawValue).tag(grouping)
                                }
                            }
                            .pickerStyle(.radioGroup)
                            .font(.subheadline)

                            if let hint = viewModel.rangePreviewHint {
                                Text(hint.text)
                                    .font(.caption)
                                    .foregroundStyle(hint.isError ? .red : .secondary)
                            }
                        }
                    } else if viewModel.options.mode == .fixedChunk {
                        Divider()
                        HStack {
                            Text("每份包含页数：")
                                .font(.subheadline)
                            Stepper(
                                value: $viewModel.options.chunkSize,
                                in: 1...max(1, viewModel.pageCount > 0 ? viewModel.pageCount : 999)
                            ) {
                                Text("\(viewModel.options.chunkSize) 页")
                                    .font(.subheadline.bold())
                                    .monospacedDigit()
                                    .frame(minWidth: 44, alignment: .trailing)
                            }
                            Spacer()
                            if viewModel.pageCount > 0 {
                                let partCount = Int(ceil(Double(viewModel.pageCount) / Double(max(1, viewModel.options.chunkSize))))
                                Text("预计生成 \(partCount) 个 PDF")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label("拆分方式", systemImage: "scissors")
                    .font(.headline)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    if viewModel.options.outputsSinglePageFiles {
                        Picker("输出格式", selection: $viewModel.options.singlePageFormat) {
                            ForEach(SinglePageFormat.allCases) { format in
                                Text(format.rawValue).tag(format)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()

                        Text("当前格式：\(viewModel.options.singlePageFormat.displayDescription)")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if viewModel.options.singlePageFormat.isImageFormat {
                            Divider()
                            HStack {
                                Text("图片清晰度：")
                                    .font(.subheadline)
                                Picker("", selection: $viewModel.options.dpi) {
                                    ForEach(ExportDPI.allCases) { dpi in
                                        Text(dpi.label).tag(dpi)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 220)
                            }

                            if viewModel.options.singlePageFormat == .jpeg {
                                HStack {
                                    Text("JPEG 质量：")
                                        .font(.subheadline)
                                    Slider(value: $viewModel.options.jpegQuality, in: 0.5...1.0, step: 0.05)
                                    Text("\(Int((viewModel.options.jpegQuality * 100).rounded()))%")
                                        .font(.subheadline)
                                        .monospacedDigit()
                                        .frame(width: 42, alignment: .trailing)
                                }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.fill")
                                .foregroundStyle(.secondary)
                            Text("当前模式按多页分段合并输出为 PDF 文件。如需生成单页 PNG / JPG / TIFF / PDF，请切换到「按单页拆分」或选择「逐页生成单页文件」。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label("输出文件格式", systemImage: "photo.on.rectangle.angled")
                    .font(.headline)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("文件名前缀：")
                            .font(.subheadline)
                        TextField("默认使用原文件名", text: $viewModel.options.filenamePrefix)
                            .textFieldStyle(.roundedBorder)
                    }

                    Text("命名示例：\(viewModel.sampleFileName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Toggle("在保存位置自动创建独立文件夹（推荐，避免散落大量文件）", isOn: $viewModel.options.createSubfolder)
                        .font(.subheadline)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label("输出设置", systemImage: "folder.badge.gearshape")
                    .font(.headline)
            }
        }
    }

    // MARK: - 底部操作栏

    private var bottomActionBar: some View {
        VStack(spacing: 8) {
            if viewModel.isProcessing {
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
            } else if let lastResult = viewModel.lastResult {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("拆分成功！共生成 \(lastResult.generatedFiles.count) 个文件（\(lastResult.totalPagesExported) 页）")
                        .font(.caption)
                    Spacer()
                    Button("在 Finder 中打开") {
                        NSWorkspace.shared.open(lastResult.outputDirectory)
                    }
                    .controlSize(.small)
                }
            }

            HStack {
                if viewModel.sourceURL != nil {
                    Text(viewModel.summaryText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("请先选择或拖入一个 PDF 文件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    viewModel.startSplit()
                } label: {
                    Label("选择保存目录并开始拆分", systemImage: "scissors")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(viewModel.sourceURL == nil || viewModel.isProcessing)
            }
        }
    }
}
