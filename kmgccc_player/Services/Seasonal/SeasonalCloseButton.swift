import MuciInterface
import MuciTheme
import SwiftUI

/// 迷你播放条上方右缘的关闭按钮，材质与播放条一致。
struct SeasonalCloseButton: View {
    static let diameter: CGFloat = 24

    let action: () -> Void

    @ObservedObject private var themeStore = ThemeStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: Self.diameter, height: Self.diameter)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .liquidGlassCircle(
            colorScheme: colorScheme,
            accentColor: themeStore.usesFallbackThemeColor ? nil : themeStore.accentColor,
            prominence: .prominent,
            materialStyle: .regular,
            isFloating: true
        )
        .padding(.trailing, 8)
        .help("关闭季节装饰")
        .accessibilityLabel("关闭季节装饰")
    }
}
