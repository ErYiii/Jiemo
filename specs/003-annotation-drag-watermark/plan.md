# Implementation Plan: 标注可拖动与水印工具

**Branch**: `003-annotation-drag-watermark` | **Date**: 2026-12-09 | **Spec**: [spec.md](./spec.md)

## Summary

分两部分：(1) 画完标注自动回选择模式并选中该标注，让已有的拖动/手柄能力真正顺手可达；(2) 新增文字水印标注类型，复用同一套选中、拖动、撤销、导出链路。

## Technical Context

- **语言/框架**：Swift 6（严格并发）、AppKit + CoreGraphics + SwiftUI
- **最低系统**：macOS 14+
- **现有能力**：`Annotation.translated(dx:dy:)` / `scaled(to:)`、`AnnotationHitTester.hitTest` / `hitTestHandle` / `resizedFrame`、`AnnotationRenderer.drawText`、`MosaicFilterCache` 已支持按位置重新采样
- **关键状态**：`CanvasView.annotationInteraction`（`.none/.drawing/.moving/.resizing`）、`editorState.activeTool`
- **测试**：CommandLineTools + 自建 XCTest 兼容层（192 个既有测试）
- **未知项**：无（水印定为文字水印，用户已确认）

## Constitution Check

| 原则 | 合规性 | 说明 |
| --- | --- | --- |
| I 不离开原地 | ✅ | 全部在同一画布内完成，无新窗口 |
| II 零等待与键盘优先 | ✅ | 画完即可拖，无需额外按键；保留 V 键与工具快捷键 |
| III 本地隐私 | ✅ | 纯系统框架，无网络 |
| IV 单一渲染链 | ✅ | 水印走 `AnnotationRenderer`，屏幕与导出共用 |
| V 测试先行 | ✅ | 纯逻辑（状态切换判定、水印命中、坐标计算）先写测试 |

**结论**：无违规项。

## Project Structure

### Documentation (this feature)

- `specs/003-annotation-drag-watermark/` 下 spec / research / data-model / quickstart / checklists / tasks / verification / converged

### Source Code

**修改**：

- `Jiemo/Annotation/AnnotationModels.swift`
  - `AnnotationKind` 新增 `.watermark`，含标题、快捷键（建议 `W`）、图标（如 `water.waves` / `text`）
  - `digitShortcut`  water 留空（1~9 已占满）
- `Jiemo/Annotation/AnnotationRenderer.swift`
  - 新增 `drawWatermark(item:in:)`：半透明、较大字号、可换行，颜色取 `item.style.color` 但强制 alpha ≤ 0.35
  - `intersectsDirtyRect` 的 watermark 分支给足 margin
- `Jiemo/Annotation/AnnotationHitTester.swift`
  - `isPoint` 的 `switch` 新增 `.watermark` 分支（按 frame 命中）
- `Jiemo/Toolbar/SelectionToolbarView.swift`
  - `orderedTools` 加入 `.watermark`
- `Jiemo/Toolbar/EditorState.swift`
  - 若 `AnnotationKind.supportsColor` 等属性用了 `switch`，补 `.watermark` 分支（支持颜色、字号）
- `Jiemo/Overlay/CanvasView.swift`
  - **核心**：`mouseUp` 的 `.drawing` 分支，绘制完成后 `editorState.syncActiveTool(nil)` + `stateMachine.setAnnotating(false)` + `selectAnnotation(draft.id)` + 刷新工具条/光标
  - `beginDrawingAnnotation` 支持 `.watermark`（点击弹文字输入，复用 `beginEditingExistingText` 的输入控件或新建一个临时输入器）
  - `AnnotationKind.fromShortcut("w")` 映射水印
  - 游标：选择模式下的 `updateCursorForCurrentPoint` 在鼠标悬停标注上时可显示 `openHand`（可选优化）

**测试**：

- `JiemoTests/AnnotationDragWatermarkTests.swift`
  - 绘制完成后应切回选择模式（纯判定函数）
  - 水印命中测试
  - 水印 unsupported/支持属性判定
  - 水印 `translated` 后坐标正确

## 关键实现要点

1. **画完回选择模式**：在 `mouseUp` 的 `.drawing` 成功分支加 `syncActiveTool(nil)` + `setAnnotating(false)` + `selectAnnotation(draft.id)`。这样选中框和手柄立刻出现，用户直接拖。
2. **连续绘制不打断**：用户再点工具或按快捷键即可重新激活；`V` 键仍可回选择模式。
3. **水印输入**：复用现有文字编辑器的输入面板（在图片上点击后出现输入框，回车/失焦确认），生成 `.watermark` 标注。若复用成本高，最小实现是点击后用 `NSAlert` 输入文字——但会破坏"不离开原地"原则，优先复用现有 `ActiveTextEditor`。
4. **水印渲染**：半透明（alpha ≤ 0.35）、字号偏大（如 32pt）、默认斜向或水平居中。必须在 `drawText` 基础上改，避免重复 CoreText 排版代码。
5. **导出一致**：水印走 `AnnotationRenderer.draw`，导出路径已共用，无需额外改动。

## 风险与取舍

| 风险 | 影响 | 缓解 |
| --- | --- | --- |
| 画完自动切回选择模式改变用户习惯 | 连续画同类标注需重新点工具 | 用户明确要求"画完能直接拖"；快捷键与工具栏仍在，一次点击即可恢复 |
| 水印输入复用文字编辑器失败 | 水印无法输入文字 | 保留降级：双击水印可编辑文字，首次点击弹输入框 |
| 水印新增枚举值导致 `switch` 遗漏 | 编译错误（Swift 会强制穷举） | 编译器会暴露所有遗漏点，逐一补齐 |
| 打码移动后残留旧像素 | 视觉错误 | `MosaicFilterCache` 键含位置，移动后自动重新采样，已确认 |

## Complexity Tracking

无宪法例外。

## 阶段产物

- Phase 0：`research.md`
- Phase 1：`data-model.md`、`quickstart.md`、`plan.md`
- Phase 2 → `tasks.md`
