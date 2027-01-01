import SwiftUI

/// Above the keyboard while a line is typed: the font's label and Done. Everything else comes only when it is needed,
/// or when the label is touched.
struct LineBar: View {
    let editing: LineEditing
    let session: LineSession
    let importFont: () -> Void
    @State private var isStyling = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isSaving: Bool { !editing.acceptsChanges }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Spacing.md) {
                label
                Button("Done") { editing.finish() }
                    .buttonStyle(.word(size: 17, weight: .semibold, color: AppColor.accent))
                    .fixedSize()
                    .disabled(isSaving)
            }
            // The line has to stay in sight above all this.
            AtMost(height: verticalSizeClass == .compact ? 60 : 236) {
                ViewThatFits(in: .vertical) {
                    below
                    ScrollView { below }
                }
            }
        }
        .padding(.horizontal, Spacing.md)
        .frame(maxWidth: 560)
        .floatingSurface(in: RoundedRectangle(cornerRadius: Radius.floating, style: .continuous), isSolid: true)
        .padding(.horizontal, Spacing.xs)
        .padding(.bottom, Spacing.xs)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        #if targetEnvironment(simulator)
        .onAppear { isStyling = UserDefaults.standard.bool(forKey: "styling") }
        #endif
        .onChange(of: session.label) { old, new in
            // Never silently: VoiceOver hears every change of the font.
            guard old.source != new.source || old.isProblem != new.isProblem else { return }
            if new.isProblem { Haptics.warning() }
            UIAccessibility.post(notification: .announcement, argument: new.text)
        }
        .onChange(of: session.notes) { old, new in
            let added = new.filter { !old.contains($0) }.map(\.text).joined(separator: " ")
            if !added.isEmpty { UIAccessibility.post(notification: .announcement, argument: added) }
        }
        .onChange(of: session.refusal) { _, refusal in
            if let refusal { UIAccessibility.post(notification: .announcement, argument: refusal) }
        }
    }

    private var below: some View {
        VStack(spacing: 0) {
            if isStyling { style }
            needs
        }
    }

    // MARK: The label

    private var label: some View {
        Button { toggle() } label: {
            HStack(spacing: Spacing.xs) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        Text(session.label.font).foregroundStyle(AppColor.ink)
                        Text(" – ").foregroundStyle(AppColor.inkSoft)
                        source
                    }
                    .lineLimit(1)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(session.label.font).foregroundStyle(AppColor.ink).lineLimit(1).minimumScaleFactor(0.7)
                        source.lineLimit(1).minimumScaleFactor(0.7)
                    }
                }
                if !session.label.isProblem {
                    Image(systemName: isStyling ? "chevron.down" : "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AppColor.inkSoft)
                }
            }
            .font(AppFont.ui(15, relativeTo: .subheadline))
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
            if value.translation.height < 0 || abs(value.translation.width) > abs(value.translation.height) { setStyling(true) } else { setStyling(false) }
        })
        .disabled(isSaving)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Font")
        .accessibilityValue(session.label.text)
        .accessibilityHint(session.label.action == .importFont ? "Imports a font" : "Shows size, colour and alignment")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
    }

    private var source: some View {
        Text(session.label.source).foregroundStyle(session.label.isProblem ? AppColor.accent : AppColor.inkSoft)
    }

    private func toggle() {
        if session.label.action == .importFont { importFont() } else { setStyling(!isStyling) }
    }

    private func setStyling(_ isOn: Bool) {
        if isOn != isStyling { withAppAnimation { isStyling = isOn } }
    }

    // MARK: Behind the label

    @ViewBuilder
    private var style: some View {
        Hairline()
        if verticalSizeClass == .compact {
            // On its side the phone is short, so everything goes in one row.
            ScrollView(.horizontal) {
                HStack(spacing: Spacing.lg) {
                    SizeLine(session: session)
                    ColorLine(session: session, pageColors: editing.pageColors)
                    AlignLine(session: session).frame(width: 220)
                    putBack
                }
            }
            .scrollIndicators(.hidden)
            .disabled(isSaving)
        } else {
            VStack(spacing: 0) {
                SizeLine(session: session)
                ScrollView(.horizontal) { ColorLine(session: session, pageColors: editing.pageColors) }.scrollIndicators(.hidden)
                AlignLine(session: session)
                putBack.frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(isSaving)
        }
    }

    /// The way out without a change. What was typed can be brought back, so a slip costs nothing.
    @ViewBuilder
    private var putBack: some View {
        if session.canBringBack {
            Button("Bring my change back") { session.bringBack() }.buttonStyle(.word(size: 15))
        } else if session.isChanged {
            Button("Put the line back") { editing.putBack() }.buttonStyle(.word(size: 15))
        }
    }

    // MARK: Only when needed

    @ViewBuilder
    private var needs: some View {
        if session.phase == .asking {
            Hairline()
            sentence(session.notes.filter(\.needsConsent).map(\.text).joined(separator: " "))
            HStack {
                putBack
                Spacer()
                Button("Apply anyway") { editing.finish(accepting: true) }
                    .buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
            }
        } else if let refusal = session.refusal {
            Hairline()
            HStack(spacing: Spacing.md) {
                sentence(refusal, color: AppColor.accent)
                if !isStyling { putBack.fixedSize() }
            }
        } else {
            if session.label.action == .chooseMatch || session.plan?.step == .matched {
                Hairline()
                MatchLine(session: session, importFont: importFont)
            }
            if [.importFont, .takeAway].contains(session.label.action), !isStyling { putBack.frame(maxWidth: .infinity, alignment: .leading) }
            if let note = editing.fontNote { sentence(note) }
            if !session.notes.isEmpty { sentence(session.notes.map(\.text).joined(separator: " ")) }
        }
    }

    private func sentence(_ text: String, color: Color = AppColor.inkSoft) -> some View {
        Text(text)
            .font(AppFont.ui(14, relativeTo: .footnote))
            .foregroundStyle(color)
            .lineLimit(4)
            .minimumScaleFactor(0.8)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Spacing.xs)
    }
}

/// As high as its content needs, up to a limit.
private struct AtMost: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: proposal.width ?? size.width, height: min(size.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The closest fonts, best first. Choosing one shows it on the page; nothing is stored before "Done".
private struct MatchLine: View {
    let session: LineSession
    let importFont: () -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.lg) {
                // One that its maker forbids is of no use here. Settings says why when it is imported.
                ForEach(session.candidates.filter(\.isAllowed)) { candidate in
                    let isChosen = session.options.match == candidate.face
                    Button { session.choose(isChosen ? nil : candidate.face) } label: {
                        Text(candidate.face.fullName)
                            .foregroundStyle(candidate.coversAllLetters ? AppColor.ink : AppColor.inkSoft)
                            .overlay(alignment: .bottom) { if isChosen { AppColor.accent.frame(height: 1.5).offset(y: 3) } }
                            .frame(minHeight: minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                    .accessibilityHint(candidate.coversAllLetters ? "Shows the missing letters in this font" : "Lacks some of the letters")
                }
                Button("Import a font", action: importFont)
                    .buttonStyle(.word(size: 15, color: AppColor.accent))
            }
            .font(AppFont.ui(15, relativeTo: .subheadline))
            .fixedSize(horizontal: true, vertical: false)
        }
        .scrollIndicators(.hidden)
    }
}
private struct SizeLine: View {
    let session: LineSession

    private var size: Double { session.options.size ?? session.line.fontSize }

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Button("Smaller") { change(-1) }.buttonStyle(.word(size: 15))
            Text("\(size.formatted(.number.precision(.fractionLength(0...1)))) pt")
                .font(AppFont.ui(15, weight: .medium, relativeTo: .subheadline).monospacedDigit())
                .foregroundStyle(AppColor.ink)
                .frame(minWidth: 64)
            Button("Larger") { change(1) }.buttonStyle(.word(size: 15))
            if session.options.size != nil {
                Button("Original") { session.choose(size: nil) }
                    .buttonStyle(.word(size: 15, color: AppColor.inkSoft))
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Size")
        .accessibilityValue("\(size.formatted(.number.precision(.fractionLength(0...1)))) points")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: change(1)
            case .decrement: change(-1)
            @unknown default: break
            }
        }
    }

    private func change(_ direction: Double) {
        let next = LineSize.step(from: size, by: direction)
        session.choose(size: abs(next - session.line.fontSize) < 0.01 ? nil : next)
        Haptics.selection()
    }
}

private struct ColorLine: View {
    let session: LineSession
    let pageColors: [UInt32]

    var body: some View {
        let current = session.options.color ?? session.line.color >> 8
        HStack(spacing: 0) {
            ForEach(LineColors.choices(original: session.line.color >> 8, page: pageColors), id: \.self) { color in
                Button { session.choose(color: color == session.line.color >> 8 ? nil : color) } label: {
                    Circle()
                        .fill(Color(rgb: color))
                        .overlay { Circle().strokeBorder(AppColor.ink.opacity(0.25), lineWidth: 1) }
                        .frame(width: 24, height: 24)
                        .padding(3)
                        .overlay { if color == current { Circle().strokeBorder(AppColor.accent, lineWidth: 1.5) } }
                        .frame(width: minimumTarget, height: minimumTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(LineColors.name(color))
                .accessibilityAddTraits(color == current ? .isSelected : [])
            }
        }
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double(rgb >> 16 & 0xFF) / 255, green: Double(rgb >> 8 & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }
}

/// Which part of the line stays where it is when its length changes. The engine judges that from the lines around it.
private struct AlignLine: View {
    let session: LineSession

    var body: some View {
        let current = session.options.anchor == .automatic ? session.plan?.anchor ?? .left : session.options.anchor
        HStack(spacing: 0) {
            ForEach([LineAnchor.left, .center, .right], id: \.self) { anchor in
                Button { session.choose(anchor) } label: {
                    Text(anchor == .left ? "Left" : anchor == .center ? "Centre" : "Right")
                        .font(AppFont.ui(15, weight: .medium, relativeTo: .subheadline))
                        .foregroundStyle(current == anchor ? AppColor.ink : AppColor.inkSoft)
                        .overlay(alignment: .bottom) { if current == anchor { AppColor.accent.frame(height: 1.5).offset(y: 3) } }
                        .frame(maxWidth: .infinity, minHeight: minimumTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(anchor == .left ? "Left edge stays in place" : anchor == .center ? "Centre stays in place" : "Right edge stays in place")
                .accessibilityAddTraits(current == anchor ? .isSelected : [])
            }
        }
    }
}
