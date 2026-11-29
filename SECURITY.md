# 安全策略

## 支持的版本

只有最新发布的版本会收到安全修复。

## 报告漏洞

**请不要公开提 Issue。** 请通过 GitHub 的
[私密漏洞报告](https://github.com/r0eXpeR/jiemo/security/advisories/new) 提交，内容尽量包括：

- 受影响的版本与 macOS 版本
- 复现步骤或概念验证
- 可能的影响

收到后会尽快确认，修复发布前请勿公开细节。

## 特别关注的问题

截墨处理的是屏幕画面，以下类型的问题优先级最高：

- 「安全遮挡」或马赛克可被还原、导出图片中残留被遮挡的原始像素
- 截图内容被写入到用户未预期的位置
- 发布包的签名、完整性问题

## 校验下载的发布包

每个发布版本都附带 `.sha256` 校验文件：

```bash
shasum -a 256 -c Jiemo-<版本号>.dmg.sha256
```

只从本仓库的 [Releases](https://github.com/r0eXpeR/jiemo/releases) 页面下载截墨。
