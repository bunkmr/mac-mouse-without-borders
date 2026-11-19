#!/bin/bash
# 构建并打包为 .app（无 Xcode 也能跑）。
# 使用本地构建路径 /tmp/mwbbuild，避免在网络同步卷上写入 .build 导致极慢。
set -e
cd "$(dirname "$0")"

echo "==> 编译 MWBMacClientApp (release, 本地构建路径)"
swift build -c release --build-path /tmp/mwbbuild --product MWBMacClientApp

BIN=/tmp/mwbbuild/release/MWBMacClientApp
APP=/tmp/MWBMacClient.app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN" "$APP/Contents/MacOS/MWBMacClientApp"
cp App/Info.plist "$APP/Contents/Info.plist"
cp App/MWBMacClient.entitlements "$APP/Contents/Entitlements.plist"

echo "==> 自签名 (无开发者证书时仅本机可用)"
codesign --force --deep --sign - \
    --entitlements App/MWBMacClient.entitlements \
    "$APP" || echo "    codesign 跳过（可忽略，首次运行仍可被系统签名）"

echo "==> 已生成: $APP"
open "$APP"
