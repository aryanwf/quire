import SwiftUI

/// What the label above the keyboard shows. It can be swiped.
private enum LineTool: String, CaseIterable, Identifiable {
    case font, size, colour, align

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

/// Above the keyboard while a line is typed: the font, the consequences, and the end of it.
struct LineBar: View {
    let editing: LineEditing
    let session: LineSession
    let importFont: () -> Void
    @State private var tool = LineTool.font
    @State private var isForward = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isSaving: Bool { session.phase == .saving || session.phase == .closed }

    var body: some View {
        VStack(spacing: 0) {
            if verticalSizeClass == .compact {
                // On its side the phone is short, so everything goes in one row.
                HStack(spacing: Spacing.sm) {
                    cancel
                    tools.fixedSize()
                    content.frame(maxWidth: .infinity)
                    done
                }
            } else if typeSize.isAccessibilitySize {
                HStack { cancel; Spacer(); done }
                tools
                Hairline()
                content
            } else {
                HStack(spacing: Spacing.xs) {
                    cancel
                    tools.frame(maxWidth: .infinity)
                    done
                }
                Hairline()
                content
            }
            below
        }
        .padding(.horizontal, Spacing.md)
        .frame(maxWidth: verticalSizeClass == .compact ? .infinity : 520)
        .floatingSurface()
        .padding(.horizontal, Spacing.xs)
        .padding(.bottom, Spacing.xs)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .onChange(of: session.label) { old, new in
            // Never silently: VoiceOver hears every change of the font.
            guard old.source != new.source || old.isProblem != new.isProblem else { return }
            if new.isProblem {
                Haptics.warning()
                show(.font)
            }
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

    private var cancel: some View {
        Button("Cancel") { editing.cancel() }
            .buttonStyle(.word(size: 16, color: AppColor.inkSoft))
            .disabled(isSaving)
    }

    private var done: some View {
        Button(isSaving ? "Saving" : "Done") { editing.finish() }
            .buttonStyle(.word(size: 16, weight: .semibold, color: AppColor.accent))
            .disabled(isSaving || session.phase == .asking)
            .accessibilityHint("Puts the new text on the page")
    }

    private var tools: some View {
        HStack(spacing: 0) {
            ForEach(LineTool.allCases) { item in
                Button { show(item) } label: {
                    Text(item.title)
                        .font(AppFont.ui(15, weight: tool == item ? .semibold : .regular, relativeTo: .subheadline))
                        .foregroundStyle(tool == item ? AppColor.ink : AppColor.inkSoft)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, Spacing.xs)
                        .frame(maxWidth: .infinity, minHeight: minimumTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(tool == item ? .isSelected : [])
            }
        }
        .disabled(isSaving)
    }

    private func show(_ next: LineTool) {
        guard next != tool, let from = LineTool.allCases.firstIndex(of: tool), let to = LineTool.allCases.firstIndex(of: next) else { return }
        isForward = to > from
        withAppAnimation { tool = next }
    }

    private func turn(by step: Int) {
        guard let index = LineTool.allCases.firstIndex(of: tool), LineTool.allCases.indices.contains(index + step) else { return }
        show(LineTool.allCases[index + step])
        Haptics.selection()
    }

    private var content: some View {
        Group {
            switch tool {
            case .font: FontLine(label: session.label, importFont: importFont)
            case .size: SizeLine(session: session)
            case .colour: ColorLine(session: session, pageColors: editing.pageColors)
            case .align: AlignLine(session: session)
            }
        }
        .frame(maxWidth: .infinity, minHeight: minimumTarget)
        .id(tool)
        .appTransition(.asymmetric(
            insertion: .move(edge: isForward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: isForward ? .leading : .trailing).combined(with: .opacity)
        ))
        .clipped()
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 20).onEnded { value in
            guard abs(value.translation.width) > abs(value.translation.height) else { return }
            turn(by: value.translation.width < 0 ? 1 : -1)
        })
        .disabled(isSaving)
    }

    // MARK: Below the label

    /// Only what there is to say: a question, a refusal, fonts to choose from, or what the edit brings with it.
    @ViewBuilder
    private var below: some View {
        if session.phase == .asking {
            Hairline()
            VStack(alignment: .leading, spacing: 0) {
                sentence(session.notes.filter(\.needsConsent).map(\.text).joined(separator: " "))
                HStack {
                    Button("Keep typing") { session.reconsider() }
                        .buttonStyle(.word(size: 16))
                    Spacer()
                    Button("Apply anyway") { editing.finish(accepting: true) }
                        .buttonStyle(.word(size: 16, weight: .semibold, color: AppColor.accent))
                }
            }
        } else if let refusal = session.refusal {
            Hairline()
            sentence(refusal, color: AppColor.accent)
        } else {
            if tool == .font, session.label.isProblem || session.plan?.step == .matched {
                Hairline()
                MatchLine(session: session, importFont: importFont)
            }
            if let note = editing.fontNote, tool == .font {
                sentence(note)
            }
            if !session.notes.isEmpty {
                Hairline()
                sentence(session.notes.map(\.text).joined(separator: " "))
            }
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

/// "Garamond Premier – Original".
private struct FontLine: View {
    let label: FontLabel
    let importFont: () -> Void

    var body: some View {
        if label.action == .importFont {
            Button(action: importFont) { text }.buttonStyle(.plain)
        } else {
            text
        }
    }

    private var text: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                Text(label.font).foregroundStyle(AppColor.ink)
                Text(" – ").foregroundStyle(AppColor.inkSoft)
                source
            }
            .lineLimit(1)
            VStack(spacing: 0) {
                Text(label.font).foregroundStyle(AppColor.ink).lineLimit(1).minimumScaleFactor(0.7)
                source.lineLimit(1).minimumScaleFactor(0.7)
            }
        }
        .font(AppFont.ui(15, weight: .medium, relativeTo: .subheadline))
        .frame(maxWidth: .infinity, minHeight: minimumTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Font")
        .accessibilityValue(label.text)
    }

    private var source: some View {
        Text(label.source).foregroundStyle(label.isProblem ? AppColor.accent : AppColor.inkSoft)
    }
}

/// The closest fonts, best first. Choosing one shows it on the page; nothing is changed before "Done".
private struct MatchLine: View {
    let session: LineSession
    let importFont: () -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.lg) {
                ForEach(session.candidates) { candidate in
                    let isChosen = session.options.match == candidate.face
                    Button { session.choose(isChosen ? nil : candidate.face) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(candidate.face.fullName)
                                .foregroundStyle(candidate.isAllowed ? AppColor.ink : AppColor.inkSoft)
                                .overlay(alignment: .bottom) { if isChosen { AppColor.accent.frame(height: 1.5).offset(y: 2) } }
                            if let remark = remark(candidate) {
                                Text(remark).font(AppFont.ui(12, relativeTo: .caption)).foregroundStyle(AppColor.inkSoft)
                            }
                        }
                        .frame(minHeight: minimumTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!candidate.isAllowed)
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                    .accessibilityHint("Shows the missing letters in this font")
                }
                Button("Import a font", action: importFont)
                    .buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
            }
            .font(AppFont.ui(15, weight: .medium, relativeTo: .subheadline))
            .fixedSize(horizontal: true, vertical: false)
        }
        .scrollIndicators(.hidden)
    }

    private func remark(_ candidate: FontCandidate) -> String? {
        if !candidate.isAllowed { return "Its maker doesn't allow this" }
        if !candidate.coversAllLetters { return "Lacks some of the letters" }
        return candidate == session.candidates.first ? "Closest" : nil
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
        ScrollView(.horizontal) {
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
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
        .defaultScrollAnchor(.leading)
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
