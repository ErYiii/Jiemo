# Implementation Plan: 剪贴板文字贴图

**Branch**: `002-clipboard-text-pin` | **Date**: 2026-12-05 | **Spec**: [spec.md](./spec.md)

## Summary

在现有「贴图上次截图」快捷键入口加一层剪贴板文字判定：剪贴板有非空纯文本时，用 AppKit 离屏渲染一张白底黑字位图，包装成 `ExportOutcome` 后交给现有 `pinFinishedImage` 链路贴出；没有文字时原样执行 `pinLastCapture()`。不新增快捷键、不新增贴图类型、不引入外部依赖。

## Technical Context

- **语言/框架**：Swift 6（严格并发）、AppKit（NSAttributedString / NSStringDrawing / NSGraphicsContext）、CoreGraphics；现有依赖 KeyboardShortcuts
- **最低系统**：macOS 14+
- **入口**：`CaptureCoordinator.pinLastCapture()`（由全局快捷键触发）
- **渲染**：离屏位图，Retina 2x，白底不透明，16pt 系统字体，600pt 最大内容宽度，16pt 四周留白
- **复用链路**：`ExportService.encodePNG` → `ExportOutcome` → `CaptureCoordinator.pinFinishedImage` → `PinWindowManager.pin` → `PinPersistenceStore`
- **测试**：CommandLineTools + SwiftPM 自建 XCTest 兼容层（180 个既有测试）；新增纯逻辑测试
- **未知项**：无（关键决策已由用户确认，技术选型已在 research.md 解决）

## Constitution Check

| 原则 | 合规性 | 说明 |
| --- | --- | --- |
| I 不离开原地 | ✅ | 复用现有贴图链路，无独立编辑窗口 |
| II 零等待与键盘优先 | ✅ | 复用已有快捷键，零额外按键；渲染在 1 秒内完成 |
| III 本地隐私 | ✅ | 纯系统框架，无网络请求，无遥测 |
| IV 单一渲染链 | ✅ | 输出 `ExportOutcome` 走现有 `pinFinishedImage`，屏幕与导出共用链路 |
| V 测试先行于发布 | ✅ | 文本判空/布局计算抽纯函数先写单测；附手动验收清单 |

**结论**：无违规项，无需例外说明。

## Project Structure

### Documentation (this feature)

- `specs/002-clipboard-text-pin/spec.md` — 规格
- `specs/002-clipboard-text-pin/research.md` — 技术研究
- `specs/002-clipboard-text-pin/data-model.md` — 数据模型
- `specs/002-clipboard-text-pin/quickstart.md` — 验证清单
- `specs/002-clipboard-text-pin/checklists/requirements.md` — 规格质量检查

### Source Code (repository root)

**新增**：

- `Jiemo/ClipboardText/ClipboardTextRenderer.swift`
  - 文本规范化纯函数（`normalizedText(from:)`）
  - 布局计算纯函数（`layout(for:font:maxWidth:padding:maxHeight:)`）
  - 离屏渲染（`render(layout:) -> CGImage?`）
  - 结果类型 `TextImageLayout`、`TextRenderError`

**修改**：

- `Jiemo/App/CaptureCoordinator.swift`
  - `pinLastCapture()`：入口处先判定剪贴板文字，有则走 `pinClipboardText()`，否则保持原逻辑
  - 新增 `pinClipboardText()`：取文本 → 规范化 → 布局 → 渲染 → 编码 PNG → 构造 `ExportOutcome` → 调 `pinFinishedImage` → 持久化
- `CHANGELOG.md`：在「未发布」段写面向用户的说明
- `README.md`：功能列表补一条（可选）

**测试**：

- `JiemoTests/ClipboardTextRendererTests.swift`
  - 空白判定、制表符展开、换行保留、宽度上限、高度上限、行数统计

**不改动**：

- 快捷键定义（`ShortcutNames.swift`）——复用现有 `.pinLastCapture`
- 贴图窗口、持久化结构、菜单结构——全部复用

## 关键实现要点

1. **剪贴板判空**：`NSPasteboard.general.string(forType: .string)`，trim 后为空视为无文字。不调用 `clearContents()`。
2. **渲染顺序**：先 `boundingRect` 算尺寸，检查高度上限，再创建 `CGContext` 填白底、绘制文字。避免先画后发现过大。
3. **Retina**：`CGContext` 尺寸用 `imageSize * 2`，绘制前 `scale(2, 2)`，`backingScale = 2.0`，与现有贴图一致。
4. **位置**：`anchorRect` 用当前鼠标所在屏幕的 `visibleFrame` 中心，与 `pinClipboardImage` 完全一致。
5. **持久化**：成功后构造 `PinnedSnapshot` 并 `upsert`，与 `pinClipboardImage` 一致；`onClosed` 里调 `removePinPersistence(id:)`。
6. **失败提示**：文本过长、渲染失败、PNG 编码失败都用 `HUDToastPresenter.shared.show(...)`，文案面向用户。

## 风险与取舍

| 风险 | 影响 | 缓解 |
| --- | --- | --- |
| `NSAttributedString` 中文换行度量与预期不符 | 图片尺寸不准、文字被裁 | 用 `usesLineFragmentOrigin`，渲染后目视验证；单测覆盖布局计算 |
| 用户复制的 HTML 文本带不可见字符 | 出现方块或错位 | 只取 `.string` 纯文本，规范化替换控制字符 |
| 极长文本导致内存/卡顿 | App 卡死 | 高度上限 2 屏，超限前拒绝渲染 |
| 复用 `pinLastCapture` 改变原有行为 | 回归 | 只有剪贴板有非空文字才走新路径，其余原样；单测 + 场景 4/5 验收 |
| Retina 缩放导致文字模糊 | 观感差 | 2x 位图 + 同一套 `ExportOutcome.backingScale`，与截图贴图一致 |

## Complexity Tracking

无宪法例外，无额外复杂度需要记录。

## 阶段产物

- Phase 0：`research.md` ✅
- Phase 1：`data-model.md` ✅、`quickstart.md` ✅、`plan.md` ✅（本文件）
- Phase 2 → `tasks.md`（下一步）
