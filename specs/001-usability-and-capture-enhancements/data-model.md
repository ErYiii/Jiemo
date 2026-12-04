# Data Model: 易用性与捕获增强

**Feature**: 001-usability-and-capture-enhancements | **Date**: 2026-12-04

## ExportFormat

导出格式枚举，决定编码方式与默认后缀。

| 值 | 后缀 | 有损 | 说明 |
| --- | --- | --- | --- |
| png | .png | 否 | 默认，保留透明 |
| jpeg | .jpg | 是 | 质量档位 0.5–1.0，透明合成白底 |
| webp | .webp | 是 | 质量档位 0.5–1.0，透明合成白底 |
| tiff | .tiff | 否 | 无损 |

**校验规则**：JPEG/WebP 质量参数必须落在 0.5...1.0；另存为的文件后缀必须与所选格式一致；导出必须使用与屏幕预览相同的合成图像。

## ExportSaveRequest

一次另存为请求。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| format | ExportFormat | 目标格式 |
| url | URL | 用户指定的完整文件路径 |
| quality | Double | 有损格式使用，默认 0.9 |
| sourceImage | CGImage | 已合成的成品图 |

**状态**：`pending → writing → completed | failed`。失败不得修改用户默认保存设置。

## HistoryEntry

一条截图历史记录。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| id | UUID | 唯一标识 |
| createdAt | Date | 截图完成时间 |
| imageFileName | String | 相对 `History/` 目录的文件名 |
| pixelSize | CGSize | 原图像素尺寸 |
| displayID | UInt32 | 来源显示器 |
| isLongCapture | Bool | 是否长截图 |

**关系**：`HistoryEntry` 一对一引用一个本地图片文件；索引文件为 `HistoryEntry` 数组，按 `createdAt` 倒序。

**校验规则**：
- 索引条数不得超过 `historyLimit`（默认 50）。
- 超限时删除最旧条目及其图片文件。
- 图片文件缺失时跳过该条，启动时清理失效索引。

## PinnedSnapshot

一条可恢复的贴图状态。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| id | UUID | 对应贴图窗口 ID |
| imageFileName | String | 本地图片文件名 |
| origin | CGPoint | 屏幕坐标原点（AppKit 左下原点） |
| size | CGSize | 当前显示尺寸 |
| zoom | Double | 缩放比例 0.5...3.0 |
| opacity | Double | 透明度 0.1...1.0 |
| ignoresMouseEvents | Bool | 是否鼠标穿透 |
| displayID | UInt32 | 所在显示器，用于多屏恢复 |

**状态**：`active → archived（退出时）→ restored（启动时）| discarded（文件缺失或屏幕不存在）`。

## ElementCandidate

鼠标下的一个界面元素候选区域。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| frame | CGRect | 快照坐标系下的元素矩形 |
| role | String? | 无障碍角色，如 AXButton |
| screenHeight | CGFloat | 用于 AX 坐标翻转的屏幕高度 |
| pid | pid_t | 所属进程，用于排除自身 |

**校验规则**：
- frame 宽高必须大于 1pt，否则视为无效候选。
- 候选必须完全落在当前截图快照范围内。
- 排除截墨自身进程的候选。

## DelayedCaptureSession

一次延时截图会话。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| duration | TimeInterval | 3 / 5 / 10 秒 |
| startedAt | Date | 开始时间 |
| isCancelled | Bool | 取消标记 |

**状态**：`scheduled → counting → firing → cancelled`。取消必须在倒计时结束前生效，且不得产生剪贴板或文件变更。

## AnnotationKind 扩展

| 新值 | 快捷键 | 模型 | 撤销行为 |
| --- | --- | --- | --- |
| line | `L` 冲突，改用 `I` | 复用两点端点模型，无箭头 | 与现有标注一致 |
| eraser | `E` | 不新增标注对象，命中已有标注则删除 | 整条删除记为一步 |

**校验规则**：橡皮擦不得修改底层截图像素；橡皮擦拖过同一标注多次只记一步撤销。
