import SwiftUI

struct CoverView: View {
    let record: DocumentRecord
    let library: LibraryModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    // White pages glare in a dark room.
                    .overlay { Color.black.opacity(colorScheme == .dark ? 0.14 : 0) }
            } else {
                BlankCover(word: word)
            }
        }
        .aspectRatio(1 / aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: Radius.cover, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Radius.cover, style: .continuous).strokeBorder(AppColor.hairline, lineWidth: 1) }
        .task(id: "\(record.status) \(record.editedAt?.timeIntervalSince1970 ?? 0)") {
            guard record.status == .new || record.status == .ready else { return }
            let cover = await library.covers.cover(of: record, in: library.store)
            if !Task.isCancelled { image = cover }
        }
        .accessibilityHidden(true)
    }

    private var aspect: CGFloat {
        let known = image.map { $0.size.height / $0.size.width } ?? record.coverAspect.map { CGFloat($0) }
        // A receipt or a banner is shown whole, within reason.
        return min(max(known ?? 1.414, 0.4), 2.2)
    }

    private var word: String? {
        switch record.status {
        case .locked: return "Locked"
        case .unreadable: return "Unreadable"
        case .new, .ready: return nil
        }
    }
}

/// A sheet without a picture: still being drawn, or not drawable.
struct BlankCover: View {
    let word: String?

    var body: some View {
        AppColor.surface
            .overlay {
                if let word {
                    Text(word)
                        .font(AppFont.display(24, italic: true, relativeTo: .body))
                        .foregroundStyle(AppColor.inkSoft)
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .padding(Spacing.sm)
                }
            }
    }
}
