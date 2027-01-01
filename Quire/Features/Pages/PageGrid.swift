import SwiftUI
import UIKit

/// The pages as a collection view: only what is on the screen exists, and the system moves pages under the finger,
/// scrolls at the edges and lifts several pages at once.
struct PageGrid: UIViewControllerRepresentable {
    let model: PagesModel
    let isNight: Bool
    let bookmarks: Set<Int>
    let currentPage: Int
    let insets: EdgeInsets
    let open: (PageItem) -> Void
    // Read here, so that SwiftUI notices when they change.
    let arrangement: PageArrangement
    let selection: Set<Int>
    let columns: Int
    let isEnabled: Bool

    func makeUIViewController(context: Context) -> PageGridController {
        let grid = PageGridController(model: model, isNight: isNight, reveal: model.takeRevealed() ?? currentPage)
        #if targetEnvironment(simulator)
        model.grid = grid
        #endif
        return grid
    }

    func updateUIViewController(_ grid: PageGridController, context: Context) {
        grid.open = open
        grid.bookmarks = bookmarks
        grid.currentPage = currentPage
        grid.show(
            arrangement, selection: selection, columns: columns, isNight: isNight, isEnabled: isEnabled,
            insets: UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        )
    }
}

final class PageGridController: UIViewController, UICollectionViewDelegate, UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    var open: ((PageItem) -> Void)?
    var bookmarks: Set<Int> = []
    var currentPage = 0
    private let model: PagesModel
    private var isNight: Bool
    /// Shown first.
    private var place: Int?
    /// Pages can be changed now.
    private var isEnabled = false
    private var items: [Int: PageItem] = [:]
    private var order: [Int] = []
    private var selection: Set<Int> = []
    private var columns = 0
    private var columnsBeforePinch = 3
    private var hasAppeared = false
    /// Where several pages would go.
    private let marker = UIView()

    private lazy var grid = UICollectionView(frame: .zero, collectionViewLayout: Self.layout(columns: 3))
    private lazy var data = makeDataSource()

    init(model: PagesModel, isNight: Bool, reveal place: Int) {
        self.model = model
        self.place = place
        self.isNight = isNight
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    override func loadView() {
        grid.backgroundColor = .clear
        grid.delegate = self
        grid.dragDelegate = self
        grid.dropDelegate = self
        grid.dragInteractionEnabled = true
        // Cells that were made ahead would appear as they were before a change.
        grid.isPrefetchingEnabled = false
        grid.reorderingCadence = .immediate
        grid.contentInsetAdjustmentBehavior = .never
        grid.alwaysBounceVertical = true
        grid.allowsMultipleSelection = true
        grid.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched)))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped)), twice = UITapGestureRecognizer(target: self, action: #selector(tappedTwice))
        twice.numberOfTapsRequired = 2
        for gesture in [tap, twice] {
            // Selecting a page doesn't wait for a second tap.
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesEnded = false
            grid.addGestureRecognizer(gesture)
        }
        marker.backgroundColor = UIColor(AppColor.accent)
        marker.isHidden = true
        marker.layer.zPosition = 1
        grid.addSubview(marker)
        view = grid
    }

    // MARK: Showing

    func show(
        _ arrangement: PageArrangement, selection: Set<Int>, columns: Int, isNight: Bool, isEnabled: Bool, insets: UIEdgeInsets
    ) {
        if grid.contentInset != insets {
            grid.contentInset = insets
            grid.verticalScrollIndicatorInsets = insets
        }
        let isNewlyEnabled = isEnabled != self.isEnabled
        self.isEnabled = isEnabled
        let animated = hasAppeared && !UIAccessibility.isReduceMotionEnabled
        if columns != self.columns {
            self.columns = columns
            grid.setCollectionViewLayout(Self.layout(columns: columns), animated: animated)
        }
        let before = items
        let looksDifferent = isNight != self.isNight || isNewlyEnabled || selection.isEmpty != self.selection.isEmpty
        let changedSelection = selection.symmetricDifference(self.selection)
        self.isNight = isNight
        self.selection = selection
        let moved = take(arrangement, animated: animated)
        for index in grid.indexPathsForVisibleItems {
            guard let id = data.itemIdentifier(for: index), let cell = grid.cellForItem(at: index) as? PageCell else { continue }
            if moved || looksDifferent || changedSelection.contains(id) || before[id] != items[id] { configure(cell, id: id) }
        }
        if let target = hasAppeared ? model.takeRevealed() : nil, order.indices.contains(target) {
            grid.scrollToItem(at: IndexPath(item: target, section: 0), at: .centeredVertically, animated: animated)
        }
        hasAppeared = true
    }

    /// The first place can only be found once the grid has its size.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let place, grid.bounds.height > 0, !order.isEmpty else { return }
        self.place = nil
        grid.scrollToItem(at: IndexPath(item: min(place, order.count - 1), section: 0), at: .centeredVertically, animated: false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        model.middle = grid.indexPathForItem(at: CGPoint(x: grid.bounds.midX, y: grid.bounds.midY))?.item ?? model.middle
    }

    /// Returns whether the order is a new one.
    @discardableResult
    private func take(_ arrangement: PageArrangement, animated: Bool) -> Bool {
        items = Dictionary(uniqueKeysWithValues: arrangement.items.map { ($0.id, $0) })
        let order = arrangement.items.map(\.id)
        guard order != self.order else { return false }
        self.order = order
        var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
        snapshot.appendSections([0])
        snapshot.appendItems(order)
        data.apply(snapshot, animatingDifferences: animated)
        return true
    }

    private func renumber() {
        for index in grid.indexPathsForVisibleItems {
            if let id = data.itemIdentifier(for: index), let cell = grid.cellForItem(at: index) as? PageCell { configure(cell, id: id) }
        }
    }

    #if targetEnvironment(simulator)
    func scrollForScreenshot(to page: Int) {
        grid.scrollToItem(at: IndexPath(item: page, section: 0), at: .centeredVertically, animated: false)
    }
    #endif

    private static func layout(columns: Int) -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { _, environment in
            // On its side the screen has room for more.
            let isWide = environment.container.contentSize.width > 600
            let count = isWide ? columns * 2 : columns
            let gap: CGFloat = columns > 4 ? Spacing.xs : Spacing.md
            let width = (environment.container.effectiveContentSize.width - 2 * Spacing.screen - CGFloat(count - 1) * gap) / CGFloat(count)
            let height = NSCollectionLayoutDimension.absolute((width * 1.414 + PageCell.labelHeight).rounded())
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1 / CGFloat(count)), heightDimension: .fractionalHeight(1)))
            let row = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: height), repeatingSubitem: item, count: count)
            row.interItemSpacing = .fixed(gap)
            let section = NSCollectionLayoutSection(group: row)
            section.interGroupSpacing = columns > 4 ? Spacing.sm : Spacing.lg
            section.contentInsets = .init(top: Spacing.lg, leading: Spacing.screen, bottom: Spacing.lg, trailing: Spacing.screen)
            return section
        }
    }

    private func makeDataSource() -> UICollectionViewDiffableDataSource<Int, Int> {
        let registration = UICollectionView.CellRegistration<PageCell, Int> { [weak self] cell, _, id in self?.configure(cell, id: id) }
        return .init(collectionView: grid) { grid, index, id in
            grid.dequeueConfiguredReusableCell(using: registration, for: index, item: id)
        }
    }

    private func configure(_ cell: PageCell, id: Int) {
        guard let item = items[id], let index = data.indexPath(for: id)?.item ?? order.firstIndex(of: id) else { return }
        var isBookmarked = false, isCurrent = false
        if case .page(0, let number) = item.origin {
            isBookmarked = bookmarks.contains(number)
            isCurrent = currentPage == number && selection.isEmpty
        }
        // A larger picture for larger sheets, in a few steps, so that pinching doesn't draw everything again.
        let points: CGFloat = columns <= 2 ? 240 : columns == 3 ? 130 : 90
        cell.show(item, number: index + 1, model: model, isNight: isNight, points: points, isSelected: selection.contains(id),
                  isCurrent: isCurrent, isBookmarked: isBookmarked)
        cell.accessibilityCustomActions = isEnabled ? actions(for: id, at: index) : nil
    }

    // MARK: VoiceOver

    private func actions(for id: Int, at index: Int) -> [UIAccessibilityCustomAction] {
        func action(_ name: String, _ perform: @escaping (PagesModel) -> Void) -> UIAccessibilityCustomAction {
            UIAccessibilityCustomAction(name: name) { [weak self] _ in
                guard let self, self.isEnabled else { return false }
                perform(self.model)
                self.follow(id)
                return true
            }
        }
        // With a selection, the actions are for all of it, as in the dock. It can change until then.
        let pages = { [weak self] () -> Set<Int> in self.map { $0.model.selection.contains(id) ? $0.model.selection : [id] } ?? [] }
        var result: [UIAccessibilityCustomAction] = []
        result.append(UIAccessibilityCustomAction(name: "Read this page") { [weak self] _ in
            guard let self, let item = self.items[id] else { return false }
            self.open?(item)
            return true
        })
        if index > 0 {
            result.append(action("Move earlier") { $0.move([id], before: index - 1) })
            result.append(action("Move to the beginning") { $0.move([id], before: 0) })
        }
        if index < order.count - 1 {
            result.append(action("Move later") { $0.move([id], before: index + 2) })
            result.append(action("Move to the end") { [count = order.count] in $0.move([id], before: count) })
        }
        result.append(action("Rotate") { $0.turn(pages()) })
        result.append(action("Duplicate") { $0.duplicate(pages()) })
        result.append(action("Delete") { $0.delete(pages()) })
        return result
    }

    /// VoiceOver stays with the page that was moved.
    private func follow(_ id: Int) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let index = self.data.indexPath(for: id) else { return }
            self.grid.scrollToItem(at: index, at: .centeredVertically, animated: false)
            self.grid.layoutIfNeeded()
            if let cell = self.grid.cellForItem(at: index) { UIAccessibility.post(notification: .layoutChanged, argument: cell) }
        }
    }

    // MARK: Touch

    func collectionView(_ grid: UICollectionView, shouldSelectItemAt index: IndexPath) -> Bool {
        if !model.isBusy, let id = data.itemIdentifier(for: index) { model.toggle(id) }
        return false  // The model keeps the selection.
    }

    @objc private func tappedTwice(_ gesture: UITapGestureRecognizer) {
        guard !model.isBusy, let index = grid.indexPathForItem(at: gesture.location(in: grid)), let id = data.itemIdentifier(for: index), let item = items[id] else { return }
        open?(item)
    }

    /// Beside the pages.
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        if grid.indexPathForItem(at: gesture.location(in: grid)) == nil, !model.isBusy { model.selectNone() }
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began: columnsBeforePinch = model.columns
        case .changed:
            let wanted = min(max(Int((CGFloat(columnsBeforePinch) / gesture.scale).rounded()), 1), 6)
            guard wanted != model.columns else { return }
            model.columns = wanted
            Haptics.selection()
        default: break
        }
    }

    // MARK: Dragging

    func collectionView(_ grid: UICollectionView, itemsForBeginning session: UIDragSession, at index: IndexPath) -> [UIDragItem] {
        guard isEnabled, let id = data.itemIdentifier(for: index) else { return [] }
        // A selected page takes the others along.
        let ids = selection.contains(id) ? [id] + order.filter { selection.contains($0) && $0 != id } : [id]
        session.localContext = self
        return ids.map(dragItem)
    }

    /// Pages tapped while others are in the air join them.
    func collectionView(_ grid: UICollectionView, itemsForAddingTo session: UIDragSession, at index: IndexPath, point: CGPoint) -> [UIDragItem] {
        guard let id = data.itemIdentifier(for: index), !session.items.contains(where: { $0.localObject as? Int == id }) else { return [] }
        return [dragItem(id)]
    }

    private func dragItem(_ id: Int) -> UIDragItem {
        // Empty: pages are only moved within the table.
        let item = UIDragItem(itemProvider: NSItemProvider())
        item.localObject = id
        return item
    }

    func collectionView(_ grid: UICollectionView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool { true }

    func collectionView(_ grid: UICollectionView, dragPreviewParametersForItemAt index: IndexPath) -> UIDragPreviewParameters? { previewParameters(at: index) }
    func collectionView(_ grid: UICollectionView, dropPreviewParametersForItemAt index: IndexPath) -> UIDragPreviewParameters? { previewParameters(at: index) }

    private func previewParameters(at index: IndexPath) -> UIDragPreviewParameters? {
        guard let cell = grid.cellForItem(at: index) as? PageCell else { return nil }
        let parameters = UIDragPreviewParameters()
        parameters.visiblePath = UIBezierPath(rect: cell.sheetFrame)
        parameters.backgroundColor = .clear
        return parameters
    }

    func collectionView(_ grid: UICollectionView, canHandle session: UIDropSession) -> Bool { session.localDragSession?.localContext as? PageGridController === self }

    func collectionView(_ grid: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath index: IndexPath?) -> UICollectionViewDropProposal {
        // The grid makes room for one page only, and refuses several. For those a line shows the place.
        guard session.items.count > 1 else {
            marker.isHidden = true
            return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
        }
        let gap = gap(at: session.location(in: grid))
        marker.isHidden = gap == nil
        if let gap { marker.frame = gap.line }
        return UICollectionViewDropProposal(operation: .move, intent: .unspecified)
    }

    func collectionView(_ grid: UICollectionView, dropSessionDidExit session: UIDropSession) { marker.isHidden = true }
    func collectionView(_ grid: UICollectionView, dropSessionDidEnd session: UIDropSession) { marker.isHidden = true }

    /// The place between two pages that is nearest to a point, as the index of the page behind it.
    private func gap(at point: CGPoint) -> (index: Int, line: CGRect)? {
        func distance(_ frame: CGRect) -> CGFloat {
            hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
        }
        let cells = grid.collectionViewLayout.layoutAttributesForElements(in: grid.bounds)?.filter { $0.representedElementCategory == .cell } ?? []
        guard let nearest = cells.min(by: { distance($0.frame) < distance($1.frame) }) else { return nil }
        let isBehind = point.x > nearest.frame.midX, frame = nearest.frame
        let x = isBehind ? frame.maxX + 5 : frame.minX - 7
        return (nearest.indexPath.item + (isBehind ? 1 : 0), CGRect(x: x, y: frame.minY, width: 2, height: frame.height - PageCell.labelHeight))
    }

    func collectionView(_ grid: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
        let ids = coordinator.items.compactMap { $0.dragItem.localObject as? Int }
        guard isEnabled, !ids.isEmpty else { return }
        let moved = Set(ids)
        if ids.count == 1 {
            // The place counts as if the page had already left its old one.
            let rest = order.filter { !moved.contains($0) }, place = min(coordinator.destinationIndexPath?.item ?? rest.count, rest.count)
            model.move(moved, before: place < rest.count ? order.firstIndex(of: rest[place]) ?? order.count : order.count)
        } else if let gap = gap(at: coordinator.session.location(in: grid)) {
            model.move(moved, before: gap.index)
        }
        // The pages land where they belong only if the grid knows their new places by now.
        take(model.arrangement, animated: !UIAccessibility.isReduceMotionEnabled)
        for item in coordinator.items {
            if let id = item.dragItem.localObject as? Int, let index = data.indexPath(for: id) { coordinator.drop(item.dragItem, toItemAt: index) }
        }
        renumber()
        Haptics.impact()
    }
}

/// One page on the light table. Every page stands on the same line, whatever its shape.
final class PageCell: UICollectionViewCell {
    static let labelHeight: CGFloat = 30

    private let sheet = UIView()
    private let picture = UIImageView()
    private let ribbon = UIView()
    private let number = UILabel()
    private let badge = UIView()
    private var size = CGSize(width: 1, height: 1.414)
    private var item: PageItem?
    private var shown = ""
    private var drawing: Task<Void, Never>?

    /// Where the page itself is, without its number.
    var sheetFrame: CGRect { sheet.frame }

    override init(frame: CGRect) {
        super.init(frame: frame)
        sheet.clipsToBounds = true
        sheet.addSubview(picture)
        sheet.addSubview(ribbon)
        ribbon.backgroundColor = AppColor.ribbon
        number.textAlignment = .center
        number.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: UIFont(name: "InstrumentSans-SemiBold", size: 13) ?? .systemFont(ofSize: 13), maximumPointSize: 20)
        badge.layer.cornerRadius = Radius.sm
        badge.layer.cornerCurve = .continuous
        [sheet, badge, number].forEach(contentView.addSubview)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

    override func prepareForReuse() {
        super.prepareForReuse()
        drawing?.cancel()
        picture.image = nil
        shown = ""
    }

    func show(
        _ item: PageItem, number index: Int, model: PagesModel, isNight: Bool, points: CGFloat, isSelected: Bool,
        isCurrent: Bool, isBookmarked: Bool
    ) {
        self.item = item
        let source = model.sourceSize(of: item) ?? CGSize(width: 1, height: 1.414)
        size = item.displayedSize(of: source)
        sheet.backgroundColor = isNight ? AppColor.nightPage : .white
        ribbon.isHidden = !isBookmarked
        number.text = "\(index)"

        let accent = UIColor(AppColor.accent)
        let isMarked = isSelected || isCurrent
        sheet.layer.borderWidth = isSelected ? 3 : isMarked ? 2 : 1
        sheet.layer.borderColor = (isMarked ? accent : UIColor(AppColor.hairline)).resolvedColor(with: traitCollection).cgColor
        // Not by colour alone: the number of a selected page sits on a filled badge.
        badge.backgroundColor = isSelected ? UIColor(AppColor.button) : .clear
        number.textColor = isSelected ? UIColor(AppColor.onButton) : isCurrent ? accent : UIColor(AppColor.inkSoft)
        setNeedsLayout()

        accessibilityLabel = "Page \(index)"
        accessibilityValue = [
            isCurrent ? "Being read" : nil, isBookmarked ? "Bookmarked" : nil, item.turn != 0 ? "Turned" : nil,
            item.crop != .unchanged && item.crop != .whole ? "Cropped" : nil
        ].compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = isSelected ? [.button, .selected] : .button
        accessibilityHint = isSelected ? "Takes it out of the selection" : "Selects this page"
        draw(item, source: source, model: model, isNight: isNight, points: points)
    }

    private func draw(_ item: PageItem, source size: CGSize, model: PagesModel, isNight: Bool, points: CGFloat) {
        guard case .page(let source, let page) = item.origin else {
            drawing?.cancel()
            picture.image = nil
            shown = "blank"
            return
        }
        // A cropped page needs more of its picture.
        let part = max(item.visibleArea.width, 0.1)
        let width = PageLayout.pixelWidth(for: size, width: points / part, scale: max(traitCollection.displayScale, 1), maxPixels: part < 1 ? 1_600_000 : 700_000)
        let key = "\(source) \(page) \(width) \(isNight)"
        guard key != shown else { return }
        shown = key
        drawing?.cancel()
        let pictures = model.sources[source].pictures
        if let image = pictures.recentPage(page, pixelWidth: width, isNight: isNight) {
            picture.image = UIImage(cgImage: image)
            return
        }
        drawing = Task { [weak self] in
            // Pages that only fly past aren't drawn.
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled, let image = try? await pictures.page(page, pixelWidth: width, isNight: isNight), !Task.isCancelled else { return }
            self?.picture.image = UIImage(cgImage: image)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let room = CGRect(x: 0, y: 0, width: contentView.bounds.width, height: contentView.bounds.height - Self.labelHeight)
        let aspect = PageLayout.aspect(size)
        let width = min(room.width, room.height / aspect), height = width * aspect
        sheet.frame = CGRect(x: (room.width - width) / 2, y: room.maxY - height, width: width, height: height).integral
        layoutPicture()
        ribbon.frame = CGRect(x: sheet.bounds.width - 14, y: 0, width: 6, height: 16)
        let text = number.sizeThatFits(CGSize(width: room.width, height: Self.labelHeight))
        let badgeWidth = min(max(text.width + 14, 28), room.width)
        number.frame = CGRect(x: 0, y: room.maxY + 5, width: room.width, height: Self.labelHeight - 7)
        badge.frame = CGRect(x: (room.width - badgeWidth) / 2, y: number.frame.minY, width: badgeWidth, height: number.frame.height)
    }

    /// Turns and cuts the source's picture, which is what storing will do to the page.
    private func layoutPicture() {
        guard let item else { return }
        picture.transform = .identity
        let sideways = item.turn % 180 != 0
        let window = sideways ? CGSize(width: sheet.bounds.height, height: sheet.bounds.width) : sheet.bounds.size
        picture.bounds = CGRect(origin: .zero, size: window)
        picture.center = CGPoint(x: sheet.bounds.midX, y: sheet.bounds.midY)
        picture.layer.contentsRect = item.visibleArea
        picture.transform = CGAffineTransform(rotationAngle: CGFloat(item.turn) * .pi / 180)
    }
}
