# Tasks: 易用性与捕获增强

**Input**: Design documents from `/specs/001-usability-and-capture-enhancements/`
**Prerequisites**: plan.md, spec.md, research.md, data-model.md, quickstart.md

## Phase 1: Setup (Shared Infrastructure)

- [x] T001 Fork 仓库到 ErYiii/Jiemo，本地工作副本切换 origin 并添加 upstream
- [x] T002 初始化 spec-kit 脚手架，编写 constitution v1.0.0
- [x] T003 编写 spec.md / research.md / data-model.md / plan.md / quickstart.md / requirements 检查清单

---

## Phase 2: Foundational (Blocking Prerequisites)

- [x] T004 在 `Jiemo/Settings/PreferencesStore.swift` 增加全部新偏好字段与默认值（放大镜默认 true、历史上限 50、延时 3 秒、导出格式与质量、元素捕获开关、贴图持久化开关）
- [x] T005 在 `Jiemo/Settings/SettingsView.swift` 增加对应设置分区与绑定
- [x] T006 在 `Jiemo/Support/AppLogger.swift` 增加新模块日志分类（如需要）

**Checkpoint**: 配置层就绪，所有用户故事可开始。

---

## Phase 3: User Story 1 - 小十字与元素级捕获 (Priority: P1) MVP

**Goal**: 全屏十字消失，小十字 + 元素级捕获可用。

**Independent Test**: 按 `⌃⇧A` 截图，确认无全屏十字；悬停按钮高亮、单击精确选中；按住 `⌘` 回退自由框选。

- [x] T007 [P] [US1] 新增 `Jiemo/Capture/ElementSnapper.swift`：系统级 AXUIElement 命中、frame 读取、坐标翻转、自身进程过滤、权限检查
- [x] T008 [P] [US1] 新增 `JiemoTests/ElementSnapperTests.swift`：坐标翻转与候选过滤单元测试
- [x] T009 [US1] 在 `Jiemo/Overlay/CanvasView.swift` 接入鼠标移动时的元素候选查询，把结果传给 `OverlayBackdropView` 高亮；单击时以元素矩形作为选区；`⌘` 临时关闭
- [x] T010 [US1] 在 `Jiemo/Overlay/OverlayBackdropView.swift` 为元素候选增加细线高亮绘制
- [x] T011 [US1] 在 `Jiemo/Settings/ShortcutNames.swift` 或 `PreferencesStore.swift` 增加元素捕获开关偏好
- [x] T012 [US1] 全屏十字默认关闭：`Jiemo/Overlay/OverlayBackdropView.swift` 的 `updateCrosshair` 按 `showCrosshairGuides` 控制，`Jiemo/Settings/PreferencesStore.swift` 默认值改为 false
- [x] T013 [US1] 在 `Jiemo/Settings/PermissionGuideView.swift` 增加元素捕获所需的辅助功能权限引导

**Checkpoint**: US1 可独立验收。

---

## Phase 4: User Story 2 - 快捷键钉图与一键钉图 (Priority: P1)

**Goal**: 两个全局快捷键 + 覆盖层内钉图链路。

**Independent Test**: `⌃⇧P` 截图并钉图；`⌃⇧V` 把上次截图钉到屏幕。

- [x] T014 [P] [US2] 在 `Jiemo/Settings/ShortcutNames.swift` 增加 `captureAndPin`（⌃⇧P）与 `pinLastCapture`（⌃⇧V）
- [x] T015 [US2] 在 `Jiemo/App/CaptureCoordinator.swift` 增加 `pinAfterSelection` 流程入口，选区完成后直接贴图
- [x] T016 [US2] 在 `Jiemo/App/AppDelegate.swift` 注册新全局快捷键回调
- [x] T017 [US2] 在 `Jiemo/App/StatusBarMenuController.swift` 增加两个新菜单项并显示在设置快捷键区
- [x] T018 [US2] 在 `Jiemo/Settings/SettingsView.swift` 增加两个快捷键 Recorder

**Checkpoint**: US2 可独立验收，且不影响现有 `⌘P`。

---

## Phase 5: User Story 3 - 多格式导出与另存为 (Priority: P2)

**Goal**: JPEG / WebP / TIFF 导出 + 单次另存为。

**Independent Test**: 另存为三种格式，文件可打开、标注与画面一致。

- [x] T019 [P] [US3] 新增 `Jiemo/Export/ExportFormat.swift`：格式枚举、后缀、质量范围、UTType 映射
- [x] T020 [P] [US3] 新增 `JiemoTests/ExportFormatTests.swift`：格式映射与质量边界单元测试
- [x] T021 [US3] 在 `Jiemo/Export/ExportService.swift` 用 ImageIO 增加多格式编码，复用同一份合成 CGImage
- [x] T022 [US3] 在 `Jiemo/Export/ExportService.swift` 增加另存为（NSSavePanel）入口，不修改默认偏好
- [x] T023 [US3] 在 `Jiemo/Toolbar/SelectionToolbarView.swift` 与 `Jiemo/App/StatusBarMenuController.swift` 增加「另存为…」入口
- [x] T024 [US3] 在 `Jiemo/Settings/SettingsView.swift` 增加默认导出格式与质量设置

**Checkpoint**: US3 可独立验收。

---

## Phase 6: User Story 4 - 截图历史 (Priority: P2)

**Goal**: 本地截图历史，可浏览/复用/清理。

**Independent Test**: 连续 3 张截图，历史面板按倒序显示，可标注/贴图/复制/删除/清空。

- [x] T025 [P] [US4] 新增 `Jiemo/History/CaptureHistoryStore.swift`：本地索引读写、图片落盘、上限淘汰、失效清理
- [x] T026 [P] [US4] 新增 `JiemoTests/CaptureHistoryStoreTests.swift`：淘汰与失效清理单元测试
- [x] T027 [US4] 新增 `Jiemo/History/HistoryWindow.swift`：SwiftUI 历史面板与操作入口
- [x] T028 [US4] 在 `Jiemo/App/CaptureCoordinator.swift` 导出成功后写入历史
- [x] T029 [US4] 在 `Jiemo/App/StatusBarMenuController.swift` 增加「截图历史…」入口
- [x] T030 [US4] 在 `Jiemo/App/AppDelegate.swift` 启动时清理失效历史记录

**Checkpoint**: US4 可独立验收。

---

## Phase 7: User Story 5 - 贴图持久化、穿透与剪贴板贴图 (Priority: P2)

**Goal**: 贴图跨重启恢复、可穿透、可从剪贴板生成。

**Independent Test**: 重启后贴图恢复；穿透生效；剪贴板图片生成贴图。

- [x] T031 [P] [US5] 新增 `Jiemo/Pins/PinPersistenceStore.swift`：贴图快照编解码、UserDefaults 读写、文件缺失与屏幕拔掉处理
- [x] T032 [P] [US5] 新增 `JiemoTests/PinPersistenceTests.swift`：快照编解码与异常记录跳过单元测试
- [x] T033 [US5] 在 `Jiemo/Overlay/PinnedScreenshotWindow.swift` 增加 `ignoresMouseEvents` 切换与右键菜单项
- [x] T034 [US5] 在 `Jiemo/Overlay/PinnedScreenshotWindow.swift` 变化回调中写入贴图快照
- [x] T035 [US5] 在 `Jiemo/App/AppDelegate.swift` 启动时恢复贴图
- [x] T036 [US5] 在 `Jiemo/Overlay/QuickPreviewWindow.swift` 或 `Jiemo/App/CaptureCoordinator.swift` 增加「剪贴板贴图」入口
- [x] T037 [US5] 在 `Jiemo/App/StatusBarMenuController.swift` 增加「剪贴板贴图」菜单项
- [x] T038 [US5] 在 `Jiemo/Settings/SettingsView.swift` 增加「关闭全部贴图时清除持久化」提示

**Checkpoint**: US5 可独立验收。

---

## Phase 8: User Story 6 - 放大镜默认开启 (Priority: P2)

**Goal**: 新用户框选时默认看到放大镜。

**Independent Test**: 全新偏好下截图可见放大镜；关闭后持久化。

- [x] T039 [US6] 在 `Jiemo/Settings/PreferencesStore.swift` 把 `showMagnifier` 默认值改为 true（T004 已含，此项验证）
- [x] T040 [US6] 在 `Jiemo/Settings/SettingsView.swift` 更新放大镜设置文案，说明默认开启

**Checkpoint**: US6 可独立验收。

---

## Phase 9: User Story 7 - 延时截图 (Priority: P3)

**Goal**: 倒计时截图，可取消。

**Independent Test**: 3 秒倒计时截图包含悬停菜单；Esc 可取消。

- [x] T041 [P] [US7] 新增 `Jiemo/Capture/DelayedCaptureService.swift`：倒计时会话、取消、显示器/睡眠/锁屏通知
- [x] T042 [P] [US7] 新增 `JiemoTests/DelayedCaptureTests.swift`：取消状态机单元测试
- [x] T043 [US7] 新增倒计时 HUD（可复用 `Jiemo/Overlay/HUDToastWindow.swift`）
- [x] T044 [US7] 在 `Jiemo/Settings/ShortcutNames.swift` 增加延时截图全局快捷键
- [x] T045 [US7] 在 `Jiemo/App/CaptureCoordinator.swift` 接入延时截图会话与取消
- [x] T046 [US7] 在 `Jiemo/App/StatusBarMenuController.swift` 与 `Jiemo/Settings/SettingsView.swift` 增加入口与时长设置

**Checkpoint**: US7 可独立验收。

---

## Phase 10: User Story 8 - 直线与橡皮擦 (Priority: P3)

**Goal**: 直线（角度约束）与橡皮擦（作用于标注，可撤销）。

**Independent Test**: 画直线、⇧ 角度吸附、橡皮擦删除标注、撤销恢复、导出一致。

- [x] T047 [P] [US8] 在 `Jiemo/Annotation/AnnotationModels.swift` 增加 `line` 与 `eraser` 类型、快捷键与标题
- [x] T048 [P] [US8] 在 `Jiemo/Annotation/AnnotationRenderer.swift` 增加直线渲染
- [x] T049 [P] [US8] 在 `Jiemo/Annotation/AnnotationHitTester.swift` 增加直线命中与橡皮擦命中
- [x] T050 [US8] 在 `Jiemo/Overlay/CanvasView.swift` 接入直线绘制（复用 `GeometryHelpers.snapEndpointTo45Degrees`）与橡皮擦拖动删除
- [x] T051 [US8] 在 `Jiemo/Annotation/UndoStack.swift` 增加橡皮擦合并规则
- [x] T052 [US8] 在 `Jiemo/Toolbar/SelectionToolbarView.swift` 增加两个工具按钮
- [x] T053 [P] [US8] 新增 `JiemoTests/AnnotationToolExpansionTests.swift`：直线与橡皮擦模型/撤销单元测试

**Checkpoint**: US8 可独立验收。

---

## Phase 11: Polish & Cross-Cutting Concerns

- [x] T054 [P] 更新 `README.md` 功能说明、快捷键表与对比表
- [x] T055 [P] 更新 `CHANGELOG.md` 未发布段落
- [x] T056 [P] 更新 `docs/PROGRESS.md` 与必要的设计文档
- [x] T057 运行 `swiftc -frontend -parse` 静态语法校验，修复解析错误（全部通过；本机无 Xcode，未做完整构建）
- [x] T058 编译与测试：用 CommandLineTools + SwiftPM 完成全量编译，170 个单元测试全部通过（见 quickstart.md A 节）；正式 Xcode 构建命令见 B 节
- [ ] T059 按 `quickstart.md` 执行手动验收清单（GUI 手感项需真机人工确认）
- [x] T060 提交到 fork 的 `001-usability-and-capture-enhancements` 分支（提交 2d8af1c，已推送）

---

## Dependencies & Execution Order

- Phase 1 → Phase 2 → 所有 User Story
- US1（P1）与 US2（P1）可在 Phase 2 后并行
- US3–US8 按优先级顺序推进，均可独立验收
- Phase 11 依赖全部 User Story 完成

## Implementation Strategy

按用户指定范围全量实现：P0 四项（US3/4/5/6）+ P1 两项（US7/8）+ 用户新增三项（US1/2 与放大镜默认）。P2 清单（英文界面、公证、Homebrew、多窗口、带壳、OCR、录屏）明确排除。

## Notes

- 本机无 Xcode，用 CommandLineTools + SwiftPM + 最小 XCTest 兼容层完成编译与测试（170/170 通过）；T059 的 GUI 手感项仍需真机人工确认。
- 每个任务完成后勾选，禁止批量勾选未实现项。
