# 数据模型：标注可拖动与水印工具

**功能**：003-annotation-drag-watermark
**日期**：2026-12-09

## 实体变更

### AnnotationKind（已有枚举，新增成员）

- 新增 `.watermark`（水印）
- 标题：`水印`
- 字母快捷键：`W`
- 数字快捷键：空（1~9 已被占用）
- 符号：`water.waves` 或 `text.badge.star`
- `supportsColor` / `supportsFontSize`：true
- `supportsLineWidth` / `supportsFillToggle` / `supportsMosaicOptions`：false

### Annotation（已有实体，不新增字段）

水印复用现有 `Annotation` 的 `text`、`frame`、`style`，不引入新字段：

- `text`：水印文字
- `frame`：水印区域（决定拖动与缩放范围）
- `style.color`：水印颜色（渲染时 alpha 压到 ≤ 0.35）
- `style.fontSize`：水印字号（默认 32pt）

### AnnotationDocument（已有实体，不变）

水印作为普通 `Annotation` 存入 `items`，自动获得撤销/重做、持久化与导出能力。

## 状态转换

### 绘制后入口切换（核心）

```
用户选择工具（如 rect）
  → 在画布上拖动绘制
  → mouseUp: 生成标注 draft
      ├→ doc.append(draft); undoStack.record(doc)   （已有）
      ├→ editorState.syncActiveTool(nil)            （新增）
      ├→ stateMachine.setAnnotating(false)          （新增）
      └→ selectAnnotation(draft.id)                 （新增）
  → 选中框与四角手柄出现
  → 用户直接拖动 = .moving；拖手柄 = .resizing
```

### 水印创建

```
选择水印工具
  → 在图片上点击/拖动确定区域
  → 原地输入文字（复用 ActiveTextEditor 或临时输入框）
  → 回车确认 → 生成 .watermark 标注
  → 走同一套「绘制后入口切换」流程
```

## 校验规则

| 规则 | 条件 | 结果 |
| --- | --- | --- |
| 水印文字非空 | `text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty` | 不生成标注 |
| 水印透明度 | 渲染时 | `alpha = min(style.color.alpha, 0.35)` |
| 水印不越界 | 拖动/缩放后 | frame 钳制在图片范围内 |
| 绘制后切选择模式 | 所有标注类型 | 工具取消激活 + 选中新标注 |
| 撤销/重做 | 移动与新增水印 | 都记入 undoStack，⌘Z/⇧⌘Z 正确 |
