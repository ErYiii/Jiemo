# Research: 易用性与捕获增强

**Feature**: 001-usability-and-capture-enhancements | **Date**: 2026-12-04

## 1. 元素级捕获的实现路径

- **Decision**: 使用 Application Services 的 `AXUIElementCreateSystemWide()` + `AXUIElementCopyElementAtPosition`，读取命中元素的 `kAXFrameAttribute` 作为元素矩形；把 AppKit 左下原点坐标转换为 AX 左上角原点坐标后再查询，并把结果转换回截图快照坐标系。
- **Rationale**: 这是 macOS 唯一系统级、无需第三方依赖的控件级命中方案；返回矩形就是控件真实边界，满足「单击精确选中元素」。按 z-order 命中，天然跟随最上层窗口。
- **Alternatives considered**: ① 图像边缘检测（Vision/OpenCV）——需要引入依赖，且无法区分控件语义，对纯色区域误判高；② 只用现有 `ScreenCaptureKit` 的窗口列表——只能做到窗口级，不满足元素级需求。
- **Pitfalls**: 坐标必须翻转 Y（`screenHeight - y`）；`kAXFrameAttribute` 返回 AXValue 需转为 CGRect；Electron/Chromium 的 AX 树惰性构建可能返回 AXGroup，需向上回溯到有 frame 的祖先；无权限或不支持时返回 `.cannotComplete` / `.notImplemented`，必须静默回退。

## 2. 全屏十字的移除

- **Decision**: 保留 `CursorFactory.precisionCrosshair` 小十字光标；把 `OverlayBackdropView` 的 `guideH` / `guideV` 全屏虚线改为默认不显示，`showCrosshairGuides` 偏好默认改为 `false`，`updateCrosshair` 内部按偏好控制显隐。
- **Rationale**: 小十字已经存在且是用户想要的效果；全屏参考线只是偏好项，改默认值 + 开关即可满足需求，风险最低，不破坏已有代码结构。
- **Alternatives considered**: 直接删除绘制代码——不可逆，用户若想恢复需重写；改为只画 40pt 短十字——与已有光标重复，视觉更乱。

## 3. 多格式导出

- **Decision**: 在 `ExportService` 增加 `ExportFormat` 枚举（png / jpeg / webp / tiff），用 ImageIO `CGImageDestination` 编码；JPEG/WebP 传 `kCGImageDestinationLossyCompressionQuality`，PNG/TIFF 无损。保留现有 `encodePNG` 作为 PNG 路径，复用同一份合成 `CGImage`。
- **Rationale**: ImageIO 是系统框架，macOS 14 原生支持 WebP 编码与 TIFF，不增加依赖、不联网，符合宪法第三条。
- **Alternatives considered**: 引入第三方图像库——违反依赖约束；只做 JPEG——不满足用户明确的三种格式。

## 4. 另存为

- **Decision**: 用 `NSSavePanel` 让用户一次指定目录、文件名与格式；导出时只写用户选中的文件，不修改 `PreferencesStore` 的默认设置。
- **Rationale**: 符合「单次指定」的验收场景，且与现有默认保存链路解耦。

## 5. 截图历史

- **Decision**: 新建本地 `CaptureHistoryStore`，元数据用 JSON（Codable）保存在 `Application Support/Jiemo/history-index.json`，图片文件保存在同目录 `History/`；每次导出成功后写入一条，超过上限时删除最旧记录及文件。UI 用 SwiftUI 窗口，从菜单栏打开。
- **Rationale**: 完全本地、无网络、无数据库依赖；与现有 `ReopenableCapture` 共用文件基础，便于「标注上次截图」扩展为「标注任意历史图」。
- **Alternatives considered**: Core Data——对 50 条记录过重；只存内存——不满足跨会话复用。

## 6. 贴图持久化与穿透

- **Decision**: `PinWindowManager` 在每次新增/关闭/移动/缩放/透明度变化时把贴图快照写入 `UserDefaults`（JSON）；启动时读取并恢复。鼠标穿透通过 `NSPanel.ignoresMouseEvents` 切换，右键菜单加开关。
- **Rationale**: 状态量小，UserDefaults 足够；面板级属性切换即时生效，无需重建窗口。
- **Pitfalls**: 恢复时必须检查图片文件是否存在；屏幕已拔掉时跳过对应贴图；`ignoresMouseEvents = true` 后右键菜单无法再打开，需提供菜单栏统一开关作为逃生通道。

## 7. 延时截图

- **Decision**: 新增 `DelayedCaptureService`，倒计时用 `Task` + `ContinuousClock`，显示一个轻量 HUD 窗口显示剩余秒数；Esc 或显示器变化/睡眠/锁屏时取消；结束后走现有截图链路。
- **Rationale**: 复用现有截图与导出链路，只增加「等待」前置阶段。
- **Alternatives considered**: `DispatchQueue.asyncAfter`——取消与睡眠处理较繁琐；`Timer`——需要 RunLoop 管理，Task 更贴合项目 Swift 6 并发风格。

## 8. 直线与橡皮擦

- **Decision**: `AnnotationKind` 增加 `.line` 与 `.eraser`；直线复用箭头两点模型但渲染为无箭头线段，角度约束复用 `GeometryHelpers.snapEndpointTo45Degrees`；橡皮擦在拖动中做命中测试，删除命中的标注并写入撤销栈（整条标注为粒度）。
- **Rationale**: 复用现有模型与撤销栈，最小改动覆盖验收场景；橡皮擦作用于标注对象而非像素，符合宪法「单一渲染链」。
- **Alternatives considered**: 真正的像素级擦除——需要撤销时恢复像素，破坏标注模型的可编辑性，且导出链无法复用。

## 9. 快捷键钉图

- **Decision**: 在 `ShortcutNames.swift` 增加 `captureAndPin`（默认 ⌃⇧P）与 `pinLastCapture`（默认 ⌃⇧V）；`CaptureCoordinator` 增加 `pinAfterSelection` 标志，选区确认时直接调用贴图入口；「贴图上次截图」复用菜单栏同名逻辑。
- **Rationale**: 与现有 `⌘P`（覆盖层内钉图）共用同一实现，不新增第二条渲染链。

## 10. 编译环境限制

- **Decision**: 本机缺少 Xcode 与 xcodegen（`xcode-select` 指向 CommandLineTools，`xcodegen` 不在 PATH）。实现阶段用源码静态检查与 `swiftc -frontend -parse` 做语法校验；真实构建与测试命令写入 `quickstart.md`，由具备 Xcode 的机器执行。
- **Rationale**: 无法在本机完成 SC-009 的编译验收，必须如实记录，不能声称已通过。
- **Alternatives considered**: 安装 Xcode——体积大且当前环境不允许；跳过语法校验——风险过高。
