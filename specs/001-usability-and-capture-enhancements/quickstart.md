# Quickstart: 易用性与捕获增强验收

**Feature**: 001-usability-and-capture-enhancements | **Date**: 2026-12-04

## 前置条件

- macOS 14+，Xcode 16+，XcodeGen（`brew install xcodegen`）。
- 已授予屏幕录制权限；元素级捕获与长截图自动滚动需要辅助功能权限。
- 当前分支：`001-usability-and-capture-enhancements`。

## 构建与测试

### A. 无 Xcode 环境（CommandLineTools + SwiftPM）

本机已在只有 CommandLineTools 的环境下验证通过，使用 `Package.swift` + `TestSupport/` 最小 XCTest 兼容层：

```bash
swift build --disable-sandbox                       # 编译全部源码（零错误）
swift build --disable-sandbox --product JiemoTestsRunner
```

运行 170 个用例（需装配成 .app 让 `Bundle.main` 正确）：

```bash
APP=/tmp/Jiemo.app
rm -rf $APP && mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp .build/debug/JiemoTestsRunner $APP/Contents/MacOS/Jiemo
cp THIRD_PARTY_NOTICES.md $APP/Contents/Resources/
cp Jiemo/Resources/Info.plist $APP/Contents/
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier io.github.r0exper.jiemo" $APP/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 1.1.0" $APP/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion 1" $APP/Contents/Info.plist
codesign --force --sign - --timestamp=none $APP
$APP/Contents/MacOS/Jiemo
```

预期：`通过 170  失败 0  共 170`。

编译完整 App（含 `@main` 与全部源码，直接产出可运行二进制）：

```bash
B=.build/arm64-apple-macosx/debug
swiftc -o /tmp/JiemoBin -target arm64-apple-macos14.0 \
  -swift-version 6 -strict-concurrency=complete \
  -I $B/Modules -I $B $(ls Jiemo/*/*.swift) $B/KeyboardShortcuts.build/*.o \
  -framework AppKit -framework SwiftUI -framework ScreenCaptureKit -framework Carbon
```

### B. 有 Xcode 的环境（正式构建）

```bash
xcodegen generate
xcodebuild -scheme Jiemo test
xcodebuild -scheme Jiemo -configuration Debug build
```

预期：170 个单元测试全部通过，Debug 构建零告警。

## 验收场景

### 1. 小十字与元素级捕获

1. 按 `⌃⇧A` 截图。
2. 预期：画面上没有横贯全屏的虚线十字，只有跟随鼠标的小十字光标。
3. 把鼠标移到工具栏按钮上：按钮边界出现高亮。
4. 单击：选区精确等于该按钮边界。
5. 按住 `⌘`：元素高亮消失，可自由拖拽框选。

### 2. 钉图快捷键

1. 按 `⌃⇧P`，框选松手。
2. 预期：截图直接成为置顶贴图。
3. 按 `⌃⇧V`。
4. 预期：最近一次截图被钉到屏幕。
5. 在覆盖层内按 `⌘P`，确认原有钉图行为未变。

### 3. 多格式导出与另存为

1. 完成一张截图并标注。
2. 触发「另存为」，分别保存为 JPEG、WebP、TIFF。
3. 预期：三种文件都能用「预览」打开，标注与画面一致；全局默认保存设置未被改动。

### 4. 截图历史

1. 连续截图 3 张，从菜单栏打开「截图历史」。
2. 预期：列表按时间倒序显示 3 张。
3. 对其中一张执行标注、贴图、复制、删除。
4. 点击「清空历史」，确认记录与文件都被清理。

### 5. 贴图持久化与穿透

1. 钉一张图，调整位置、缩放、透明度，开启鼠标穿透。
2. 退出截墨并重新启动。
3. 预期：贴图恢复到退出前状态，穿透保持开启；点击贴图下方区域可操作下层窗口。
4. 复制一张图片到剪贴板，执行「剪贴板贴图」，确认生成新贴图。

### 6. 放大镜默认

1. 用全新偏好（或删除 `defaults delete io.github.r0exper.jiemo`）后截图。
2. 预期：框选时放大镜默认显示；设置中关闭后下次不再显示。

### 7. 延时截图

1. 设置中把延时设为 3 秒，触发延时截图。
2. 把鼠标悬停到某个菜单上。
3. 预期：倒计时结束后自动截图，画面包含该菜单；倒计时中按 `Esc` 可取消。

### 8. 直线与橡皮擦

1. 选择直线工具（快捷键 `I`），拖拽画一条直线。
2. 按住 `⇧` 画线，确认吸附到水平/垂直/45°。
3. 选择橡皮擦（快捷键 `E`），拖过该直线。
4. 预期：直线被删除，底层截图未被擦除；`⌘Z` 可恢复。

## 静态校验（本机可执行）

```bash
cd Jiemo
for f in $(git diff --name-only --diff-filter=ACM -- '*.swift'); do
  swiftc -frontend -parse "$f" || exit 1
done
```

该命令只做语法解析，不能替代完整构建与真机验收。
