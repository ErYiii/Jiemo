import AppKit
import CoreGraphics
import Foundation

/// 屏幕录制权限检测、系统设置跳转与授权后一键重启服务
@MainActor
enum PermissionService {

    /// 启动时是否已有权限（在 `applicationDidFinishLaunching` 中首次读取）
    ///
    /// 运行中才授权时，系统设置里开关虽然已开、检测也返回已授权，
    /// 但 ScreenCaptureKit 要等进程重启后才真正放行。
    static let grantedAtLaunch = CGPreflightScreenCaptureAccess()

    /// 检测显示已授权，但系统截屏接口实际拒绝了（未重启或授权记录与签名不匹配）
    private(set) static var captureDeniedDespiteGrant = false

    static func recordCaptureDenied() {
        if hasScreenCapturePermission() {
            captureDeniedDespiteGrant = true
        }
    }

    /// 开关已开，但需要重启截墨才能截图
    static var needsRelaunchToApply: Bool {
        hasScreenCapturePermission() && (!grantedAtLaunch || captureDeniedDespiteGrant)
    }

    /// 检测当前进程是否已获得屏幕录制权限（不会触发系统弹窗）
    static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// 触发系统屏幕录制权限请求（仅首次会弹出系统提示框）
    @discardableResult
    static func requestScreenCapturePermission() -> Bool {
        let granted = CGRequestScreenCaptureAccess()
        AppLogger.capture.info("请求屏幕录制权限结果：\(granted, privacy: .public)")
        return granted
    }

    /// 清除本 App 的屏幕录制授权记录并重新注册（异步后台执行 tccutil，避免阻塞主线程）
    ///
    /// 场景：签名变化（如 ad-hoc 改为证书签名、证书续期）后，TCC 中旧记录
    /// 绑定的代码要求与当前 App 不匹配，系统设置里开关显示已开启但实际无效。
    /// 重置后重新请求，系统会以当前签名重新登记到列表中。
    static func resetScreenCapturePermission(completion: (@MainActor () -> Void)? = nil) {
        guard let bundleID = Bundle.main.bundleIdentifier else {
            completion?()
            return
        }

        Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = ["reset", "ScreenCapture", bundleID]
            do {
                try process.run()
                process.waitUntilExit()
                AppLogger.capture.info("已重置屏幕录制授权记录，退出码：\(process.terminationStatus, privacy: .public)")
            } catch {
                AppLogger.capture.error("重置授权记录失败：\(error.localizedDescription, privacy: .public)")
            }
            await MainActor.run {
                requestScreenCapturePermission()
                completion?()
            }
        }
    }

    /// 直接打开「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」页面
    static func openScreenRecordingSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture"
        ]
        for urlString in candidates {
            if let url = URL(string: urlString), NSWorkspace.shared.open(url) {
                AppLogger.capture.info("已打开系统设置屏幕录制权限页")
                return
            }
        }
    }

    /// 直接打开「系统设置 → 隐私与安全性 → 辅助功能」页面
    static func openAccessibilitySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
        ]
        for urlString in candidates {
            if let url = URL(string: urlString), NSWorkspace.shared.open(url) {
                AppLogger.capture.info("已打开系统设置辅助功能权限页")
                return
            }
        }
    }

    /// 授权后重启当前应用，使 macOS TCC 权限立即生效
    static func relaunchApplication() {
        AppRelauncher.relaunch()
    }
}
