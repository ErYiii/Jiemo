# 缺陷评估：元素级捕获无效果、贴图标注入口体验断裂

**日期**：2026-12-04 | **分支**：001-usability-and-capture-enhancements

## 症状（用户实测）

1. 鼠标移到按钮/输入框上时没有蓝色预选高亮框，松手只得到「外围最大的框」。
2. 贴图悬浮条上的「继续标注」点击后，画面切回全屏冻结截图（框选画面），不是原地在贴图上展开标注；拖动贴图也会触发同样的切换。

## 根因

### 问题 1：元素命中恒为 nil

复现命令（探针程序模拟 App 内同一条调用链）：

```
AXIsProcessTrusted = false
AXUIElementCopyElementAtPosition → -25211 (kAXErrorAPIDisabled)
```

- **直接原因**：进程没有「辅助功能」授权，`ElementSnapper.candidate` 第 31 行 `guard isAuthorized else { return nil }` 直接返回 nil，`hoveredElement` 恒为 nil，高亮层永不显示。
- **触发条件**：`project.yml` 中该 App 未声明用途说明，且 `enableElementSnap` 打开时**没有主动申请授权**，用户无从得知需要授权。
- **为什么现有测试没拦住**：`ElementSnapperTests` 只测坐标换算纯函数，不触碰 `AXIsProcessTrusted` 与真实 AX 调用。

### 问题 2：即使授权，也只会拿到大框

`candidate` 的回溯方向是**向上找祖先**（`kAXParentAttribute`，最多 6 层），逻辑是「当前元素 frame 无效或等于整屏就往上退」。命中元素若是 `AXGroup`/`AXScrollArea` 这类无边界容器，就一路退到窗口级大框。Snipaste 的做法相反：**向下钻**，在命中元素内部继续找包含该点的最小子元素。

### 问题 3：标注入口不是原地

- 文案：`PinnedScreenshotWindow` 中写死「继续标注」，语义上暗示「接着上次标注」。
- 行为：`onReannotate` → `PinWindowManager.pin` 里 `close(id:)` 关闭贴图 → `CaptureCoordinator.reopenForAnnotation` 重新弹出**全屏冻结覆盖层**并按原始选区显示。用户看到的就是「画面切回框选截图」，且贴图消失了。

## 修复方案

1. `ElementSnapper`：命中后**向下递归**取包含该点的最小元素（深度 ≤ 8），失败再向上退一级；过滤不可见/零尺寸元素。
2. 授权：开启元素捕获时主动 `AXIsProcessTrustedWithOptions` 申请，设置页显示当前授权状态与一键跳转。
3. 高亮：由 `systemTeal` 0.08 填充 + 1.5pt 细边，改为清晰的蓝色边框 + 轻填充，与 Snipaste 观感一致。
4. 贴图文案与行为：文案统一为「标注」；点击后在**贴图当前位置**叠加标注画布（同尺寸窗口），确认后原地更新贴图，不再重开全屏覆盖层。

## 验证步骤

- 授权后把鼠标移到任意按钮：出现蓝色细框，松手得到该按钮边界。
- 贴图上点「标注」：工具条出现在贴图旁，画面不切换，贴图不消失。
- 标注确认后：贴图内容更新，位置不变。
