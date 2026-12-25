#!/bin/zsh
# 编译「海印」App（可执行文件 HaiyinApp）与内置 haiyin 命令，安装到 /Applications/海印.app，
# 并刷新 ~/.haiyin/bin/haiyin 与 ~/.local/bin/haiyin 软链。
# 看得见的用中文（App 名、安装位置），程序内部使用英文（可执行文件 HaiyinApp、App 标识 local.luotao.haiyin、~/.haiyin/）。
set -e
cd "${0:a:h}/.."
ROOT="$PWD"
NAME="海印"                              # Dock、菜单栏、关于里显示的名字，也是 .app 文件夹名
EXE="HaiyinApp"                          # 可执行文件名保持英文（与 haiyin 命令区分，避免 macOS 大小写冲突）
VERSION="1.5.0"                          # 每次发版递增
BUILD="13"                                # 构建号每次发版 +1
APP="/Applications/$NAME.app"

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN="$BIN_DIR/$EXE"
CLI_BIN="$BIN_DIR/haiyin"

[[ -f app/AppIcon.icns ]] || { swift app/make-icon.swift app/icon_1024.png && app/make-icns.sh; }

TMP="$(mktemp -d)/$NAME.app"
mkdir -p "$TMP/Contents/MacOS" "$TMP/Contents/Resources/zh-Hans.lproj"
cp "$BIN" "$TMP/Contents/MacOS/$EXE"
cp "$CLI_BIN" "$TMP/Contents/MacOS/haiyin"
cp app/AppIcon.icns "$TMP/Contents/Resources/AppIcon.icns"
if [ -d "$ROOT/Resources/skills" ]; then
  cp -R "$ROOT/Resources/skills" "$TMP/Contents/Resources/skills"
fi
cat > "$TMP/Contents/Info.plist" <<PLIST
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
# 截图常驻进程用的小助手包：同一个 haiyin 的副本，但有自己的 App 标识。
# 不能直接用 Contents/MacOS/haiyin 跑常驻：那样系统会把它认成「海印」本身，
# 常驻进程在跑时点 Dock 打开海印只会激活它、主程序起不来（T40 实测）。
SHOT_APP="$TMP/Contents/Helpers/海印截图.app"
mkdir -p "$SHOT_APP/Contents/MacOS"
cp "$CLI_BIN" "$SHOT_APP/Contents/MacOS/haiyin"
cat > "$SHOT_APP/Contents/Info.plist" <<PLIST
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
# 签名：本机有开发者证书就用它签（系统按「开发者 + App 标识」认 App，重装后「文稿」等授权不用再点一次）；
# 干净的 Mac 没证书就退回临时签名（每次重装会重新问一次授权）。可用 HAIYIN_SIGN_ID 指定证书名。
# --timestamp=none：不连苹果的时间戳服务器，编译安装全程不上网
SIGN_ID="${HAIYIN_SIGN_ID:-}"
if [ -z "$SIGN_ID" ]; then
  for kind in "Developer ID Application" "Apple Development"; do
    SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 "\"$kind:" | awk '{print $2}')
    [ -n "$SIGN_ID" ] && break
  done
fi
if [ -n "$SIGN_ID" ] && codesign --force --deep --timestamp=none -s "$SIGN_ID" "$TMP" 2>/dev/null; then
  echo "签名：$(security find-identity -v -p codesigning | grep -m1 "$SIGN_ID" | sed 's/.*"\(.*\)"/\1/')"
else
  codesign --force --deep -s - "$TMP"
  echo "签名：临时签名（没找到开发者证书，重装后系统会再问一次「文稿」授权）"
fi

# 正在运行就先退出（有任务在跑时 App 会问）。
# 只认装好的 App（路径形如 xxx.app/Contents/MacOS/HaiyinApp）；工人副本里 .build/ 下的预览版不算，不挡安装
RUNNING="\.app/Contents/MacOS/$EXE\$"
if pgrep -fq "$RUNNING"; then
  osascript -e 'quit app id "local.luotao.haiyin"' || true
  for i in {1..50}; do pgrep -fq "$RUNNING" || break; sleep 0.1; done
  if pgrep -fq "$RUNNING"; then echo "App 还开着（可能有任务在跑），没有替换" >&2; exit 1; fi
fi
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
rm -rf "$APP"
mv "$TMP" "$APP"
touch "$APP"
$LSREGISTER -f "$APP"
mkdir -p "$HOME/.haiyin/bin" "$HOME/.local/bin"
ln -sfn "$APP/Contents/MacOS/haiyin" "$HOME/.haiyin/bin/haiyin"
ln -sfn "$HOME/.haiyin/bin/haiyin" "$HOME/.local/bin/haiyin"
echo "已安装：$APP（haiyin 已链接到 ~/.haiyin/bin/haiyin 与 ~/.local/bin/haiyin）"
# 海印截图常驻进程：装过开机自启（haiyin shot install）就重启到新版本；没装就跳过，不自动装
SHOT_LABEL="local.luotao.haiyin.shot"
SHOT_PLIST="$HOME/Library/LaunchAgents/$SHOT_LABEL.plist"
if [ -f "$SHOT_PLIST" ]; then
  if launchctl kickstart -k "gui/$UID/$SHOT_LABEL" 2>/dev/null || launchctl bootstrap "gui/$UID" "$SHOT_PLIST"; then
    echo "截图常驻进程已重启到新版本（haiyin shot status 查看）"
  else
    echo "截图常驻进程重启失败，手动运行 haiyin shot install 再装一次" >&2
  fi
fi
# 本机翻译服务：装过开机自启（haiyin serve install）就重启到新版本；没装就跳过，不自动装
SERVE_LABEL="local.luotao.haiyin.serve"
SERVE_PLIST="$HOME/Library/LaunchAgents/$SERVE_LABEL.plist"
if [ -f "$SERVE_PLIST" ]; then
  if launchctl kickstart -k "gui/$UID/$SERVE_LABEL" 2>/dev/null || launchctl bootstrap "gui/$UID" "$SERVE_PLIST"; then
    echo "本机翻译服务已重启到新版本（haiyin serve status 查看）"
  else
    echo "本机翻译服务重启失败，手动运行 haiyin serve install 再装一次" >&2
  fi
fi
env -u HAIYIN_PANE_ID -u ITERM_SESSION_ID -u TERM_SESSION_ID open "$APP"
