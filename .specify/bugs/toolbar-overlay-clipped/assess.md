# 标注工具栏被裁切 / 占据图片空间

## 症状（用户截图）

贴图原地标注时，工具栏浮在图片底部，**下缘被裁掉一半**（只看到图标上半部分），且工具栏盖住了图片底部的聊天内容，用户看不到被遮住的截图内容。

用户诉求：工具栏不要放在截出来的图片内部，**放在图片底部外侧**，不要占据图片展示的内容空间。

## 复现步骤

1. 任意截图 → 贴图到桌面
2. 右键贴图 →「标注」
3. 观察底部工具栏：压在图片上，且下半部分被窗口边缘裁掉

## 根因

**直接原因**：`PinAnnotationEditor`（以及同类 `LongImageEditor`）把 `toolbarOverlay` 的尺寸设为 `contentSize`，即**图片本身大小**，和图片完全重叠：

```swift
toolbarOverlay = PassthroughOverlayView(frame: CGRect(origin: .zero, size: contentSize))
container.addSubview(toolbarOverlay)
canvas.externalToolbarContainer = toolbarOverlay
```

`CanvasView.refreshToolbarVisibilityAndPosition()` 在 `externalToolbarContainer` 分支把工具条放在容器底部：

```swift
let y = container.isFlipped
    ? max(4 - shadowPad, containerBounds.height - exactSize.height - bottomMargin)
    : bottomMargin
```

容器是顶左坐标（flipped），`y = 容器高 - 工具条高 - margin`。工具条贴着图片底边，而窗口尺寸 = 图片尺寸，没有为工具条留任何空间——**工具条下缘正好落在窗口边界上，被裁掉**；并且工具条覆盖的图片底部内容无法看到。

**触发条件**：贴图原地标注 / 长图标注（文档模式），工具栏挂在 `externalToolbarContainer` 上。普通全屏截图的工具栏挂在画布上，不受影响。

**为什么现有测试没拦住**：`CanvasView` 的工具条定位是纯布局代码，没有对应的单元测试；手动验收清单里也没有覆盖「工具条是否遮挡图片内容 / 是否完整可见」这一视觉判据。

## 修复方向

把工具栏从「覆盖在图片上的 overlay」改为「图片下方独立区域」：

- 窗口高度 = 图片显示高度 + 工具条高度 + 间距
- 图片视图与标注画布只占上半部分（图片区）
- 工具条容器放在图片区下方，独立占一条 bar
- 顶左坐标下，工具条贴图片底边但不超出窗口

同步修 `LongImageEditor`（同类问题，但它是有标题栏的可滚动窗口，工具栏悬浮在底部外层容器——需确认是否同样遮挡图片）。

## 验证判据

- 截图对比：工具条完整可见（上下边缘都不被裁）
- 工具条上方是图片，二者不重叠：工具条 `frame.minY >= 图片区 maxY`
- 图片内容可完整查看（工具条不再压住底部内容）
- 原有标注交互（拖动、标注、完成、Esc）无回归
