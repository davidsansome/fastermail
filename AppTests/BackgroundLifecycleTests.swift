import Foundation
import Testing
@testable import Fastermail

@MainActor
@Suite("Background lifecycle")
struct BackgroundLifecycleTests {
    /// Stands in for the app. A drain runs until `finishDrains` or until it is cancelled.
    @MainActor
    private final class FakeApp {
        var isDatabaseOpen = true
        var closes = 0
        var drains = 0
        var runningDrains = 0
        var abandons = 0
        var assertions = 0
        var resumes = 0
        var expiries: [String: @MainActor () -> Void] = [:]
        private var releasedDrains = 0

        func finishDrains() { releasedDrains = drains }

        private func drain() async -> Bool {
            drains += 1
            runningDrains += 1
            defer { runningDrains -= 1 }
            let number = drains
            while releasedDrains < number, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        var reads = 0

        func makeLifecycle() -> BackgroundLifecycle {
            BackgroundLifecycle(host: BackgroundLifecycle.Host(
                isAppInBackground: { false },
                timeRemaining: { 30 },
                beginAssertion: { name, onExpiry in
                    self.expiries[name] = onExpiry
                    self.assertions += 1
                    var isHeld = true
                    return {
                        if isHeld { self.assertions -= 1 }
                        isHeld = false
                    }
                },
                stopSyncing: { _ in await self.drain() },
                abandonSyncing: {
                    Task {
                        guard !Task.isCancelled else { return }
                        self.abandons += 1
                    }
                },
                resumeSending: { self.resumes += 1 },
                openDatabase: { self.isDatabaseOpen = true },
                readDatabaseAgain: { self.reads += 1 },
                closeDatabase: {
                    self.isDatabaseOpen = false
                    self.closes += 1
                },
                scheduleBackgroundWork: { _ in }
            ))
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    /// Lets anything wrongly started show itself.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(50))
    }

    @Test("A push during the scene's wind-down stops it, and one wind-down follows the push")
    func overlappingSceneAndPush() async throws {
        let app = FakeApp()
        let lifecycle = app.makeLifecycle()
        lifecycle.sceneDidEnterBackground()
        try await waitUntil { app.runningDrains == 1 }

        let push = lifecycle.beginWork("Test")
        let action = lifecycle.beginWork("Test")
        try await waitUntil { app.runningDrains == 0 }
        await lifecycle.endWork(push)
        #expect(app.drains == 1)
        #expect(app.isDatabaseOpen)

        let ending = Task { await lifecycle.endWork(action) }
        try await waitUntil { app.runningDrains == 1 }
        // Asked again meanwhile: it joins the one running.
        lifecycle.sceneDidEnterBackground()
        try await settle()
        #expect(app.drains == 2)
        #expect(app.isDatabaseOpen)

        app.finishDrains()
        await ending.value
        #expect(app.closes == 1)
        #expect(app.assertions == 0)
    }

    @Test("Expiry closes the database at once, and the work's late end starts nothing")
    func expiryThenLateEnd() async throws {
        let app = FakeApp()
        let lifecycle = app.makeLifecycle()
        lifecycle.sceneDidEnterBackground()
        let work = lifecycle.beginWork("Test")

        let abandoning = lifecycle.expire(work)
        #expect(!app.isDatabaseOpen)
        await abandoning?.value
        #expect(app.abandons == 1)

        let drainsBefore = app.drains
        await lifecycle.endWork(work)
        #expect(lifecycle.expire(work) == nil)
        try await settle()
        #expect(app.drains == drainsBefore)
        #expect(app.runningDrains == 0)
        #expect(!app.isDatabaseOpen)

        // New work starts things again.
        let next = lifecycle.beginWork("Test")
        #expect(app.isDatabaseOpen)
        let ending = Task { await lifecycle.endWork(next) }
        try await waitUntil { app.runningDrains == 1 }
        app.finishDrains()
        await ending.value
        #expect(!app.isDatabaseOpen)
    }

    @Test("Returning during a drain keeps the database open")
    func foregroundDuringDrain() async throws {
        let app = FakeApp()
        let lifecycle = app.makeLifecycle()
        lifecycle.sceneDidEnterBackground()
        try await waitUntil { app.runningDrains == 1 }

        lifecycle.sceneDidBecomeActive()
        try await waitUntil { app.runningDrains == 0 && app.assertions == 0 }
        #expect(app.isDatabaseOpen)
        #expect(app.closes == 0)
    }

    @Test("Only a return from being away has the database read again")
    func readsAgainOnReturn() async throws {
        let app = FakeApp()
        let lifecycle = app.makeLifecycle()
        lifecycle.sceneDidBecomeActive()
        #expect(app.reads == 0)
        lifecycle.sceneDidEnterBackground()
        lifecycle.sceneDidBecomeActive()
        #expect(app.reads == 1)
        // As after Control Center.
        lifecycle.sceneDidBecomeActive()
        #expect(app.reads == 1)
    }

    @Test("Sign-out ends a drain before going on, and nothing drains or closes until it is done")
    func signOutDuringDrain() async throws {
        let app = FakeApp()
        let lifecycle = app.makeLifecycle()
        lifecycle.sceneDidEnterBackground()
        try await waitUntil { app.runningDrains == 1 }

        let teardown = await lifecycle.beginTeardown()
        #expect(app.runningDrains == 0)
        let push = lifecycle.beginWork("Test")
        await lifecycle.endWork(push)
        lifecycle.sceneDidEnterBackground()
        try await settle()
        #expect(app.drains == 1)
        #expect(app.isDatabaseOpen)

        let ending = Task { await lifecycle.endWork(teardown) }
        try await waitUntil { app.runningDrains == 1 }
        app.finishDrains()
        await ending.value
        #expect(!app.isDatabaseOpen)
    }

    @Test("Work that runs out of time during its final wind-down still closes the database at once")
    func expiryDuringFinalWindDown() async throws {
        let app = FakeApp()
        let lifecycle = app.makeLifecycle()
        lifecycle.sceneDidEnterBackground()
        var isCancelled = false
        let work = lifecycle.beginWork("Action") { isCancelled = true }
        let ending = Task { await lifecycle.endWork(work) }
        try await waitUntil { app.runningDrains == 1 }

        app.expiries["Action"]?()

        #expect(isCancelled)
        #expect(!app.isDatabaseOpen)
        await ending.value
        try await waitUntil { app.runningDrains == 0 && app.assertions == 0 }
        #expect(app.closes == 1)
    }

    @Test("Going away again after a tap that never reached the front winds down again")
    func backgroundInactiveBackground() async throws {
        let app = FakeApp()
        let lifecycle = app.makeLifecycle()
        lifecycle.sceneDidEnterBackground()
        try await waitUntil { app.runningDrains == 1 }
        app.finishDrains()
        try await waitUntil { !app.isDatabaseOpen }

        lifecycle.appIsReturning()
        #expect(app.isDatabaseOpen)
        lifecycle.sceneDidEnterBackground()
        try await waitUntil { app.drains == 2 && app.runningDrains == 1 }
        app.finishDrains()
        try await waitUntil { !app.isDatabaseOpen }
    }

    @Test("Sign-out while away keeps the app running, and closes the database if time runs out")
    func signOutWhileAway() async throws {
        let app = FakeApp()
        let lifecycle = app.makeLifecycle()
        let teardown = await lifecycle.beginTeardown()
        lifecycle.sceneDidEnterBackground()
        #expect(app.assertions == 1)
        #expect(app.isDatabaseOpen)

        app.expiries["FastermailSignOut"]?()

        #expect(!app.isDatabaseOpen)
        await lifecycle.endWork(teardown)
        #expect(app.assertions == 0)
        #expect(app.drains == 0)
    }

    @Test("Returning or new work right after expiry calls off the rest of it")
    func lateAbandon() async throws {
        let app = FakeApp()
        let lifecycle = app.makeLifecycle()
        lifecycle.sceneDidEnterBackground()

        let first = lifecycle.expire(lifecycle.beginWork("Test"))
        lifecycle.sceneDidBecomeActive()
        await first?.value
        lifecycle.sceneDidEnterBackground()
        let second = lifecycle.expire(lifecycle.beginWork("Test"))
        _ = lifecycle.beginWork("Test")
        await second?.value

        #expect(app.abandons == 0)
        #expect(app.isDatabaseOpen)
    }
}
