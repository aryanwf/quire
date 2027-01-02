import SwiftUI

/// Takes the place of the reading tools in the dock while lines can be chosen: one sentence, and the way back once
/// there is something to go back to.
struct EditDock: View {
    let editing: LineEditing
    let showHistory: () -> Void
    let unlock: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.md) {
                note.lineLimit(3).frame(minWidth: 120)
                buttons
            }
            VStack(alignment: .leading, spacing: 0) {
                note.padding(.top, Spacing.sm)
                HStack(spacing: Spacing.lg) { buttons }
            }
        }
        .padding(.horizontal, Spacing.md)
        .frame(minHeight: minimumTarget)
    }

    private var note: some View {
        Text(editing.isStoring ? "Saving…" : editing.note)
            .font(AppFont.ui(15, relativeTo: .subheadline))
            .foregroundStyle(AppColor.inkSoft)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.updatesFrequently)
    }

    @ViewBuilder
    private var buttons: some View {
        if editing.isRestricted {
            Button("Unlock", action: unlock)
                .buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
        } else if editing.editor != nil {
            if editing.steps.canUndo {
                Button("Undo") { editing.undo() }
                    .buttonStyle(.word(size: 15))
                    // Further taps are further steps.
                    .disabled(editing.isStoring && !editing.isTravelling)
            }
            if editing.steps.canRedo {
                Button("Redo") { editing.redo() }
                    .buttonStyle(.word(size: 15))
                    .disabled(editing.isStoring && !editing.isTravelling)
            }
            if editing.hasHistory {
                Menu("More") {
                    if editing.canCompare { Button("Show the page before my edits") { editing.compare(true) } }
                    Button("Earlier versions", action: showHistory)
                }
                .menuStyle(.button)
                .buttonStyle(.word(size: 15))
                .disabled(editing.isStoring)
            }
        }
    }
}

/// A sentence next to the place it is about.
struct CalloutView: View {
    let callout: LineEditing.Callout
    /// Kept free at the top and the bottom.
    let insets: EdgeInsets
    let isRestricted: Bool
    let unlock: () -> Void
    let dismiss: () -> Void

    var body: some View {
        NextToPoint(point: callout.point, insets: insets) {
            VStack(alignment: .leading, spacing: 0) {
                Text(callout.text)
                    .font(AppFont.ui(15, relativeTo: .subheadline))
                    .foregroundStyle(AppColor.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, Spacing.sm)
                if isRestricted {
                    Button("Enter the owner password", action: unlock)
                        .buttonStyle(.word(size: 15, weight: .semibold, color: AppColor.accent))
                }
            }
            .padding(.horizontal, Spacing.md)
            .floatingSurface(in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous), isSolid: true)
            .onTapGesture(perform: dismiss)
            .accessibilityElement(children: .contain)
            .accessibilityAction(.escape, dismiss)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
    }
}

/// Above a point, or below it where there is no room, and always inside the screen.
struct NextToPoint: Layout {
    let point: CGPoint
    let insets: EdgeInsets

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let margin = Spacing.md, distance: CGFloat = 28
        let wanted = ProposedViewSize(width: min(320, bounds.width - 2 * margin), height: nil)
        for subview in subviews {
            let size = subview.sizeThatFits(wanted)
            let x = min(max(point.x - size.width / 2, margin), max(bounds.width - size.width - margin, margin))
            let top = insets.top + Spacing.xs, bottom = bounds.height - insets.bottom - Spacing.xs - size.height
            var y = point.y - distance - size.height
            if y < top { y = point.y + distance }
            y = min(max(y, top), max(bottom, top))
            subview.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(size))
        }
    }
}
