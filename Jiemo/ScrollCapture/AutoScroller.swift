import AppKit
import ApplicationServices
import QuartzCore

/// 自动滚动的速度与结束判定（纯逻辑，可单测）
///
/// - 基准速度跟随视口高度：视口越高，每秒滚得越多，拼接节奏一致
/// - 闭环控制：系统会给合成滚轮事件加速（实测 60Hz 小步长时约放大 7 倍，随设备与设置变化），
///   所以发送量 = 目标速度 × 增益，增益按「实际拼进来的内容速度」持续校准
/// - 对不上（滚得太快、页面在懒加载）时减速一半、停顿一下，并往回退一小段让画面重新接上，
///   之后有新内容再逐步恢复；连续几次都接不上就不再回退，交给会话提示用户
/// - 持续一段时间没有新内容，判定为到底
struct AutoScrollPolicy: Equatable, Sendable {

    /// 每秒滚动约这么多个视口高度
    static let viewportsPerSecond: CGFloat = 0.85
    static let minimumSpeed: CGFloat = 240
    static let maximumSpeed: CGFloat = 1_400
    /// 对不上后停顿的时长（秒），给页面渲染、懒加载留时间
    static let recoveryPause: TimeInterval = 0.3
    /// 每次有新内容时速度恢复的比例
    static let recoveryStep: CGFloat = 0.15
    /// 持续这么久没有新内容就判定到底（秒）；留够懒加载的时间
    static let stallTimeout: TimeInterval = 1.4
    /// 初始增益：按系统约 4~7 倍的加速保守估计，宁可起步慢，也不要一上来就滚飞
    static let initialGain: CGFloat = 0.2
    static let gainRange: ClosedRange<CGFloat> = 0.02...4
    /// 测速窗口（秒）：窗口太短受帧抖动影响，太长收敛慢
    static let measureWindow: TimeInterval = 0.3
    /// 对不上时往回退的距离（视口长度的比例）：回到与参考帧有重叠的位置
    static let backtrackViewports: CGFloat = 0.4
    /// 回退速度（基准速度的倍数）
    static let backtrackSpeedFactor: CGFloat = 2
    /// 没有新内容的情况下最多连续回退几次
    static let maximumBacktracks = 3

    let baseSpeed: CGFloat
    /// 滚动方向上的视口长度（pt）
    let viewportLength: CGFloat
    /// 还要往回退的距离（pt，目标量，未乘增益）
    private(set) var pendingBacktrack: CGFloat = 0
    /// 自上次有新内容以来连续对不上的次数
    private(set) var consecutiveLosses = 0
    /// 正在从对不上中恢复：这期间画面在动（往回退、重新经过已拼范围）也算「没停」
    private(set) var isRecovering = false
    /// 本轮回退结束时刻：若回退完一小段时间仍处于对不上状态，可触发下一轮回退直到上限
    private(set) var lastBacktrackCompletedAt: TimeInterval?
    /// 当前速度（pt/s）
    private(set) var speed: CGFloat
    private(set) var pausedUntil: TimeInterval = 0
    private(set) var lastProgressAt: TimeInterval
    /// 发送量与目标速度之比（补偿系统对合成事件的加速）
    private(set) var gain: CGFloat = Self.initialGain
    private var windowStart: TimeInterval
    private var windowPoints: CGFloat = 0

    init(viewportHeight: CGFloat, now: TimeInterval) {
        let base = min(Self.maximumSpeed, max(Self.minimumSpeed, viewportHeight * Self.viewportsPerSecond))
        baseSpeed = base
        speed = base
        viewportLength = viewportHeight
        lastProgressAt = now
        windowStart = now
    }

    /// 本帧应发送的滚动量（pt）；停顿中返回 0
    func delta(now: TimeInterval, elapsed: TimeInterval) -> CGFloat {
        guard now >= pausedUntil else { return 0 }
        return speed * gain * CGFloat(max(0, min(elapsed, 0.1)))
    }

    /// 拼接到了新内容（points：新内容的高度，pt）
    mutating func noteProgress(now: TimeInterval, points: CGFloat) {
        lastProgressAt = now
        consecutiveLosses = 0
        isRecovering = false
        pendingBacktrack = 0
        lastBacktrackCompletedAt = nil
        speed = min(baseSpeed, speed + baseSpeed * Self.recoveryStep)
        windowPoints += points
        let span = now - windowStart
        guard span >= Self.measureWindow else { return }
        // 实测速度与目标的比值开平方再乘到增益上：阻尼收敛，避免来回振荡
        let measured = windowPoints / CGFloat(span)
        if measured > 1 {
            let ratio = min(2, max(0.5, speed / measured))
            gain = min(Self.gainRange.upperBound, max(Self.gainRange.lowerBound, gain * ratio.squareRoot()))
        }
        windowStart = now
        windowPoints = 0
    }

    /// 两帧对不上：减速并停顿
    mutating func noteLostTrack(now: TimeInterval) {
        speed = max(Self.minimumSpeed * 0.5, speed * 0.5)
        pausedUntil = now + Self.recoveryPause
        // 停顿期间不测速
        windowStart = now + Self.recoveryPause
        windowPoints = 0
        // 停顿与恢复的时间不算作「没有新内容」
        lastProgressAt = max(lastProgressAt, now + Self.recoveryPause)
        consecutiveLosses += 1
        isRecovering = true
        lastBacktrackCompletedAt = nil
        pendingBacktrack = consecutiveLosses <= Self.maximumBacktracks
            ? viewportLength * Self.backtrackViewports
            : 0
    }

    /// 画面在动但没有新内容（往回退、在已拼范围内移动）：恢复期间算作还在推进
    mutating func noteMotion(now: TimeInterval) {
        guard isRecovering else { return }
        lastProgressAt = max(lastProgressAt, now)
    }

    /// 本帧应往回退的量（pt，已乘增益）；停顿期或不需要回退时返回 0
    mutating func takeBacktrack(now: TimeInterval? = nil, elapsed: TimeInterval) -> CGFloat {
        if let now, now < pausedUntil { return 0 }
        guard pendingBacktrack > 0 else { return 0 }
        let step = min(pendingBacktrack, baseSpeed * Self.backtrackSpeedFactor * CGFloat(max(0, min(elapsed, 0.1))))
        pendingBacktrack -= step
        if pendingBacktrack <= 0.0001 {
            pendingBacktrack = 0
            lastBacktrackCompletedAt = now
        }
        return step * gain
    }

    /// 一轮回退结束后若仍持续处于「对不上」状态，且尚未耗尽回退次数，可再次触发回退
    func shouldRetryBacktrack(now: TimeInterval, retryDelay: TimeInterval = 0.35) -> Bool {
        guard isRecovering, pendingBacktrack == 0, now >= pausedUntil else { return false }
        guard consecutiveLosses < Self.maximumBacktracks else { return false }
        guard let completedAt = lastBacktrackCompletedAt else { return false }
        return now - completedAt >= retryDelay
    }

    /// 暂停后继续：重新计时，避免把暂停的时间算成到底
    mutating func resume(now: TimeInterval) {
        lastProgressAt = now
        pausedUntil = 0
        windowStart = now
        windowPoints = 0
        pendingBacktrack = 0
        consecutiveLosses = 0
        isRecovering = false
        lastBacktrackCompletedAt = nil
    }

    /// 是否已经持续一段时间没有新内容（到底了）
    func isStalled(now: TimeInterval) -> Bool {
        now - lastProgressAt >= Self.stallTimeout
    }
}

/// 自动滚动器：以显示器刷新节奏向选区发送像素级滚轮事件
///
/// 发送端每帧只有 1pt 左右、节奏有颗粒，但系统会对滚轮事件重新做平滑：
/// 实测页面收到的是每 6 ms 约 26px 的均匀位移，所以不需要（也不应该）改成连续式事件。
/// 连续式事件实测会被系统按速度持续累积加速（同样每帧发 4px，页面收到 4 → 64px 一路上涨），反而难以控速。
///
/// 发送合成事件需要「辅助功能」权限。安全措施：
/// - 只在指针位于选区内时发送；指针移出立即暂停，避免滚动其它窗口
/// - 用事件的来源进程号区分「用户自己在滚」与「截墨在滚」。
///   注意：不能往事件里写 `eventSourceUserData` 标记——实测（macOS 27）写了之后系统会直接丢弃该事件
@MainActor
final class AutoScroller {

    enum State: Equatable {
        case idle
        /// 已启动，等待用户将指针移入选区后开始滚动（例如用鼠标点了提示条上的播放按钮）
        case waitingForPointer
        case running
        /// 滚动途中指针移出选区，暂停发送
        case pointerOutside
    }

    /// 选区（AppKit 全局坐标）
    let selectionGlobal: CGRect
    /// 滚动方向：纵向发送 wheel1（向下），横向发送 wheel2（向右）
    let axis: ScrollAxis
    private(set) var state: State = .idle
    private(set) var policy: AutoScrollPolicy
    var onStateChange: ((State) -> Void)?
    /// 持续没有新内容（到底）时回调
    var onStalled: (() -> Void)?
    /// 指针是否正悬停在会被截墨自身浮层（如 HUD 面板）挡住的位置
    var isPointerBlocked: (() -> Bool)?
    /// 拼接器当前是否仍处于「对不上」状态（用于回退失败后继续重试或及时中止）
    var isTrackLost: (() -> Bool)?

    /// 跟随显示器刷新节奏（ProMotion 上 120Hz）发送，页面滚动更顺；拿不到显示链接时退回 60Hz 定时器
    private let driverSlot = ScrollDriverSlot()
    private var lastTick: TimeInterval = 0
    private var carry: CGFloat = 0
    private var backtrackCarry: CGFloat = 0

    deinit {
        driverSlot.invalidate()
    }

    init(selectionGlobal: CGRect, axis: ScrollAxis = .vertical) {
        self.selectionGlobal = selectionGlobal
        self.axis = axis
        // 速度按滚动方向上的视口长度计算
        let viewport = axis == .horizontal ? selectionGlobal.width : selectionGlobal.height
        self.policy = AutoScrollPolicy(viewportHeight: viewport, now: ProcessInfo.processInfo.systemUptime)
    }

    /// 是否已获得发送合成事件所需的辅助功能权限
    static var isPermitted: Bool { AXIsProcessTrusted() }

    /// 弹出系统的辅助功能授权提示（系统对话框里可直接跳到设置）
    static func requestPermission() {
        // 即 kAXTrustedCheckOptionPrompt；该全局常量在 Swift 6 严格并发下不能直接引用
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    var isActive: Bool { state != .idle }

    func start() {
        guard state == .idle else { return }
        let now = ProcessInfo.processInfo.systemUptime
        resumePolicy(now: now)
        lastTick = now
        carry = 0
        backtrackCarry = 0
        setState(isPointerInside ? .running : .waitingForPointer)
        let center = CGPoint(x: selectionGlobal.midX, y: selectionGlobal.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main {
            let proxy = DisplayLinkProxy { [weak self] in self?.tick() }
            let link = screen.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.step(_:)))
            link.add(to: .main, forMode: .common)
            driverSlot.set(displayLink: link, timer: nil)
        } else {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            driverSlot.set(displayLink: nil, timer: timer)
        }
    }

    func stop() {
        driverSlot.invalidate()
        setState(.idle)
    }

    /// 自动滚动是否已经放弃回退（连续几次都接不上）
    var hasExhaustedRecovery: Bool {
        policy.consecutiveLosses > AutoScrollPolicy.maximumBacktracks
    }

    func noteProgress(points: CGFloat) {
        policy.noteProgress(now: ProcessInfo.processInfo.systemUptime, points: points)
        debugLog("progress +\(Int(points))pt speed=\(Int(policy.speed)) gain=\(String(format: "%.3f", policy.gain))")
    }

    func noteLostTrack() {
        policy.noteLostTrack(now: ProcessInfo.processInfo.systemUptime)
        debugLog("lostTrack speed=\(Int(policy.speed)) backtrack=\(Int(policy.pendingBacktrack))pt")
    }

    /// 画面在动但没有新内容（回退途中、重新经过已拼范围）
    func noteMotion() {
        policy.noteMotion(now: ProcessInfo.processInfo.systemUptime)
    }

    /// 调试输出：设置环境变量 JIEMO_AUTOSCROLL_DEBUG=1 时打印到标准输出（压测脚本使用）
    private static let isDebugEnabled = ProcessInfo.processInfo.environment["JIEMO_AUTOSCROLL_DEBUG"] == "1"
    private func debugLog(_ message: @autoclosure () -> String) {
        guard Self.isDebugEnabled else { return }
        print(String(format: "[auto %.3f] ", ProcessInfo.processInfo.systemUptime) + message())
    }

    private var isPointerInside: Bool {
        let mouse = NSEvent.mouseLocation
        guard selectionGlobal.contains(mouse) else { return false }
        if isPointerBlocked?() == true { return false }
        return true
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastTick
        lastTick = now

        guard isPointerInside else {
            if state == .running { setState(.pointerOutside) }
            return
        }
        if state == .pointerOutside || state == .waitingForPointer {
            // 指针进入选区：从现在重新计时，不把等待/离开的时间算成到底
            resumePolicy(now: now)
            setState(.running)
            return
        }

        // 上一轮回退结束仍对不上时，按上限再次触发回退，避免盲目继续往前滚飞
        if isTrackLost?() == true, policy.shouldRetryBacktrack(now: now) {
            policy.noteLostTrack(now: now)
            debugLog("retry backtrack #\(policy.consecutiveLosses)")
            return
        }

        // 对不上后先停顿再往回退一小段，让画面回到与参考帧有重叠的位置
        let back = policy.takeBacktrack(now: now, elapsed: elapsed)
        if back > 0 {
            backtrackCarry += back
            let step = backtrackCarry.rounded(.down)
            if step >= 1 {
                backtrackCarry -= step
                debugLog("backtrack \(Int(step))")
                postScroll(points: -step)
            }
            return
        }

        if policy.isStalled(now: now) {
            debugLog("stalled")
            stop()
            onStalled?()
            return
        }

        carry += policy.delta(now: now, elapsed: elapsed)
        let step = carry.rounded(.down)
        guard step >= 1 else { return }
        carry -= step
        debugLog("post \(Int(step))")
        postScroll(points: step)
    }

    /// 发送一次像素级滚轮事件（points 为正向前滚、为负往回滚）：优先发送到当前鼠标所在位置（指哪滚哪，双栏页面更精准），并夹紧在选区内
    private func postScroll(points: CGFloat) {
        let amount = Int32(-points)
        let isHorizontal = axis == .horizontal
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: isHorizontal ? 2 : 1,
            wheel1: isHorizontal ? 0 : amount,
            wheel2: isHorizontal ? amount : 0,
            wheel3: 0
        ) else { return }
        let mouse = NSEvent.mouseLocation
        let safeRect = selectionGlobal.width > 8 && selectionGlobal.height > 8
            ? selectionGlobal.insetBy(dx: 2, dy: 2)
            : selectionGlobal
        let targetAppKit: CGPoint
        if selectionGlobal.contains(mouse) {
            targetAppKit = CGPoint(
                x: min(max(mouse.x, safeRect.minX), safeRect.maxX),
                y: min(max(mouse.y, safeRect.minY), safeRect.maxY)
            )
        } else {
            targetAppKit = CGPoint(x: selectionGlobal.midX, y: selectionGlobal.midY)
        }
        // CG 全局坐标原点在主屏（origin == .zero）左上角
        let primaryHeight = (NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first)?.frame.height ?? 0
        event.location = CGPoint(x: targetAppKit.x, y: primaryHeight - targetAppKit.y)
        event.post(tap: .cghidEventTap)
    }

    /// 开始或继续滚动前重置计时；若此刻画面仍「对不上」，立刻进入回退恢复
    ///
    /// 帧流对连续的「对不上」只上报一次：手动滚丢后再按空格，或滚丢时指针移出又移回，
    /// 自动滚动都收不到这个信号，会先盲目往前滚 1.4 秒、离能接上的位置越来越远
    private func resumePolicy(now: TimeInterval) {
        policy.resume(now: now)
        if isTrackLost?() == true {
            policy.noteLostTrack(now: now)
            debugLog("resume while lost → backtrack")
        }
    }

    private func setState(_ newState: State) {
        guard newState != state else { return }
        state = newState
        onStateChange?(newState)
    }

    /// 判断一个滚轮事件是不是截墨自己发出的：看来源进程号。
    /// 系统把一次合成滚动拆成多个平滑事件时，来源进程号保持不变（已实测）
    static func isOwnEvent(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) == Int64(ProcessInfo.processInfo.processIdentifier)
    }
}

/// `CADisplayLink` 需要 Objective-C 目标对象：转发到闭包，且不强引用滚动器
@MainActor
private final class DisplayLinkProxy: NSObject {
    private let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func step(_ link: CADisplayLink) {
        handler()
    }
}

/// 供 `@MainActor` 类在 `deinit` 中安全释放 `CADisplayLink` / `Timer` 的线程安全槽
private final class ScrollDriverSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var displayLink: CADisplayLink?
    private var timer: Timer?

    func set(displayLink: CADisplayLink?, timer: Timer?) {
        lock.lock()
        let oldLink = self.displayLink
        let oldTimer = self.timer
        self.displayLink = displayLink
        self.timer = timer
        lock.unlock()
        oldLink?.invalidate()
        oldTimer?.invalidate()
    }

    func invalidate() {
        set(displayLink: nil, timer: nil)
    }
}
