import AppKit
import Darwin
import Foundation

/// 安装位置检查：引导用户把截墨移到「应用程序」文件夹，并处理多副本同时运行
///
/// 为什么要做：
/// - 直接在 DMG 里或「下载」文件夹里双击运行时，macOS 会把 App 放到随机只读路径运行（App Translocation），
///   屏幕录制授权、开机自启都绑定在这个临时路径上，下次启动就失效；
/// - DMG 推出后 App 所在卷消失，菜单栏图标会直接“蒸发”；
/// - 新旧两个副本同时运行时，全局快捷键只会注册到其中一个，表现为“快捷键时灵时不灵”。
@MainActor
enum InstallLocationService {

    private static let suppressKey = "install.suppressMoveToApplications"

    // MARK: - 位置判断

    /// 当前 App 实际所在位置（被系统随机路径运行时还原为原始位置）
    static var originalBundleURL: URL {
        AppTranslocation.originalURL(for: Bundle.main.bundleURL) ?? Bundle.main.bundleURL
    }

    static var isTranslocated: Bool {
        AppTranslocation.isTranslocated(Bundle.main.bundleURL)
    }

    static var isInApplicationsFolder: Bool {
        let path = originalBundleURL.resolvingSymlinksInPath().path
        return applicationDirectories.contains { path.hasPrefix($0.path + "/") }
    }

    /// 是否位于只读卷（通常是挂载的 DMG）
    static var isOnReadOnlyVolume: Bool {
        (try? originalBundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
    }

    /// 诊断信息中展示的安装位置（家目录用 ~ 代替，不暴露用户名）
    static var locationSummary: String {
        if isInApplicationsFolder { return "应用程序文件夹" }
        if isOnReadOnlyVolume { return "磁盘映像（DMG）内" }
        let path = originalBundleURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return isTranslocated ? "\(path)（系统随机路径运行）" : path
    }

    private static var applicationDirectories: [URL] {
        FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
            .map { $0.resolvingSymlinksInPath() }
    }

    // MARK: - 移到应用程序文件夹

    /// 不在应用程序文件夹时询问是否移动
    ///
    /// - Returns: `true` 表示已经开始移动并即将从新位置重启，调用方应停止后续初始化
    static func moveToApplicationsIfNeeded() -> Bool {
        #if DEBUG
        // 开发调试时从 DerivedData 运行是正常的，不打扰
        return false
        #else
        guard !isInApplicationsFolder,
              !UserDefaults.standard.bool(forKey: suppressKey) else {
            return false
        }

        let alert = NSAlert()
        alert.messageText = "把截墨移到「应用程序」文件夹？"
        alert.informativeText = isOnReadOnlyVolume
            ? "截墨正在磁盘映像里运行。移到「应用程序」后，屏幕录制授权和开机自启才能长期有效，磁盘映像也会自动推出。"
            : "放在「应用程序」文件夹里，屏幕录制授权和开机自启才能长期有效。"
        alert.addButton(withTitle: "移到应用程序")
        alert.addButton(withTitle: "暂不移动")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "不再询问"

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()

        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: suppressKey)
        }
        guard response == .alertFirstButtonReturn else {
            AppLogger.app.info("用户选择暂不移动到应用程序文件夹")
            return false
        }

        do {
            let destination = try performMove()
            AppLogger.app.info("已复制到应用程序文件夹，准备从新位置重启")
            AppRelauncher.relaunch(
                at: destination,
                detachingVolume: isOnReadOnlyVolume ? volumeURL(of: originalBundleURL) : nil
            )
            return true
        } catch {
            AppLogger.app.error("移动到应用程序文件夹失败：\(error.localizedDescription, privacy: .public)")
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = "没能移动截墨"
            failure.informativeText = "请手动把截墨拖进「应用程序」文件夹后重新打开。\n\n\(error.localizedDescription)"
            failure.addButton(withTitle: "好")
            failure.runModal()
            return false
        }
        #endif
    }

    /// 复制到应用程序文件夹，返回新位置
    private static func performMove() throws -> URL {
        let fileManager = FileManager.default
        let source = Bundle.main.bundleURL
        let bundleName = originalBundleURL.lastPathComponent

        // 优先 /Applications；标准用户没有写权限时退回 ~/Applications
        let systemApplications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let userApplications = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let directory: URL
        if fileManager.isWritableFile(atPath: systemApplications.path) {
            directory = systemApplications
        } else {
            try fileManager.createDirectory(at: userApplications, withIntermediateDirectories: true)
            directory = userApplications
        }
        let destination = directory.appendingPathComponent(bundleName, isDirectory: true)

        // 先完成文件替换，成功后再退出旧版本：替换可能被系统拦截（如「App 管理」权限），
        // 先退出的话失败时用户手里一个能运行的截墨都没有。正在运行的 App 包移到废纸篓不影响其进程。
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.trashItem(at: destination, resultingItemURL: nil)
        }
        try fileManager.copyItem(at: source, to: destination)

        // 旧版本还在运行时退出它，否则新版本启动后两个进程抢快捷键
        terminateOtherInstances()

        // 用户已经在 Gatekeeper 中确认打开过这个 App；复制出来的新副本若仍带隔离标记，
        // 会再次被随机路径运行，授权又绑定到临时路径上（与 LetsMove 等通行做法一致）
        runTool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", destination.path])

        // 原副本在可写位置（如「下载」）时移到废纸篓，避免以后误开旧版本
        if !isOnReadOnlyVolume {
            try? fileManager.trashItem(at: originalBundleURL, resultingItemURL: nil)
        }
        return destination
    }

    private static func volumeURL(of url: URL) -> URL? {
        try? url.resourceValues(forKeys: [.volumeURLKey]).volume
    }

    // MARK: - 多副本运行

    /// 其他正在运行的同 Bundle ID 进程
    static var otherInstances: [NSRunningApplication] {
        let current = NSRunningApplication.current
        return NSRunningApplication.runningApplications(withBundleIdentifier: AppInfo.bundleIdentifier)
            .filter { $0.processIdentifier != current.processIdentifier }
    }

    /// 已有截墨在运行时让用户选择保留哪一个
    ///
    /// - Returns: `true` 表示本进程应当退出
    static func resolveDuplicateInstance() -> Bool {
        guard !otherInstances.isEmpty else { return false }

        let alert = NSAlert()
        alert.messageText = "截墨已经在运行"
        alert.informativeText = "同时运行两个截墨会导致快捷键时灵时不灵。要使用哪一个？"
        alert.addButton(withTitle: "继续使用已运行的")
        alert.addButton(withTitle: "改用这一个")
        NSApp.activate(ignoringOtherApps: true)

        if alert.runModal() == .alertFirstButtonReturn {
            AppLogger.app.info("已有实例在运行，本进程退出")
            return true
        }
        terminateOtherInstances()
        return false
    }

    /// 请求其他实例退出，最多等待 2 秒
    private static func terminateOtherInstances() {
        let others = otherInstances
        guard !others.isEmpty else { return }
        others.forEach { $0.terminate() }

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, others.contains(where: { !$0.isTerminated }) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        others.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }

    @discardableResult
    private static func runTool(_ path: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}

// MARK: - 重启

/// 等当前进程完全退出后再从指定位置启动
///
/// 以前用 `open -n` 立即启动新进程再退出旧进程，两个实例会短暂共存，
/// 新进程启动时会被多实例检查误判。改为由一个独立的 shell 等待旧进程退出后再启动。
@MainActor
enum AppRelauncher {

    static func relaunch(at bundleURL: URL = Bundle.main.bundleURL, detachingVolume volume: URL? = nil) {
        let pid = ProcessInfo.processInfo.processIdentifier
        // 参数通过位置参数传入，不拼接进脚本，路径里的空格与引号都安全
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.1; done
        /usr/bin/open "$2"
        if [ -n "$3" ]; then /usr/bin/hdiutil detach "$3" -quiet || true; fi
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "jiemo-relaunch", String(pid), bundleURL.path, volume?.path ?? ""]
        do {
            try process.run()
            AppLogger.app.info("准备重启：\(bundleURL.path, privacy: .public)")
            NSApp.terminate(nil)
        } catch {
            AppLogger.app.error("重启失败：\(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - App Translocation

/// 查询系统随机路径运行（App Translocation）状态
///
/// Security 框架提供了这两个 C 函数但没有公开头文件，按 LetsMove 等项目的做法动态查找；
/// 找不到时退化为“不认为被随机路径运行”，不影响主流程。
enum AppTranslocation {

    private typealias IsTranslocatedFn = @convention(c) (CFURL, UnsafeMutablePointer<Bool>, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Bool
    private typealias OriginalPathFn = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?

    private nonisolated(unsafe) static let securityHandle: UnsafeMutableRawPointer? =
        dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY)

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle = securityHandle,
              let pointer = dlsym(handle, name) else {
            return nil
        }
        return unsafeBitCast(pointer, to: type)
    }

    static func isTranslocated(_ url: URL) -> Bool {
        guard let function = symbol("SecTranslocateIsTranslocatedURL", as: IsTranslocatedFn.self) else {
            return url.path.contains("/AppTranslocation/")
        }
        var result = false
        _ = function(url as CFURL, &result, nil)
        return result
    }

    static func originalURL(for url: URL) -> URL? {
        guard isTranslocated(url),
              let function = symbol("SecTranslocateCreateOriginalPathForURL", as: OriginalPathFn.self),
              let original = function(url as CFURL, nil) else {
            return nil
        }
        return original.takeRetainedValue() as URL
    }
}
