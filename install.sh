#!/bin/bash
set -e
cd "$(dirname "$0")"

DEST="/Applications/AppDeck.app"

echo "→ 停止旧实例"
pkill -f "AppDeck.app/Contents/MacOS/AppDeck" 2>/dev/null || true
sleep 0.5

echo "→ 安装到 /Applications"
if [ -d "$DEST" ]; then rm -rf "$DEST" 2>/dev/null || { echo "权限不足，请用 Finder 手动替换"; exit 1; }; fi
cp -R AppDeck.app "$DEST" 2>/dev/null || { echo "复制失败，请手动把 AppDeck.app 拖到 /Applications"; exit 1; }

echo "→ 拷贝天气动画资源"
mkdir -p "$DEST/Contents/Resources/WeatherLottie"
cp Resources/WeatherLottie/*.json "$DEST/Contents/Resources/WeatherLottie/"

echo "→ 签名"
xattr -cr "$DEST"
if security find-identity -v -p codesigning 2>/dev/null | grep -q '"AppDeck Dev 3"'; then
  codesign --force --deep --sign "AppDeck Dev 3" "$DEST"
else
  codesign --force --deep --sign - "$DEST"
fi

echo "→ 启动"
open "$DEST"

# 清理工作区里的开发副本：不删的话 Spotlight 会同时索引两份 AppDeck，
# 用户在 Spotlight 搜索时会看到重复条目
rm -rf "$(pwd)/AppDeck.app" "$(pwd)/AppDeck"

echo "✓ 已安装到 /Applications 并启动"
echo "  菜单栏右上角会出现网格图标，点击即可打开启动台"
