# 辅助功能授权失效 & 贴图关不掉

## 问题一：已授权但程序仍报未授权

### 症状

用户在系统设置「辅助功能」里为列表中已存在的条目打开开关，截墨仍在设置页显示「尚未授权」，元素捕获无反应。

### 根因

截图证据：列表中被勾选的条目是 **`Jiemo-1.1`**，而当前运行的是 `/Applications/Jiemo.app`（1.2.0）。

关键在签名。旧版是 ad-hoc 签名：

```
# designated => cdhash H"38b3547914e0844457495a3e157f8de5e9c6b33a"
```

macOS TCC 用 **designated requirement** 识别应用。ad-hoc 签名的 DR 就是 **cdhash**——只由二进制内容决定。每次重新编译链接，cdhash 必变，系统就认为这是**另一个程序**，之前那条授权记录对新二进制完全无效。旧版 1.1.0 用的是 `Jiemo Self-Signed` 证书，所以能跨版本保留授权；但那张证书已不在本机钥匙串（`0 valid identities`）。

### 修复

1. 生成固定自签名证书（CN=Jiemo Self-Signed，EKU=Code Signing），导入登录钥匙串并设为代码签名可信。
2. 用它重签 App，DR 变为：

```
designated => identifier "io.github.r0exper.jiemo" and certificate root = H"ef0d5da4b680150fb47c261a7bd3603bfda651da"
```

绑定到证书而非二进制，**此后重新编译不再丢失授权**。
3. 启动时若元素捕获已开启但未授权，主动发起一次系统登记，让用户能在列表里看到当前这个签名版本。

## 问题二：桌面上的贴图双击 / Esc 关不掉

### 根因

`AppDelegate.restorePinnedSnapshots()` 恢复上次退出前的贴图时，传了空闭包：

```swift
onClose: {},
onCloseAll: {},
```

贴图的双击与 Esc 都走 `onCloseCallback`，于是**什么都不发生**，窗口永久驻留；下次启动又被恢复出来，越积越多。

### 修复

`onClose` 改为 `PinWindowManager.shared.close(id:)`（内部 teardown 会触发 onClosed 清理持久化记录），`onCloseAll` 改为 `closeAll()`。

## 问题三：标注编辑器收不到键盘

`PinAnnotationEditor` 用 `.borderless` 窗口，而 borderless NSWindow 默认 `canBecomeKey == false`，键盘事件根本不进来：Esc 取消、⌘Z、工具快捷键全部失效。改为自定义 `KeyableBorderlessWindow` 重写 `canBecomeKey`。

## 问题四：设置页授权状态不刷新

授权状态在 body 里读取一次，系统层面变更后 UI 不更新。改为 `AccessibilityStatusRow`，用 1 秒轮询 + `didBecomeActiveNotification` 触发刷新。

## 验证

- 编译 0 error，180 个单测全通过
- 重签后系统主动弹出「"jiemo" 想要使用辅助功能来控制这台电脑」，证明新签名已被识别
