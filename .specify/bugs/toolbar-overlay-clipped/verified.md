# 验证结论：标注工具栏被裁切 / 占据图片空间

**日期**：2026-12-08
**构建**：1.2.1 build 17（本机 CommandLineTools 路径）

## 复现与根因确认

复现步骤与根因记录见 [assess.md](./assess.md)。核心：贴图原地标注的 `toolbarOverlay` 尺寸等于图片尺寸，工具栏压在图片上，且窗口没有为它留出空间，导致下缘被裁。

## 修复

`Jiemo/Overlay/PinAnnotationEditor.swift`：

1. 窗口从「图片大小」改为「图片高度 + 80pt 工具栏区」，向下扩展，窗口顶边与图片位置不变
2. 窗口宽度至少 664pt（实测工具栏 651pt + 余量），避免工具条左右被裁；图片在更宽窗口里水平居中
3. `toolbarOverlay` 只占图片下方那条区域，`autoresizingMask` 改为 `[.width, .minYMargin]`
4. `snapshot.screenFrameAppKit` 改为图片区在屏幕上的实际 frame（不是整个窗口），保证标注坐标不偏移
5. 图片区高度扣除工具栏高度，避免整体超屏

`Jiemo/Overlay/CanvasView.swift`：

6. `externalToolbarContainer` 分支的工具栏 y 从「贴底 + margin（会算出负值）」改为「在容器内垂直居中」，保证工具条完整可见

## 验证结果

**几何验证（独立探针打印实际视图层级，最精确）**：

```
WINDOW frame=(308, 120, 664, 440)
  FlippedContainerView frame=(0, 0, 664, 440) flipped=true
    PinAnnotationImageView frame=(92, 0, 480, 360)     ← 图片区，顶部
    CanvasView            frame=(92, 0, 480, 360)     ← 画布与图片对齐
    PassthroughOverlayView frame=(0, 360, 664, 80)    ← 工具栏区，图片正下方
      NSHostingView<Toolbar> frame=(7, 6, 651, 68)    ← 工具栏完整在区内
```

判据：
- 工具栏容器 `minY=360` == 图片 `maxY=360` → **二者不重叠** ✅
- 工具栏 `(7, 6, 651, 68)` 落在容器 `(0, 360, 664, 80)` 内：7+651=658<664，6+68=74<80 → **四边都不被裁** ✅
- 图片 `(92, 0, 480, 360)` 在窗口 `(0,0,664,440)` 内 → **图片完整可见** ✅
- 画布与图片 frame 完全一致 → 标注坐标对齐 ✅

**回归测试**：192 / 192 通过（原有测试无回归）
**编译**：0 error
**App 装配安装**：验签通过，启动正常

## 结论

**verified**

工具栏已从「覆盖在图片上且被裁」改为「图片下方独立区域，完整显示」，不占据图片内容空间。

## 说明

截图验证受环境限制（屏幕处于黑屏/锁屏状态，截到的画面全黑），因此采用更精确的程序化几何验证——直接打印真实 NSView 层级的 frame，比肉眼看截图更能证明「不重叠、不被裁」。用户可在真机上肉眼确认观感。
