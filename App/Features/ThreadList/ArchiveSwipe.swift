import DesignSystem
import UIKit

/// Decides when a row being swiped sideways is far enough across to be archived.
struct ArchiveSwipeTracker {
    /// How far the row moves before the whole icon, with its margins, is uncovered.
    static let armDistance: CGFloat = 68
    /// Moving back this far under `armDistance` disarms. The gap stops a finger resting on the line from flickering.
    private static let disarmSlack: CGFloat = 10
    /// A release moving back towards the start at this speed (points per second) cancels.
    private static let cancelVelocity: CGFloat = 250

    private(set) var isArmed = false

    /// Returns `true` when this movement armed or disarmed the swipe.
    mutating func update(offset: CGFloat) -> Bool {
        let threshold = isArmed ? Self.armDistance - Self.disarmSlack : Self.armDistance
        let nextArmed = abs(offset) >= threshold
        defer { isArmed = nextArmed }
        return nextArmed != isArmed
    }

    func shouldArchive(offset: CGFloat, velocity: CGFloat) -> Bool {
        let outwardVelocity = offset < 0 ? -velocity : velocity
        return isArmed && outwardVelocity > -Self.cancelVelocity
    }
}

/// Sits still behind a thread row. As the row slides away it uncovers the archive icon, then the word "Archive".
final class ArchiveSwipeRevealView: UIView {
    private static let iconSide: CGFloat = 28

    private let iconView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 19, weight: .semibold)
        let view = UIImageView(image: UIImage(systemName: "archivebox.fill", withConfiguration: config))
        view.contentMode = .center
        return view
    }()

    private let titleLabel: UILabel = {
        let label = UILabel()
        label.text = "Archive"
        label.font = Typography.UIKit.sender(isUnread: true)
        label.textColor = ThemePalette.UIKit.onSwipeAction
        return label
    }()

    /// Whether the row is moving right, uncovering this view's left side.
    var isOnLeft = true {
        didSet { if oldValue != isOnLeft { setNeedsLayout() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        clipsToBounds = true
        accessibilityElementsHidden = true
        addSubview(iconView)
        addSubview(titleLabel)
        applyColors(isArmed: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        titleLabel.font = Typography.UIKit.sender(isUnread: true)
        let titleSize = titleLabel.intrinsicContentSize
        let iconCenter = ArchiveSwipeTracker.armDistance / 2
        // The title starts where the row's edge is when the swipe arms, so it only ever shows on green.
        let titleCenter = ArchiveSwipeTracker.armDistance + titleSize.width / 2
        // Bounds and center rather than frame, because the icon may be mid-pop.
        iconView.bounds.size = CGSize(width: Self.iconSide, height: Self.iconSide)
        iconView.center = CGPoint(x: isOnLeft ? iconCenter : bounds.width - iconCenter, y: bounds.midY)
        titleLabel.bounds.size = titleSize
        titleLabel.center = CGPoint(x: isOnLeft ? titleCenter : bounds.width - titleCenter, y: bounds.midY)
    }

    func setArmed(_ isArmed: Bool, animated: Bool) {
        guard animated else {
            applyColors(isArmed: isArmed)
            return
        }
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.applyColors(isArmed: isArmed)
        }
        guard isArmed, !UIAccessibility.isReduceMotionEnabled else { return }
        iconView.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
        UIView.animate(springDuration: 0.35, bounce: 0.4, options: [.allowUserInteraction]) {
            self.iconView.transform = .identity
        }
    }

    private func applyColors(isArmed: Bool) {
        backgroundColor = isArmed ? ThemePalette.UIKit.swipeArchive : ThemePalette.UIKit.badgeBackground
        iconView.tintColor = isArmed ? ThemePalette.UIKit.onSwipeAction : ThemePalette.UIKit.textSecondary
    }
}

/// Lets a thread row be swiped left or right to archive it.
@MainActor
final class ArchiveSwipeController: NSObject, UIGestureRecognizerDelegate {
    private struct Drag {
        let cell: ThreadListCell
        let threadId: String
        let startOffset: CGFloat
        var tracker = ArchiveSwipeTracker()
    }

    /// Called once the thread's row has slid off screen.
    var onArchive: ((_ threadId: String) -> Void)?

    /// Turning this off mid-swipe slides the row back.
    var isEnabled: Bool {
        get { pan.isEnabled }
        set { if pan.isEnabled != newValue { pan.isEnabled = newValue } }
    }

    private let pan = UIPanGestureRecognizer()
    private weak var collectionView: UICollectionView?
    private let haptic: UIImpactFeedbackGenerator
    private var drag: Drag?

    init(collectionView: UICollectionView) {
        self.collectionView = collectionView
        haptic = UIImpactFeedbackGenerator(style: .light, view: collectionView)
        super.init()
        pan.maximumNumberOfTouches = 1
        pan.allowedScrollTypesMask = .continuous
        pan.delegate = self
        pan.addTarget(self, action: #selector(handlePan))
        collectionView.addGestureRecognizer(pan)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        let velocity = pan.velocity(in: collectionView)
        guard abs(velocity.x) > abs(velocity.y), let cell = cellUnderTouch() else { return false }
        return cell.threadId != nil && !cell.isSwipedAway
    }

    private func cellUnderTouch() -> ThreadListCell? {
        guard let collectionView,
              let indexPath = collectionView.indexPathForItem(at: pan.location(in: collectionView))
        else { return nil }
        return collectionView.cellForItem(at: indexPath) as? ThreadListCell
    }

    @objc private func handlePan() {
        switch pan.state {
        case .began:
            guard let cell = cellUnderTouch(), let threadId = cell.threadId else { return }
            // The row may still be sliding back from the last swipe, so pick it up where it is.
            drag = Drag(cell: cell, threadId: threadId, startOffset: cell.grabSwipe())
            pan.setTranslation(.zero, in: collectionView)
            haptic.prepare()
            updateDrag()
        case .changed:
            updateDrag()
        case .ended:
            finishDrag(canArchive: true)
        case .cancelled, .failed:
            finishDrag(canArchive: false)
        default:
            break
        }
    }

    private func updateDrag() {
        // The cell shows another thread if this one left the list during the swipe.
        guard var current = drag, current.cell.threadId == current.threadId else { return }
        let offset = current.startOffset + pan.translation(in: collectionView).x
        let armedChanged = current.tracker.update(offset: offset)
        current.cell.setSwipeOffset(offset)
        if armedChanged {
            current.cell.setSwipeArmed(current.tracker.isArmed)
            if current.tracker.isArmed {
                haptic.impactOccurred()
                haptic.prepare()
            }
        }
        drag = current
    }

    private func finishDrag(canArchive: Bool) {
        guard let current = drag else { return }
        drag = nil
        let cell = current.cell
        let threadId = current.threadId
        guard cell.threadId == threadId else { return }

        let velocity = pan.velocity(in: collectionView).x
        guard canArchive, current.tracker.shouldArchive(offset: cell.swipeOffset, velocity: velocity) else {
            cell.slideBack(velocity: velocity)
            return
        }
        cell.slideAway(velocity: velocity) { [weak self] in
            self?.onArchive?(threadId)
        }
    }
}
