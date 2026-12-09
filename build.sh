#!/bin/bash
set -e
cd "$(dirname "$0")"

echo "→ 停止运行中的实例"
pkill -f "AppDeck.app/Contents/MacOS/AppDeck" 2>/dev/null || true
pkill -f "/Applications/AppDeck.app/Contents/MacOS/AppDeck" 2>/dev/null || true
sleep 0.5

echo "→ 编译（SPM，含 Lottie 动画库；首次构建会拉取依赖）"
# --disable-sandbox：本机 swift build 默认沙箱会报 sandbox_apply Operation not permitted
swift build --disable-sandbox -c release
BIN=".build/release/AppDeck"
[ -f "$BIN" ] || { echo "构建失败"; exit 1; }
cp "$BIN" AppDeck

echo "→ 打包为 .app"
mkdir -p AppDeck.app/Contents/MacOS AppDeck.app/Contents/Resources
cp AppDeck AppDeck.app/Contents/MacOS/AppDeck
cp Info.plist AppDeck.app/Contents/Info.plist
[ -f AppDeck.icns ] && cp AppDeck.icns AppDeck.app/Contents/Resources/AppDeck.icns
# 天气动画资源：漏拷的话面板顶部不出动画（install.sh 也会拷一份到 /Applications）
mkdir -p AppDeck.app/Contents/Resources/WeatherLottie
cp Resources/WeatherLottie/*.json AppDeck.app/Contents/Resources/WeatherLottie/ 2>/dev/null || true

echo "→ 签名"
xattr -cr AppDeck.app
# 优先用固定开发证书（TCC 授权跨重建保持有效）；没有证书时回退 ad-hoc
if security find-identity -v -p codesigning 2>/dev/null | grep -q '"AppDeck Dev 3"'; then
  codesign --force --deep --sign "AppDeck Dev 3" AppDeck.app
else
  codesign --force --deep --sign - AppDeck.app
fi

echo "✓ 构建完成：$(pwd)/AppDeck.app"
