# 快速验证：剪贴板文字贴图

**功能**：002-clipboard-text-pin

## 前置条件

- macOS 14 或更高版本
- 已安装 1.2.0 之后包含本功能的 Jiemo 构建
- 「贴图上次截图」快捷键已设置为自己习惯的键（默认为 ⌃⇧V，用户本机为 F3）

## 构建与测试（本机 CommandLineTools 路径）

```bash
cd Jiemo
swift build --disable-sandbox
swift build --disable-sandbox --product JiemoTestsRunner
cp .build/debug/JiemoTestsRunner /tmp/Jiemo.app/Contents/MacOS/Jiemo
codesign --force --sign - --timestamp=none /tmp/Jiemo.app
/tmp/Jiemo.app/Contents/MacOS/Jiemo
```

预期：单元测试全部通过，无新增失败。

有 Xcode 的机器可用标准命令：

```bash
xcodegen generate
xcodebuild -scheme Jiemo test
```

## 手动验收清单

### 场景 1：短文本

1. 在任意应用中复制一个短词，如 `hello`
2. 按「贴图上次截图」快捷键（默认 ⌃⇧V / 本机 F3）
3. **预期**：屏幕中央出现一张白底黑字图片，内容为 `hello`，四周留白均匀，宽度贴合文字
4. 拖动、缩放、右键标注、保存这张图
5. **预期**：行为与普通贴图完全一致

### 场景 2：多行中文长文本

1. 复制一段含换行、超过 600px 宽的中文文本
2. 按该快捷键
3. **预期**：文字自动换行，全部内容可见，无截断、无重叠、无乱码
4. **预期**：图片高度随行数增长，不超过屏幕高度

### 场景 3：剪贴板保持不变

1. 复制文字 `snipaste-test`
2. 按该快捷键贴出文字图
3. 在任意输入框按 ⌘V
4. **预期**：粘贴出的仍是 `snipaste-test`，剪贴板未被图片覆盖

### 场景 4：无文字时回归原行为

1. 先截图一次（任意区域）
2. 复制一张图片到剪贴板，或清空剪贴板文字
3. 按该快捷键
4. **预期**：贴出的是刚才那张截图，不是文字图

### 场景 5：空白文本

1. 复制一段只有空格和换行的文本
2. 按该快捷键
3. **预期**：不生成空白图，回退到「贴图上次截图」行为

### 场景 6：超长文本

1. 复制数万字的文本
2. 按该快捷键
3. **预期**：出现明确的「文本过长」提示，不生成超大图，App 不卡顿、不崩溃

### 场景 7：连续多次

1. 复制一段文字，连续按该快捷键 3 次
2. **预期**：屏幕上出现 3 张独立文字图，互不覆盖，App 正常
