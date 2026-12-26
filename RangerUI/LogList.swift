import SwiftUI

/// A lazy stack only estimates the height of the lines that it did not show, and on iOS 26 it can stop at the estimated end without any line.
struct LogList: UIViewRepresentable {
    let lines: [ContainerLogs.Line]
    let failures: [String]
    let namesContainers: Bool
    @Binding var followsEnd: Bool
    let copy: (ContainerLogs.Line) -> Void

    func makeUIView(context: Context) -> LogListView { LogListView(namesContainers: namesContainers) }

    func updateUIView(_ list: LogListView, context: Context) {
        list.copy = copy
        list.onFollow = { followsEnd = $0 }
        list.show(lines, failures: failures, namesContainers: namesContainers, following: followsEnd, animated: context.transaction.animation != nil)
    }
}

final class LogListView: UICollectionView, UICollectionViewDelegateFlowLayout {
    private static let margin: CGFloat = 16
    private static let padding: CGFloat = 14
    private static let edge: CGFloat = 8

    var copy: (ContainerLogs.Line) -> Void = { _ in }
    var onFollow: (Bool) -> Void = { _ in }
    private var namesContainers: Bool
    private let flow = LogLayout()
    private let ruler = LogCell.makeLabel()
    private let card = UIView()
    private var notice: UIView?
    private var lines: [ContainerLogs.Line] = []
    private var failures: [String] = []
    private var heights: [ContainerLogs.Line: CGFloat] = [:]
    private lazy var style = LogStyle(traitCollection)
    private var follows = true
    private var isUpdating = false
    private var isReturningToEnd = false
    private var pageSize = CGSize.zero
    private var measuredWidth: CGFloat = 0
    private var offset: CGFloat = 0
    /// New lines can move the end while a finger holds the page. Only a scroll up from this end stops the following.
    private var followedEnd: CGFloat = 0
    private lazy var source = UICollectionViewDiffableDataSource<Int, ContainerLogs.Line>(collectionView: self) { [unowned self] _, path, line in
        let cell = dequeueReusableCell(withReuseIdentifier: "line", for: path)
        guard let label = (cell as? LogCell)?.label else { return cell }
        label.attributedText = style.text(of: line, namesContainer: namesContainers)
        label.accessibilityLabel = [line.followsGap ? ContainerLogs.gap : nil, namesContainers ? line.container : nil, line.text]
            .compactMap { $0 }.joined(separator: ", ")
        label.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Copy line") { [unowned self] _ in copy(line); return true }]
        return cell
    }

    private var end: CGFloat { max(contentSize.height - bounds.height, 0) }
    /// `isDragging` can stay true while the page decelerates.
    private var isHeld: Bool { isDragging && !isDecelerating }

    init(namesContainers: Bool) {
        self.namesContainers = namesContainers
        super.init(frame: .zero, collectionViewLayout: flow)
        flow.minimumLineSpacing = 6
        backgroundColor = .clear
        alwaysBounceVertical = true
        keyboardDismissMode = .onDrag
        contentInsetAdjustmentBehavior = .never
        register(LogCell.self, forCellWithReuseIdentifier: "line")
        card.backgroundColor = UIColor(.panel)
        card.layer.cornerRadius = 18
        card.layer.cornerCurve = .continuous
        card.layer.zPosition = -1
        addSubview(card)
        delegate = self
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]) { (list: Self, _) in
            list.update {
                list.style = LogStyle(list.traitCollection)
                list.measure()
                list.reloadData()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ lines: [ContainerLogs.Line], failures: [String], namesContainers: Bool, following: Bool, animated: Bool) {
        let returnsToEnd = following && !follows
        if namesContainers != self.namesContainers {
            update {
                self.namesContainers = namesContainers
                measure()
                reloadData()
            }
        }
        if lines != self.lines || failures != self.failures {
            update {
                if failures != self.failures {
                    self.failures = failures
                    layoutNotice()
                    flow.invalidateLayout()
                }
                self.lines = lines
                var snapshot = NSDiffableDataSourceSnapshot<Int, ContainerLogs.Line>()
                snapshot.appendSections([0])
                snapshot.appendItems(lines)
                source.apply(snapshot, animatingDifferences: false)
            }
            if heights.count > 2 * ContainerLogs.limitWhileReading { heights = [:] }
        }
        follows = following
        if returnsToEnd { scrollToEnd(animated: animated) }
    }

    override func layoutSubviews() {
        // UIKit moves the page before the layout of a new size, so the last offset gives the place of the lines.
        let held = bounds.size == pageSize || isUpdating ? nil : visibleLines(at: offset)
        if bounds.width != measuredWidth { measure() }
        super.layoutSubviews()
        let top = flow.sectionInset.top - Self.padding
        card.frame = CGRect(x: Self.margin, y: top, width: bounds.width - 2 * Self.margin, height: contentSize.height - Self.edge - top)
        if let held {
            pageSize = bounds.size
            followEndOrHold(held)
        } else if !isUpdating {
            if end - contentOffset.y < 24 {
                followedEnd = end
                setFollows(true)
            } else if !isReturningToEnd, contentOffset.y < min(offset, followedEnd - 24) {
                setFollows(false)
            }
            offset = contentOffset.y
        }
    }

    private func setFollows(_ value: Bool) {
        guard value != follows else { return }
        follows = value
        onFollow(value)
    }

    /// An update of the lines moves the page itself, and that is not a scroll by the user.
    private func update(_ change: () -> Void) {
        let held = visibleLines(at: contentOffset.y)
        isUpdating = true
        change()
        layoutIfNeeded()
        isUpdating = false
        followEndOrHold(held)
    }

    private func visibleLines(at offset: CGFloat) -> [(line: ContainerLogs.Line, top: CGFloat)] {
        indexPathsForVisibleItems.sorted().compactMap { path in
            guard let line = source.itemIdentifier(for: path), let cell = cellForItem(at: path) else { return nil }
            return (line, cell.frame.minY - offset)
        }
    }

    private func followEndOrHold(_ held: [(line: ContainerLogs.Line, top: CGFloat)]) {
        if follows {
            if !isHeld {
                scrollToEnd(animated: isReturningToEnd)
            } else if end < followedEnd {
                followedEnd = end
                contentOffset.y = min(contentOffset.y, end)
            }
        } else if !held.isEmpty {
            let top = held.lazy.compactMap { [self] row in
                source.indexPath(for: row.line).flatMap { layoutAttributesForItem(at: $0) }.map { $0.frame.minY - row.top }
            }.first ?? 0
            let place = CGPoint(x: 0, y: max(min(top, end), 0))
            if contentOffset.y > end {
                // UIKit starts a scroll to the end if the lines become shorter than the place of the page. This call stops it.
                setContentOffset(place, animated: false)
            } else if abs(top - contentOffset.y) > 0.5 {
                contentOffset = place
            }
            // The change can put the page at the end without a move, and only a layout starts the following.
            setNeedsLayout()
        }
        offset = contentOffset.y
    }

    /// The call also stops a movement that still runs, so it is necessary when the page is already at the end.
    private func scrollToEnd(animated: Bool) {
        followedEnd = end
        let moves = animated && abs(end - contentOffset.y) > 0.5
        setContentOffset(CGPoint(x: 0, y: end), animated: moves)
        // The end of an animation that this call replaces clears the flag.
        isReturningToEnd = moves
    }

    private func measure() {
        measuredWidth = bounds.width
        heights = [:]
        layoutNotice()
        flow.invalidateLayout()
    }

    private func layoutNotice() {
        notice?.removeFromSuperview()
        notice = nil
        var top = Self.edge
        if !failures.isEmpty {
            let view = UIHostingConfiguration { LogsNotice(failures: failures) }.margins(.all, 0).makeContentView()
            let size = CGSize(width: bounds.width - 2 * Self.margin, height: UIView.layoutFittingCompressedSize.height)
            let height = view.systemLayoutSizeFitting(size, withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
            view.frame = CGRect(x: Self.margin, y: top, width: size.width, height: height)
            addSubview(view)
            notice = view
            top += height + 10
        }
        let side = Self.margin + Self.padding
        flow.sectionInset = UIEdgeInsets(top: top + Self.padding, left: side, bottom: Self.padding + Self.edge, right: side)
    }

    func collectionView(_ view: UICollectionView, layout: UICollectionViewLayout, sizeForItemAt path: IndexPath) -> CGSize {
        let width = max(bounds.width - 2 * (Self.margin + Self.padding), 1)
        guard bounds.width > 0, let line = source.itemIdentifier(for: path) else { return CGSize(width: width, height: 1) }
        if let height = heights[line] { return CGSize(width: width, height: height) }
        ruler.attributedText = style.text(of: line, namesContainer: namesContainers)
        let height = ruler.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        heights[line] = height
        return CGSize(width: width, height: height)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard isReturningToEnd else { return }
        isReturningToEnd = false
        setContentOffset(contentOffset, animated: false)
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        isReturningToEnd = false
        return true
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { returnToFollowedEnd() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { returnToFollowedEnd() }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { isReturningToEnd = false }

    private func returnToFollowedEnd() {
        if follows { scrollToEnd(animated: true) }
    }

    func collectionView(_ view: UICollectionView, contextMenuConfigurationForItemsAt paths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard let line = paths.first.flatMap(source.itemIdentifier) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, actionProvider: { [unowned self] _ in
            UIMenu(children: [UIAction(title: "Copy line", image: UIImage(systemName: "doc.on.doc")) { [unowned self] _ in copy(line) }])
        })
    }

    func collectionView(_ view: UICollectionView, contextMenuConfiguration menu: UIContextMenuConfiguration,
                        highlightPreviewForItemAt path: IndexPath) -> UITargetedPreview? { preview(of: path) }

    func collectionView(_ view: UICollectionView, contextMenuConfiguration menu: UIContextMenuConfiguration,
                        dismissalPreviewForItemAt path: IndexPath) -> UITargetedPreview? { preview(of: path) }

    private func preview(of path: IndexPath) -> UITargetedPreview? {
        guard let cell = cellForItem(at: path) as? LogCell else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = card.backgroundColor
        parameters.visiblePath = UIBezierPath(roundedRect: cell.bounds.insetBy(dx: -8, dy: -8), cornerRadius: 10)
        return UITargetedPreview(view: cell.label, parameters: parameters)
    }
}

private final class LogLayout: UICollectionViewFlowLayout {
    /// Without this, UIKit compares the old line widths with a narrower page and logs a warning for each line.
    override func invalidationContext(forBoundsChange bounds: CGRect) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange: bounds)
        if bounds.width != collectionView?.bounds.width {
            (context as? UICollectionViewFlowLayoutInvalidationContext)?.invalidateFlowLayoutDelegateMetrics = true
        }
        return context
    }
}

private struct LogStyle {
    private let line: [NSAttributedString.Key: Any]
    private let container: [NSAttributedString.Key: Any]
    private let gap: [NSAttributedString.Key: Any]

    init(_ traits: UITraitCollection) {
        let caption = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits)
        let small = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traits).pointSize, weight: .semibold)
        // Without a paragraph style of its own, the label cuts the last paragraph after one row.
        func paragraph(spaceAfter points: CGFloat) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.lineBreakStrategy = .standard
            style.paragraphSpacing = points
            return style
        }
        let monospaced = caption.fontDescriptor.withDesign(.monospaced).map { UIFont(descriptor: $0, size: 0) } ?? caption
        line = [.font: monospaced, .foregroundColor: UIColor.label, .paragraphStyle: paragraph(spaceAfter: 0)]
        container = [.font: small, .foregroundColor: UIColor(.action), .paragraphStyle: paragraph(spaceAfter: 1)]
        gap = [.font: small, .foregroundColor: UIColor(.orange), .paragraphStyle: paragraph(spaceAfter: 5)]
    }

    func text(of line: ContainerLogs.Line, namesContainer: Bool) -> NSAttributedString {
        let text = NSMutableAttributedString()
        if line.followsGap { text.append(NSAttributedString(string: ContainerLogs.gap + "\n", attributes: gap)) }
        if namesContainer { text.append(NSAttributedString(string: line.container + "\n", attributes: container)) }
        text.append(NSAttributedString(string: line.text.isEmpty ? " " : line.text, attributes: self.line))
        return text
    }
}

private final class LogCell: UICollectionViewCell {
    let label = makeLabel()

    static func makeLabel() -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        return label
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.frame = contentView.bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
