import Combine
import SwiftUI

enum ToolTab: String, CaseIterable, Identifiable {
    case split = "拆分 PDF"
    case merge = "合并为 PDF"
    case rotate = "智能纠偏"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .split: return "scissors"
        case .merge: return "doc.on.doc"
        case .rotate: return "rotate.right"
        }
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published var selectedTab: ToolTab = .split
    let splitViewModel = SplitViewModel()
    let mergeViewModel = MergeViewModel()
    let rotateViewModel = RotateViewModel()

    /// 支持从 Finder 拖入文件到应用图标上直接打开
    func openExternalURLs(_ urls: [URL]) {
        let supported = urls.filter { MergeFileKind.detect(for: $0) != nil }
        guard !supported.isEmpty else { return }
        if supported.count == 1, MergeFileKind.detect(for: supported[0]) == .pdf {
            if selectedTab == .rotate {
                rotateViewModel.loadSourcePDF(url: supported[0])
            } else {
                selectedTab = .split
                splitViewModel.loadSourcePDF(url: supported[0])
            }
        } else {
            selectedTab = .merge
            mergeViewModel.addURLs(supported)
        }
    }
}

struct ContentView: View {
    @ObservedObject var store: AppStore

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "doc.viewfinder.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("PDF 工坊")
                            .font(.headline)
                        Text("macOS 原生 PDF 拆分 · 多格式合并 · 智能方向纠偏工具")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Picker("功能模式", selection: $store.selectedTab) {
                    ForEach(ToolTab.allCases) { tab in
                        Label(tab.rawValue, systemImage: tab.systemImage)
                            .tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 330)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            ZStack {
                SplitView(viewModel: store.splitViewModel)
                    .opacity(store.selectedTab == .split ? 1 : 0)
                    .allowsHitTesting(store.selectedTab == .split)

                MergeView(viewModel: store.mergeViewModel)
                    .opacity(store.selectedTab == .merge ? 1 : 0)
                    .allowsHitTesting(store.selectedTab == .merge)

                RotateView(viewModel: store.rotateViewModel)
                    .opacity(store.selectedTab == .rotate ? 1 : 0)
                    .allowsHitTesting(store.selectedTab == .rotate)
            }
        }
        .frame(minWidth: 860, minHeight: 580)
    }
}
