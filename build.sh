#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_NAME="PDFToolbox.app"
APP_DIR="$BUILD_DIR/$APP_NAME"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> 清理旧构建产物..."
rm -rf "$APP_DIR" "$BUILD_DIR/AppIcon.iconset"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "==> 生成应用图标 (AppIcon.icns)..."
swift "$ROOT_DIR/Resources/make_icon.swift" "$RESOURCES_DIR/AppIcon.icns"

echo "==> 编译原生 macOS 应用..."
swiftc \
    -O \
    -parse-as-library \
    -framework SwiftUI \
    -framework AppKit \
    -framework PDFKit \
    -framework UniformTypeIdentifiers \
    -framework ImageIO \
    -framework CoreGraphics \
    -framework CoreText \
    -framework Vision \
    -framework Accelerate \
    -lcompression \
    "$ROOT_DIR/Sources/Models.swift" \
    "$ROOT_DIR/Sources/ZipWriter.swift" \
    "$ROOT_DIR/Sources/PDFProcessor.swift" \
    "$ROOT_DIR/Sources/PDFDeskewEngine.swift" \
    "$ROOT_DIR/Sources/PDFLayoutAnalyzer.swift" \
    "$ROOT_DIR/Sources/DocumentConverter.swift" \
    "$ROOT_DIR/Sources/SplitView.swift" \
    "$ROOT_DIR/Sources/MergeView.swift" \
    "$ROOT_DIR/Sources/RotateView.swift" \
    "$ROOT_DIR/Sources/ConvertView.swift" \
    "$ROOT_DIR/Sources/ContentView.swift" \
    "$ROOT_DIR/Sources/PDFToolboxApp.swift" \
    -o "$MACOS_DIR/PDFToolbox"

echo "==> 复制 Info.plist..."
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

echo "==> 执行本地代码签名 (ad-hoc)..."
codesign --force --deep --sign - "$APP_DIR"

echo "==> 构建完成：$APP_DIR"
