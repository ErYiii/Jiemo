import SwiftUI

/// 按下时轻微缩小、松手弹回的按钮样式
///
/// 用“按下反馈”代替“悬停放大”：悬停放大会让图标与文字重采样发虚、且鼠标划过一排按钮时
/// 整排跳动；按下回弹只在真正点击时出现，手感扎实，也与 macOS 原生控件的克制风格一致。
struct PressableButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.9

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.62), value: configuration.isPressed)
    }
}
