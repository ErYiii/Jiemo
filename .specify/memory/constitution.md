<!--
Sync Impact Report
Version change: 1.0.0 → 1.0.0 (initial ratification)
Modified principles: N/A (first version)
Added sections: Core Principles (5), Additional Constraints, Development Workflow, Governance
Removed sections: N/A
Follow-up TODOs: NONE
-->

# 截墨 Jiemo Constitution

## Core Principles

### I. 不离开原地
截图、标注、确认必须在同一个覆盖层内完成。新增功能不得把主流程赶进独立编辑窗口；确有必要的窗口（长图标注、设置）必须保持入口从原流程直达，且导出复用同一条链路。

**理由**：原地完成是截墨区别于 Shottr 的根基，任何新增能力都不能以破坏主链路手感为代价。

### II. 零等待与键盘优先
所有高频动作必须有单键或组合键入口；导出确认必须在确认瞬间完成剪贴板登记，重活放后台。新增设置项的默认值必须让首次用户无需配置即可用。

**理由**：截图是高频短动作，多一次点击或一次等待会直接被用户感知。

### III. 本地隐私（不可协商）
任何功能不得发起网络请求、不得上传截图、不得收集使用数据。OCR 等新能力只能使用系统本地框架；不得引入带遥测的第三方 SDK。

**理由**：README 与 PRIVACY.md 对用户做了明确承诺，破坏承诺等于破坏产品信任。

### IV. 单一渲染链
屏幕显示与导出必须共用同一套标注渲染代码；新增标注类型、导出格式、美化效果都必须同时接入屏幕预览与导出，禁止只在其中一侧实现。

**理由**：历史 bug 多来自屏幕与导出不一致（色彩、边缘、标注位置），统一链路是防回归的根本手段。

### V. 测试先行于发布
新增可纯逻辑判断的行为（状态机、坐标、编解码、模型转换）必须先写单元测试再实现；涉及 UI 手感的项目必须有可复现的手动验收清单。测试脚本与端到端脚本必须随功能一起交付。

**理由**：仓库已有 151 个单元测试与多个端到端脚本，新增功能不得降低此基线。

## Additional Constraints

- 语言与框架：macOS 侧使用 Swift 6（严格并发）、AppKit + SwiftUI、ScreenCaptureKit；Windows 侧 C# / .NET Framework 4.8 由社区维护，改动需评估是否同步。
- 最小系统版本：macOS 14+；不得引入需要更高系统版本才能编译的 API 而不做可用性判断。
- 依赖：只允许系统框架与仓库现有依赖（KeyboardShortcuts）；新增外部依赖需先在 plan.md 中论证。
- 权限：屏幕录制、辅助功能权限必须按需申请并给出引导；不得在启动时索取非必要权限。
- 数据：截图历史、贴图持久化等本地存储只写入用户默认目录或应用沙盒，不写系统目录；必须提供清理入口。

## Development Workflow

- 每个功能批次先产出 `specs/NNN-*/spec.md`、`plan.md`、`tasks.md`，再动业务代码。
- 任务逐条勾选，禁止批量勾选未实现项。
- 每批次结束运行 `xcodebuild -scheme Jiemo test`，并在 tasks.md 记录结果。
- 提交信息遵循 `feat:` / `fix:` / `docs:` / `test:` 前缀；不跳过 hook。
- 发布前在 CHANGELOG.md 的「未发布」段落写面向用户的说明。

## Governance

- 本宪法优先于任何局部实现习惯；与实现冲突时先改实现，改宪法需走修订流程。
- 修订需说明变更原因、影响范围与迁移方案，并递增版本号（MAJOR 破坏性原则、MINOR 新增原则、PATCH 澄清）。
- 每个 PR 必须对照本宪法检查；违反原则的实现必须在合并前修正或给出书面例外。
- 运行时开发指南见 `.specify/memory/constitution.md` 本身与 `docs/ARCHITECTURE.md`。

**Version**: 1.0.0 | **Ratified**: 2026-12-04 | **Last Amended**: 2026-12-04
