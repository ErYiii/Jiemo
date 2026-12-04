import KeyboardShortcuts
import SwiftUI

/// 屏幕录制权限引导窗口
///
/// 设计参考 macOS 原生授权引导：只保留图标、一句说明和一个主操作。
/// 窗口可见期间每秒轮询授权状态，授权生效后自动切换为完成态；窗口关闭时随 `.task` 自动停止，零后台唤醒。
struct PermissionGuideView: View {

    @State private var isAuthorized = PermissionService.hasScreenCapturePermission()
    @State private var needsRelaunch = PermissionService.needsRelaunchToApply
    @State private var didReset = false
    @AppStorage("permission.didRequestScreenCapture") private var didRequest = false

    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .padding(.bottom, 14)

            Text(titleText)
                .font(.system(size: 15, weight: .semibold))
                .padding(.bottom, 6)

            Text(messageText)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 20)

            primaryButton

            if needsRelaunch {
                Button("重启后仍无效？重置授权") {
                    resetAuthorization()
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
                .padding(.top, 14)
            }

            if !isAuthorized {
                Text(hintText)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)

                troubleshootLinks
                    .padding(.top, 14)

                if showsLocationWarning {
                    Label("截墨不在「应用程序」文件夹，授权可能在下次启动后失效。建议先移过去再授权。", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 14)
                }
            }
        }
        .padding(.horizontal, 32)
        .padding(.top, 28)
        .padding(.bottom, 22)
        .frame(width: 340)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                refreshStatus()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatus()
        }
    }

    // MARK: - 子视图

    @ViewBuilder
    private var primaryButton: some View {
        if needsRelaunch {
            Button(action: PermissionService.relaunchApplication) {
                Text("重启截墨").frame(maxWidth: .infinity)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        } else if isAuthorized {
            Button(action: onDismiss) {
                Text("完成").frame(maxWidth: .infinity)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        } else {
            Button(action: openSettings) {
                Text("打开系统设置").frame(maxWidth: .infinity)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    /// 从 DMG、下载文件夹运行时，授权会绑定到系统随机路径上，下次启动就失效
    private var showsLocationWarning: Bool {
        #if DEBUG
        false
        #else
        !InstallLocationService.isInApplicationsFolder
        #endif
    }

    private var titleText: String {
        if needsRelaunch { return "还差一步：重启截墨" }
        return isAuthorized ? "已获得屏幕录制权限" : "允许截墨录制屏幕"
    }

    private var messageText: String {
        if needsRelaunch { return "权限已经打开，重启截墨后生效。" }
        return isAuthorized ? readyText : "截图需要读取屏幕画面，内容只在本机处理。"
    }

    private var readyText: String {
        if let shortcut = KeyboardShortcuts.Name.captureRegionDisplay {
            return "现在按 \(shortcut) 就能开始截图。"
        }
        return "现在可以从菜单栏图标开始截图。"
    }

    private var hintText: String {
        didReset
            ? "已重置，请在列表中重新开启 Jiemo。"
            : "在列表中开启 Jiemo，按系统提示重新打开即可。"
    }

    /// 兜底操作：开关已开但不生效时重置记录；或手动重启使权限生效
    private var troubleshootLinks: some View {
        HStack(spacing: 14) {
            Button("开了仍无效？重置授权") {
                resetAuthorization()
            }
            Button("重启截墨") {
                PermissionService.relaunchApplication()
            }
        }
        .buttonStyle(.link)
        .font(.system(size: 11))
    }

    // MARK: - 操作

    /// 首次点击触发系统授权请求（同时把 App 登记进系统设置列表）；若系统未自动弹窗则直接打开设置页，确保一点即达
    private func openSettings() {
        if didRequest {
            PermissionService.openScreenRecordingSettings()
        } else {
            didRequest = true
            let granted = PermissionService.requestScreenCapturePermission()
            if !granted {
                PermissionService.openScreenRecordingSettings()
            }
        }
    }

    private func resetAuthorization() {
        didRequest = true
        didReset = true
        PermissionService.resetScreenCapturePermission {
            PermissionService.openScreenRecordingSettings()
            refreshStatus()
        }
    }

    private func refreshStatus() {
        let granted = PermissionService.hasScreenCapturePermission()
        if granted != isAuthorized {
            isAuthorized = granted
        }
        let relaunch = PermissionService.needsRelaunchToApply
        if relaunch != needsRelaunch {
            needsRelaunch = relaunch
        }
    }
}
