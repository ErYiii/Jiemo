# Tasks: 标注可拖动与水印工具

**Input**: 设计文档来自 `specs/003-annotation-drag-watermark/`
**Prerequisites**: plan.md、spec.md、research.md、data-model.md

## Format: `[ID] [P?] [Story] Description`

---

## Phase 1: 纯逻辑与测试（先失败）

- [x] T001 [US1] 新建 `Jiemo/Annotation/AnnotationFlowPolicy.swift`：绘制后回选择模式策略、水印文字校验/透明度/边界钳制
- [x] T002 [US1] 新建 `JiemoTests/AnnotationDragWatermarkTests.swift`，14 个用例覆盖策略、水印快捷键、命中、移动、钳制、透明度
- [x] T003 运行测试确认 T002 先失败（编译错误），记录基线

---

## Phase 2: 水印类型接入

- [x] T004 [US2] `AnnotationModels.swift` 的 `AnnotationKind` 新增 `.watermark`：标题/快捷键 W/图标/支持颜色与字号
- [x] T005 [US2] `AnnotationRenderer.swift` 新增 `drawWatermark`（CoreText 半透明大字），补 switch 分支（编译器强制穷举）
- [x] T006 [US2] `AnnotationHitTester.swift` 补水印命中分支
- [x] T007 [US2] `SelectionToolbarView.swift` 的 `orderedTools` 加入 `.watermark`
- [x] T008 [US3] `CanvasView.swift` 三处 switch 补水印：绘制入口、草稿更新、草稿校验
- [x] T009 编译 0 错误，确认所有 switch 穷举完整

---

## Phase 3: 画完即可拖动（US1 核心）

- [x] T010 [US1] 新增 `pendingTextKind` 状态，`beginNewTextEditor(at:kind:)` 支持水印
- [x] T011 [US1] 新增统一收尾 `afterAnnotationCreated(kind:id:)`：按策略切回选择模式并选中新标注
- [x] T012 [US1] `mouseUp` 的 `.drawing` 分支调用统一收尾
- [x] T013 [US1] `finishTextEditing` 用 `pendingTextKind` 生成标注，新建路径调用统一收尾
- [x] T014 [US1] 水印移动时钳制在图片范围内

---

## Phase 4: 验证与收敛

- [x] T015 全量测试：206 / 206 通过（原 192 + 新 14）
- [x] T016 修正测试运行器生成逻辑（一个文件多个测试类、类声明格式差异），恢复并超过原基线
- [x] T017 测量新增水印后工具栏宽度 721pt，同步调整 `toolbarMinWidth` 至 734pt 避免裁切
- [ ] T018 按 `quickstart.md` 7 个场景真机手动验收（需用户确认）
- [ ] T019 产出收敛报告 `converged.md`

---

## Dependencies & Execution Order

- Phase 1（纯逻辑+测试）→ Phase 2（类型接入）→ Phase 3（入口体验）→ Phase 4（验证）
- 每阶段完成即编译确认

## Notes

- 水印图片化/平铺化不在本次范围（research.md 有理由）
- 打码移动无需改动：`MosaicFilterCache` 键含位置，自动重新采样
