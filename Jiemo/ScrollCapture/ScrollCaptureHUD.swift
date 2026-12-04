import AppKit
import SwiftUI

/// 长截图提示条的状态
@MainActor
@Observable
final class ScrollCaptureHUDModel {

    enum Status: Equatable {
        /// 采集启动中
        case preparing
        /// 已就绪，等待用户滚动
        case waitingForScroll
        /// 正在拼接
        case stitching
        /// 滚得太快，两帧之间没有重叠
        case tooFast
        /// 还在往下滚，但已经没有新内容
        case reachedBottom
        /// 已达长度上限
        case limitReached
        /// 自动滚动需要辅助功能权限
        case needsAccessibility
        /// 自动滚动已就绪，等待用户把指针移入选区（如点击播放按钮后）
        case waitingForPointer
        /// 自动滚动中指针移出了选区，已暂停
        case pointerOutside
        /// 自动滚动推不动这个页面
        case autoScrollIneffective
        /// 正在生成成品
        case finishing
    }

    var status: Status = .preparing
    /// 已拼接的高度（像素）
    var pixelHeight: Int = 0
    /// 是否正在自动滚动
    var isAutoScrolling = false
    /// 已识别为横向长截图
    var isHorizontal = false

    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?
    var onToggleAutoScroll: (() -> Void)?
    var onRequestAccessibility: (() -> Void)?

    var isWarning: Bool { status == .tooFast }

    var title: String {
        switch status {
        case .preparing: return "正在准备长截图"
        case .waitingForScroll: return "滚动页面开始拼接"
        case .stitching: return isHorizontal
            ? "横向已拼接 \(pixelHeight.formatted()) px"
            : "已拼接 \(pixelHeight.formatted()) px"
        case .tooFast: return "滚动太快了"
        case .reachedBottom: return isHorizontal ? "似乎已经到头" : "似乎已经到底"
        case .limitReached: return "已达长度上限"
        case .needsAccessibility: return "自动滚动需要辅助功能权限"
        case .waitingForPointer: return "移入选区开始自动滚动"
        case .pointerOutside: return "自动滚动已暂停"
        case .autoScrollIneffective: return "这里无法自动滚动"
        case .finishing: return "正在生成长图"
        }
    }

    var subtitle: String {
        switch status {
        case .preparing: return "马上就好"
        case .waitingForScroll: return "向下或向右滚动，空格自动滚动"
        case .stitching: return isAutoScrolling ? "自动滚动中 · 空格暂停" : "⏎ 完成 · 空格自动滚动"
        case .tooFast: return "往回滚一点就能接上"
        case .reachedBottom: return "按 ⏎ 完成"
        case .limitReached: return "\(pixelHeight.formatted()) px · 按 ⏎ 完成"
        case .needsAccessibility: return "点「授权」，允许后再按空格"
        case .waitingForPointer: return "把指针放到要滚动的区域"
        case .pointerOutside: return "把指针移回选区即可继续"
        case .autoScrollIneffective: return "页面没有响应，请手动滚动"
        case .finishing: return "\(pixelHeight.formatted()) px"
        }
    }

    var symbolName: String {
        switch status {
        case .preparing, .finishing: return "hourglass"
        case .waitingForScroll: return "arrow.down"
        case .stitching: return isHorizontal ? "arrow.left.and.right.square" : "rectangle.expand.vertical"
        case .tooFast: return "exclamationmark.triangle.fill"
        case .reachedBottom: return "checkmark.circle.fill"
        case .limitReached: return "ruler"
        case .needsAccessibility: return "hand.raised.fill"
        case .waitingForPointer, .pointerOutside: return "cursorarrow.motionlines"
        case .autoScrollIneffective: return "hand.point.up.left"
        }
    }
}

// MARK: - 视图

struct ScrollCaptureHUDView: View {

    @Bindable var model: ScrollCaptureHUDModel

    var body: some View {
        HStack(spacing: 10) {
            statusIcon
                .frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 1) {
                Text(model.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: false))
                    .animation(.easeOut(duration: 0.12), value: model.pixelHeight)
                Text(model.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 192, alignment: .leading)
            .lineLimit(1)

            // 固定宽度：「授权」与播放按钮切换时面板尺寸不变（面板大小在创建时确定）
            autoScrollButton
                .frame(width: 48)

            Button {
                model.onCancel?()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(PressableButtonStyle(pressedScale: 0.9))
            .help("取消（Esc）")
            .disabled(model.status == .finishing)

            Button {
                model.onFinish?()
            } label: {
                HStack(spacing: 4) {
                    Text("完成")
                    Image(systemName: "return")
                        .font(.system(size: 10, weight: .bold))
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(Color.accentColor, in: Capsule())
            }
            .buttonStyle(PressableButtonStyle(pressedScale: 0.94))
            .help("完成长截图（⏎）")
            .disabled(model.status == .preparing || model.status == .finishing)
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .modifier(HUDSurface())
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: model.status)
    }

    /// 自动滚动开关；缺少权限时变成「授权」
    @ViewBuilder
    private var autoScrollButton: some View {
        if model.status == .needsAccessibility {
            Button {
                model.onRequestAccessibility?()
            } label: {
                Text("授权")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
            }
            .buttonStyle(PressableButtonStyle(pressedScale: 0.94))
            .help("打开辅助功能授权")
        } else {
            Button {
                model.onToggleAutoScroll?()
            } label: {
                Image(systemName: model.isAutoScrolling ? "pause.fill" : "play.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(model.isAutoScrolling ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 26)
                    .background(
                        model.isAutoScrolling
                            ? Color.accentColor.opacity(0.16)
                            : Color.primary.opacity(0.08),
                        in: Circle()
                    )
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(PressableButtonStyle(pressedScale: 0.9))
            .help(model.isAutoScrolling ? "暂停自动滚动（空格）" : "自动滚动（空格）")
            .disabled(model.status == .preparing || model.status == .finishing || model.status == .limitReached)
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        if model.status == .preparing || model.status == .finishing {
            ProgressView()
                .controlSize(.small)
        } else {
            Image(systemName: model.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(iconColor)
                .symbolEffect(.bounce, value: model.status)
                .contentTransition(.symbolEffect(.replace))
        }
    }

    private var iconColor: Color {
        switch model.status {
        case .tooFast, .needsAccessibility, .pointerOutside, .autoScrollIneffective: return .orange
        case .reachedBottom: return .green
        default: return .accentColor
        }
    }
}

/// 提示条底板：macOS 26 用 Liquid Glass，更早的系统用磨砂材质加细描边
///
/// `glassEffect` 只在 macOS 26 SDK 中提供；用旧版 SDK（CommandLineTools / 早期 Xcode）
/// 编译时编译器版本低于 6.2，走磨砂分支，保证同一份源码在两种工具链下都能构建。
private struct HUDSurface: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: .capsule)
        } else {
            frosted(content)
        }
        #else
        frosted(content)
        #endif
    }

    @ViewBuilder
    private func frosted(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.3), .primary.opacity(0.12)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.8
                    )
            }
            .shadow(color: .black.opacity(0.22), radius: 12, x: 0, y: 4)
    }
}

// MARK: - 面板

/// 长截图提示条面板：不激活截墨、不抢目标 App 的前台，但能成为 key 接收 ⏎ / Esc
@MainActor
final class ScrollCaptureHUDPanel: NSPanel {

    /// 面板四周为投影预留的透明边距
    static let shadowInset: CGFloat = 18

    var onReturn: (() -> Void)?
    var onEscape: (() -> Void)?
    var onSpace: (() -> Void)?

    init(model: ScrollCaptureHUDModel) {
        let hosting = NSHostingView(rootView: ScrollCaptureHUDView(model: model).padding(Self.shadowInset))
        let size = hosting.fittingSize
        super.init(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        isMovableByWindowBackground = true
        hosting.frame = CGRect(origin: .zero, size: size)
        contentView = hosting
        alphaValue = 0
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: // Return / 小键盘 Enter
            onReturn?()
        case 53: // Esc
            onEscape?()
        case 49: // 空格：自动滚动开关（按住连发不处理）
            if !event.isARepeat { onSpace?() }
        default:
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}
