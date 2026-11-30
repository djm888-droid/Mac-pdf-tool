import AppKit
import Combine
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class MergeViewModel: ObservableObject {
    @Published var items: [MergeInputItem] = []
    @Published var thumbnails: [UUID: NSImage] = [:]
    @Published var options = MergeOptions()
    @Published var isDropTargeted = false

    @Published var isProcessing = false
    @Published var progress: Double = 0
    @Published var statusMessage: String = ""
    @Published var lastResult: MergeResult?
    @Published var errorMessage: String?

    var hasImageItems: Bool {
        items.contains { $0.kind == .image }
    }

    var canStartMerge: Bool {
        guard !isProcessing, !items.isEmpty else { return false }
        if items.count == 1 {
            // 单个非 PDF 文件也可直接转换导出为 PDF
            return items[0].kind != .pdf
        }
        return true
    }

    var summaryText: String {
        if items.isEmpty {
            return "支持 PDF、图片（PNG/JPG/TIFF/HEIC/WebP 等）及文档（DOCX/RTF/HTML/TXT/MD）混合合并"
        }
        let knownSum = items.compactMap(\.knownPageCount).reduce(0, +)
        let dynamicCount = items.filter { $0.knownPageCount == nil }.count
        if dynamicCount == 0 {
            return "已添加 \(items.count) 个文件，预计合并总计 \(knownSum) 页"
        } else if knownSum == 0 {
            return "已添加 \(items.count) 个文档文件（合并时按 A4 自动分页）"
        } else {
            return "已添加 \(items.count) 个文件（已知 \(knownSum) 页 + \(dynamicCount) 个文档自动分页）"
        }
    }

    func pickFilesToAdd() {
        let panel = NSOpenPanel()
        panel.title = "选择要合并的文件（支持 PDF、图片、文档与文本）"
        panel.allowedContentTypes = MergeFileKind.supportedUTTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            addURLs(panel.urls)
        }
    }

    func sortByFileName() {
        items.sort { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
    }

    func clearAll() {
        items.removeAll()
        thumbnails.removeAll()
        lastResult = nil
        errorMessage = nil
    }

    func moveItems(fromOffsets source: IndexSet, toOffset destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
    }

    func moveItem(at index: Int, offset: Int) {
        let target = index + offset
        guard target >= 0, target < items.count else { return }
        items.swapAt(index, target)
    }

    func removeItem(at index: Int) {
        guard index >= 0, index < items.count else { return }
        let removed = items.remove(at: index)
        thumbnails.removeValue(forKey: removed.id)
    }

    func addURLs(_ urls: [URL]) {
        var addedCount = 0
        var invalidNames: [String] = []
        for url in urls {
            if let item = MergeInputItem.from(url: url) {
                items.append(item)
                addedCount += 1
                loadThumbnailAsync(for: item)
            } else {
                invalidNames.append(url.lastPathComponent)
            }
        }
        if addedCount > 0 {
            lastResult = nil
        }
        if !invalidNames.isEmpty {
            errorMessage = "以下文件格式暂不支持或无法读取，已忽略：\(invalidNames.joined(separator: "、"))"
        } else if addedCount > 0 {
            errorMessage = nil
        }
    }

    private func loadThumbnailAsync(for item: MergeInputItem) {
        let id = item.id
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let image = PDFProcessor.renderMergeThumbnail(
                for: item,
                maxSize: CGSize(width: 72, height: 96)
            ) else {
                return
            }
            DispatchQueue.main.async {
                self?.thumbnails[id] = image
            }
        }
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        let urlProviders = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !urlProviders.isEmpty else { return false }

        let group = DispatchGroup()
        let lock = NSLock()
        var collected: [URL] = []

        for provider in urlProviders {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                defer { group.leave() }
                if let url {
                    lock.lock()
                    collected.append(url)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) { [weak self] in
            let sorted = collected.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            self?.addURLs(sorted)
        }
        return true
    }

    func startMerge() {
        guard canStartMerge else { return }

        let panel = NSSavePanel()
        panel.title = "保存合并后的 PDF"
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        let defaultStem = items.first?.url.deletingPathExtension().lastPathComponent ?? "合并文档"
        panel.nameFieldStringValue = items.count == 1 ? "\(defaultStem).pdf" : "\(defaultStem)_合并.pdf"
        if let firstDir = items.first?.url.deletingLastPathComponent() {
            panel.directoryURL = firstDir
        }

        guard panel.runModal() == .OK, let outputURL = panel.url else { return }

        let urls = items.map(\.url)
        let currentOptions = options
        isProcessing = true
        progress = 0
        statusMessage = "准备开始合并..."
        errorMessage = nil
        lastResult = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result = try PDFProcessor.mergeFiles(
                    sourceURLs: urls,
                    outputURL: outputURL,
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

struct MergeView: View {
    @ObservedObject var viewModel: MergeViewModel

    var body: some View {
        VStack(spacing: 0) {
            // 顶部工具栏
            HStack(spacing: 10) {
                Button {
                    viewModel.pickFilesToAdd()
                } label: {
                    Label("添加文件...", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    viewModel.sortByFileName()
                } label: {
                    Label("按名称排序", systemImage: "arrow.up.arrow.down")
                }
                .disabled(viewModel.items.count < 2)

                Spacer()

                HStack(spacing: 6) {
                    Text("图片排版：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $viewModel.options.imagePageLayout) {
                        ForEach(ImageMergePageLayout.allCases) { layout in
                            Text(layout.rawValue).tag(layout)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 195)
                }

                Button(role: .destructive) {
                    viewModel.clearAll()
                } label: {
                    Label("清空", systemImage: "trash")
                }
                .disabled(viewModel.items.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            // 主列表或拖拽区
            Group {
                if viewModel.items.isEmpty {
                    emptyDropZone
                        .padding(16)
                } else {
                    List {
                        ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { index, item in
                            mergeRow(index: index, item: item)
                        }
                        .onMove { source, destination in
                            viewModel.moveItems(fromOffsets: source, toOffset: destination)
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                    .overlay(
                        RoundedRectangle(cornerRadius: 0)
                            .stroke(viewModel.isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 2)
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onDrop(of: [.fileURL], isTargeted: $viewModel.isDropTargeted) { providers in
                viewModel.handleDrop(providers: providers)
            }

            Divider()

            bottomActionBar
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private var emptyDropZone: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.on.doc.fill")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(viewModel.isDropTargeted ? Color.accentColor : Color.secondary)

            Text("将任意支持格式的文件拖入此处合并为 PDF")
                .font(.headline)

            VStack(spacing: 4) {
                Text("支持格式：PDF、图片（PNG / JPG / TIFF / HEIC / WebP / BMP / GIF）")
                Text("以及文档与文本（DOCX / DOC / RTF / HTML / TXT / MD / CSV / JSON）")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

            Button("选择要合并的文件...") {
                viewModel.pickFilesToAdd()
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

    private func badgeColor(for kind: MergeFileKind) -> Color {
        switch kind {
        case .pdf: return .red
        case .image: return .blue
        case .plainText: return .green
        case .richDocument: return .orange
        }
    }

    private func mergeRow(index: Int, item: MergeInputItem) -> some View {
        HStack(spacing: 12) {
            Text("\(index + 1)")
                .font(.caption.bold())
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .center)

            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 0.5)
                    )
                if let thumb = viewModel.thumbnails[item.id] {
                    Image(nsImage: thumb)
                        .resizable()
                        .scaledToFit()
                        .padding(2)
                } else {
                    Image(systemName: item.kind == .image ? "photo" : "doc.richtext")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 34, height: 44)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.formatLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .foregroundStyle(badgeColor(for: item.kind))
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(badgeColor(for: item.kind).opacity(0.14))
                        )

                    Text(item.fileName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HStack(spacing: 10) {
                    Label(item.pageCountDescription, systemImage: "book.pages")
                    Text(item.formattedFileSize)
                    Text(item.url.deletingLastPathComponent().path)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .foregroundStyle(.tertiary)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 4) {
                Button {
                    viewModel.moveItem(at: index, offset: -1)
                } label: {
                    Image(systemName: "arrow.up")
                }
                .disabled(index == 0)
                .help("上移")

                Button {
                    viewModel.moveItem(at: index, offset: 1)
                } label: {
                    Image(systemName: "arrow.down")
                }
                .disabled(index == viewModel.items.count - 1)
                .help("下移")

                Button(role: .destructive) {
                    viewModel.removeItem(at: index)
                } label: {
                    Image(systemName: "xmark")
                }
                .help("移除")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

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
                    Text("合并成功！已将 \(lastResult.sourceFileCount) 个文件合并为 \(lastResult.totalPageCount) 页 PDF")
                        .font(.caption)
                    Spacer()
                    Button("打开预览") {
                        NSWorkspace.shared.open(lastResult.outputURL)
                    }
                    .controlSize(.small)
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([lastResult.outputURL])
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
                    viewModel.startMerge()
                } label: {
                    Label(
                        viewModel.items.count == 1 ? "转换并保存 PDF..." : "合并并保存 PDF...",
                        systemImage: "doc.on.doc"
                    )
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!viewModel.canStartMerge)
            }
        }
    }
}
