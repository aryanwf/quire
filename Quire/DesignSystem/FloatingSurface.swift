import SwiftUI

/// The material of controls that float over a page: Liquid Glass from iOS 26, plain paper before that and for people
/// who reduce transparency. The glass is tinted so words stay readable over any page, and small
/// controls stay solid, because small glass switches between light and dark with the page under it.
private struct FloatingSurface<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    let shape: S
    let isSolid: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26, *), !reduceTransparency, !isSolid {
            content
                .environment(\.colorScheme, colorScheme)
                .glassEffect(.regular.tint(AppColor.surface.opacity(0.88)), in: shape)
        } else {
            content
                .background {
                    shape.fill(AppColor.surface)
                        .overlay { shape.strokeBorder(AppColor.hairline, lineWidth: 1) }
                        .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                }
        }
    }
}

extension View {
    func floatingSurface<S: InsettableShape>(in shape: S, isSolid: Bool = false) -> some View {
        modifier(FloatingSurface(shape: shape, isSolid: isSolid))
    }

    func floatingSurface(cornerRadius: CGFloat = Radius.floating) -> some View {
        floatingSurface(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
