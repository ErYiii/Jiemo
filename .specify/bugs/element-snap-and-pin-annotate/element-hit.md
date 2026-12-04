# 元素捕获失效 & 高亮只闪一下

## 症状

1. 元素级捕获完全没效果：松手只得到「外围最大的框」。
2. 授权后仍显示「尚未授权」。
3. 开启后高亮只闪零点几秒就消失，不跟随光标持续更新。

## 根因一：覆盖层挡住了 AX 命中（决定性证据）

探针实测：

```
无覆盖层：pid=68642（微信）  role=AXGroup   命中自己=false
有覆盖层：pid=31001（自己）  role=AXWindow  命中自己=true
```

截墨的截图覆盖层铺满整屏后，`AXUIElementCopyElementAtPosition` 命中的是**截墨自己的窗口**。旧代码用 `pid != getpid()` 把这次命中判为无效，于是悬停时高亮永远为 nil——元素捕获实际上从未生效过。

## 根因二：授权记录绑在旧证书上

```
旧版 1.1.0：certificate leaf = H"4175a694..."
当前 1.2.0：certificate root = H"ef0d5da4..."
```

用户勾选的是 `Jiemo-1.1`（旧证书），对当前 App 完全无效。已在上一轮用固定自签名证书重签解决。

## 根因三：AX 查询同步跑在主线程

一次完整命中要遍历无障碍树，实测 **8~36ms**。旧代码在 `mouseMoved` 里同步执行，主线程被持续占住，高亮表现为「闪一下、跟不上鼠标」。

## 根因四：放大镜绘制崩溃（间歇性）

崩溃栈两次都落在 `MagnifierView.draw` 的 CoreText 路径：`TAttributes::ApplyFont` 对字体属性字典插入 nil。放大镜默认开启后才暴露。

## 修复

1. **`ElementSnapper`**：先从 `CGWindowList` 找出光标下最上层的非截墨窗口，再进入该 App 内部做命中（`AXUIElementCreateApplication(pid)` + `AXUIElementCopyElementAtPosition`）。同时保留向下钻取最小元素、向上退一层的兜底。
2. **`CanvasView`**：命中查询改为后台执行。鼠标移动只登记「最新目标点」，同一时刻只跑一个查询，查完立即用最新点继续，序号防过期。
3. **`MagnifierView`**：三处字体由每帧新建改为静态缓存，并校验 PostScript 名有效性；取不到就跳过文字绘制，绝不让绘制路径抛异常。

## 验证

| 项 | 方法 | 结果 |
| --- | --- | --- |
| 全量编译 | `swift build --disable-sandbox` | 0 error |
| 单元测试 | 180 个用例 | 180 通过 / 0 失败 |
| 命中稳定性 | 覆盖层存在时连续 60 次查询 | 60/60 命中，平均 4.4ms |
| 高亮跟随 | 沿 x 轴移动 8 个点 | 返回 3 个不同候选框 |
| 崩溃 | 装配 .app 启动 + 触发截图 | 无新崩溃报告 |
