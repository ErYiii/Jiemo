# Implementation Plan: 易用性与捕获增强

**Branch**: `001-usability-and-capture-enhancements` | **Date**: 2026-12-04 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/001-usability-and-capture-enhancements/spec.md`

## Summary

在现有截墨原地截图/标注/导出主链路上增加 9 项能力：移除全屏十字并改为小十字 + 元素级捕获、两个钉图快捷键、多格式导出与另存为、截图历史、贴图持久化/穿透/剪贴板贴图、放大镜默认开启、延时截图、直线与橡皮擦。全部使用系统框架与本地存储，保持离线与原地完成原则。

## Technical Context

**Language/Version**: Swift 6（严格并发），C# 12 / .NET Framework 4.8（Windows 社区版仅模型对齐）

**Primary Dependencies**: AppKit、SwiftUI、ScreenCaptureKit、Application Services（AXUIElement）、ImageIO、Accelerate、KeyboardShortcuts（现有唯一第三方依赖）

**Storage**: 本地文件（Application Support/Jiemo/History）、UserDefaults（偏好与贴图快照）、JSON 索引

**Testing**: XCTest（现有 151 个用例）+ 端到端脚本（scripts/stress）+ 手动验收清单

**Target Platform**: macOS 14+（Apple Silicon / Intel），Windows 10 1903+

**Project Type**: 桌面应用（菜单栏常驻）

**Performance Goals**: 元素命中查询 ≤ 16ms/次；4K 全屏导出不阻塞剪贴板登记；长截图性能不回退

**Constraints**: 完全离线、不引入新依赖、不破坏原地工作流、屏幕显示与导出共用渲染链

**Scale/Scope**: 截图历史默认 50 张；贴图默认最多 20 张；单功能批次约 9 个模块

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

| 原则 | 评估 | 结论 |
| --- | --- | --- |
| I. 不离开原地 | 全部新增能力从现有覆盖层与菜单栏进入，不新开独立编辑窗口（历史面板与延时 HUD 为辅助面板，不承载标注） | 通过 |
| II. 零等待与键盘优先 | 钉图、元素捕获、延时截图均有单键入口；导出继续用 promise 剪贴板 | 通过 |
| III. 本地隐私 | AXUIElement、ImageIO、UserDefaults、本地文件均为系统能力，无网络请求 | 通过 |
| IV. 单一渲染链 | 新导出格式复用同一份合成 CGImage；橡皮擦操作标注模型而非像素 | 通过 |
| V. 测试先行 | 新增纯逻辑（坐标转换、格式映射、历史淘汰、撤销合并）配套单元测试，手动验收清单覆盖手感项 | 通过 |

**Post-design re-check**: 全部通过，无需 Complexity Tracking 例外。

## Project Structure

### Documentation (this feature)

```text
specs/001-usability-and-capture-enhancements/
├── spec.md                    # 功能规格
├── plan.md                    # 本文件
├── research.md                # 技术决策
├── data-model.md              # 数据模型
├── quickstart.md              # 验收指南
├── checklists/requirements.md # 规格质量检查
└── tasks.md                   # 任务清单（由 /speckit.tasks 生成）
```

### Source Code (repository root)

```text
Jiemo/
├── Capture/
│   ├── CaptureModels.swift          # 增加 ElementCandidate
│   ├── CaptureService.swift         # 元素快照与延时截图入口
│   ├── ElementSnapper.swift         # 新增：AXUIElement 元素级捕获
│   └── DelayedCaptureService.swift  # 新增：延时截图会话
├── Export/
│   ├── ExportService.swift          # 增加多格式编码与另存为
│   └── ExportFormat.swift           # 新增：格式枚举与质量映射
├── History/
│   ├── CaptureHistoryStore.swift    # 新增：历史读写、淘汰、清理
│   └── HistoryWindow.swift          # 新增：SwiftUI 历史面板
├── Pins/
│   ├── PinPersistenceStore.swift    # 新增：贴图快照持久化
│   └── PinMousePassThrough.swift    # 新增：鼠标穿透开关
├── Overlay/
│   ├── OverlayBackdropView.swift    # 全屏十字默认关闭
│   ├── CanvasView.swift             # 元素吸附、直线/橡皮擦、钉图标志
│   ├── PinnedScreenshotWindow.swift # 穿透与状态恢复
│   └── QuickPreviewWindow.swift     # 剪贴板贴图入口
├── Annotation/
│   ├── AnnotationModels.swift       # 增加 line / eraser
│   ├── AnnotationRenderer.swift     # 直线渲染
│   ├── AnnotationHitTester.swift    # 橡皮擦命中
│   └── UndoStack.swift              # 擦除合并
├── Toolbar/
│   ├── SelectionToolbarView.swift   # 新工具按钮与另存为
│   └── EditorState.swift            # 新工具状态与快捷键
├── Settings/
│   ├── ShortcutNames.swift          # 两个新全局快捷键
│   ├── PreferencesStore.swift       # 新增偏好默认值
│   └── SettingsView.swift           # 新增设置分区
├── App/
│   ├── CaptureCoordinator.swift     # 钉图流程与延时截图
│   ├── StatusBarMenuController.swift# 新菜单入口
│   └── AppDelegate.swift            # 启动时恢复贴图与历史清理
└── Support/
    └── CursorFactory.swift          # 保留小十字光标
JiemoTests/
├── ElementSnapperTests.swift        # 新增：坐标转换与候选过滤
├── ExportFormatTests.swift          # 新增：格式与质量映射
├── CaptureHistoryStoreTests.swift   # 新增：淘汰与失效清理
├── PinPersistenceTests.swift        # 新增：快照编解码
└── DelayedCaptureTests.swift        # 新增：取消状态机
```

**Structure Decision**: 采用仓库既有的按职责分层结构，新增 `History/` 与 `Pins/` 两个目录分别承载历史与贴图持久化；其它改动就地扩展现有模块，避免另起并行实现。

## Complexity Tracking

> 无宪法违规，无需记录例外。
