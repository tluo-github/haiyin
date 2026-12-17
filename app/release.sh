#!/bin/bash
# 分架构打能发给别的 Mac 的「海印」DMG：默认同时编 arm64 与 x86_64，
# 分别按公证要求签名（强化运行 + 安全时间戳）→ 做 DMG → 签名 → 公证 → 钉票 → 生成 SHA256SUMS.txt。
# 用法：
#   NOTARY_PROFILE=<notary-profile> ./app/release.sh                 # 默认出 arm64 + x86_64 双包
#   ARCHS="arm64" NOTARY_PROFILE=<notary-profile> ./app/release.sh   # 仅出单架构
# 产物：
#   ~/Documents/安装包/海印/<版本>/海印-<版本>-arm64.dmg
#   ~/Documents/安装包/海印/<版本>/海印-<版本>-x86_64.dmg
#   ~/Documents/安装包/海印/<版本>/SHA256SUMS.txt
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

NAME="海印"
EXE="HaiyinApp"
VERSION=$(grep -m1 '^VERSION=' app/build.sh | sed -E 's/^VERSION="([^"]+)".*/\1/')
BUILD=$(grep -m1 '^BUILD=' app/build.sh | sed -E 's/^BUILD="([^"]+)".*/\1/')
[ -n "$VERSION" ] && [ -n "$BUILD" ] || { echo "无法从 app/build.sh 读取 VERSION / BUILD"; exit 1; }

ARCHS="${ARCHS:-arm64 x86_64}"
OUT="$HOME/Documents/安装包/$NAME/$VERSION"
mkdir -p "$OUT"

SIGN_ID=$(security find-identity -v -p codesigning | grep -m1 '"Developer ID Application:' | awk '{print $2}')
[ -n "$SIGN_ID" ] || { echo "没找到 Developer ID Application 证书"; exit 1; }

[[ -f app/AppIcon.icns ]] || { swift app/make-icon.swift app/icon_1024.png && app/make-icns.sh; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# 强化运行下要用 AppleScript 控制 iTerm（haiyin say / tab / focus），必须声明 apple-events
ENT="$WORK/entitlements.plist"
cat > "$ENT" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.automation.apple-events</key><true/>
</dict></plist>
PLIST

sign() { codesign --force --timestamp --options runtime --entitlements "$ENT" -s "$SIGN_ID" "$1"; }

build_arch_dmg() {
  local ARCH="$1"
  echo ""
  echo "========== 构建 $NAME $VERSION ($ARCH) =========="
  swift build -c release --arch "$ARCH"
  local BIN_DIR
  BIN_DIR="$(swift build -c release --arch "$ARCH" --show-bin-path)"
  local BIN="$BIN_DIR/$EXE"
  local CLI_BIN="$BIN_DIR/haiyin"

  lipo -info "$BIN" | grep -q "$ARCH" || { echo "$BIN 架构校验失败（期望 $ARCH）"; exit 1; }
  lipo -info "$CLI_BIN" | grep -q "$ARCH" || { echo "$CLI_BIN 架构校验失败（期望 $ARCH）"; exit 1; }

  local STAGE="$WORK/src-$ARCH"
  local A="$STAGE/$NAME.app"
  rm -rf "$STAGE"
  mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources/zh-Hans.lproj"
  cp "$BIN" "$A/Contents/MacOS/$EXE"
  cp "$CLI_BIN" "$A/Contents/MacOS/haiyin"
  cp app/AppIcon.icns "$A/Contents/Resources/AppIcon.icns"
  if [ -d "$ROOT/Resources/skills" ]; then
    cp -R "$ROOT/Resources/skills" "$A/Contents/Resources/skills"
  fi

  cat > "$A/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$EXE</string>
  <key>CFBundleIdentifier</key><string>local.luotao.haiyin</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
  <key>CFBundleLocalizations</key><array><string>zh-Hans</string></array>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>海印：本机 AI 协作与调度台</string>
  <key>NSAppleEventsUsageDescription</key><string>列举 iTerm2 分屏、切换分屏与启动 AI 会话。</string>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>任意文件</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>None</string>
    <key>LSItemContentTypes</key><array><string>public.item</string><string>public.folder</string></array>
  </dict></array>
</dict></plist>
PLIST

  local HELPER="$A/Contents/Helpers/海印截图.app"
  mkdir -p "$HELPER/Contents/MacOS"
  cp "$CLI_BIN" "$HELPER/Contents/MacOS/haiyin"
  cat > "$HELPER/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>haiyin</string>
  <key>CFBundleIdentifier</key><string>local.luotao.haiyin.shot</string>
  <key>CFBundleName</key><string>海印截图</string>
  <key>CFBundleDisplayName</key><string>海印截图</string>
  <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

  # 由内到外签：小助手里的 haiyin → 小助手包 → 主包里的 haiyin → 主包
  sign "$HELPER/Contents/MacOS/haiyin"
  sign "$HELPER"
  sign "$A/Contents/MacOS/haiyin"
  sign "$A"
  codesign --verify --deep --strict "$A"
  echo "已按公证要求签名 ($ARCH)：$(codesign -dv "$A" 2>&1 | grep -m1 'flags=')"

  ln -s /Applications "$STAGE/应用程序"
  local DMG="$OUT/$NAME-$VERSION-$ARCH.dmg"
  hdiutil create -volname "$NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" -quiet
  codesign --force --timestamp -s "$SIGN_ID" "$DMG"
  echo "DMG 已签名：$DMG"

  if [ -z "${NOTARY_PROFILE:-}" ]; then
    echo "没设 NOTARY_PROFILE，跳过公证。要公证：NOTARY_PROFILE=<凭据名> ./app/release.sh"
    return 0
  fi
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --no-s3-acceleration --wait --timeout 20m
  xcrun stapler staple "$DMG"
  spctl -a -vv -t open --context context:primary-signature "$DMG" 2>&1 | head -3
  xcrun stapler validate "$DMG"
  echo "已公证并钉票：$DMG"
}

for ARCH in $ARCHS; do
  build_arch_dmg "$ARCH"
done

(
  cd "$OUT"
  rm -f SHA256SUMS.txt
  shasum -a 256 "$NAME-$VERSION-"*.dmg > SHA256SUMS.txt
)
echo ""
echo "========== 全部产物校验（$OUT/SHA256SUMS.txt） =========="
cat "$OUT/SHA256SUMS.txt"
