import AppKit
import SwiftUI

/// 提示胶囊语义色调
enum HUDToastTone: Sendable {
    case success
    case info
    case warning
    case error

    var color: Color {
        switch self {
        case .success: return .green
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    static func inferred(from icon: String) -> HUDToastTone {
        if icon.contains("triangle") || icon.contains("xmark") {
            return .warning
        }
        if icon.contains("info") {
            return .info
        }
        return .success
    }
}

/// 轻量非侵入式完成反馈 HUD 浮窗（复制或保存成功后平滑淡入淡出）
@MainActor
final class HUDToastPresenter {

    static let shared = HUDToastPresenter()

    private var activeWindow: NSPanel?
    private var exitingWindows: [NSPanel] = []
    private var dismissWorkItem: DispatchWorkItem?

    /// 是否有提示正在屏幕上（含正在淡出的窗口）
    var isVisible: Bool { activeWindow != nil || !exitingWindows.isEmpty }

    /// 立即撤下提示（再次截图前调用，避免提示胶囊被截进新截图）
    func dismissImmediately() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        activeWindow?.orderOut(nil)
        activeWindow = nil
        for panel in exitingWindows {
            panel.orderOut(nil)
        }
        exitingWindows.removeAll()
    }

    /// - Parameters:
    ///   - duration: 停留时长；默认 1.35 秒适合“已复制”等短反馈，需要阅读的提示可适当延长
    ///   - tone: 图标语义颜色；传 nil 时按图标名称自动推断
    func show(
        icon: String,
        title: String,
        subtitle: String? = nil,
        duration: TimeInterval = 1.35,
        tone: HUDToastTone? = nil
    ) {
        dismissImmediately()

        let resolvedTone = tone ?? HUDToastTone.inferred(from: icon)
        let view = HUDToastView(icon: icon, title: title, subtitle: subtitle, tone: resolvedTone)
        let hosting = NSHostingView(rootView: view)
        hosting.layoutSubtreeIfNeeded()
        let contentSize = hosting.fittingSize

        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        let screenFrame = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = CGPoint(
            x: (screenFrame.midX - contentSize.width * 0.5).rounded(),
            y: (screenFrame.minY + 72).rounded()
        )

        let panel = NSPanel(
            contentRect: CGRect(origin: origin, size: contentSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.contentView = hosting
        panel.alphaValue = 0

        panel.orderFrontRegardless()
        activeWindow = panel

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1.0
        }

        let work = DispatchWorkItem { [weak self, weak panel] in
            guard let self, let panel else { return }
            if self.activeWindow === panel {
                self.activeWindow = nil
            }
            self.exitingWindows.append(panel)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                panel.animator().alphaValue = 0.0
            } completionHandler: {
                Task { @MainActor in
                    panel.orderOut(nil)
                    self.exitingWindows.removeAll { $0 === panel }
                }
            }
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}

private struct HUDToastView: View {
    let icon: String
    let title: String
    let subtitle: String?
    let tone: HUDToastTone

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tone.color)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: .capsule)
        .overlay {
            Capsule()
                .strokeBorder(.primary.opacity(0.14), lineWidth: 0.75)
        }
        .shadow(color: .black.opacity(0.22), radius: 14, x: 0, y: 5)
        .padding(12)
    }
}
