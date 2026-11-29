import AppKit
import XCTest
@testable import Jiemo

/// 分发与安装相关回归测试：应用信息、诊断信息隐私、随机路径运行检测、第三方声明打包
@MainActor
final class DistributionTests: XCTestCase {

    func testBundleIdentifierUsesOwnedNamespace() {
        // 发版后再改 Bundle ID 会让所有用户重新授权屏幕录制，这里锁定命名空间
        XCTAssertTrue(AppInfo.bundleIdentifier.hasPrefix("io.github.r0exper.jiemo"))
    }

    func testVersionIsReadFromInfoPlist() {
        XCTAssertFalse(AppInfo.version.isEmpty)
        XCTAssertNotEqual(AppInfo.version, "0.0.0", "应读取到 Info.plist 中的 CFBundleShortVersionString")
        XCTAssertTrue(AppInfo.displayVersion.contains(AppInfo.build))
    }

    func testIssueURLPrefillsEnvironmentWithoutPersonalData() throws {
        let url = AppInfo.newIssueURL
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "github.com")
        XCTAssertTrue(components.path.hasSuffix("/issues/new"))

        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["template"], "bug_report.yml")
        XCTAssertEqual(items["app-version"], AppInfo.displayVersion)
        XCTAssertNotNil(items["macos-version"])
        XCTAssertFalse(url.absoluteString.contains(NSUserName()), "反馈链接不得包含用户名")
    }

    func testDiagnosticsDoNotExposeHomeDirectory() {
        let text = AppInfo.diagnosticsText
        XCTAssertTrue(text.contains(AppInfo.displayVersion))
        XCTAssertFalse(text.contains(NSHomeDirectory()), "诊断信息中的路径应以 ~ 代替家目录")
    }

    func testOrdinaryPathIsNotTranslocated() {
        let url = URL(fileURLWithPath: "/Applications/Jiemo.app")
        XCTAssertFalse(AppTranslocation.isTranslocated(url))
        XCTAssertNil(AppTranslocation.originalURL(for: url))
    }

    func testThirdPartyNoticesAreBundled() {
        // MIT 许可证要求随分发包附带版权声明
        let notices = AppInfo.thirdPartyNotices
        XCTAssertTrue(notices.contains("KeyboardShortcuts"))
        XCTAssertTrue(notices.contains("Permission is hereby granted"))
    }

    func testSigningSummaryIsDetermined() {
        XCTAssertNotEqual(AppInfo.signingSummary, "未知")
    }
}
