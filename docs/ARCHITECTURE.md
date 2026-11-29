# 截墨 · 技术架构

## 1. 总览

```
┌──────────────┐   快捷键    ┌────────────────┐  CGImage(每屏)  ┌─────────────────┐
│ App/菜单栏    │ ─────────▶ │ CaptureService │ ──────────────▶ │ OverlayController│
└──────────────┘            └────────────────┘                 └────────┬────────┘
                                                                        │ 每块屏一个
                                                               ┌────────▼────────┐
                                                               │ OverlayWindow    │
                                                               │  ├ FrozenLayer   │ 静止截图
                                                               │  ├ CanvasView    │ 选区 + 标注渲染
                                                               │  ├ Magnifier     │ 放大镜
                                                               │  └ ToolbarHost   │ SwiftUI 工具条
                                                               └────────┬────────┘
                                                                        │ 完成
                                                               ┌────────▼────────┐
                                                               │ ExportService    │ 合成 PNG → 剪贴板/文件
                                                               └─────────────────┘
```

## 2. 模块职责

### App（启动与分发）

- `AppDelegate`：启动顺序 = 测试环境判断 → 安装位置检查 → 多副本检查 → 菜单栏 / 快捷键 / 预热
- `InstallLocationService`：不在「应用程序」时询问移动并从新位置重启；
  `AppTranslocation` 动态查找 Security 框架的随机路径查询函数；`AppRelauncher` 等旧进程退出后再启动
- `AppInfo`（Support）：版本、外部链接（一律交给浏览器）、诊断信息、第三方声明读取
- 发布：`scripts/release.sh` 构建 Universal → 按 Developer ID > 自签名 > ad-hoc 的优先级签名 → 生成 DMG 与 SHA-256（用法见脚本头部注释）

### Capture

- `PermissionService`：`CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess`
- `CaptureService`：
  - 按快捷键时并发截取所有屏幕：`SCScreenshotManager.captureImage`
  - 同时取窗口列表：`SCShareableContent.current`，用于悬停吸附
  - 为了把延迟压到最低，`SCShareableContent` 可以预热，并在
    App 激活或屏幕变化时刷新缓存
- 产物：`CaptureSnapshot { screen, image: CGImage, scale, windows: [WindowInfo] }`

### Overlay

- `OverlayWindow`：无边框 `NSPanel`
  - `level = .screenSaver`，`collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`
  - 不激活其他 App，`becomesKey` 以接收键盘事件
- `SelectionStateMachine`（纯逻辑，可单测）：

```
idle ──拖动──▶ selecting ──松开──▶ selected ──选工具──▶ annotating
  ▲                                  │  ▲                  │
  └──────────── Esc ─────────────────┘  └──── 完成一笔 ─────┘
selected / annotating ──回车/⌘C/⌘S──▶ exporting ──▶ 关闭
```

- 覆盖层视图分两层（窗口 contentView 为容器，二者为兄弟视图）：
  - `OverlayBackdropView`（下层，layer-hosting，纯 GPU 图层）：冻结底图、
    暗色遮罩（`CAShapeLayer` evenOdd 挖空）、悬停窗口蓝色描边（切换时 0.12s 过渡）
  - 底座还负责全屏十字参考线（固定路径的 `CAShapeLayer`，移动只改 position）
  - `CanvasView`（上层，Core Graphics 绘制）：只画标注、临时标注、标题栏预览；
    状态变化统一调用 `invalidateCanvas()`：同步 GPU 图层 + 只重绘「选区外扩一圈」区域
  - `SelectionChromeLayer`（`CanvasView` 第 0 个子图层）：选区边框、控制点、
    尺寸标签、悬停窗口标签；位于标注之上、工具条与放大镜之下
  - 性能原则：随鼠标每帧变化的元素一律做成图层，禁止在 `draw(_:)` 中整屏重绘
  - ⚠️ 不要把底图作为 `CanvasView` 的子图层：子图层永远盖在 `draw(_:)` 输出之上
- `MagnifierView`：从冻结图采样，最近邻放大，显示坐标与颜色

### Annotation

- 模型均为值类型，坐标使用**选区坐标系（pt，原点为选区左上角）**

```swift
enum AnnotationKind { case rect, ellipse, arrow, pen, text, mosaic, counter, spotlight, highlight }

struct Annotation: Identifiable, Equatable {
    let id: UUID
    var kind: AnnotationKind
    var frame: CGRect          // 包围盒
    var points: [CGPoint]      // 画笔 / 箭头
    var style: AnnotationStyle // 颜色、粗细、字号、马赛克强度
    var text: String?
    var number: Int?
}

struct AnnotationDocument {
    var selection: CGRect      // 屏幕坐标中的选区
    var items: [Annotation]
}
```

- `UndoStack`：保存 `AnnotationDocument` 快照（值类型，代价低，实现简单）
- `AnnotationRenderer`：唯一的绘制入口，屏幕显示和导出共用同一套代码，
  保证所见即所得
- 马赛克 / 模糊：基于冻结图裁切区域，CoreGraphics 降采样（马赛克每块 1 像素、网格锚定原点）+ vImage 帐篷卷积（模糊），结果按（区域, 模式, 强度）缓存，32MB 字节预算淘汰

### Toolbar

- SwiftUI 视图，用 `NSHostingView` 嵌入覆盖层
- 通过 `@Observable` 的 `EditorState` 与画布共享当前工具、样式
- 位置算法 `ToolbarLayout.position(selection:screen:size:)` 为纯函数，可单测

### Export

- 把冻结图裁成选区（像素坐标 = pt × scale）
- 用 `CGContext` 按 scale 重放 `AnnotationRenderer`
- 输出 PNG：`NSPasteboard` 写入；或保存到文件

### Settings

- SwiftUI `Settings` 场景 + `@AppStorage`
- `KeyboardShortcuts` 管理快捷键
- `SMAppService.mainApp` 管理开机自启

## 3. 关键技术点

- **冻结屏幕的速度**：先显示覆盖层窗口，再异步贴图会闪烁。
  正确顺序是先拿到图，再一次性 `orderFront`。并发截取多屏
- **坐标系**：AppKit 屏幕坐标原点在左下，CGImage 在左上。
  统一在 `CoordinateSpace` 工具里转换，并写单元测试
- **混合 DPI**：每块屏有自己的 `backingScaleFactor`，导出按选区所在屏的 scale
- **文字输入**：文字工具使用临时 `NSTextView` 内联编辑，以支持输入法候选框；
  编辑完成后转为模型
- **Esc 安全退出**：任何状态都能用 Esc 退出，防止覆盖层卡死

## 4. 依赖

- `KeyboardShortcuts`（MIT）：全局快捷键 + 设置录制控件
- 其他全部使用系统框架
