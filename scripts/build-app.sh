#!/usr/bin/env bash
# 构建 Release 版截墨，输出到 Build/Jiemo.app
set -euo pipefail

cd "$(dirname "$0")/.."

xcodegen generate --quiet
xcodebuild -scheme Jiemo -configuration Release \
  -derivedDataPath Build/DerivedData build -quiet

rm -rf Build/Jiemo.app
cp -R Build/DerivedData/Build/Products/Release/Jiemo.app Build/

# 从 LaunchServices 注销中间产物，避免系统启动到 DerivedData 里的副本
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u Build/DerivedData/Build/Products/Release/Jiemo.app 2>/dev/null || true

echo "✅ 已生成 Build/Jiemo.app"
codesign -dv Build/Jiemo.app 2>&1 | grep -E "^(Authority|TeamIdentifier|Signature)=" | head -3
