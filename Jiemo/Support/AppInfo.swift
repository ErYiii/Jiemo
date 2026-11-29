import AppKit
import Foundation
import Security

/// 应用元信息、外部链接与诊断信息
///
/// 关于页、菜单栏、问题反馈共用这一份数据，避免版本号与链接散落各处。
/// 所有链接都交给浏览器打开，截墨进程本身不发起任何网络请求。
enum AppInfo {

    // MARK: - 版本

    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }

    /// 形如 “1.0.0（12）”
    static var displayVersion: String {
        "\(version)（\(build)）"
    }

    static var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "io.github.r0exper.jiemo"
    }

    // MARK: - 链接

    static let repositoryURL = URL(string: "https://github.com/r0eXpeR/jiemo")!
    static let releasesURL = URL(string: "https://github.com/r0eXpeR/jiemo/releases")!
    static let privacyURL = URL(string: "https://github.com/r0eXpeR/jiemo/blob/main/PRIVACY.md")!
    static let licenseURL = URL(string: "https://github.com/r0eXpeR/jiemo/blob/main/LICENSE")!

    /// 新建问题反馈页：用 GitHub Issue 表单的 URL 预填版本与系统信息
    ///
    /// 只是在浏览器里打开一个预填好的表单，用户看过、确认后才会提交。
    static var newIssueURL: URL {
        var components = URLComponents(url: repositoryURL.appendingPathComponent("issues/new"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "template", value: "bug_report.yml"),
            URLQueryItem(name: "app-version", value: displayVersion),
            URLQueryItem(name: "macos-version", value: macOSVersion),
            URLQueryItem(name: "chip", value: architecture)
        ]
        return components.url ?? repositoryURL
    }

    // MARK: - 运行环境

    static var macOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// 当前进程的实际架构（Intel 机器上跑 Universal 包时为 x86_64）
    static var architecture: String {
        #if arch(arm64)
        return "Apple 芯片（arm64）"
        #else
        return "Intel（x86_64）"
        #endif
    }

    /// 签名类型：用于排查“授权开了但不生效”这类与签名身份相关的问题
    static var signingSummary: String {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return "未知"
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else {
            return "未知"
        }
        guard let certificates = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else {
            return "ad-hoc（无证书）"
        }
        let name = SecCertificateCopySubjectSummary(leaf) as String? ?? "未知证书"
        if name.hasPrefix("Developer ID Application") {
            return "Developer ID"
        }
        if name.hasPrefix("Apple Development") || name.hasPrefix("Mac Developer") {
            return "Apple Development（开发证书）"
        }
        return "自签名证书"
    }

    /// 便于用户一键复制、贴进 Issue 的诊断信息（不含任何截图内容或个人文件路径以外的数据）
    @MainActor
    static var diagnosticsText: String {
        let permission = PermissionService.hasScreenCapturePermission() ? "已授权" : "未授权"
        return """
        截墨 \(displayVersion)
        \(macOSVersion) · \(architecture)
        签名：\(signingSummary)
        安装位置：\(InstallLocationService.locationSummary)
        屏幕录制权限：\(permission)
        Bundle ID：\(bundleIdentifier)
        """
    }

    // MARK: - 第三方声明

    /// 随 App 分发的第三方版权声明全文（MIT 许可证要求随分发包附带）
    static var thirdPartyNotices: String {
        guard let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "未找到第三方声明文件，请访问项目主页查看。"
        }
        return text
    }

    // MARK: - 操作

    @MainActor
    static func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    @MainActor
    static func copyDiagnostics() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(diagnosticsText, forType: .string)
    }
}
