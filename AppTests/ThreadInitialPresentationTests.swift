import Testing
@testable import Fastermail

@Suite("Thread Initial Presentation Tests")
struct ThreadInitialPresentationTests {
    private typealias Msg = (id: String, isUnread: Bool, isDraft: Bool)

    @Test("0 unread expands the last message with no scroll target")
    func zeroUnread() {
        let p = ThreadInitialPresentation.compute(emails: [("a", false, false), ("b", false, false)] as [Msg])
        #expect(p.expandedIds == ["b"])
        #expect(p.scrollTargetEmailId == nil)
    }

    @Test("1 unread expands only that message with no scroll target")
    func oneUnread() {
        let p = ThreadInitialPresentation.compute(emails: [("a", true, false), ("b", false, false)] as [Msg])
        #expect(p.expandedIds == ["a"])
        #expect(p.scrollTargetEmailId == nil)
    }

    @Test("2+ unread expands all unread and targets the earliest")
    func manyUnread() {
        let p = ThreadInitialPresentation.compute(
            emails: [("a", false, false), ("b", true, false), ("c", false, false), ("d", true, false), ("e", true, false)] as [Msg]
        )
        #expect(p.expandedIds == ["b", "d", "e"])
        #expect(p.scrollTargetEmailId == "b")
    }

    @Test("Unread drafts are not counted toward the 2+ rule")
    func draftsIgnored() {
        let p = ThreadInitialPresentation.compute(
            emails: [("a", true, false), ("b", true, true)] as [Msg]
        )
        #expect(p.expandedIds == ["a"])
        #expect(p.scrollTargetEmailId == nil)
    }

    @Test("Empty thread yields nothing")
    func empty() {
        let p = ThreadInitialPresentation.compute(emails: [])
        #expect(p.expandedIds.isEmpty)
        #expect(p.scrollTargetEmailId == nil)
    }
}
