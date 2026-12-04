#!/bin/bash
# 截墨压力测试：复用 App 源码编译成命令行程序，真实截屏 + 覆盖层 + 打码导出循环，
# 输出耗时与内存占用（phys_footprint）。需要在已授予“屏幕录制”权限的终端中运行。
#
# 用法：
#   scripts/stress-test.sh              # 连续 25 轮：截屏 → 覆盖层 → 打码/聚光灯导出（屏幕会闪现覆盖层，空闲态不压暗）
#   scripts/stress-test.sh mosaicdrag   # 模拟拖动打码框 240 帧（不显示界面），可加 "x blur" 测模糊
#   scripts/stress-test.sh bisect       # 逐阶段测量合成内存
#   scripts/stress-test.sh scroll       # 长截图端到端：真实采集一个自动滚动的条码长页面，逐行验证拼接连续；加 fast 测快速滑动与丢失对齐后的恢复；
#                                       加 auto 测自动滚动到底并自动完成（终端需要辅助功能权限，没有时跳过）
#   scripts/stress-test.sh scrollui     # 长截图界面流程：真实运行边框 / 预览列 / 提示条与完成流程，并截屏供目视检查
#   scripts/stress-test.sh scrollflow   # 长截图完整流程：覆盖层 ⌘L → 淡出 → 拼接 → 完成 → 导出与预览卡片（只保存到临时目录，不动剪贴板）
#   scripts/stress-test.sh scroll scrollbar         # 模拟浮动滚动条：成品右边缘不应有滑块残留
#   scripts/stress-test.sh scroll scrollbar legacy  # 系统常显滚动条：只报告残留（首末屏滑块无法去除）
#   scripts/stress-test.sh scrollbench   # 拼接性能基准：4K 全宽选区每帧耗时
#   scripts/stress-test.sh scroll up     # 从页面中段开始，往上滚到顶再滚到底：验证往上补内容
#   scripts/stress-test.sh scroll horizontal     # 横向页面：自动识别方向、转置拼接
#   scripts/stress-test.sh scrollflow horizontal # 横向完整流程，中途截屏检查横向预览带
#   scripts/stress-test.sh longedit      # 长图标注窗口：滚到中段画矩形、回车导出并校验
#   scripts/stress-test.sh scrollbadge  # 长截图快捷键入口：截屏检查覆盖层顶部的模式提示，Esc 退出
#   scripts/stress-test.sh pinlong      # 超长图贴图：检查初始显示顶部、按 End 显示底部
#   模式可组合：nocap（复用同一截图）/ noov（不显示覆盖层）/ noexp（不导出），如 nocap-noov
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/jiemo-stress"
FILES=$(find Jiemo -name '*.swift' ! -name 'ShortcutNames.swift' ! -name 'SettingsView.swift' \
  ! -name 'JiemoApp.swift' ! -name 'StatusBarMenuController.swift' ! -name 'AppDelegate.swift' ! -name 'PermissionGuideView.swift')
# shellcheck disable=SC2086
swiftc -O -swift-version 6 -o "$OUT" $FILES scripts/stress/*.swift
"$OUT" "$@"
