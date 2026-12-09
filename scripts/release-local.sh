#!/usr/bin/env bash
# 截墨发布（无 Xcode 工具链适配版）
#
# 与 scripts/release.sh 的区别：本机只有 CommandLineTools，没有 Xcode / XcodeGen，
# 因此不能走 xcodebuild 的 Universal 构建。改为：
#   1. 用 SwiftPM 分别编译 arm64 与 x86_64
#   2. 用 swiftc 链接出两个架构的完整 App 二进制（含 @main 入口）
#   3. 用 lipo 合并成 Universal
#   4. 签名 → dmgbuild 打 DMG → 校验 → sha256
#
# 用法：scripts/release-local.sh <版本号> [构建号]
#   例：scripts/release-local.sh 1.2.0
#
# 签名身份：优先 Jiemo Self-Signed（自签名，保留屏幕录制授权），
#   可用 JIEMO_SIGN_IDENTITY 指定证书名或 SHA-1。
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

VERSION="${1:-}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "用法：scripts/release-local.sh <版本号，如 1.2.0> [构建号]"
  exit 1
fi
BUILD_NUMBER="${2:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ && "$BUILD_NUMBER" -gt 0 ]] || BUILD_NUMBER=1

APP_NAME="Jiemo"
VOLUME_NAME="截墨 Jiemo"
OUT="$ROOT/Build/release"
APP="$OUT/$APP_NAME.app"
DMG="$OUT/$APP_NAME-$VERSION.dmg"
VENV="$ROOT/Build/.venv-dmg"

step() { printf '\n\033[1m▸ %s\033[0m\n' "$1"; }
warn() { printf '\n\033[33m⚠️  %s\033[0m\n' "$1"; }
fail() { printf '\n\033[31m❌ %s\033[0m\n' "$1"; exit 1; }

# ---------------------------------------------------------------------------
step "预检"
command -v swiftc >/dev/null || fail "未找到 swiftc"
command -v lipo >/dev/null || fail "未找到 lipo"
if [[ -n "$(git status --porcelain 2>/dev/null)" ]]; then
  warn "工作区有未提交的改动，发布包将包含这些改动"
fi
echo "版本 ${VERSION}（构建号 ${BUILD_NUMBER}）"

# ---------------------------------------------------------------------------
step "选择签名身份"
IDENTITY="${JIEMO_SIGN_IDENTITY:-Jiemo Self-Signed}"
if ! security find-identity -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  # 允许直接给 SHA-1
  if ! security find-identity -p codesigning 2>/dev/null | grep -qi "$IDENTITY"; then
    fail "找不到签名身份「$IDENTITY」。可用 JIEMO_SIGN_IDENTITY 指定，或先运行 scripts/create-signing-cert.sh"
  fi
fi
echo "✅ ${IDENTITY}"

# ---------------------------------------------------------------------------
step "编译两个架构"
ARCHES=(arm64 x86_64)
for ARCH in "${ARCHES[@]}"; do
  echo "── $ARCH"
  swift build --disable-sandbox -c release --target Jiemo --arch "$ARCH" 2>&1 | tail -1
done

# ---------------------------------------------------------------------------
step "链接完整 App 二进制"
# 关键：SwiftPM 的 library target 不含 @main 入口，必须把全部源码一起编译，
# 否则链接出来的是库而不是可执行文件。
declare -a BINARIES
for ARCH in "${ARCHES[@]}"; do
  B=".build/${ARCH}-apple-macosx/release"
  SRC_FILES=$(ls Jiemo/*/*.swift)
  OBJ_FILES=$(ls "$B"/KeyboardShortcuts.build/*.o)
  swiftc -o "/tmp/Jiemo-$ARCH" \
    -target "${ARCH}-apple-macos14.0" \
    -swift-version 6 \
    -strict-concurrency=complete \
    -O -whole-module-optimization \
    -I "$B/Modules" -I "$B" \
    $SRC_FILES $OBJ_FILES \
    -framework AppKit -framework SwiftUI -framework ScreenCaptureKit -framework Carbon
  BINARIES+=("/tmp/Jiemo-$ARCH")
  echo "  $ARCH → $(du -h "/tmp/Jiemo-$ARCH" | cut -f1)"
done

# ---------------------------------------------------------------------------
step "装配 Universal App"
rm -rf "$OUT"
mkdir -p "$OUT" "$APP/Contents/MacOS" "$APP/Contents/Resources"

lipo -create "${BINARIES[@]}" -output "$APP/Contents/MacOS/$APP_NAME"
ARCHS="$(lipo -archs "$APP/Contents/MacOS/$APP_NAME")"
[[ "$ARCHS" == *arm64* && "$ARCHS" == *x86_64* ]] || fail "不是 Universal 包（实际架构：${ARCHS}）"
echo "架构：${ARCHS}"

# 资源：依赖包、第三方声明、图标
cp -R .build/arm64-apple-macosx/release/KeyboardShortcuts_KeyboardShortcuts.bundle \
      "$APP/Contents/Resources/"
cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"

# 图标与资产：从已安装的 1.1.0 备份里取（actool 需要 Xcode 才能编译 Assets.xcassets）
# 图标来源（无 Xcode 时无法用 actool 编译 Assets.xcassets，需复用已编译好的图标）
ICON_SRC=""
for candidate in \
  "/Applications/Jiemo.app/Contents/Resources" \
  "$ROOT/Build/release/Jiemo.app/Contents/Resources" \
  "$HOME/Desktop/Jiemo-1.1.0-backup.app/Contents/Resources"; do
  if [[ -f "$candidate/AppIcon.icns" ]]; then
    ICON_SRC="$candidate"
    break
  fi
done
if [[ -n "$ICON_SRC" ]]; then
  cp "$ICON_SRC/AppIcon.icns" "$APP/Contents/Resources/"
  [[ -f "$ICON_SRC/Assets.car" ]] && cp "$ICON_SRC/Assets.car" "$APP/Contents/Resources/"
  echo "已复用图标资源：$ICON_SRC"
else
  fail "找不到已编译的图标资源（AppIcon.icns）。请在有 Xcode 的机器上用 scripts/release.sh 发布"
fi

echo "APPL" > "$APP/Contents/PkgInfo"

python3 - "$APP/Contents/Info.plist" "$VERSION" "$BUILD_NUMBER" <<'PY'
import plistlib, sys
src, version, build = sys.argv[1], sys.argv[2], sys.argv[3]
d = plistlib.load(open(src, 'rb')) if __import__('os').path.exists(src) else {}
d.update({
    'CFBundleName': 'Jiemo',
    'CFBundleDisplayName': 'Jiemo',
    'CFBundleExecutable': 'Jiemo',
    'CFBundleIdentifier': 'io.github.r0exper.jiemo',
    'CFBundleShortVersionString': version,
    'CFBundleVersion': build,
    'CFBundlePackageType': 'APPL',
    'CFBundleInfoDictionaryVersion': '6.0',
    'CFBundleIconFile': 'AppIcon',
    'CFBundleIconName': 'AppIcon',
    'LSMinimumSystemVersion': '14.0',
    'LSUIElement': True,
    'CFBundleDevelopmentRegion': 'zh-Hans',
    'CFBundleLocalizations': ['zh-Hans'],
    'LSApplicationCategoryType': 'public.app-category.productivity',
    'NSHumanReadableCopyright': 'Copyright © 2026 Jiemo 贡献者 · MIT 许可证',
})
for k in ['DTXcode','DTXcodeBuild','DTSDKName','DTSDKBuild','DTPlatformName',
          'DTPlatformVersion','DTPlatformBuild','DTCompiler','BuildMachineOSBuild',
          'CFBundleSupportedPlatforms']:
    d.pop(k, None)
plistlib.dump(d, open(src, 'wb'))
print("Info.plist 已生成")
PY

# ---------------------------------------------------------------------------
step "签名"
xattr -cr "$APP"
TIMESTAMP_FLAG="--timestamp=none"

# 由内向外逐个签名（Apple 不推荐 --deep 签名）
while IFS= read -r -d '' nested; do
  codesign --force --options runtime $TIMESTAMP_FLAG -s "$IDENTITY" "$nested"
done < <(find "$APP/Contents" -depth \( -name "*.framework" -o -name "*.dylib" -o -name "*.bundle" -o -name "*.xpc" \) -print0)
codesign --force --options runtime $TIMESTAMP_FLAG -s "$IDENTITY" "$APP"

codesign --verify --strict --deep "$APP" || fail "签名校验失败"
REQ="$(codesign -d -r- "$APP" 2>&1 | sed -n "s/^designated => //p")"
echo "签名要求：${REQ:-代码哈希（ad-hoc，每次构建都会变）}"

# ---------------------------------------------------------------------------
step "制作 DMG"
DMGBUILD_VERSION="2.0.0"
if ! "$VENV/bin/python3" -c "import dmgbuild" 2>/dev/null; then
  echo "首次运行：安装 dmgbuild $DMGBUILD_VERSION 到 Build/.venv-dmg"
  python3 -m venv "$VENV"
  PIP_USER=0 "$VENV/bin/pip" install --quiet --disable-pip-version-check "dmgbuild==$DMGBUILD_VERSION"
fi

DMG_WORK="$(mktemp -d)"
trap 'rm -rf "$DMG_WORK"' EXIT
BG_FLAGS=()
[[ "$IDENTITY" != "Developer ID Application"* ]] && BG_FLAGS+=(--unsigned)
swift scripts/generate-dmg-background.swift "$DMG_WORK" ${BG_FLAGS[@]+"${BG_FLAGS[@]}"} >/dev/null

"$VENV/bin/python3" -m dmgbuild \
  -s scripts/dmg-settings.py \
  -D app="$APP" \
  -D background="$DMG_WORK/background.png" \
  -D volume_icon="$APP/Contents/Resources/AppIcon.icns" \
  "$VOLUME_NAME" "$DMG" >/dev/null

codesign --force $TIMESTAMP_FLAG -s "$IDENTITY" "$DMG"

# ---------------------------------------------------------------------------
step "校验"
hdiutil verify -quiet "$DMG" && echo "DMG 结构完整"
(cd "$OUT" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
SHA="$(cut -d' ' -f1 "$DMG.sha256")"
SIZE="$(du -h "$DMG" | cut -f1 | xargs)"

echo
echo "发布包就绪"
echo "   DMG    : $DMG ($SIZE)"
echo "   SHA256 : $SHA"
echo "   架构   : $ARCHS"
echo "   签名   : $IDENTITY"
