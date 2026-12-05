# 数据模型：剪贴板文字贴图

**功能**：002-clipboard-text-pin
**日期**：2026-12-05

## 实体

### ClipboardText（值类型，纯逻辑）

表示从系统剪贴板取出并规范化后的文本，是渲染的输入。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `raw` | String | 剪贴板原始纯文本 |
| `normalized` | String | 规范化后的文本：制表符展开、不可见控制字符替换、保留换行 |

**规则**：
- `raw` 经过 `trimmingCharacters(in: .whitespacesAndNewlines)` 后为空 → 判定为「无文字」，不生成实体。
- 制表符 `\t` 展开为固定数量空格。
- 换行符 `\n`、`\r\n` 保留。
- 除换行与制表符外的不可见控制字符替换为空格。

**状态**：无（纯值类型，一次判定后即丢弃）。

### TextImageLayout（值类型，纯逻辑）

文字图的布局计算结果，决定渲染位图的尺寸。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `text` | String | 规范化后的文本 |
| `contentSize` | CGSize | 文字内容占用的逻辑尺寸（不含留白） |
| `imageSize` | CGSize | 最终位图逻辑尺寸（含四周留白） |
| `lineCount` | Int | 换行后的行数 |

**规则**：
- 字体：系统字体 16pt。
- 最大内容宽度：600pt。
- 四周留白：每边 16pt。
- `imageSize = contentSize + 32pt`（宽高各加两侧留白）。
- 内容高度超过「2 屏高度」上限 → 判定为过长，拒绝渲染。

**状态**：无（纯计算结果）。

### TextPinnedImage（渲染产物）

由 `TextImageLayout` 渲染出的位图，交给现有贴图链路。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `cgImage` | CGImage | 白底黑字的位图（Retina 2x 物理像素） |
| `pngData` | Data | PNG 编码结果，供持久化与保存 |
| `backingScale` | CGFloat | 固定 2.0，与现有贴图一致 |
| `pixelSize` | CGSize | 物理像素尺寸 |

**关系**：`TextPinnedImage` 被包装成 `ExportOutcome` 后交给 `pinFinishedImage`，最终生成一个标准的 `PinnedSnapshot`。**不新增快照类型**。

### PinnedSnapshot（现有实体，复用）

本功能不修改其结构。文字图生成的贴图与截图贴图使用同一结构、同一持久化、同一窗口管理器。

## 状态转换

```
剪贴板文字
   │ 判空
   ├─ 空 ──→ pinLastCapture()（原有行为）
   │
   └─ 非空 ──→ ClipboardText.normalized
                  │ 布局计算
                  ├─ 超长 ──→ HUD 提示，不生成
                  │
                  └─ 正常 ──→ TextImageLayout
                                 │ 离屏渲染 + PNG 编码
                                 ├─ 失败 ──→ HUD 提示
                                 └─ 成功 ──→ TextPinnedImage
                                                │ 包装 ExportOutcome
                                                └→ pinFinishedImage → PinnedSnapshot → 贴图窗口
```

## 校验规则汇总

| 规则 | 触发条件 | 结果 |
| --- | --- | --- |
| 文本非空 | trim 后为空 | 回退到原有贴图行为 |
| 宽度上限 | 内容宽度 > 600pt | 自动换行，宽度保持 600pt |
| 高度上限 | 内容高度 > 2 屏高度 | HUD 提示，拒绝渲染 |
| 背景不透明 | 始终 | 纯白填充，非透明 |
| 文字对比度 | 始终 | 深色文字压白底 |
| 剪贴板不变 | 始终 | 不写入 NSPasteboard |
