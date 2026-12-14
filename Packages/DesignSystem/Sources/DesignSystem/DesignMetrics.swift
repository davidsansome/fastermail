import CoreGraphics

/// Shared spacing, radii, and sizing metrics for crisp Fastmail-inspired layout density.
public enum DesignMetrics: Sendable {
    // MARK: - Spacing

    public static let spacingXXS: CGFloat = 2
    public static let spacingXS: CGFloat = 4
    public static let spacingSM: CGFloat = 8
    public static let spacingMD: CGFloat = 12
    public static let spacingLG: CGFloat = 16
    public static let spacingXL: CGFloat = 24
    public static let spacingXXL: CGFloat = 32

    // MARK: - Corner Radii

    public static let radiusXS: CGFloat = 4
    public static let radiusSM: CGFloat = 6
    public static let radiusMD: CGFloat = 10
    public static let radiusLG: CGFloat = 14
    public static let radiusPill: CGFloat = 999

    // MARK: - Component Dimensions

    public static let unreadDotSize: CGFloat = 9
    public static let hairlineWidth: CGFloat = 1
    public static let toastProgressHeight: CGFloat = 3
    public static let progressRingSize: CGFloat = 22
    public static let progressRingLineWidth: CGFloat = 2.5
    public static let minimumTapTarget: CGFloat = 44
}
