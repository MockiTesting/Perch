#!/bin/bash
# 一键打包 Perch.app（开发用，固定自签名证书）。
# 关键：用固定身份签名（非 ad-hoc），重编译后 TCC（辅助功能）授权与登录项不再失效。
# 就地覆盖二进制 + ditto 保留资源分支。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Perch.app"

# 固定签名证书（第一次运行时由 Scripts/setup_signing.sh 创建）
KEYCHAIN="$HOME/Library/Keychains/PerchCodesign.keychain-db"
CERT_NAME="Perch Development"
SIGN_ID=""
if security find-identity -v -p codesigning "$KEYCHAIN" >/dev/null 2>&1; then
  # 提取 SHA-1 哈希（identity 行的第一个字段，形如 "  1) HASH \"name\""）。
  SIGN_ID=$(security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -oE '[0-9A-F]{40}' | head -1)
fi

echo "==> 编译"
cd "$ROOT"
swift build --disable-sandbox -c release

BIN="$ROOT/.build/release/Perch"

echo "==> 组装 ${APP}（就地覆盖，保留资源分支）"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp -f "$BIN" "$APP/Contents/MacOS/Perch"
cp -f "$ROOT/Config/Info.plist" "$APP/Contents/Info.plist"
cp -f "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

echo "==> 签名"
if [ -n "$SIGN_ID" ]; then
  # 把专用钥匙串加入搜索列表并解锁，codesign 才能访问证书。
  security list-keychains -d user -s "$KEYCHAIN" "$HOME/Library/Keychains/login.keychain-db" 2>/dev/null || true
  security unlock-keychain -p "perch-dev" "$KEYCHAIN" 2>/dev/null || true
  codesign --force --deep --sign "$SIGN_ID" --keychain "$KEYCHAIN" --timestamp=none "$APP"
  echo "已用固定证书签名: $SIGN_ID"
else
  echo "警告：未找到固定签名证书，回退 ad-hoc 签名（TCC 授权将失效）。"
  echo "请先运行 Scripts/setup_signing.sh 创建证书。"
  codesign --force --deep --sign - --timestamp=none "$APP"
fi
codesign --verify --deep --strict "$APP" && echo "signed ok: $APP"

echo "==> 完成: $APP"
