#!/usr/bin/env bash
# 截墨一键发布：构建 Universal Release → 签名 → （可选）公证 → 制作 DMG → 校验 → 生成校验和
#
# 依赖：XcodeGen；DMG 由 dmgbuild 生成（首次运行自动装进 Build/.venv-dmg）
#
# 用法：scripts/release.sh <版本号> [构建号]
#   例：scripts/release.sh 1.0.0
#   构建号默认取 git 提交数（必须单调递增，系统靠它判断新旧）
#
# 签名身份自动选择（可用 JIEMO_SIGN_IDENTITY 指定）：
#   1. Developer ID Application   → 可公证，用户下载后双击即可打开（最佳体验）
#   2. Jiemo Self-Signed（自签名） → 更新后屏幕录制授权保留，首次打开需在系统设置里放行一次
#   3. ad-hoc                      → 每次更新都要重新授权，默认拒绝，仅供测试
#   Apple Development 开发证书会把个人姓名写进签名，且不能用于分发，默认拒绝使用。
#
# 可选环境变量：
#   JIEMO_SIGN_IDENTITY    指定签名身份（证书名或 SHA-1）
#   JIEMO_NOTARY_PROFILE   notarytool 钥匙串配置名，提供且使用 Developer ID 时自动公证
#                          （创建：xcrun notarytool store-credentials <名称> --apple-id … --team-id …）
#   JIEMO_ALLOW_ADHOC=1    没有固定证书时允许 ad-hoc 打包（仅供测试）
#
# 产物：Build/release/Jiemo-<版本号>.dmg 与同名 .sha256
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

VERSION="${1:-}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "用法：scripts/release.sh <版本号，如 1.0.0> [构建号]"
  exit 1
fi
BUILD_NUMBER="${2:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ && "$BUILD_NUMBER" -gt 0 ]] || BUILD_NUMBER=1

APP_NAME="Jiemo"
VOLUME_NAME="截墨 Jiemo"
OUT="$ROOT/Build/release"
DERIVED="$ROOT/Build/ReleaseDerivedData"
APP="$OUT/$APP_NAME.app"
DMG="$OUT/$APP_NAME-$VERSION.dmg"

step() { printf '\n\033[1m▸ %s\033[0m\n' "$1"; }
warn() { printf '\033[33m⚠️  %s\033[0m\n' "$1"; }
fail() { printf '\033[31m❌ %s\033[0m\n' "$1"; exit 1; }

# ---------------------------------------------------------------------------
step "预检"
command -v xcodegen >/dev/null || fail "未安装 XcodeGen：brew install xcodegen"
if [[ -n "$(git status --porcelain 2>/dev/null)" ]]; then
  warn "工作区有未提交的改动，发布包将包含这些改动"
fi
echo "版本 ${VERSION}（构建号 ${BUILD_NUMBER}）"

# ---------------------------------------------------------------------------
step "选择签名身份"
IDENTITY="${JIEMO_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  # 不加 -v：自签名证书不受信任，但 codesign 可以正常使用
  IDENTITIES="$(security find-identity -p codesigning 2>/dev/null || true)"
  if grep -q '"Developer ID Application' <<<"$IDENTITIES"; then
    IDENTITY="$(grep -m1 -o '"Developer ID Application[^"]*"' <<<"$IDENTITIES" | tr -d '"')"
  elif grep -q '"Jiemo Self-Signed"' <<<"$IDENTITIES"; then
    IDENTITY="Jiemo Self-Signed"
  else
    IDENTITY="-"
  fi
fi

case "$IDENTITY" in
  "Developer ID Application"*) SIGN_KIND="developer-id" ;;
  "-")                          SIGN_KIND="adhoc" ;;
  "Apple Development"*|"Mac Developer"*)
    [[ "${JIEMO_ALLOW_DEV_CERT:-0}" == "1" ]] || fail "拒绝使用开发证书「${IDENTITY}」发布：它会把个人姓名写进签名，且 Gatekeeper 不认可。
   没有 Developer ID 时请运行 scripts/create-signing-cert.sh 创建自签名证书。"
    SIGN_KIND="development" ;;
  *)                            SIGN_KIND="self-signed" ;;
esac

case "$SIGN_KIND" in
  developer-id) echo "✅ ${IDENTITY}（可公证）" ;;
  self-signed)  echo "✅ ${IDENTITY}（自签名：更新后授权保留；首次打开需在系统设置里放行）" ;;
  adhoc)
    # ad-hoc 包每个版本签名身份都不同，用户覆盖安装后屏幕录制授权会失效，与 README 的说明不符
    [[ "${JIEMO_ALLOW_ADHOC:-0}" == "1" ]] || fail "未找到固定签名证书。ad-hoc 包会让用户每次更新都重新授权屏幕录制。
   请先运行 scripts/create-signing-cert.sh；仅本地测试可设置 JIEMO_ALLOW_ADHOC=1"
    warn "使用 ad-hoc 签名（仅供测试，不要公开发布）" ;;
esac

# ---------------------------------------------------------------------------
step "构建 Universal Release"
xcodegen generate --quiet
rm -rf "$OUT"
mkdir -p "$OUT"
# 构建阶段统一 ad-hoc，签名在下一步按发布身份重做；
# 命令行设置优先级最高，可屏蔽 Signing.local.xcconfig 里的个人开发证书
xcodebuild -scheme Jiemo -configuration Release -destination "generic/platform=macOS" \
  -derivedDataPath "$DERIVED" \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual \
  ONLY_ACTIVE_ARCH=NO \
  build -quiet

cp -R "$DERIVED/Build/Products/Release/$APP_NAME.app" "$APP"
# 从 LaunchServices 注销中间产物，避免系统把截墨关联到 DerivedData 里的副本
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$DERIVED/Build/Products/Release/$APP_NAME.app" 2>/dev/null || true

ARCHS="$(lipo -archs "$APP/Contents/MacOS/$APP_NAME")"
[[ "$ARCHS" == *arm64* && "$ARCHS" == *x86_64* ]] || fail "不是 Universal 包（实际架构：${ARCHS}）"
echo "架构：$ARCHS"

# ---------------------------------------------------------------------------
step "签名"
xattr -cr "$APP"
TIMESTAMP_FLAG="--timestamp=none"
[[ "$SIGN_KIND" == "developer-id" ]] && TIMESTAMP_FLAG="--timestamp"

# 由内向外逐个签名（Apple 不推荐 --deep 签名）
while IFS= read -r -d '' nested; do
  codesign --force --options runtime $TIMESTAMP_FLAG -s "$IDENTITY" "$nested"
done < <(find "$APP/Contents" -depth \( -name "*.framework" -o -name "*.dylib" -o -name "*.bundle" -o -name "*.xpc" \) -print0)
codesign --force --options runtime $TIMESTAMP_FLAG -s "$IDENTITY" "$APP"

codesign --verify --strict --deep "$APP" || fail "签名校验失败"
REQ="$(codesign -d -r- "$APP" 2>&1 | sed -n "s/^designated => //p")"; echo "签名要求：${REQ:-代码哈希（ad-hoc，每次构建都会变）}"
if codesign -dv "$APP" 2>&1 | grep -q "Authority=Apple Development"; then
  [[ "$SIGN_KIND" == "development" ]] || fail "签名中仍含开发证书信息"
fi

# ---------------------------------------------------------------------------
notarize() {
  local target="$1"
  xcrun notarytool submit "$target" --keychain-profile "$JIEMO_NOTARY_PROFILE" --wait
}

NOTARIZED=0
if [[ "$SIGN_KIND" == "developer-id" && -n "${JIEMO_NOTARY_PROFILE:-}" ]]; then
  step "公证 App"
  ZIP="$OUT/$APP_NAME-notarize.zip"
  ditto -c -k --keepParent "$APP" "$ZIP"
  notarize "$ZIP"
  xcrun stapler staple "$APP"
  rm -f "$ZIP"
  NOTARIZED=1
elif [[ "$SIGN_KIND" == "developer-id" ]]; then
  warn "已用 Developer ID 签名但未设置 JIEMO_NOTARY_PROFILE，跳过公证"
fi

# ---------------------------------------------------------------------------
step "制作 DMG"
# dmgbuild 装在 Build/ 下的独立虚拟环境里（已被 git 忽略），首次运行自动安装，不影响系统 Python
VENV="$ROOT/Build/.venv-dmg"
DMGBUILD_VERSION="2.0.0"
if ! "$VENV/bin/python3" -c "import dmgbuild" 2>/dev/null; then
  echo "首次运行：安装 dmgbuild $DMGBUILD_VERSION 到 Build/.venv-dmg"
  python3 -m venv "$VENV"
  PIP_USER=0 "$VENV/bin/pip" install --quiet --disable-pip-version-check "dmgbuild==$DMGBUILD_VERSION"
fi

DMG_WORK="$(mktemp -d)"
trap 'rm -rf "$DMG_WORK"' EXIT
BG_FLAGS=()
[[ "$NOTARIZED" == "1" ]] || BG_FLAGS+=(--unsigned)
swift scripts/generate-dmg-background.swift "$DMG_WORK" ${BG_FLAGS[@]+"${BG_FLAGS[@]}"} >/dev/null

"$VENV/bin/python3" -m dmgbuild \
  -s scripts/dmg-settings.py \
  -D app="$APP" \
  -D background="$DMG_WORK/background.png" \
  -D volume_icon="$APP/Contents/Resources/AppIcon.icns" \
  "$VOLUME_NAME" "$DMG" >/dev/null

if [[ "$SIGN_KIND" != "adhoc" ]]; then
  codesign --force $TIMESTAMP_FLAG -s "$IDENTITY" "$DMG"
fi
if [[ "$NOTARIZED" == "1" ]]; then
  step "公证 DMG"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
fi

# ---------------------------------------------------------------------------
step "校验"
hdiutil verify -quiet "$DMG" && echo "DMG 结构完整"
(cd "$OUT" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
SHA="$(cut -d' ' -f1 "$DMG.sha256")"
SIZE="$(du -h "$DMG" | cut -f1 | xargs)"

if [[ "$NOTARIZED" == "1" ]]; then
  spctl -a -t open --context context:primary-signature -v "$DMG" 2>&1 | sed 's/^/Gatekeeper：/'
  GATEKEEPER_NOTE="已公证，用户下载后双击即可打开"
else
  GATEKEEPER_NOTE="未公证：用户首次打开需在「系统设置 → 隐私与安全性」点「仍要打开」（README 已说明）"
fi

cat <<SUMMARY

✅ 发布包已生成
   文件：${DMG}（${SIZE}）
   SHA-256：$SHA
   签名：${IDENTITY}（${SIGN_KIND}）
   架构：$ARCHS
   Gatekeeper：$GATEKEEPER_NOTE

下一步：在另一台 Mac 或新用户账户上走一遍下载、放行、授权、覆盖安装流程，再上传到 GitHub Releases。
SUMMARY
