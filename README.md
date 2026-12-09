# PDF 工坊（PDFToolbox）

一个轻量级 macOS 原生桌面小程序，基于 **Swift / SwiftUI / PDFKit / CoreGraphics / ImageIO / CoreText / Vision / Accelerate** 原生开发，零第三方依赖，编译后体积不足 2 MB，可在 macOS 上直接双击运行。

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

### 3. 智能方向识别与特殊角度纠偏（Deskew）
- **两阶段自动识别**：
  - **大方向自动扶正（0° / 90° / 180° / 270°）**：电子文字 PDF 毫秒级矢量方向检测；扫描件/图片 PDF 通过 Apple 原生 Vision 四方向中英文 OCR 综合评分精准识别横放与倒立页面。
  - **特殊角度精细纠偏（扫歪转水平）**：融合 **Vision 文本行几何拟合**（加权中位数抗印章/噪点，精度 ~0.1°）、**纸张边框检测**与 **`Accelerate` 水平投影轮廓分析**（支持纯表格/无文字扫描页）。
- **灵活交互控制**：
  - 支持 **自定义纠偏角度范围**（`±1°` ~ `±45°`，含 `±5° / ±15° / ±30° / ±45°` 快捷档位）。
  - 实时旋转预览 + 可开关 **水平/垂直参考网格线**，支持 `0.1°` 精度滑块与步进微调。
  - 支持 **一键将当前页角度应用到全部页** 及单页/全部页重置。
- **无损优先导出**：
  - 纯 90° / 180° / 270° 旋转页面直接修改 PDF 元数据，**100% 无损**、不增大体积。
  - 含小数角度页面通过矢量级 `CGContext` CTM 变换重绘，提供「保持原页尺寸（白底填充）」和「微缩适配（完整保留四角）」两种边缘模式。

### 4. 办公文档格式转换（Word / PPT / 通用办公兼容格式）
- 支持将 **PDF、Word、RTF、HTML、TXT、Markdown 及图片** 转换为以下通用办公格式：
  - **Word 文档（`.docx`）**：标准 OOXML，兼容 Microsoft Word、WPS、Apple Pages、LibreOffice（支持「可编辑内容」与「原版样式保真」两种模式）。
  - **PPT 演示文稿（`.pptx`）**：标准 OpenXML，兼容 PowerPoint、WPS 演示、Apple Keynote、LibreOffice（支持自适应比例 / 16:9 / 4:3，以及「原版高清演示」与「可编辑文本框」两种模式）。
  - **ODT 开放文档（`.odt`）**：ISO OpenDocument Text 标准，兼容 LibreOffice、WPS、Word、Google Docs。
  - **RTF 富文本（`.rtf`）**、**自包含 HTML（`.html`）**、**Markdown（`.md`）**、**纯文本（`.txt`）** 以及 **PDF（`.pdf`）**。
- 支持 **扫描页自动 Apple Vision OCR 提取中英文文字**、自定义清晰度 DPI，以及指定页码范围局部转换。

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
  -framework Vision -framework Accelerate -lcompression \
  Sources/Models.swift Sources/ZipWriter.swift Sources/PDFProcessor.swift \
  Sources/PDFDeskewEngine.swift Sources/DocumentConverter.swift Tests/run_tests.swift \
  -o /tmp/pdf_toolbox_tests && /tmp/pdf_toolbox_tests && rm -f /tmp/pdf_toolbox_tests
```

## 目录结构

```text
.
├── Sources/
│   ├── PDFToolboxApp.swift     # 应用入口、主窗口与标准 macOS 菜单栏
│   ├── ContentView.swift       # 主导航界面与外部拖放打开支持
│   ├── Models.swift            # 数据模型、格式枚举、纠偏与转换配置
│   ├── ZipWriter.swift         # 零依赖纯 Swift 标准 ZIP 归档写入器
│   ├── PDFProcessor.swift      # 核心 PDF 拆分 / 多格式合并 / 高清渲染引擎
│   ├── PDFDeskewEngine.swift   # 智能四方向识别 / 特殊角度纠偏 / 无损导出引擎
│   ├── PDFLayoutAnalyzer.swift # 2D 几何版面分析与矢量Logo/图形/富文本/页脚重建引擎
│   ├── DocumentConverter.swift # 办公格式转换引擎（DOCX/PPTX/ODT/RTF/HTML/MD/TXT/PDF）
│   ├── SplitView.swift         # 拆分 PDF 视图与 ViewModel
│   ├── MergeView.swift         # 多格式合并视图与 ViewModel
│   ├── RotateView.swift        # 智能纠偏与旋转预览视图与 ViewModel
│   └── ConvertView.swift       # 办公格式转换视图与 ViewModel
├── Resources/
│   ├── Info.plist              # macOS App 元数据与支持文件类型声明
│   └── make_icon.swift         # 原生应用图标 AppIcon.icns 生成脚本
├── Tests/
│   └── run_tests.swift         # 拆分、合并、纠偏与办公格式转换全链路端到端测试
└── build.sh                    # 一键编译打包脚本
```
