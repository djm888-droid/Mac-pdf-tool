# PDF 工坊（PDFToolbox）

一个轻量级 macOS 原生桌面小程序，基于 **Swift / SwiftUI / PDFKit / CoreGraphics / ImageIO / CoreText** 原生开发，零第三方依赖，编译后体积不足 2 MB，可在 macOS 上直接双击运行。

## 核心功能

### 1. 拆分 PDF
- 支持拖拽或选择 PDF，提供左侧**逐页缩略图翻页预览**。
- 三种拆分模式：
  - **按单页拆分**：每一页导出为独立单页文件。
  - **按页码范围拆分**：支持中英文分隔符（如 `1-3, 5, 8-10`），可选「每个范围合并为一个 PDF」或「所选页面逐页生成单页文件」。
  - **按固定页数均分**：每 N 页自动拆分为一个 PDF。
- **单页输出格式可选**：
  - `PDF`（单页矢量无损）
  - `PNG`（无损高清图片）
  - `JPEG`（支持 50%–100% 压缩质量调节）
  - `TIFF`（LZW 无损压缩）
  - 图片格式支持 **72 / 150 / 200 / 300 DPI** 清晰度选择，自动处理旋转页方向与白色背景。

### 2. 多格式合并为 PDF
- 支持将多种常见格式混合合并为一个 PDF（单个非 PDF 文件也可直接转换导出为 PDF）：
  - **PDF**：`.pdf`
  - **图片**：`.png`、`.jpg`、`.jpeg`、`.tiff`、`.tif`（含多页 TIFF）、`.heic`、`.heif`、`.bmp`、`.gif`、`.webp`（自动校正 EXIF 旋转方向）
  - **文本与代码**：`.txt`、`.md`、`.csv`、`.json`、`.xml`、`.log`、`.yaml`（UTF-8 / GB18030 自动回退，A4 自动分页为可检索矢量文字）
  - **文档**：`.docx`、`.doc`、`.rtf`、`.rtfd`、`.html`、`.htm`
- 支持拖拽调整合并顺序、按文件名排序，以及图片排版模式切换（**按图片原尺寸保留 DPI** / **统一适配 A4 自动方向**）。

## 本地编译与运行

仅需 macOS 与 Apple Command Line Tools（`xcode-select --install`），无需安装完整 Xcode 或任何第三方依赖。

```bash
# 一键编译、生成应用图标并完成本地签名
./build.sh

# 运行生成的 macOS 应用
open ./build/PDFToolbox.app
```

也可以将 `./build/PDFToolbox.app` 直接拖到 `/Applications` 或桌面随时双击打开。

## 运行自动化测试

```bash
swiftc -parse-as-library \
  -framework AppKit -framework PDFKit -framework UniformTypeIdentifiers \
  -framework ImageIO -framework CoreGraphics -framework CoreText \
  Sources/Models.swift Sources/PDFProcessor.swift Tests/run_tests.swift \
  -o /tmp/pdf_toolbox_tests && /tmp/pdf_toolbox_tests && rm -f /tmp/pdf_toolbox_tests
```

## 目录结构

```text
.
├── Sources/
│   ├── PDFToolboxApp.swift   # 应用入口、主窗口与标准 macOS 菜单栏
│   ├── ContentView.swift     # 主导航界面与外部拖放打开支持
│   ├── Models.swift          # 数据模型、格式枚举与页码范围解析器
│   ├── PDFProcessor.swift    # 核心 PDF 拆分 / 多格式合并 / 高清渲染引擎
│   ├── SplitView.swift       # 拆分 PDF 视图与 ViewModel
│   └── MergeView.swift       # 多格式合并视图与 ViewModel
├── Resources/
│   ├── Info.plist            # macOS App 元数据与支持文件类型声明
│   └── make_icon.swift       # 原生应用图标 AppIcon.icns 生成脚本
├── Tests/
│   └── run_tests.swift       # 核心拆分与多格式合并端到端测试
└── build.sh                  # 一键编译打包脚本
```
