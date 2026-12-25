import DesignSystem
import UIKit

/// High-performance, pure-UIKit `UICollectionViewListCell` built for 120Hz scrolling.
/// Uses exclusively `ThemePalette.UIKit` and `Typography.UIKit` tokens.
final class ThreadListCell: UICollectionViewListCell {
    static let avatarSize: CGFloat = 36
    static let unreadDotDiameter: CGFloat = 8
    static let textLeadingInset: CGFloat = 66

    private static let selectedCheckmarkImage: UIImage? = {
        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)
        return UIImage(systemName: "checkmark", withConfiguration: config)
    }()

    // MARK: - Subviews

    /// Holds the whole row, so that a swipe can slide it off `swipeRevealView`.
    private let slidingView: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    private let swipeRevealView = ArchiveSwipeRevealView()
    /// Whether the row has been swiped off screen and is waiting to be removed from the list.
    private(set) var isSwipedAway = false

    private let unreadDotView: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.backgroundColor = ThemePalette.UIKit.unreadIndicator
        v.layer.cornerRadius = unreadDotDiameter / 2
        v.isAccessibilityElement = false
        return v
    }()

    private let avatarContainer: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.layer.cornerRadius = avatarSize / 2
        v.clipsToBounds = true
        v.isAccessibilityElement = false
        return v
    }()

    private let avatarCircleView: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.layer.cornerRadius = avatarSize / 2
        v.layer.borderWidth = DesignMetrics.hairlineWidth
        v.isAccessibilityElement = false
        return v
    }()

    private let avatarInitialsLabel: UILabel = {
        let lbl = UILabel()
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.textAlignment = .center
        lbl.adjustsFontSizeToFitWidth = true
        lbl.minimumScaleFactor = 0.75
        lbl.isAccessibilityElement = false
        return lbl
    }()

    /// The sender's picture, covering the initials when there is one.
    private let avatarImageView: UIImageView = {
        let iv = UIImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.layer.cornerRadius = avatarSize / 2
        iv.isHidden = true
        iv.isAccessibilityElement = false
        return iv
    }()
    private var avatarRequest: AvatarRequest?
    private var avatarTask: Task<Void, Never>?

    private let selectionBadgeView: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.layer.cornerRadius = avatarSize / 2
        v.isHidden = true
        v.alpha = 0
        v.isAccessibilityElement = false
        return v
    }()

    private let selectionCheckmarkImageView: UIImageView = {
        let iv = UIImageView(image: selectedCheckmarkImage)
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.contentMode = .scaleAspectFit
        iv.tintColor = ThemePalette.UIKit.onAccent
        iv.isHidden = true
        iv.isAccessibilityElement = false
        return iv
    }()

    private let senderLabel: UILabel = {
        let lbl = UILabel()
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.numberOfLines = 1
        lbl.lineBreakMode = .byTruncatingTail
        lbl.textColor = ThemePalette.UIKit.textPrimary
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        lbl.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return lbl
    }()

    private let countBadgeContainer: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.backgroundColor = ThemePalette.UIKit.badgeBackground
        v.layer.cornerRadius = DesignMetrics.radiusXS + 2
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        return v
    }()

    private let countBadgeLabel: UILabel = {
        let lbl = UILabel()
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = Typography.UIKit.badge
        lbl.textColor = ThemePalette.UIKit.badgeText
        lbl.textAlignment = .center
        lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
        lbl.setContentHuggingPriority(.required, for: .horizontal)
        return lbl
    }()

    private let pinImageView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let iv = UIImageView(image: UIImage(systemName: "pin.fill", withConfiguration: config))
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.tintColor = ThemePalette.UIKit.pinHighlight
        iv.contentMode = .scaleAspectFit
        iv.isHidden = true
        iv.setContentCompressionResistancePriority(.required, for: .horizontal)
        iv.setContentHuggingPriority(.required, for: .horizontal)
        return iv
    }()

    private let attachmentImageView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        let iv = UIImageView(image: UIImage(systemName: "paperclip", withConfiguration: config))
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.tintColor = ThemePalette.UIKit.textTertiary
        iv.contentMode = .scaleAspectFit
        iv.isHidden = true
        iv.setContentCompressionResistancePriority(.required, for: .horizontal)
        iv.setContentHuggingPriority(.required, for: .horizontal)
        return iv
    }()

    private let timestampLabel: UILabel = {
        let lbl = UILabel()
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = Typography.UIKit.timestamp
        lbl.textColor = ThemePalette.UIKit.textTertiary
        lbl.textAlignment = .right
        lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
        lbl.setContentHuggingPriority(.required, for: .horizontal)
        return lbl
    }()

    private let subjectLabel: UILabel = {
        let lbl = UILabel()
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.numberOfLines = 1
        lbl.lineBreakMode = .byTruncatingTail
        lbl.textColor = ThemePalette.UIKit.textPrimary
        return lbl
    }()

    private let previewLabel: UILabel = {
        let lbl = UILabel()
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.numberOfLines = 2
        lbl.lineBreakMode = .byTruncatingTail
        lbl.font = Typography.UIKit.previewSnippet
        lbl.textColor = ThemePalette.UIKit.textSecondary
        return lbl
    }()

    private let labelsStackView: UIStackView = {
        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = DesignMetrics.spacingXS
        stack.isHidden = true
        return stack
    }()

    private let labelsScrollSpacer: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return v
    }()

    private let textColumnStack: UIStackView = {
        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 3
        return stack
    }()

    private var pillBorderTokens: [(view: UIView, token: ColorToken)] = []
    private var renderedLabels: [ThreadLabelBadge] = []
    private var hasRenderedLabels: Bool = false
    private var renderedAvatarInitials: String?
    private var renderedAvatarColorToken: LabelColorToken?
    private var renderedMultiSelectMode: Bool?
    private var renderedMultiSelected: Bool?
    private var configuredThreadId: String?
    private var isActiveRow: Bool = false
    private var isMultiSelected: Bool = false
    private var currentModel: ThreadRowModel?

    // MARK: - Init

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupHierarchy()
        // One VoiceOver stop per row, so that its Archive action can be reached.
        isAccessibilityElement = true
        avatarInitialsLabel.font = Self.avatarInitialsFont(compatibleWith: traitCollection)
        registerForTraitChanges([
            UITraitUserInterfaceStyle.self,
            UITraitAccessibilityContrast.self,
            UITraitPreferredContentSizeCategory.self,
            UITraitLegibilityWeight.self,
        ]) { (self: Self, _) in
            self.refreshDynamicAppearance()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Setup

    private func setupHierarchy() {
        countBadgeContainer.addSubview(countBadgeLabel)
        NSLayoutConstraint.activate([
            countBadgeLabel.leadingAnchor.constraint(equalTo: countBadgeContainer.leadingAnchor, constant: 6),
            countBadgeLabel.trailingAnchor.constraint(equalTo: countBadgeContainer.trailingAnchor, constant: -6),
            countBadgeLabel.topAnchor.constraint(equalTo: countBadgeContainer.topAnchor, constant: 1.5),
            countBadgeLabel.bottomAnchor.constraint(equalTo: countBadgeContainer.bottomAnchor, constant: -1.5),
        ])

        let topRowSpacer = UIView()
        topRowSpacer.translatesAutoresizingMaskIntoConstraints = false
        topRowSpacer.setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        topRowSpacer.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)

        let topRow = UIStackView(arrangedSubviews: [
            senderLabel,
            countBadgeContainer,
            topRowSpacer,
            pinImageView,
            attachmentImageView,
            timestampLabel,
        ])
        topRow.translatesAutoresizingMaskIntoConstraints = false
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 6

        textColumnStack.addArrangedSubview(topRow)
        textColumnStack.addArrangedSubview(subjectLabel)
        textColumnStack.addArrangedSubview(previewLabel)
        textColumnStack.addArrangedSubview(labelsStackView)
        textColumnStack.setCustomSpacing(6, after: previewLabel)

        avatarCircleView.addSubview(avatarInitialsLabel)
        avatarCircleView.addSubview(avatarImageView)
        selectionBadgeView.addSubview(selectionCheckmarkImageView)
        avatarContainer.addSubview(avatarCircleView)
        avatarContainer.addSubview(selectionBadgeView)

        contentView.addSubview(swipeRevealView)
        contentView.addSubview(slidingView)
        slidingView.addSubview(unreadDotView)
        slidingView.addSubview(avatarContainer)
        slidingView.addSubview(textColumnStack)

        let avatarBottomGuard = avatarContainer.bottomAnchor.constraint(
            lessThanOrEqualTo: slidingView.bottomAnchor,
            constant: -11
        )
        avatarBottomGuard.priority = .defaultHigh

        NSLayoutConstraint.activate([
            slidingView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            slidingView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            slidingView.topAnchor.constraint(equalTo: contentView.topAnchor),
            slidingView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            unreadDotView.leadingAnchor.constraint(equalTo: slidingView.leadingAnchor, constant: 5),
            unreadDotView.centerYAnchor.constraint(equalTo: avatarContainer.centerYAnchor),
            unreadDotView.widthAnchor.constraint(equalToConstant: Self.unreadDotDiameter),
            unreadDotView.heightAnchor.constraint(equalToConstant: Self.unreadDotDiameter),

            avatarContainer.leadingAnchor.constraint(equalTo: unreadDotView.trailingAnchor, constant: 5),
            avatarContainer.topAnchor.constraint(equalTo: textColumnStack.topAnchor, constant: 2),
            avatarContainer.widthAnchor.constraint(equalToConstant: Self.avatarSize),
            avatarContainer.heightAnchor.constraint(equalToConstant: Self.avatarSize),
            avatarBottomGuard,

            avatarCircleView.leadingAnchor.constraint(equalTo: avatarContainer.leadingAnchor),
            avatarCircleView.trailingAnchor.constraint(equalTo: avatarContainer.trailingAnchor),
            avatarCircleView.topAnchor.constraint(equalTo: avatarContainer.topAnchor),
            avatarCircleView.bottomAnchor.constraint(equalTo: avatarContainer.bottomAnchor),

            avatarImageView.leadingAnchor.constraint(equalTo: avatarCircleView.leadingAnchor),
            avatarImageView.trailingAnchor.constraint(equalTo: avatarCircleView.trailingAnchor),
            avatarImageView.topAnchor.constraint(equalTo: avatarCircleView.topAnchor),
            avatarImageView.bottomAnchor.constraint(equalTo: avatarCircleView.bottomAnchor),

            avatarInitialsLabel.leadingAnchor.constraint(equalTo: avatarCircleView.leadingAnchor, constant: 3),
            avatarInitialsLabel.trailingAnchor.constraint(equalTo: avatarCircleView.trailingAnchor, constant: -3),
            avatarInitialsLabel.centerYAnchor.constraint(equalTo: avatarCircleView.centerYAnchor),

            selectionBadgeView.leadingAnchor.constraint(equalTo: avatarContainer.leadingAnchor),
            selectionBadgeView.trailingAnchor.constraint(equalTo: avatarContainer.trailingAnchor),
            selectionBadgeView.topAnchor.constraint(equalTo: avatarContainer.topAnchor),
            selectionBadgeView.bottomAnchor.constraint(equalTo: avatarContainer.bottomAnchor),

            selectionCheckmarkImageView.centerXAnchor.constraint(equalTo: selectionBadgeView.centerXAnchor),
            selectionCheckmarkImageView.centerYAnchor.constraint(equalTo: selectionBadgeView.centerYAnchor),
            selectionCheckmarkImageView.widthAnchor.constraint(equalToConstant: 18),
            selectionCheckmarkImageView.heightAnchor.constraint(equalToConstant: 18),

            textColumnStack.leadingAnchor.constraint(equalTo: avatarContainer.trailingAnchor, constant: 12),
            textColumnStack.trailingAnchor.constraint(equalTo: slidingView.trailingAnchor, constant: -16),
            textColumnStack.topAnchor.constraint(equalTo: slidingView.topAnchor, constant: 11),
            textColumnStack.bottomAnchor.constraint(equalTo: slidingView.bottomAnchor, constant: -11),
        ])
    }

    // MARK: - Archive Swipe

    override func layoutSubviews() {
        super.layoutSubviews()
        swipeRevealView.frame = contentView.bounds
    }

    var threadId: String? { configuredThreadId }

    /// How far the row has been moved sideways. Positive is right.
    var swipeOffset: CGFloat { slidingView.transform.tx }

    func setSwipeOffset(_ offset: CGFloat) {
        swipeRevealView.isHidden = false
        if offset != 0 {
            swipeRevealView.isOnLeft = offset > 0
        }
        slidingView.transform = CGAffineTransform(translationX: offset, y: 0)
    }

    func setSwipeArmed(_ isArmed: Bool) {
        swipeRevealView.setArmed(isArmed, animated: true)
    }

    /// Stops the row where it is on screen, and returns its offset.
    func grabSwipe() -> CGFloat {
        let offset = slidingView.layer.presentation()?.affineTransform().tx ?? swipeOffset
        slidingView.layer.removeAllAnimations()
        setSwipeOffset(offset)
        // Each swipe starts unarmed.
        swipeRevealView.setArmed(false, animated: false)
        return offset
    }

    func slideBack(velocity: CGFloat) {
        let offset = swipeOffset
        guard offset != 0 else {
            resetSwipe()
            return
        }
        UIView.animate(
            springDuration: 0.35,
            bounce: 0,
            initialSpringVelocity: -velocity / offset,
            options: [.allowUserInteraction]
        ) {
            self.slidingView.transform = .identity
        } completion: { finished in
            // Unfinished means the row was grabbed again.
            if finished, self.swipeOffset == 0 {
                self.resetSwipe()
            }
        }
    }

    func slideAway(velocity: CGFloat, completion: @escaping () -> Void) {
        isSwipedAway = true
        let target = swipeOffset < 0 ? -bounds.width : bounds.width
        // Carry on at the finger's speed, within limits.
        let remaining = abs(target - swipeOffset)
        let duration = min(0.18, max(0.1, remaining / max(abs(velocity), 1)))
        UIView.animate(withDuration: duration, delay: 0, options: [.curveLinear]) {
            self.slidingView.transform = CGAffineTransform(translationX: target, y: 0)
        } completion: { _ in
            completion()
        }
    }

    private func resetSwipe() {
        isSwipedAway = false
        slidingView.layer.removeAllAnimations()
        slidingView.transform = .identity
        swipeRevealView.isHidden = true
        swipeRevealView.setArmed(false, animated: false)
    }

    // MARK: - Configuration

    func configure(
        with model: ThreadRowModel,
        dates: DateDisplay,
        avatarStore: AvatarStore,
        isActiveThread: Bool,
        isMultiSelectMode: Bool,
        isMultiSelected: Bool
    ) {
        let isInPlaceUpdate = (configuredThreadId == model.threadId)
        self.configuredThreadId = model.threadId
        self.currentModel = model
        self.isActiveRow = isActiveThread
        self.isMultiSelected = isMultiSelected

        // Sender monogram avatar & in-place multi-select circle/checkmark swap
        configureAvatar(
            initials: model.avatarInitials,
            colorToken: model.avatarColorToken,
            isMultiSelectMode: isMultiSelectMode,
            isMultiSelected: isMultiSelected,
            animated: isInPlaceUpdate && UIView.areAnimationsEnabled
        )
        loadAvatarPicture(for: model.avatarRequest, from: avatarStore)

        // Unread indicator
        unreadDotView.alpha = model.isUnread ? 1.0 : 0.0

        // Typography & text
        senderLabel.text = model.senderText
        senderLabel.font = Typography.UIKit.sender(isUnread: model.isUnread)
        senderLabel.textColor = ThemePalette.UIKit.textPrimary

        if model.messageCount > 1 {
            countBadgeLabel.text = "\(model.messageCount)"
            countBadgeContainer.isHidden = false
        } else {
            countBadgeContainer.isHidden = true
        }

        pinImageView.isHidden = !model.isPinned
        attachmentImageView.isHidden = !model.hasAttachment
        let timestamp = dates.compact(Date(timeIntervalSince1970: model.latestReceivedAt), .threadList)
        timestampLabel.text = timestamp
        timestampLabel.font = Typography.UIKit.timestamp

        subjectLabel.text = model.subject
        subjectLabel.font = Typography.UIKit.subject(isUnread: model.isUnread)
        subjectLabel.textColor = model.isUnread
            ? ThemePalette.UIKit.textPrimary
            : ThemePalette.UIKit.textPrimary.withAlphaComponent(0.92)

        previewLabel.text = model.preview
        previewLabel.isHidden = model.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        previewLabel.font = Typography.UIKit.previewSnippet

        configureLabelPills(model.labels)

        // Accessibility
        accessibilityIdentifier = "threadList.row.\(model.threadId)"
        var accessibilityParts: [String] = []
        if model.isUnread { accessibilityParts.append("Unread") }
        if model.isPinned { accessibilityParts.append("Pinned") }
        accessibilityParts.append(model.senderText)
        if model.messageCount > 1 { accessibilityParts.append("\(model.messageCount) messages") }
        accessibilityParts.append(model.subject)
        accessibilityParts.append(timestamp)
        if isMultiSelectMode {
            accessibilityParts.append(isMultiSelected ? "Selected" : "Not selected")
        }
        accessibilityLabel = accessibilityParts.joined(separator: ", ")

        setNeedsUpdateConfiguration()
    }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        var bg = UIBackgroundConfiguration.listCell()
        if isMultiSelected || isActiveRow || state.isHighlighted {
            bg.backgroundColor = ThemePalette.UIKit.selectedRowBackground
        } else {
            bg.backgroundColor = ThemePalette.UIKit.backgroundPrimary
        }
        backgroundConfiguration = bg
        slidingView.backgroundColor = bg.backgroundColor
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetSwipe()
        currentModel = nil
        configuredThreadId = nil
        isActiveRow = false
        isMultiSelected = false
    }

    /// Resets cell content cleanly if a diffable snapshot briefly references an evicted thread model.
    func configurePlaceholder() {
        currentModel = nil
        configuredThreadId = nil
        isActiveRow = false
        isMultiSelected = false
        renderedAvatarInitials = nil
        renderedAvatarColorToken = nil
        renderedMultiSelectMode = nil
        renderedMultiSelected = nil
        showAvatarPicture(nil)
        avatarRequest = nil
        avatarTask?.cancel()
        avatarContainer.isHidden = true
        avatarCircleView.isHidden = true
        avatarInitialsLabel.text = nil
        selectionBadgeView.isHidden = true
        selectionBadgeView.alpha = 0
        selectionCheckmarkImageView.isHidden = true
        unreadDotView.alpha = 0.0
        senderLabel.text = nil
        countBadgeContainer.isHidden = true
        pinImageView.isHidden = true
        attachmentImageView.isHidden = true
        timestampLabel.text = nil
        subjectLabel.text = nil
        previewLabel.text = nil
        previewLabel.isHidden = true
        configureLabelPills([])
        accessibilityIdentifier = nil
        accessibilityLabel = nil
        setNeedsUpdateConfiguration()
    }

    // MARK: - Avatar & Selection Badge

    private func loadAvatarPicture(for request: AvatarRequest?, from store: AvatarStore) {
        let cached = request.flatMap(store.cachedPicture)
        // Keep the current picture while the same sender's next message is looked up, to avoid a flicker.
        if cached != nil || avatarRequest?.sender != request?.sender {
            showAvatarPicture(cached)
        }
        avatarRequest = request
        avatarTask?.cancel()
        guard let request, cached == nil else { return }
        avatarTask = Task { [weak self] in
            let picture = await store.picture(for: request)
            guard !Task.isCancelled, let self, self.avatarRequest == request else { return }
            self.showAvatarPicture(picture)
        }
    }

    private func showAvatarPicture(_ picture: SenderPicture?) {
        avatarImageView.image = picture?.image
        avatarImageView.isHidden = picture == nil
    }

    private func configureAvatar(
        initials: String,
        colorToken: LabelColorToken,
        isMultiSelectMode: Bool,
        isMultiSelected: Bool,
        animated: Bool
    ) {
        avatarContainer.isHidden = false

        // Zero allocations / layer churn on reuse when initials & color haven't changed.
        if renderedAvatarInitials != initials {
            avatarInitialsLabel.text = initials
            renderedAvatarInitials = initials
        }

        if renderedAvatarColorToken != colorToken {
            avatarCircleView.backgroundColor = colorToken.background.uiColor
            avatarCircleView.layer.borderColor = colorToken.border.uiColor(for: traitCollection).cgColor
            avatarInitialsLabel.textColor = colorToken.foreground.uiColor
            renderedAvatarColorToken = colorToken
        }

        let modeChanged = renderedMultiSelectMode != isMultiSelectMode
        let selectionChanged = renderedMultiSelected != isMultiSelected
        guard modeChanged || selectionChanged else { return }

        renderedMultiSelectMode = isMultiSelectMode
        renderedMultiSelected = isMultiSelected

        let applySelectionStyle = {
            if isMultiSelectMode {
                self.selectionBadgeView.isHidden = false
                if isMultiSelected {
                    self.selectionBadgeView.backgroundColor = ThemePalette.UIKit.accent
                    self.selectionBadgeView.layer.borderWidth = 0
                    self.selectionBadgeView.layer.borderColor = nil
                    self.selectionCheckmarkImageView.isHidden = false
                } else {
                    self.selectionBadgeView.backgroundColor = ThemePalette.UIKit.backgroundSecondary
                    self.selectionBadgeView.layer.borderWidth = 1.5
                    self.selectionBadgeView.layer.borderColor = Self.unselectedRingBorderColor(for: self.traitCollection)
                    self.selectionCheckmarkImageView.isHidden = true
                }
            }
        }

        if animated {
            applySelectionStyle()
            if isMultiSelectMode {
                selectionBadgeView.isHidden = false
            } else {
                avatarCircleView.isHidden = false
            }
            UIView.animate(
                withDuration: 0.16,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseInOut]
            ) {
                self.avatarCircleView.alpha = isMultiSelectMode ? 0 : 1
                self.selectionBadgeView.alpha = isMultiSelectMode ? 1 : 0
                self.selectionBadgeView.transform = isMultiSelectMode
                    ? .identity
                    : CGAffineTransform(scaleX: 0.88, y: 0.88)
            } completion: { _ in
                guard self.renderedMultiSelectMode == isMultiSelectMode else { return }
                self.avatarCircleView.isHidden = isMultiSelectMode
                self.selectionBadgeView.isHidden = !isMultiSelectMode
                self.selectionBadgeView.transform = .identity
            }
        } else {
            avatarCircleView.layer.removeAllAnimations()
            selectionBadgeView.layer.removeAllAnimations()
            applySelectionStyle()
            avatarCircleView.alpha = isMultiSelectMode ? 0 : 1
            avatarCircleView.isHidden = isMultiSelectMode
            selectionBadgeView.alpha = isMultiSelectMode ? 1 : 0
            selectionBadgeView.isHidden = !isMultiSelectMode
            selectionBadgeView.transform = .identity
        }
    }

    private static func unselectedRingBorderColor(for traitCollection: UITraitCollection) -> CGColor {
        ThemePalette.Tokens.textTertiary
            .uiColor(for: traitCollection)
            .withAlphaComponent(0.45)
            .cgColor
    }

    private static func avatarInitialsFont(compatibleWith traitCollection: UITraitCollection) -> UIFont {
        let weight: UIFont.Weight = traitCollection.legibilityWeight == .bold ? .bold : .semibold
        let baseFont = UIFont.systemFont(ofSize: 13, weight: weight)
        return UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: baseFont,
            maximumPointSize: 16,
            compatibleWith: traitCollection
        )
    }

    // MARK: - Label Pills

    private func configureLabelPills(_ labels: [ThreadLabelBadge]) {
        if hasRenderedLabels && labels == renderedLabels {
            return
        }
        renderedLabels = labels
        hasRenderedLabels = true

        for arranged in labelsStackView.arrangedSubviews {
            labelsStackView.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }
        pillBorderTokens.removeAll(keepingCapacity: true)

        guard !labels.isEmpty else {
            labelsStackView.isHidden = true
            return
        }

        let maxVisible = 3
        let visible = labels.prefix(maxVisible)
        for badge in visible {
            let pill = makePillView(
                title: badge.name,
                background: badge.colorToken.background,
                foreground: badge.colorToken.foreground,
                border: badge.colorToken.border
            )
            labelsStackView.addArrangedSubview(pill)
        }

        let overflow = labels.count - maxVisible
        if overflow > 0 {
            let overflowPill = makePillView(
                title: "+\(overflow)",
                background: ThemePalette.Tokens.badgeBackground,
                foreground: ThemePalette.Tokens.badgeText,
                border: ThemePalette.Tokens.borderSubtle
            )
            labelsStackView.addArrangedSubview(overflowPill)
        }

        labelsStackView.addArrangedSubview(labelsScrollSpacer)
        labelsStackView.isHidden = false
    }

    private func makePillView(
        title: String,
        background: ColorToken,
        foreground: ColorToken,
        border: ColorToken
    ) -> UIView {
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = background.uiColor
        container.layer.cornerRadius = 9
        container.layer.cornerCurve = .continuous
        container.layer.borderWidth = DesignMetrics.hairlineWidth
        container.layer.borderColor = border.uiColor(for: traitCollection).cgColor

        let lbl = UILabel()
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.text = title
        lbl.font = Typography.UIKit.labelPill
        lbl.textColor = foreground.uiColor
        lbl.lineBreakMode = .byTruncatingTail
        lbl.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        lbl.setContentHuggingPriority(.required, for: .horizontal)

        container.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 7),
            lbl.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -7),
            lbl.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
            lbl.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
            container.widthAnchor.constraint(lessThanOrEqualToConstant: 140),
        ])

        pillBorderTokens.append((container, border))
        return container
    }

    private func refreshDynamicAppearance() {
        for entry in pillBorderTokens {
            entry.view.layer.borderColor = entry.token.uiColor(for: traitCollection).cgColor
        }
        if let avatarToken = renderedAvatarColorToken {
            avatarCircleView.layer.borderColor = avatarToken.border.uiColor(for: traitCollection).cgColor
        }
        if renderedMultiSelectMode == true && renderedMultiSelected == false {
            selectionBadgeView.layer.borderColor = Self.unselectedRingBorderColor(for: traitCollection)
        }
        avatarInitialsLabel.font = Self.avatarInitialsFont(compatibleWith: traitCollection)
        if let model = currentModel {
            senderLabel.font = Typography.UIKit.sender(isUnread: model.isUnread)
            subjectLabel.font = Typography.UIKit.subject(isUnread: model.isUnread)
            previewLabel.font = Typography.UIKit.previewSnippet
            timestampLabel.font = Typography.UIKit.timestamp
            countBadgeLabel.font = Typography.UIKit.badge
        }
        setNeedsUpdateConfiguration()
    }
}

/// Sticky section header used for the Pinned and Messages sections in the thread list.
final class ThreadSectionHeaderView: UICollectionReusableView {
    private let iconImageView: UIImageView = {
        let config = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let iv = UIImageView(image: UIImage(systemName: "pin.fill", withConfiguration: config))
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.tintColor = ThemePalette.UIKit.pinHighlight
        iv.contentMode = .scaleAspectFit
        return iv
    }()

    private let titleLabel: UILabel = {
        let lbl = UILabel()
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = Typography.UIKit.sectionHeader
        lbl.textColor = ThemePalette.UIKit.textTertiary
        return lbl
    }()

    private let countLabel: UILabel = {
        let lbl = UILabel()
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = Typography.UIKit.badge
        lbl.textColor = ThemePalette.UIKit.pinHighlight
        return lbl
    }()

    private let bottomHairline: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.backgroundColor = ThemePalette.UIKit.separator
        return v
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let stack = UIStackView(arrangedSubviews: [iconImageView, titleLabel, countLabel, UIView()])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6

        addSubview(stack)
        addSubview(bottomHairline)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),

            bottomHairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomHairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomHairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomHairline.heightAnchor.constraint(equalToConstant: DesignMetrics.hairlineWidth),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(section: ThreadListSection, count: Int) {
        switch section {
        case .pinned:
            backgroundColor = ThemePalette.UIKit.pinBackground
            iconImageView.isHidden = false
            titleLabel.text = "PINNED"
            titleLabel.textColor = ThemePalette.UIKit.pinHighlight
            countLabel.text = "\(count)"
            countLabel.isHidden = false
            accessibilityIdentifier = "threadList.section.pinned"
        case .messages:
            backgroundColor = ThemePalette.UIKit.backgroundSecondary
            iconImageView.isHidden = true
            titleLabel.text = "MESSAGES"
            titleLabel.textColor = ThemePalette.UIKit.textTertiary
            countLabel.isHidden = true
            accessibilityIdentifier = "threadList.section.messages"
        }
    }
}
