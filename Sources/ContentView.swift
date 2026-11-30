import Combine
import SwiftUI

enum ToolTab: String, CaseIterable, Identifiable {
    case split = "拆分 PDF"
    case merge = "合并为 PDF"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .split: return "scissors"
        case .merge: return "doc.on.doc"
        }
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published var selectedTab: ToolTab = .split
    let splitViewModel = SplitViewModel()
    let mergeViewModel = MergeViewModel()

    /// 支持从 Finder 拖入文件到应用图标上直接打开
    func openExternalURLs(_ urls: [URL]) {
        let supported = urls.filter { MergeFileKind.detect(for: $0) != nil }
        guard !supported.isEmpty else { return }
        if supported.count == 1, MergeFileKind.detect(for: supported[0]) == .pdf {
            selectedTab = .split
            splitViewModel.loadSourcePDF(url: supported[0])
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
                        Text("macOS 原生轻量 PDF 拆分与合并工具")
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
                .frame(width: 240)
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
            }
        }
        .frame(minWidth: 760, minHeight: 560)
    }
}
