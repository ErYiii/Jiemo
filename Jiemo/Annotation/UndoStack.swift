import Foundation

/// 基于值类型文档快照的无限步撤销 / 重做栈（纯逻辑，零副作用，完全可单测）
struct UndoStack<State: Equatable & Sendable>: Equatable, Sendable {

    private var past: [State] = []
    private(set) var current: State
    private var future: [State] = []
    /// 上一次记录所属的合并组：连续同组的变更合并为一步撤销
    private var lastCoalescingKey: String?

    init(initial: State) {
        self.current = initial
    }

    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var undoCount: Int { past.count }
    var redoCount: Int { future.count }

    /// 记录一次新的状态变更；若状态未变化则忽略；新变更会清空重做分支
    ///
    /// - Parameter coalescingKey: 合并组标识。与上一次记录的组相同时，只更新当前状态、不新增撤销步，
    ///   用于滚轮调粗细、拖滑块、按住方向键微调这类连续操作（macOS 原生 App 的撤销粒度）。
    ///   传 nil 表示独立的一步，同时结束正在进行的合并组。
    mutating func record(_ nextState: State, coalescingKey: String? = nil) {
        guard nextState != current else { return }
        if let coalescingKey, coalescingKey == lastCoalescingKey, !past.isEmpty {
            current = nextState
            future.removeAll(keepingCapacity: false)
            return
        }
        past.append(current)
        current = nextState
        future.removeAll(keepingCapacity: false)
        lastCoalescingKey = coalescingKey
    }

    /// 静默替换当前状态而不推入历史（例如仅同步选区坐标或实时拖拽预览）
    mutating func replaceCurrentWithoutRecording(_ state: State) {
        current = state
    }

    /// 撤销一步，返回撤销后的当前状态
    @discardableResult
    mutating func undo() -> State? {
        lastCoalescingKey = nil
        guard let previous = past.popLast() else { return nil }
        future.append(current)
        current = previous
        return current
    }

    /// 重做一步，返回重做后的当前状态
    @discardableResult
    mutating func redo() -> State? {
        lastCoalescingKey = nil
        guard let next = future.popLast() else { return nil }
        past.append(current)
        current = next
        return current
    }

    /// 重置整个历史栈
    mutating func reset(to state: State) {
        past.removeAll(keepingCapacity: false)
        current = state
        future.removeAll(keepingCapacity: false)
        lastCoalescingKey = nil
    }
}
