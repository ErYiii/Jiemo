#!/bin/bash
# 生成 README 演示图：复用 App 源码，在虚构的演示桌面上摆出真实的覆盖层、工具条、预览卡片与贴图，
# 只录制本进程自己的窗口（屏幕上的其他内容不会进入画面）。需要终端有屏幕录制权限。
#
# 用法：scripts/generate-showcase.sh [输出目录，默认 docs/assets]
# 运行期间屏幕会被演示画面覆盖约 10 秒，结束后自动退出。
set -euo pipefail
cd "$(dirname "$0")/.."
OUT_BIN="${TMPDIR:-/tmp}/jiemo-showcase"
FILES=$(find Jiemo -name '*.swift' ! -name 'ShortcutNames.swift' ! -name 'SettingsView.swift' \
  ! -name 'JiemoApp.swift' ! -name 'StatusBarMenuController.swift' ! -name 'AppDelegate.swift' ! -name 'PermissionGuideView.swift')
# shellcheck disable=SC2086
swiftc -O -swift-version 6 -o "$OUT_BIN" $FILES scripts/showcase/main.swift
"$OUT_BIN" "${1:-docs/assets}"
