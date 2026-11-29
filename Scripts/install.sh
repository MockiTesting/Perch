#!/bin/bash
# 安装 Perch.app 到 /Applications 并启动。
# 用 ditto 保留资源分支与扩展属性（签名保持有效），
# 用固定签名身份，保证登录项（SMAppService）与辅助功能授权不失效。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Perch.app"
DEST="/Applications/Perch.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

[ -d "$APP" ] || { echo "错误：$APP 不存在，请先运行 Scripts/bundle.sh"; exit 1; }
[ -w /Applications ] || { echo "错误：/Applications 不可写"; exit 1; }

# 运行中替换 bundle 会让签名校验报错，先停。
pkill -x Perch 2>/dev/null || true
sleep 1

# 用 ditto 替代 rm -rf + cp，保留签名资源分支。
rm -rf "$DEST"
ditto "$APP" "$DEST"

codesign --verify --deep --strict "$DEST" && echo "installed ok: $DEST"

# 同一 bundle id 出现两份会让 open -a 命中随机一份，注销 build/ 副本。
"$LSREGISTER" -u "$PWD/$APP" 2>/dev/null || true
"$LSREGISTER" -f "$DEST" 2>/dev/null || true

open -a "$DEST"
echo "launched $(date +%T) from $DEST"
