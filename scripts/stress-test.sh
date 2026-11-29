#!/bin/bash
# 截墨压力测试：复用 App 源码编译成命令行程序，真实截屏 + 覆盖层 + 打码导出循环，
# 输出耗时与内存占用（phys_footprint）。需要在已授予“屏幕录制”权限的终端中运行。
#
# 用法：
#   scripts/stress-test.sh              # 连续 25 轮：截屏 → 覆盖层 → 打码/聚光灯导出（屏幕会闪现覆盖层，空闲态不压暗）
#   scripts/stress-test.sh mosaicdrag   # 模拟拖动打码框 240 帧（不显示界面），可加 "x blur" 测模糊
#   scripts/stress-test.sh bisect       # 逐阶段测量合成内存
#   模式可组合：nocap（复用同一截图）/ noov（不显示覆盖层）/ noexp（不导出），如 nocap-noov
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/jiemo-stress"
FILES=$(find Jiemo -name '*.swift' ! -name 'ShortcutNames.swift' ! -name 'SettingsView.swift' \
  ! -name 'JiemoApp.swift' ! -name 'StatusBarMenuController.swift' ! -name 'AppDelegate.swift' ! -name 'PermissionGuideView.swift')
# shellcheck disable=SC2086
swiftc -O -swift-version 6 -o "$OUT" $FILES scripts/stress/main.swift
"$OUT" "$@"
