#!/bin/bash
# 一次性创建 Perch 的固定自签名代码签名证书。
# 作用：让重编译后的 app 保持同一签名身份，TCC（辅助功能）授权与登录项不会失效。
# 只需运行一次；证书存于独立钥匙串 PerchCodesign.keychain-db，有效期 10 年。
set -euo pipefail

CERT_NAME="Perch Development"
KEYCHAIN="$HOME/Library/Keychains/PerchCodesign.keychain-db"
KEYCHAIN_PW="${PERCH_KEYCHAIN_PASSWORD:?请先设置环境变量 PERCH_KEYCHAIN_PASSWORD（专用钥匙串口令）}"

echo "==> 创建专用钥匙串"
security delete-keychain "$KEYCHAIN" 2>/dev/null || true
security create-keychain -p "$KEYCHAIN_PW" "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PW" "$KEYCHAIN"

echo "==> 生成自签证书（含 Code Signing EKU）"
TMP=$(mktemp -d)
openssl genrsa -out "$TMP/key.pem" 2048 2>/dev/null
openssl req -new -key "$TMP/key.pem" -out "$TMP/cert.csr" -subj "/CN=$CERT_NAME" 2>/dev/null
cat > "$TMP/ext.cnf" << 'EOF'
extendedKeyUsage=codeSigning
keyUsage=digitalSignature
basicConstraints=critical,CA:false
EOF
openssl x509 -req -in "$TMP/cert.csr" -signkey "$TMP/key.pem" -out "$TMP/cert.pem" \
  -days 3650 -extfile "$TMP/ext.cnf" 2>/dev/null

echo "==> 导入钥匙串并设为可信"
openssl pkcs12 -export -out "$TMP/cert.p12" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -passout pass:"$KEYCHAIN_PW" -name "$CERT_NAME" 2>/dev/null
security import "$TMP/cert.p12" -k "$KEYCHAIN" -P "$KEYCHAIN_PW" -A -T /usr/bin/codesign >/dev/null 2>&1
security set-key-partition-list -S apple-tool:,apple:,codesign:,/usr/bin/codesign \
  -s -k "$KEYCHAIN_PW" "$KEYCHAIN" >/dev/null 2>&1
security add-trusted-cert -d -r trustRoot -k "$KEYCHAIN" "$TMP/cert.pem" >/dev/null 2>&1

rm -rf "$TMP"

# 把钥匙串加入搜索列表，codesign 才能访问证书。
security list-keychains -d user -s "$KEYCHAIN" "$HOME/Library/Keychains/login.keychain-db" 2>/dev/null || true

echo "==> 完成。可用的签名身份："
security find-identity -v -p codesigning "$KEYCHAIN" 2>&1
