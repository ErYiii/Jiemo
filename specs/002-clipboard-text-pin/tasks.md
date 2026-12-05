# Tasks: 剪贴板文字贴图

**Input**: 设计文档来自 `specs/002-clipboard-text-pin/`
**Prerequisites**: plan.md、spec.md、research.md、data-model.md

**Tests**: 宪法 V 要求可纯逻辑判断的行为先写测试，本功能包含纯逻辑测试任务。

**Organization**: 按用户故事分组，每个故事可独立实现与验证。

## Format: `[ID] [P?] [Story] Description`

- **[P]**：可并行（不同文件、无依赖）
- **[Story]**：所属用户故事

---

## Phase 1: Setup（共享基础）

**Purpose**：新增渲染器文件与项目接线

- [x] T001 创建 `Jiemo/ClipboardText/ClipboardTextRenderer.swift`，定义 `TextImageLayout`、`TextRenderError` 类型与常量（字体 16pt、最大宽度 600pt、留白 16pt、最大高度 2 屏）
- [x] T002 [P] 在 `Package.swift` 确认 `Jiemo/ClipboardText/` 目录会被源码 glob 收录（现有 `Jiemo/*/*.swift` 模式已覆盖，仅确认不改）

---

## Phase 2: Foundational（阻塞 prerequisites）

**Purpose**：所有用户故事依赖的纯逻辑基础

**⚠️ CRITICAL**：本阶段完成前不得开始任何用户故事实现

### 测试先行（先写、先跑、先失败）

- [x] T003 [P] [US1] 在 `JiemoTests/ClipboardTextRendererTests.swift` 写空白判定测试：空串、纯空格、纯换行均判定为「无文字」
- [x] T004 [P] [US3] 在同文件写制表符展开测试：`\t` 展开为固定空格数
- [x] T005 [P] [US3] 在同文件写换行保留测试：多行文本行数与换行结构正确
- [x] T006 [P] [US3] 在同文件写宽度上限测试：短文本宽度 < 600pt，长文本宽度 = 600pt 且换行
- [x] T007 [P] [US1] 在同文件写高度上限测试：超长文本触发 `.tooLong` 错误
- [x] T008 运行测试确认 T003~T007 全部失败（编译失败也算失败），记录基线

### 基础实现

- [x] T009 [US1] 实现 `ClipboardTextRenderer.normalizedText(from:)`：trim 判空、制表符展开、控制字符替换、保留换行
- [x] T010 [US3] 实现 `ClipboardTextRenderer.layout(for:font:maxWidth:padding:maxHeight:)`：用 `NSAttributedString.boundingRect` 计算尺寸，返回 `TextImageLayout` 或 `.tooLong`
- [x] T011 运行测试确认 T003~T007 全部通过

**Checkpoint**：纯逻辑基础就绪，可开始用户故事实现

---

## Phase 3: User Story 1 - 复制文字后一键贴出文字图 (Priority: P1) 🎯 MVP

**Goal**：剪贴板有文字时，按「贴图上次截图」键贴出白底文字图

**Independent Test**：复制 `hello` → 按该键 → 屏幕出现白底黑字图，内容正确，可拖动

### Implementation for User Story 1

- [x] T012 [US1] 实现 `ClipboardTextRenderer.render(layout:)`：创建 2x `CGContext`、填纯白底、用 `NSAttributedString.draw` 绘制深色文字，返回 `CGImage`
- [x] T013 [US1] 在 `Jiemo/App/CaptureCoordinator.swift` 新增 `pinClipboardText()`：取 `NSPasteboard.general.string(forType: .string)` → 规范化 → 布局 → 渲染 → `ExportService.encodePNG` → 构造 `ExportOutcome`
- [x] T014 [US1] 在 `pinClipboardText()` 中计算 `anchorRect`（鼠标所在屏 `visibleFrame` 中心），调用 `pinFinishedImage(...)`，并补 `PinnedSnapshot` 持久化与 `onClosed` 清理
- [x] T015 [US1] 为渲染失败、PNG 编码失败、文本过长三种情况加 `HUDToastPresenter` 用户提示
- [x] T016 [US1] 在 `pinLastCapture()` 入口加判定：剪贴板有非空纯文本 → 调 `pinClipboardText()` 并 return；否则原样执行

**Checkpoint**：US1 可独立验证——复制文字按键后贴出文字图

---

## Phase 4: User Story 2 - 无文字时保持原有行为 (Priority: P1)

**Goal**：剪贴板无文字时，原「贴图上次截图」行为完全不变

**Independent Test**：复制图片或清空剪贴板 → 先截图 → 按该键 → 贴出上次截图

### Implementation for User Story 2

- [x] T017 [US2] 验证 T016 的分支条件：空白文本、剪贴板图片、剪贴板为空三种情况都走原 `pinLastCapture()` 逻辑，不改任何原有代码路径
- [ ] T018 [US2] 按 `quickstart.md` 场景 4、5 手动验收，记录结果到 `specs/002-clipboard-text-pin/verification.md`

**Checkpoint**：US1 与 US2 都独立可用，无回归

---

## Phase 5: User Story 3 - 文字图样式与 Snipaste 一致 (Priority: P2)

**Goal**：白底黑字、留白均匀、长文自动换行

**Independent Test**：复制短词/长文/多行中文，贴出后目视确认样式

### Implementation for User Story 3

- [x] T019 [US3] 核对 `render(layout:)` 的文字颜色、背景色、字体、留白与 Snipaste 观感一致；必要时微调常量
- [ ] T020 [US3] 按 `quickstart.md` 场景 1、2、6 手动验收，把渲染结果截图存到 `specs/002-clipboard-text-pin/` 并记录到 `verification.md`

**Checkpoint**：三个用户故事均可独立验证

---

## Phase 6: Polish & Cross-Cutting Concerns

**Purpose**：文档、回归、构建验证

- [x] T021 [P] 在 `CHANGELOG.md` 的「未发布」段写面向用户的说明（复制文字后按贴图键贴出白底文字图）
- [x] T022 [P] 在 `README.md` 功能列表补一条剪贴板文字贴图
- [x] T023 运行全量单元测试（180 个既有 + 新增），确认无回归
- [x] T024 用 `swiftc` 编译完整 App 二进制并装配 `.app`，安装到 `/Applications/Jiemo.app` 后启动，确认无崩溃
- [ ] T025 按 `quickstart.md` 全部 7 个场景执行手动验收，结果写入 `verification.md`
- [ ] T026 对照 `spec.md` 逐条核对 FR-001~FR-012，产出收敛报告 `converged.md`，结论为 `Converged` 或列出未满足项

---

## Dependencies & Execution Order

### Phase Dependencies

- **Phase 1 Setup**：无依赖，立即开始
- **Phase 2 Foundational**：依赖 Setup；**阻塞所有用户故事**
- **Phase 3~5 用户故事**：依赖 Phase 2；按 P1 → P1 → P2 顺序推进
- **Phase 6 Polish**：依赖所有用户故事完成

### Within Each User Story

- 测试先写且先失败（T003~T008）
- 纯函数先于渲染（T009/T010 → T012）
- 渲染先于入口接线（T012 → T013~T016）

### Parallel Opportunities

- T002 与 T001 可并行（不同文件）
- T003~T007 测试任务可并行（同一文件但互不冲突，顺序写入即可）
- T021 与 T022 可并行（不同文件）

---

## Implementation Strategy

### MVP First (User Story 1)

1. 完成 Phase 1 + Phase 2（含先失败测试）
2. 完成 Phase 3（US1）
3. **STOP and VALIDATE**：复制文字按快捷键，确认贴出文字图
4. 再进入 Phase 4~5

### Incremental Delivery

1. Phase 1+2 → 纯逻辑基础就绪
2. US1 → 核心功能可用（MVP）
3. US2 → 回归底线确认
4. US3 → 样式对齐 Snipaste
5. Phase 6 → 文档、全量测试、发布构建

---

## Notes

- [P] 任务 = 不同文件、无依赖
- [Story] 标签对应 spec.md 的用户故事，保证可追溯
- 每个用户故事可独立实现、独立验证
- 测试必须先失败再实现（宪法 V）
- 每完成一个逻辑组就提交
- 发布前必须完成 `quickstart.md` 全部手动验收
