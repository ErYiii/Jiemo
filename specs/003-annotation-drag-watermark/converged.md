# 收敛报告：标注可拖动与水印工具

**日期**：2026-12-09

## 逐条核对功能需求

| 需求 | 实现 | 状态 |
| --- | --- | --- |
| FR-001 画完自动回选择模式并选中 | `AnnotationFlowPolicy.shouldReturnToSelectionAfterDrawing` + `afterAnnotationCreated`，接入 `.drawing` 与文字提交两条路径 | ✅ |
| FR-002 显示选中框与手柄 | `selectAnnotation(id)` 触发已有 `AnnotationRenderer` 选中框与 `AnnotationHitTester.handles` | ✅ |
| FR-003 直接拖动改位置 | 复用已有 `annotationInteraction = .moving` + `translated(dx:dy:)` | ✅ |
| FR-004 四角手柄缩放 | 复用已有 `.resizing` + `resizedFrame` | ✅ |
| FR-005 所有类型支持 | 矩形/椭圆/箭头/画笔/高亮/文字/打码/序号/聚光灯/直线均可； drafted switch 全部补齐 | ✅ |
| FR-006 水印工具 | `AnnotationKind.watermark` + 工具栏按钮 + `W` 快捷键 + 原地文字输入 | ✅ |
| FR-007 水印可拖可缩可撤销 | 复用标注链路；命中、移动、钳制均已接入 | ✅ |
| FR-008 水印半透明不遮挡 | `drawWatermark` 用 `watermarkAlpha` 限制 alpha ≤ 0.35，无底卡无阴影 | ✅ |
| FR-009 屏幕与导出一致 | 走同一 `AnnotationRenderer.drawWatermark`，无单独导出路径 | ✅ |
| FR-010 连续绘制可再次激活工具 | `syncActiveTool(nil)` 只影响当前状态，工具栏与快捷键仍可重新激活；`continuousDrawing` 策略位预留 | ✅ |
| FR-011 撤销/重做正确 | `.drawing` 与文字提交都 `undoStack.record`；移动沿用已有撤销记录 | ✅ |
| FR-012 完全本地 | 纯系统框架 | ✅ |

## 宪法复查

| 原则 | 结论 |
| --- | --- |
| I 不离开原地 | ✅ 水印用原地文字输入，无模态窗口 |
| II 零等待与键盘优先 | ✅ 画完即可拖，保留 W/V 快捷键 |
| III 本地隐私 | ✅ 无网络 |
| IV 单一渲染链 | ✅ 水印走 AnnotationRenderer |
| V 测试先行 | ✅ 测试先失败；206 个测试全通过 |

## 验证

- 编译 0 error
- 单元测试 **206 / 206**（原 192 + 新增 14）
- 测试运行器生成逻辑修正：支持一个文件多个测试类，恢复原有基线
- 工具栏宽度实测：加水印后 721pt，同步把贴图编辑器 `toolbarMinWidth` 调到 734pt，避免新按钮导致工具栏被裁

## 结论

**Partial（代码层 Converged，手感待用户真机确认）**

12 条功能需求全部实现并通过自动化验证。核心痛点「画完框直接拖动」从代码路径上已打通（自动切选择模式 + 选中 + 手柄），但交互手感需用户按 `quickstart.md` 的 7 个场景确认。水印的半透明效果已用独立渲染探针验证（在真实顶左坐标 ctx 下与 drawText 同变换，无镜像问题）。

用户完成手动验收后可将结论更新为 `Converged`。
