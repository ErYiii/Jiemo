# 参与贡献

欢迎提交 Issue 与 Pull Request。较大的改动（新工具、交互变化、新依赖）请先开 Issue 讨论，避免白做。

代码结构与关键实现见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)，各功能的进度与拆分见 [docs/PROGRESS.md](docs/PROGRESS.md)。

## 开发环境

Windows 版使用 C# 和 .NET Framework 4.8 的 Windows Forms，构建方法见 [README](README.md#windows-版)。在 Windows 上运行 `dotnet test windows/Jiemo.Tests -c Release` 可检查选区几何、标注编辑、打码和图像导出。

### macOS

需要 Xcode 16+ 与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。`project.yml` 是唯一的工程来源，`.xcodeproj` 不入库。

```bash
brew install xcodegen
xcodegen generate
xcodebuild -scheme Jiemo -configuration Debug build
xcodebuild -scheme Jiemo test
```

Debug 版使用独立的 Bundle ID（`io.github.r0exper.jiemo.debug`），和正式版的授权、偏好互不干扰。

`scripts/stress-test.sh` 会用真实截屏跑连续截图、拖动打码等压测并输出耗时与内存，改动截屏、渲染、导出链路时建议跑一遍（终端需要屏幕录制权限）。

改动长截图（`Jiemo/ScrollCapture/`）时，跑一遍真实采集的端到端验证，四个场景都应输出 ✅：

```bash
scripts/stress-test.sh scroll        # 条码长页面自动滚动，逐行验证拼接连续
scripts/stress-test.sh scroll fast   # 快速滑动与丢失对齐后的恢复
scripts/stress-test.sh scrollui      # 边框、预览列、提示条与完成流程，截屏供目视检查
scripts/stress-test.sh scrollflow    # 覆盖层 ⌘L → 拼接 → 完成 → 导出与预览卡片
scripts/stress-test.sh scroll auto   # 自动滚动到底并自动完成（终端需要辅助功能权限，没有时跳过）
# 排查自动滚动：JIEMO_AUTOSCROLL_DEBUG=1 scripts/stress-test.sh scroll auto 打印发送、进度、增益与页面收到的事件
scripts/stress-test.sh scrollbadge   # 长截图模式提示
scripts/stress-test.sh pinlong       # 超长图贴图滚动查看
scripts/stress-test.sh scroll up     # 从页面中段开始，往上滚过起点：顶部补内容
scripts/stress-test.sh scroll horizontal     # 横向长截图（方向识别 + 转置拼接）
scripts/stress-test.sh scrollflow horizontal # 横向完整流程，截屏检查横向预览带
scripts/stress-test.sh longedit      # 长图标注窗口：画矩形、回车导出并校验位置与像素
# 真实采集场景请逐个运行：连在一条命令里跑，前一个场景偶尔会干扰下一个
```

## 开发流程

较大的功能（例如路线图上的条目）按下面的顺序推进，每一步都留下可追溯的记录：

1. **研究**：读相关代码，弄清接入点和现有约定，不写代码
2. **设计**：在 `docs/` 写设计文档（交互、模块结构、算法、验证方法、已知限制），复杂功能先开 Issue 讨论。参考 [docs/SCROLL_CAPTURE.md](docs/SCROLL_CAPTURE.md)
3. **拆分**：在 [docs/PROGRESS.md](docs/PROGRESS.md) 把功能拆成 P0 / P1 / P2 的勾选清单，P0 是能独立发布的最小完整体验
4. **实现**：先写可单测的纯逻辑和测试，再接界面；每接一层就编译一次，保持零告警
5. **验证**：单元测试 → 真实链路端到端（压测脚本）→ 截屏目视检查界面 → 文档中的手动验收清单
6. **收尾**：在 PROGRESS.md 打勾并追加一条变更记录（做了什么、怎么验证的、留下了什么）；在 CHANGELOG.md「未发布」写面向用户的说明；同步 README 与 ARCHITECTURE.md

## 编码约定

- Swift 6 严格并发，提交前保证零告警
- 注释、文档、提交信息使用中文，标识符使用英文
- 标注模型是值类型，渲染与模型分离；模型内坐标一律为选区内的点（pt），只在导出时乘以屏幕倍率
- 模型、几何、状态机的改动必须附带单元测试
- 覆盖层上不做同步重活：截图在按快捷键时完成，打码结果要缓存
- 覆盖层调试务必保留 `Esc` 退出路径，避免全屏窗口卡住桌面

## 性能要求

- 快捷键到覆盖层可见不超过 150 ms
- 拖动选区、绘制标注保持 60 fps（ProMotion 屏 120 fps）
- 回车到写入剪贴板不超过 100 ms
- 空闲内存不超过 40 MB

## 不接受的改动

- 网络请求、统计、崩溃上报等任何数据收集
- 独立的标注编辑窗口（原地标注是截墨的基本设计）
- 未在 PR 中说明理由的第三方依赖；新增依赖须在 `THIRD_PARTY_NOTICES.md` 附上许可证

功能新增或体验变化时，请同步更新 `README.md`、`CHANGELOG.md` 的「未发布」与 `docs/PROGRESS.md`。

## 许可

提交贡献即表示你同意以 [MIT 许可证](LICENSE) 发布你的代码。
