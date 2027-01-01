import SwiftUI

/// Chooses the part of a page that shows. With several pages selected, all of them are cut the same way.
struct CropView: View {
    let model: PagesModel
    let isNight: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @State private var area = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var start: CGRect?
    @State private var image: CGImage?

    /// The first one is shown.
    private var item: PageItem? { model.selectedItems.first { $0.isFromDocument } }
    private var ids: Set<Int> { Set(model.selectedItems.filter(\.isFromDocument).map(\.id)) }
    private static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let smallest: CGFloat = 0.05

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Crop", close: "Cancel") { dismiss() }
            if let item, let size = model.sourceSize(of: item).map(item.displayedSize) {
                GeometryReader { proxy in
                    let sheet = fitted(size, in: proxy.size)
                    ZStack(alignment: .topLeading) {
                        PagePiece(image: image, item: item, size: sheet.size, isNight: isNight)
                        cut(in: sheet.size)
                    }
                    .frame(width: sheet.width, height: sheet.height)
                    .offset(x: sheet.minX, y: sheet.minY)
                }
                .padding(.horizontal, Spacing.sm)
                .task { await draw(item) }
            }
            VStack(spacing: Spacing.xs) {
                Text((ids.count > 1 ? "All \(ids.count) pages are cut like this one. " : "") + "What you cut off is hidden, not removed. Others can bring it back.")
                    .font(AppFont.footnote)
                    .foregroundStyle(AppColor.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Crop") {
                    model.crop(ids, to: area)
                    dismiss()
                }
                .buttonStyle(.appPrimary)
                .disabled(area == Self.whole)
                Button("Show the whole page again") {
                    model.crop(ids, to: nil)
                    dismiss()
                }
                .buttonStyle(.word(size: 15))
            }
            .padding(.horizontal, Spacing.screen)
            .padding(.bottom, Spacing.xs)
        }
        .paperBackground()
        // The page needs the room more than the words do.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        // Dragging an edge down would otherwise close the sheet.
        .interactiveDismissDisabled()
        #if targetEnvironment(simulator)
        .onAppear { if ScreenshotScenario.current == "pages-crop" { area = CGRect(x: 0.1, y: 0.08, width: 0.8, height: 0.6) } }
        #endif
    }

    private func fitted(_ size: CGSize, in room: CGSize) -> CGRect {
        // Room for a finger beyond the edges.
        let room = CGRect(origin: .zero, size: room).insetBy(dx: Spacing.lg, dy: Spacing.lg)
        let scale = max(min(room.width / max(size.width, 1), room.height / max(size.height, 1)), 0.0001)
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: room.midX - width / 2, y: room.midY - height / 2, width: width, height: height)
    }

    private func draw(_ item: PageItem) async {
        guard case .page(let source, let page) = item.origin, let size = model.sourceSize(of: item) else { return }
        let width = PageLayout.pixelWidth(for: size, width: 360 / max(item.visibleArea.width, 0.1), scale: displayScale, maxPixels: 4_000_000)
        image = try? await model.sources[source].pictures.page(page, pixelWidth: width, isNight: isNight)
    }

    // MARK: The frame

    private func cut(in size: CGSize) -> some View {
        let frame = CGRect(x: area.minX * size.width, y: area.minY * size.height, width: area.width * size.width, height: area.height * size.height)
        return ZStack(alignment: .topLeading) {
            Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(frame)
            }
            .fill(AppColor.paper.opacity(0.72), style: FillStyle(eoFill: true))
            Rectangle()
                .strokeBorder(AppColor.accent, lineWidth: 2)
                .frame(width: frame.width, height: frame.height)
                .contentShape(Rectangle())
                .offset(x: frame.minX, y: frame.minY)
                .gesture(drag(in: size) { old, x, y in
                    CGRect(x: min(max(old.minX + x, 0), 1 - old.width), y: min(max(old.minY + y, 0), 1 - old.height), width: old.width, height: old.height)
                })
                .accessibilityHidden(true)
            ForEach(Handle.allCases) { handle in
                Circle()
                    .fill(AppColor.accent)
                    .frame(width: handle.isCorner ? 16 : 10, height: handle.isCorner ? 16 : 10)
                    .overlay { Circle().strokeBorder(AppColor.paper, lineWidth: 2) }
                    .frame(width: minimumTarget, height: minimumTarget)
                    .contentShape(Rectangle())
                    .position(x: frame.minX + handle.x * frame.width, y: frame.minY + handle.y * frame.height)
                    .gesture(drag(in: size) { old, x, y in handle.moved(old, x: x, y: y, smallest: Self.smallest) })
                    .modifier(Adjusting(handle: handle, area: $area, smallest: Self.smallest))
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private func drag(in size: CGSize, _ change: @escaping (CGRect, CGFloat, CGFloat) -> CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                let old = start ?? area
                start = old
                area = change(old, value.translation.width / max(size.width, 1), value.translation.height / max(size.height, 1))
            }
            .onEnded { _ in start = nil }
    }
}

/// The corners and edges of the frame.
private enum Handle: String, CaseIterable, Identifiable {
    case top, bottom, left, right, topLeft, topRight, bottomLeft, bottomRight

    var id: String { rawValue }
    var isCorner: Bool { ![.top, .bottom, .left, .right].contains(self) }
    var x: CGFloat { [.left, .topLeft, .bottomLeft].contains(self) ? 0 : [.top, .bottom].contains(self) ? 0.5 : 1 }
    var y: CGFloat { [.top, .topLeft, .topRight].contains(self) ? 0 : [.left, .right].contains(self) ? 0.5 : 1 }

    func moved(_ area: CGRect, x dx: CGFloat, y dy: CGFloat, smallest: CGFloat) -> CGRect {
        var left = area.minX, right = area.maxX, top = area.minY, bottom = area.maxY
        if x == 0 { left = min(max(left + dx, 0), right - smallest) }
        if x == 1 { right = max(min(right + dx, 1), left + smallest) }
        if y == 0 { top = min(max(top + dy, 0), bottom - smallest) }
        if y == 1 { bottom = max(min(bottom + dy, 1), top + smallest) }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}

/// In VoiceOver the four edges can be adjusted by swiping. Corners would only repeat them.
private struct Adjusting: ViewModifier {
    let handle: Handle
    @Binding var area: CGRect
    let smallest: CGFloat

    func body(content: Content) -> some View {
        if handle.isCorner {
            content.accessibilityHidden(true)
        } else {
            content
                .accessibilityElement()
                .accessibilityLabel("\(handle.rawValue.capitalized) edge")
                .accessibilityValue("\(Int((cut * 100).rounded())) percent cut off")
                .accessibilityAdjustableAction { direction in
                    let step: CGFloat = direction == .increment ? 0.02 : -0.02
                    let inward = handle == .top || handle == .left ? step : -step
                    area = handle.moved(area, x: inward, y: inward, smallest: smallest)
                }
        }
    }

    private var cut: CGFloat {
        switch handle {
        case .top: return area.minY
        case .bottom: return 1 - area.maxY
        case .left: return area.minX
        default: return 1 - area.maxX
        }
    }
}

/// A page's picture, turned and cut as it is on the table.
private struct PagePiece: View {
    let image: CGImage?
    let item: PageItem
    let size: CGSize
    let isNight: Bool

    var body: some View {
        let sideways = item.turn % 180 != 0
        let window = sideways ? CGSize(width: size.height, height: size.width) : size
        let shown = item.visibleArea
        (isNight ? Color(uiColor: AppColor.nightPage) : .white)
            .overlay {
                Color.clear
                    .frame(width: window.width, height: window.height)
                    .overlay(alignment: .topLeading) {
                        if let image {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .frame(width: window.width / shown.width, height: window.height / shown.height)
                                .offset(x: -shown.minX * window.width / shown.width, y: -shown.minY * window.height / shown.height)
                        }
                    }
                    .clipped()
                    .rotationEffect(.degrees(Double(item.turn)))
            }
            .frame(width: size.width, height: size.height)
            .overlay { Rectangle().strokeBorder(AppColor.hairline, lineWidth: 1) }
    }
}

extension PageItem {
    /// Not a blank page that was added here.
    var isFromDocument: Bool {
        if case .page = origin { return true }
        return false
    }
}
