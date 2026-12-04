import AppKit
import CoreGraphics

/// 多屏覆盖层会话控制器
///
/// 职责：
/// 1. 在所有冻结快照全部就绪后，一次性为每块显示器创建 `OverlayWindow` + `CanvasView` 并批量前置，消除闪烁。
/// 2. 协调多显示器焦点切换，以及选区激活后静默隐藏其余屏幕的悬停视觉。
/// 3. 会话结束时彻底卸载全部窗口与大尺寸图像，保证连续截图 50 次内存零累积。
@MainActor
final class OverlayController {

    struct SessionEntry {
        let displayID: CGDirectDisplayID
        let window: OverlayWindow
        let backdrop: OverlayBackdropView
        let canvas: CanvasView
    }

    private var entries: [SessionEntry] = []
    /// 截图前处于前台的 App：输入文字时截墨会激活自己（中文输入法需要），关闭后要把焦点还回去，
    /// 否则用户回车复制后直接 ⌘V，按键会落到“没有窗口的截墨”上，粘贴没反应
    private var previousFrontmostApp: NSRunningApplication?

    /// 当前是否处于截图覆盖层会话中
    var isActive: Bool { !entries.isEmpty }

    /// 展示多屏冻结覆盖层
    ///
    /// - Parameters:
    ///   - snapshots: 所有显示器的冻结截图快照
    ///   - preferences: 全局偏好存储
    ///   - preselectedRegion: 可选预设选区（用于“重截上次区域”直接定位并弹出工具条）
    ///   - initialDocument: 可选初始标注文档（用于“二次标注上次截图”恢复完整选区、标注与外观）
    ///   - initialDocumentDisplayID: 初始标注文档所属显示器 ID
    ///   - forceAnnotateInPlace: 是否强制进入原地标注模式（忽略极速复制自动关闭）
    ///   - onConfirm: 确认导出回调（附带对应显示器快照与标注文档）
    ///   - onSave: 显式保存文件回调
    ///   - onPin: 桌面贴图置顶回调
    ///   - launchesScrollCapture: 由长截图快捷键发起，框选松手直接进入长截图
    ///   - onLongCapture: 长截图回调；为 nil 时不提供长截图入口。调用时覆盖层**不会**自动关闭，
    ///     由长截图会话在拿到实时画面后调用 `dismissAll(fadeDuration:)` 淡出
    ///   - onCancel: 取消会话回调
    func present(
        snapshots: [CaptureSnapshot],
        preferences: PreferencesStore,
        preselectedRegion: LastCaptureRegion? = nil,
        initialDocument: AnnotationDocument? = nil,
        initialDocumentDisplayID: CGDirectDisplayID? = nil,
        forceAnnotateInPlace: Bool = false,
        onConfirm: @escaping (CaptureSnapshot, AnnotationDocument) -> Void,
        onCopy: ((CaptureSnapshot, AnnotationDocument) -> Void)? = nil,
        onSave: @escaping (CaptureSnapshot, AnnotationDocument) -> Void,
        onSaveAs: ((CaptureSnapshot, AnnotationDocument) -> Void)? = nil,
        onPin: @escaping (CaptureSnapshot, AnnotationDocument) -> Void,
        launchesScrollCapture: Bool = false,
        onLongCapture: ((CaptureSnapshot, AnnotationDocument) -> Void)? = nil,
        onCancel: @escaping () -> Void
    ) {
        dismissAll()

        let front = NSWorkspace.shared.frontmostApplication
        previousFrontmostApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front

        let mouseGlobalAppKit = NSEvent.mouseLocation
        var newEntries: [SessionEntry] = []
        var keyEntry: SessionEntry?

        for snapshot in snapshots {
            let initialSelection: CGRect?
            let matchedDoc: AnnotationDocument?
            if let doc = initialDocument,
               (initialDocumentDisplayID == nil || initialDocumentDisplayID == snapshot.id) {
                matchedDoc = doc
                initialSelection = doc.selection
            } else if let preset = preselectedRegion, preset.displayID == snapshot.id {
                matchedDoc = nil
                initialSelection = preset.rect
            } else {
                matchedDoc = nil
                initialSelection = nil
            }

            let window = OverlayWindow(screenFrame: snapshot.screenFrameAppKit)
            let canvas = CanvasView(
                snapshot: snapshot,
                preferences: preferences,
                initialSelection: initialSelection,
                initialDocument: matchedDoc,
                forceAnnotateInPlace: forceAnnotateInPlace || matchedDoc != nil || initialSelection != nil,
                launchesScrollCapture: launchesScrollCapture
            )

            // 分层组装：底座（底图 + 遮罩 + macOS 外观实时预览 + 悬停描边）在下，交互画布在上
            let backdrop = OverlayBackdropView(snapshot: snapshot)
            let root = NSView(frame: backdrop.frame)
            root.wantsLayer = true
            root.addSubview(backdrop)
            root.addSubview(canvas)
            canvas.backdrop = backdrop
            window.contentView = root
            window.onEscapeFallback = { [weak canvas] in
                canvas?.handleEscapeAction()
            }

            let displayID = snapshot.id
            canvas.onPointerEnteredScreen = { [weak self, weak window, weak canvas] in
                guard let self, let window else { return }
                // 若其他屏尚未确定选区，鼠标移至新屏时立即切换键盘焦点
                let hasAnySelection = self.entries.contains { $0.canvas.stateMachine.selection != nil }
                if !hasAnySelection {
                    window.makeKey()
                    window.makeFirstResponder(canvas)
                }
            }

            canvas.onSelectionActivated = { [weak self, weak window, weak canvas] in
                guard let self else { return }
                // 跨屏新建选区时立即切换当前屏为 keyWindow，确保回车/⌘C/方向键/数字工具键生效
                window?.makeKey()
                if let canvas {
                    window?.makeFirstResponder(canvas)
                }
                for entry in self.entries where entry.displayID != displayID {
                    entry.canvas.deactivateIdleVisuals()
                }
            }

            canvas.onConfirmExport = { [weak self] document in
                self?.dismissAll()
                onConfirm(snapshot, document)
            }

            if let onCopy {
                canvas.onCopyExport = { [weak self] document in
                    self?.dismissAll()
                    onCopy(snapshot, document)
                }
            }

            canvas.onSaveExport = { [weak self] document in
                self?.dismissAll()
                onSave(snapshot, document)
            }

            if let onSaveAs {
                canvas.onSaveAsExport = { [weak self] document in
                    self?.dismissAll()
                    onSaveAs(snapshot, document)
                }
            }

            canvas.onPinExport = { [weak self] document in
                self?.dismissAll()
                onPin(snapshot, document)
            }

            if let onLongCapture {
                canvas.onLongCaptureExport = { [weak self] document in
                    guard let self else { return }
                    // 其它屏的覆盖层立即撤掉，本屏保留到长截图拿到实时画面
                    self.dismissEntries { $0.displayID != displayID }
                    onLongCapture(snapshot, document)
                }
            }

            canvas.onCancelAll = { [weak self] in
                self?.dismissAll()
                onCancel()
            }

            let entry = SessionEntry(displayID: displayID, window: window, backdrop: backdrop, canvas: canvas)
            newEntries.append(entry)

            if initialSelection != nil {
                keyEntry = entry
            } else if keyEntry == nil && snapshot.screenFrameAppKit.contains(mouseGlobalAppKit) {
                keyEntry = entry
            }
        }

        entries = newEntries

        // 批量无闪烁前置显示：空闲态不压暗，冻结画面与真实桌面像素一致，上屏瞬间“无感”
        for entry in entries {
            entry.canvas.invalidateCanvas()
            entry.window.orderFrontRegardless()
        }

        // 将鼠标所在屏（或预设选区所在屏）设为 key window 并立即初始化首帧悬停与对齐线
        // 不在首帧强制预热 SwiftUI 工具条，真正按需懒加载，保证按下快捷键后首下拖动 0 卡顿
        if let primary = keyEntry ?? entries.first {
            primary.window.makeKeyAndOrderFront(nil)
            primary.window.makeFirstResponder(primary.canvas)
            primary.canvas.syncInitialPointer(globalAppKitLocation: mouseGlobalAppKit)
        }

        AppLogger.overlay.info("覆盖层已展示，共 \(self.entries.count) 块屏幕")
    }

    /// 彻底关闭所有覆盖层窗口并立即释放冻结图与滤镜缓存
    ///
    /// - Parameter fadeDuration: 大于 0 时先淡出再关闭（长截图「冻结画面溶解成实时桌面」）。
    ///   淡出期间会话已视为结束（`isActive == false`），窗口不再接收鼠标。
    func dismissAll(fadeDuration: TimeInterval = 0) {
        guard !entries.isEmpty else { return }
        let current = entries
        entries.removeAll(keepingCapacity: false)

        if fadeDuration > 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            for entry in current {
                entry.window.onEscapeFallback = nil
                entry.window.ignoresMouseEvents = true
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = fadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for entry in current {
                    entry.window.animator().alphaValue = 0
                }
            } completionHandler: {
                MainActor.assumeIsolated {
                    for entry in current {
                        Self.release(entry)
                    }
                }
            }
        } else {
            for entry in current {
                Self.release(entry)
            }
        }

        NSCursor.arrow.set()
        restoreFocusIfNeeded()
        AppLogger.overlay.debug("覆盖层已关闭并释放所有图像缓存")
    }

    /// 只关闭满足条件的屏幕（长截图时先撤掉其它屏，本屏留到实时画面就绪）
    private func dismissEntries(where predicate: (SessionEntry) -> Bool) {
        let (removed, kept) = entries.reduce(into: ([SessionEntry](), [SessionEntry]())) { result, entry in
            if predicate(entry) { result.0.append(entry) } else { result.1.append(entry) }
        }
        guard !removed.isEmpty else { return }
        entries = kept
        for entry in removed {
            Self.release(entry)
        }
    }

    private static func release(_ entry: SessionEntry) {
        entry.window.onEscapeFallback = nil
        entry.canvas.teardown()
        entry.window.contentView = nil
        entry.window.orderOut(nil)
        entry.window.close()
    }

    /// 若截图过程中截墨被激活（文字输入），关闭后把前台还给原来的 App
    ///
    /// 设置窗口、权限引导等截墨自己的普通窗口在前台时不抢回焦点。
    private func restoreFocusIfNeeded() {
        let previous = previousFrontmostApp
        previousFrontmostApp = nil
        guard NSApp.isActive, let previous, !previous.isTerminated else { return }
        let hasOwnVisibleWindow = NSApp.windows.contains { window in
            window.isVisible && !(window is NSPanel) && window.styleMask.contains(.titled)
        }
        guard !hasOwnVisibleWindow else { return }
        previous.activate(options: [])
    }
}
