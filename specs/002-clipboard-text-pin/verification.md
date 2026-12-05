# 验证记录：剪贴板文字贴图

**日期**：2026-12-05
**构建**：1.2.1 build 16（本机 CommandLineTools 路径）

## 自动化验证（通过）

| 项 | 方法 | 结果 |
| --- | --- | --- |
| 源码编译 | `swift build --disable-sandbox` | 0 error |
| 单元测试 | 自建 XCTest 兼容层 | **192 / 192 通过**（原有 180 + 新增 12） |
| 全量回归 | 同上 | 无新增失败 |
| 渲染短文本 | 独立探针 `rendertest` | 142×100 位图，1 行，白底黑字 |
| 渲染中文多行 | 同上 | 462×136 位图，2 行，中文正立、无乱码 |
| 渲染长文本 | 同上 | 1248×648 位图，16 行，自动换行、无裁切 |
| 贴图链路 | 独立探针 `pinprobe` | 渲染 390×144 → 贴图窗口 196×72，`onscreen=true` |
| App 装配安装 | `ditto` + 固定证书签名 | 验签通过，启动正常，无新崩溃报告 |

## 手动验收（需用户在真机确认）

快捷触发这一项我无法在本环境可靠验证：合成键盘事件（CGEvent）没有触发 KeyboardShortcuts 注册的全局热键，系统设置里也没有把 Jiemo 加为可发送按键的应用。**代码路径本身已用临时日志证实会执行**（`pinLastCapture` 读到 21 字符剪贴板文字 → 进入 `pinClipboardText`），渲染与贴图也分别验证通过，但「按 F3 一键贴出」这一步需要你本人试。

- [ ] 场景 1：复制短词 → 按 F3 → 出现白底文字图，可拖动
- [ ] 场景 2：复制多行中文长文本 → 按 F3 → 自动换行、全部可见
- [ ] 场景 3：贴出文字图后 ⌘V → 剪贴板仍是原文字
- [ ] 场景 4：复制图片或清空剪贴板 → 按 F3 → 贴出上次截图（原行为）
- [ ] 场景 5：复制纯空格 → 按 F3 → 不生成空白图
- [ ] 场景 6：复制数万字 → 按 F3 → 出现「文字太长了」提示
- [ ] 场景 7：连续按 F3 三次 → 三张独立贴图

## 过程中发现并修掉的真实缺陷

1. **文字上下颠倒**：`NSGraphicsContext(flipped: true)` 下 `NSMutableAttributedString.draw(in:)` 又翻了一次。改为 `flipped: false` + 手动换算左下坐标。
2. **CoreText 崩溃**：`[NSAttributedString.Key: Any]` 直接传给 `NSString.draw` 时，Swift 6 把 `NSFont` 包成 `__SwiftValue`，CoreText 调用 `pointSize` 崩溃。改用 `NSMutableAttributedString.addAttribute` 明确传对象类型。
3. **最后一行被裁**：`boundingRect.height` 与 CoreText 实际绘制高度有亚像素差异。高度取 `max(boundingRect, lineCount × lineHeight) + 4`。
4. **行尾中文标点被裁**：宽度恰好贴合 `contentSize.width` 会切掉标点。宽度加 4pt，绘制区域用 `maxWidth`。
5. **Swift 6 静态属性并发错误**：`static let defaultFont: NSFont` 不 Sendable。改为静态方法。
6. **行数计算偏高**：`ceil(总高度/行高)` 把单行算成 2 行。改为逐段计算换行后求和。
