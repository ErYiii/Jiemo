#!/usr/bin/env bash
# 创建截墨发布用的自签名代码签名证书（没有 Apple Developer Program 账号时使用）
#
# 为什么需要：
#   ad-hoc 签名的“身份”就是这次构建的代码哈希，每发一个新版本都会变，
#   用户更新后屏幕录制授权全部失效，要重新去系统设置里开一次。
#   用一张固定的自签名证书签名后，系统按“Bundle ID + 证书”识别截墨，更新后授权保留。
#   它不能让 Gatekeeper 放行（那需要 Developer ID + 公证），只解决“更新后反复授权”。
#
# 用法：scripts/create-signing-cert.sh [备份目录]
#   证书导入登录钥匙串，同时导出一份带密码的 .p12 备份到备份目录（默认 ~/Documents/Jiemo-Signing）。
#
# ⚠️ 务必妥善保管备份：证书丢失后换新证书签名，所有用户都要重新授权一次。
#    .p12 绝对不要提交到仓库（.gitignore 已忽略 *.p12）。
set -euo pipefail

CERT_NAME="${JIEMO_CERT_NAME:-Jiemo Self-Signed}"
BACKUP_DIR="${1:-$HOME/Documents/Jiemo-Signing}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
# 系统自带的 LibreSSL 导出的 p12 才能被 security 导入（Homebrew OpenSSL 3+ 的默认算法不兼容）
OPENSSL=/usr/bin/openssl

if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "ℹ️  登录钥匙串里已有「${CERT_NAME}」，无需重复创建。"
  echo "   如需在其他机器（或 CI）上使用，请导入之前备份的 .p12。"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $CERT_NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
CNF

echo "🔐 生成 RSA 2048 密钥与 20 年有效期的代码签名证书「${CERT_NAME}」…"
"$OPENSSL" req -new -x509 -newkey rsa:2048 -nodes -days 7300 \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -config "$WORK/cert.cnf" 2>/dev/null

echo
read -r -s -p "设置 .p12 备份密码（导入其他机器时需要）：" P12_PASS; echo
read -r -s -p "再输入一次：" P12_PASS2; echo
[[ "$P12_PASS" == "$P12_PASS2" && -n "$P12_PASS" ]] || { echo "❌ 两次密码不一致或为空"; exit 1; }

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
P12="$BACKUP_DIR/$(echo "$CERT_NAME" | tr ' ' '-').p12"
"$OPENSSL" pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -name "$CERT_NAME" -out "$P12" -passout "pass:$P12_PASS"
chmod 600 "$P12"

# -T 只授权 codesign 读取私钥，其他程序访问仍会弹窗确认
security import "$P12" -k "$KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign >/dev/null

echo
echo "✅ 已导入登录钥匙串：$CERT_NAME"
echo "💾 备份：${P12}（请另存一份到安全的地方，例如密码管理器）"
echo
echo "钥匙串里显示“不受信任”是正常的：codesign 可以直接使用，无需把它设为受信任。"
echo "之后运行 scripts/release.sh 会自动选用这张证书。"
