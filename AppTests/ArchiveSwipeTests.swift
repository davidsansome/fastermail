import CoreGraphics
import Testing
@testable import Fastermail

@Suite("Archive swipe")
struct ArchiveSwipeTests {
    private let armDistance = ArchiveSwipeTracker.armDistance

    @Test("Arms once past the icon, in either direction", arguments: [CGFloat(1), -1])
    func armsPastIcon(direction: CGFloat) {
        var tracker = ArchiveSwipeTracker()
        let changed1 = tracker.update(offset: direction * (armDistance - 1))
        #expect(!changed1)
        #expect(!tracker.isArmed)
        let changed2 = tracker.update(offset: direction * armDistance)
        #expect(changed2)
        #expect(tracker.isArmed)
        let changed3 = tracker.update(offset: direction * (armDistance + 80))
        #expect(!changed3)
        #expect(tracker.shouldArchive(offset: direction * (armDistance + 80), velocity: 0))
    }

    @Test("Wobbling on the line stays armed, and moving clearly back disarms")
    func disarms() {
        var tracker = ArchiveSwipeTracker()
        _ = tracker.update(offset: armDistance)
        let changed4 = tracker.update(offset: armDistance - 3)
        #expect(!changed4)
        #expect(tracker.isArmed)
        let changed5 = tracker.update(offset: armDistance - 20)
        #expect(changed5)
        #expect(!tracker.shouldArchive(offset: armDistance - 20, velocity: 2000))
    }

    @Test("Flicking back towards the start cancels", arguments: [CGFloat(1), -1])
    func flickBackCancels(direction: CGFloat) {
        var tracker = ArchiveSwipeTracker()
        let offset = direction * 150
        _ = tracker.update(offset: offset)
        #expect(!tracker.shouldArchive(offset: offset, velocity: -direction * 600))
        #expect(tracker.shouldArchive(offset: offset, velocity: direction * 600))
    }
}
