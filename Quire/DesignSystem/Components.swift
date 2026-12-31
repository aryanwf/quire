import SwiftUI

struct Panel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content.panel()
    }
}

private struct OutlinedBackground<S: InsettableShape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        content.background {
            shape.fill(AppColor.surface)
                .overlay { shape.strokeBorder(AppColor.hairline, lineWidth: 1) }
        }
    }
}

extension View {
    func panel(cornerRadius: CGFloat = Radius.md, padding: CGFloat = Spacing.md) -> some View {
        self.padding(padding).panelBackground(cornerRadius: cornerRadius)
    }

    func panelBackground(cornerRadius: CGFloat = Radius.md) -> some View {
        modifier(OutlinedBackground(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)))
    }

    func hairlineCapsule() -> some View {
        modifier(OutlinedBackground(shape: Capsule(style: .continuous)))
    }

    func paperBackground() -> some View {
        background(AppColor.paper.ignoresSafeArea())
    }
}

struct AppButtonStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppFont.button)
            .multilineTextAlignment(.center)
            .foregroundStyle(prominent ? AppColor.onAccent : AppColor.ink)
            .padding(.vertical, 14)
            .padding(.horizontal, Spacing.lg)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background {
                let shape = RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                if prominent {
                    shape.fill(AppColor.accent)
                } else {
                    shape.strokeBorder(AppColor.hairline, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
    }
}

extension ButtonStyle where Self == AppButtonStyle {
    static var appPrimary: AppButtonStyle { AppButtonStyle(prominent: true) }
    static var appSecondary: AppButtonStyle { AppButtonStyle(prominent: false) }
}

struct ProgressRing: View {
    let progress: Double
    var lineWidth: CGFloat = 3

    var body: some View {
        ZStack {
            Circle().stroke(AppColor.hairline, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0, min(1, progress)))
                .stroke(AppColor.accent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .appAnimation(value: progress)
        .accessibilityLabel("\(Int((progress * 100).rounded())) percent")
    }
}
