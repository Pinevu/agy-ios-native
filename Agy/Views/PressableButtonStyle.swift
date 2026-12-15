import SwiftUI

/// Stitch 触感按压态：仅驱动纯 GPU transform/opacity，0.09s 即时反馈无黏滞回弹
struct PressableButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96
    var pressedOpacity: Double = 0.84

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1)
            .opacity(configuration.isPressed ? pressedOpacity : 1)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
    }
}
