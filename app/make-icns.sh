#!/bin/zsh
# 由 icon_1024.png 生成 AppIcon.icns（只用系统自带的 sips、iconutil）
set -e
cd "${0:a:h}"
SET="$(mktemp -d)/AppIcon.iconset"; mkdir -p "$SET"
for s in 16 32 128 256 512; do
  sips -z $s $s icon_1024.png --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) icon_1024.png --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o AppIcon.icns
echo "写好 AppIcon.icns"
