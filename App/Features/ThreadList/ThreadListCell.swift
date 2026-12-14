import DesignSystem
import UIKit

/// High-performance, pure-UIKit `UICollectionViewListCell` built for 120Hz scrolling.
/// Uses exclusively `ThemePalette.UIKit` and `Typography.UIKit` tokens.
final class ThreadListCell: UICollectionViewListCell {
    static let reuseIdentifier = "ThreadListCell"

    // MARK: - Subviews

    private let selectionImageView: UIImageView = {
        let iv = UIImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.contentMode = .scaleAspectFit
        iv.isHidden = true
        return iv
    }()

    private let unreadDotView: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.backgroundColor = ThemePalette.UIKit.unreadIndicator
        v.layer.cornerRadius = DesignMetrics.unreadDotSize / 2
        v.isAccessibilityElement = false
        return v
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

    private var selectionLeadingWidthConstraint: NSLayoutConstraint?
    private var pillBorderTokens: [(view: UIView, token: ColorToken)] = []
    private var renderedLabels: [ThreadLabelBadge] = []
    private var hasRenderedLabels: Bool = false
    private var isActiveRow: Bool = false
    private var isMultiSelected: Bool = false
    private var currentModel: ThreadRowModel?

    // MARK: - Init

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupHierarchy()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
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

        contentView.addSubview(selectionImageView)
        contentView.addSubview(unreadDotView)
        contentView.addSubview(textColumnStack)

        let selWidth = selectionImageView.widthAnchor.constraint(equalToConstant: 0)
        selectionLeadingWidthConstraint = selWidth

        NSLayoutConstraint.activate([
            selectionImageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            selectionImageView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            selWidth,
            selectionImageView.heightAnchor.constraint(equalToConstant: 24),

            unreadDotView.leadingAnchor.constraint(equalTo: selectionImageView.trailingAnchor, constant: 4),
            unreadDotView.centerYAnchor.constraint(equalTo: senderLabel.centerYAnchor),
            unreadDotView.widthAnchor.constraint(equalToConstant: DesignMetrics.unreadDotSize),
            unreadDotView.heightAnchor.constraint(equalToConstant: DesignMetrics.unreadDotSize),

            textColumnStack.leadingAnchor.constraint(equalTo: unreadDotView.trailingAnchor, constant: 9),
            textColumnStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            textColumnStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            textColumnStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
        ])
    }

    // MARK: - Configuration

    func configure(
        with model: ThreadRowModel,
        isActiveThread: Bool,
        isMultiSelectMode: Bool,
        isMultiSelected: Bool
    ) {
        self.currentModel = model
        self.isActiveRow = isActiveThread
        self.isMultiSelected = isMultiSelected

        // Multi-select checkmark
        selectionImageView.isHidden = !isMultiSelectMode
        selectionLeadingWidthConstraint?.constant = isMultiSelectMode ? 26 : 0
        if isMultiSelectMode {
            let symbolName = isMultiSelected ? "checkmark.circle.fill" : "circle"
            let config = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
            selectionImageView.image = UIImage(systemName: symbolName, withConfiguration: config)
            selectionImageView.tintColor = isMultiSelected
                ? ThemePalette.UIKit.accent
                : ThemePalette.UIKit.borderSubtle
        }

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
        timestampLabel.text = model.timestampText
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
        accessibilityParts.append(model.timestampText)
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
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        currentModel = nil
        isActiveRow = false
        isMultiSelected = false
    }

    /// Resets cell content cleanly if a diffable snapshot briefly references an evicted thread model.
    func configurePlaceholder() {
        currentModel = nil
        isActiveRow = false
        isMultiSelected = false
        selectionImageView.isHidden = true
        selectionLeadingWidthConstraint?.constant = 0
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
    static let reuseIdentifier = "ThreadSectionHeaderView"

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
