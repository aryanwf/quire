import PhotosUI
import SwiftUI

extension Marking {
    /// Something to say or to ask takes the place of the tools, in every mode.
    var hasSentence: Bool { needsAttention || isWaiting }
}

/// Chooses a picture for a stamp. It belongs to the reader, which stays on the screen while the dock changes.
struct PicturePicker: ViewModifier {
    @Bindable var marking: Marking
    @State private var picked: PhotosPickerItem?

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $marking.isPickingPicture, selection: $picked, matching: .images)
            .onChange(of: picked) { _, item in
                guard let item else { return }
                picked = nil
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self) else { return marking.problem = "This picture can't be read." }
                    await marking.placePicture(from: data)
                }
            }
    }
}

/// The row above the modes while marking. It is always one row, which shows what can be done next: the tools, the kinds of
/// shapes or stamps, the colours, or what belongs to the selected mark.
struct MarkDock: View {
    let marking: Marking
    let unlock: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let question = marking.question {
                sentence(question) {
                    word("Mark anyway", isMain: true) { marking.answer(true) }
                    word("Cancel") { marking.answer(false) }
                }
            } else if marking.isWaiting {
                sentence("Saving…") {}
            } else if let problem = marking.problem {
                sentence(problem) {
                    if marking.draft?.refused.isEmpty == false {
                        word("Try again") { marking.tryAgain() }
                        word("Remove") { marking.removeRefused() }
                    } else if marking.hasPending {
                        word("Try again") { marking.tryAgain() }
                    }
                    word("OK") { marking.problem = nil }
                }
            } else if let obstacle = marking.obstacle {
                sentence(obstacle) { if marking.isRestricted { word("Unlock", isMain: true, action: unlock) } }
            } else if let selection = marking.selection {
                selectedRow(selection)
            } else {
                switch marking.row {
                case .tools: row { tools }
                case .shapes: row { shapes }
                case .stamps: row { stamps }
                case .look: row { look }
                }
            }
        }
        .frame(minHeight: minimumTarget)
    }

    // MARK: Layout

    private static let wide = MarkRowStyle(size: 15, margin: 6), close = MarkRowStyle(size: 15, margin: 4), small = MarkRowStyle(size: 14, margin: 4)
    private static let loose = MarkRowStyle(size: 15, margin: 12)

    /// Spread over the width if it fits, otherwise closer and a little smaller, and with large type it moves sideways.
    private func row<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            line(Self.wide, content).padding(.horizontal, Spacing.xxs)
            line(Self.close, content).padding(.horizontal, Spacing.xxs)
            line(Self.small, content)
            sideways(content)
        }
    }

    private func line<Content: View>(_ style: MarkRowStyle, @ViewBuilder _ content: () -> Content) -> some View {
        SpreadRow { content() }.environment(\.markRow, style)
    }

    private func sideways<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.horizontal) { line(Self.loose, content) }.scrollIndicators(.hidden)
    }

    /// A tap beside the mark deselects it, so Done is there only if it fits, and for VoiceOver. The width goes next.
    private func selectedRow(_ selection: PageMark) -> some View {
        let isSpoken = UIAccessibility.isVoiceOverRunning
        return ViewThatFits(in: .horizontal) {
            line(Self.wide) { selected(selection, hasDone: true) }
            line(Self.small) { selected(selection, hasDone: true) }
            if !isSpoken {
                line(Self.close) { selected(selection, hasDone: false) }.padding(.horizontal, Spacing.xxs)
                line(Self.small) { selected(selection, hasDone: false) }
            }
            sideways { selected(selection, hasDone: isSpoken) }
        }
    }

    private func sentence<Buttons: View>(_ text: String, @ViewBuilder buttons: () -> Buttons) -> some View {
        let label = Text(text)
            .font(AppFont.ui(15, relativeTo: .subheadline))
            .foregroundStyle(AppColor.inkSoft)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.updatesFrequently)
        let choices = buttons()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.md) {
                label.lineLimit(3).minimumScaleFactor(0.85).frame(minWidth: 150)
                HStack(spacing: Spacing.sm) { choices }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 0) {
                label.fixedSize(horizontal: false, vertical: true).padding(.top, Spacing.sm)
                HStack(spacing: Spacing.lg) { choices }
            }
        }
        .padding(.horizontal, Spacing.md)
    }

    private func word(_ title: String, isMain: Bool = false, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.word(size: 15, weight: isMain ? .semibold : .medium, color: isMain ? AppColor.accent : AppColor.ink))
    }

    // MARK: Rows

    @ViewBuilder
    private var tools: some View {
        MarkWord("Pen", isOn: marking.tool == .pen) { marking.choose(.pen) }
            .accessibilityHint("With VoiceOver, double-tap and hold on the page, then draw")
        MarkWord("Highlight", isOn: marking.tool == .highlight) { marking.choose(.highlight) }
        MarkWord("Shapes", isOn: marking.tool.isShape) { marking.choose(marking.settings.shape) }
        MarkWord("Note", isOn: marking.tool == .note) { marking.choose(.note) }
        MarkWord("Stamp", isOn: marking.tool == .stamp) { marking.choose(.stamp) }
        MarkWord("Erase", isOn: marking.tool == .erase) { marking.choose(.erase) }
        colorDot
    }

    @ViewBuilder
    private var colorDot: some View {
        if marking.tool.hasColor {
            let color = marking.settings[marking.tool.kind].color
            MarkDot(color: color, isOn: false) { withAppAnimation { marking.row = .look } }
                .accessibilityLabel("Colour, \(MarkColors.name(color))")
        }
    }

    @ViewBuilder
    private var shapes: some View {
        back
        ForEach(MarkTool.shapes, id: \.self) { shape in
            MarkWord(shape.title, isOn: marking.tool == shape) { marking.choose(shape) }
        }
        colorDot
    }

    @ViewBuilder
    private var stamps: some View {
        back
        ForEach(StampMaker.words, id: \.self) { stamp in
            MarkWord(stamp, isOn: false) { marking.placeStamp(stamp) }
        }
        MarkWord("Picture", isOn: false) { marking.isPickingPicture = true }
    }

    private var back: some View {
        MarkWord("Tools", isOn: false, isSoft: true) { withAppAnimation { marking.row = .tools } }
    }

    @ViewBuilder
    private var look: some View {
        let style = marking.settings[marking.tool.kind]
        colors(style.color, of: marking.tool.kind)
        if marking.tool.kind.isLine { width(style.width) }
    }

    @ViewBuilder
    private func selected(_ selection: PageMark, hasDone: Bool) -> some View {
        if selection.abilities.contains(.recolor) {
            colors(selection.mark.color, of: selection.mark.kind)
            if selection.mark.kind.isLine, !selection.mark.multiplies { width(selection.mark.width) }
        }
        if selection.mark.kind == .note, selection.takesNote {
            MarkWord("Edit", isOn: false) { if let page = marking.selected?.page { marking.open(selection, onPage: page) } }
        }
        if selection.abilities.contains(.delete) {
            MarkWord("Delete", isOn: false) { if let page = marking.selected?.page { marking.delete(selection, onPage: page) } }
        }
        if hasDone { MarkWord("Done", isOn: false) { marking.select(nil) } }
    }

    @ViewBuilder
    private func colors(_ current: UInt32, of kind: Mark.Kind) -> some View {
        ForEach(MarkColors.choices(for: kind), id: \.self) { color in
            MarkDot(color: color, isOn: color == current) {
                marking.setLook { $0.color = color }
                leaveLook()
            }
            .accessibilityLabel(MarkColors.name(color).capitalizedFirst)
            .accessibilityAddTraits(color == current ? .isSelected : [])
        }
    }

    /// The present one in a word. Each tap goes to the next, and the row stays.
    private func width(_ current: Double) -> some View {
        let name = MarkSettings.name(of: current)
        return MarkWord(name, isOn: false, room: MarkSettings.widths.map(\.name)) { marking.setLook { $0.width = MarkSettings.next(after: current) } }
            .accessibilityLabel("Width")
            .accessibilityValue(name)
            .accessibilityHint("Goes to the next width")
    }

    private func leaveLook() {
        guard marking.selection == nil else { return }
        withAppAnimation { marking.row = marking.tool.isShape ? .shapes : .tools }
    }
}

// MARK: Parts of the row

private struct MarkRowStyle {
    var size: CGFloat = 15
    /// Beside a word.
    var margin: CGFloat = 6
}

/// Gives every part the width it needs and shares out what is left. A stack gives all the same width first, and then long
/// words run into the next ones.
private struct SpreadRow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes: [CGSize] = subviews.map { $0.sizeThatFits(.unspecified) }
        let needed: CGFloat = sizes.reduce(0) { $0 + $1.width }
        return CGSize(width: max(needed, proposal.width ?? 0), height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths: [CGFloat] = subviews.map { $0.sizeThatFits(.unspecified).width }
        let needed: CGFloat = widths.reduce(0, +), more: CGFloat = max(bounds.width - needed, 0) / CGFloat(max(subviews.count, 1))
        var x = bounds.minX
        for (part, width) in zip(subviews, widths) {
            part.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width + more, height: bounds.height))
            x += width + more
        }
    }
}

private struct MarkRowKey: EnvironmentKey {
    static let defaultValue = MarkRowStyle()
}

private extension EnvironmentValues {
    var markRow: MarkRowStyle {
        get { self[MarkRowKey.self] }
        set { self[MarkRowKey.self] = newValue }
    }
}

private struct MarkWord: View {
    let title: String
    let isOn: Bool
    let isSoft: Bool
    /// Other words that can come in its place, so that the row doesn't move then.
    let room: [String]
    let action: () -> Void
    @Environment(\.markRow) private var row

    init(_ title: String, isOn: Bool, isSoft: Bool = false, room: [String] = [], action: @escaping () -> Void) {
        self.title = title
        self.isOn = isOn
        self.isSoft = isSoft
        self.room = room
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                ForEach(room, id: \.self) { Text($0).hidden() }
                Text(title)
            }
                .font(AppFont.ui(row.size, weight: .medium, relativeTo: .subheadline))
                .foregroundStyle(isSoft ? AppColor.inkSoft : AppColor.ink)
                .lineLimit(1)
                .fixedSize()
                .overlay(alignment: .bottom) { if isOn { AppColor.accent.frame(height: 1.5).offset(y: 3) } }
                .padding(.horizontal, row.margin)
                .frame(minWidth: minimumTarget, minHeight: minimumTarget)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct MarkDot: View {
    let color: UInt32
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(Color(cgColor: MarkLayers.color(color, isNight: false)))
                .overlay { Circle().strokeBorder(AppColor.inkSoft, lineWidth: 1.5) }
                .frame(width: 20, height: 20)
                .padding(3)
                .overlay { if isOn { Circle().strokeBorder(AppColor.accent, lineWidth: 1.5) } }
                .frame(minWidth: minimumTarget, minHeight: minimumTarget)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
