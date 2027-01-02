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
            .foregroundStyle(prominent ? AppColor.onButton : AppColor.ink)
            .padding(.vertical, 14)
            .padding(.horizontal, Spacing.lg)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background {
                let shape = RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                if prominent {
                    shape.fill(AppColor.button)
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

/// A control that is just its word, with a full-size touch area.
struct WordButtonStyle: ButtonStyle {
    var size: CGFloat = 17
    var weight: AppFont.Weight = .medium
    var color = AppColor.ink
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(AppFont.ui(size, weight: weight))
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(minWidth: minimumTarget, minHeight: minimumTarget)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.35)
    }
}

extension ButtonStyle where Self == WordButtonStyle {
    static var word: WordButtonStyle { WordButtonStyle() }
    static var accentWord: WordButtonStyle { WordButtonStyle(weight: .semibold, color: AppColor.accent) }
    static func word(size: CGFloat, weight: AppFont.Weight = .medium, color: Color = AppColor.ink) -> WordButtonStyle {
        WordButtonStyle(size: size, weight: weight, color: color)
    }
}

struct Hairline: View {
    var body: some View {
        AppColor.hairline.frame(height: 1).accessibilityHidden(true)
    }
}

struct WordField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 0) {
            TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(AppColor.inkSoft))
                .font(AppFont.body)
                .foregroundStyle(AppColor.ink)
                .autocorrectionDisabled()
                .frame(minHeight: minimumTarget)
            if !text.isEmpty {
                Button("Clear") { text = "" }
                    .buttonStyle(.word(size: 15, color: AppColor.inkSoft))
            }
        }
    }
}

/// The head of a sheet: what it is, and the way out.
struct SheetHeader: View {
    let title: String
    var close = "Close"
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .displayStyle(32)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Spacing.md)
            Button(close, action: onClose).buttonStyle(.word)
        }
        .padding(.horizontal, Spacing.screen)
        .padding(.top, Spacing.lg)
        .padding(.bottom, Spacing.xs)
    }
}
