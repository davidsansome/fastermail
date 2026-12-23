import Foundation
import GRDB
import Synchronization

/// Whoever uses extension databases for a limited time: one push. It exists before anything is opened, so its
/// time can run out at any stage of the work.
///
/// Uses overlap when one process handles several pushes at once, but GRDB suspends and resumes all connections of
/// the process together, those just opened included. So this holds whenever the lock is free, for each notification
/// centre the suspensions are posted on: **from the first use on, the databases are suspended exactly when no
/// owner whose time hasn't run out is opening or accessing one.**
///
/// Whoever adds the first use resumes, whoever removes the last suspends, and an expiry removes all uses of its
/// owner, for good, and suspends even if it had none.
public final class ExtensionOwner: Sendable {
    private struct Use {
        let id: UUID
        let owner: ObjectIdentifier
        let center: ObjectIdentifier
        /// `nil` while the database is being opened.
        let writer: (any DatabaseWriter)?
    }

    /// The observers (GRDB's) only set a flag and interrupt, so they can't come back for this lock.
    private static let uses = Mutex<[Use]>([])

    let notificationCenter: NotificationCenter
    /// Only set under the lock of `uses`.
    private let expired = Mutex(false)
    public var isExpired: Bool { expired.withLock { $0 } }

    /// GRDB only listens to the default centre. A test that isn't about suspension passes a `notificationCenter`
    /// of its own, so as not to suspend other tests' databases nor be suspended by them.
    public init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    /// Ends all its uses and refuses any other. Safe to repeat.
    public func expire() {
        Self.uses.withLock { uses in
            expired.withLock { $0 = true }
            let ended = uses.filter { $0.owner == ObjectIdentifier(self) }
            uses.removeAll { $0.owner == ObjectIdentifier(self) }
            if !uses.contains(where: { $0.center == ObjectIdentifier(notificationCenter) }) {
                notificationCenter.post(name: Database.suspendNotification, object: nil)
            } else {
                for use in ended { use.writer?.interrupt() }
            }
        }
    }

    /// Runs `body` with the databases resumed. `writer`: `nil` to open one.
    func use<T>(_ writer: (any DatabaseWriter)?, _ body: () throws -> T) throws -> T {
        let id = UUID()
        let center = ObjectIdentifier(notificationCenter)
        try Self.uses.withLock { uses in
            guard !isExpired else { throw StorageError.databaseTerminallyExpired }
            if !uses.contains(where: { $0.center == center }) {
                notificationCenter.post(name: Database.resumeNotification, object: nil)
            }
            uses.append(Use(id: id, owner: ObjectIdentifier(self), center: center, writer: writer))
        }
        defer {
            Self.uses.withLock { uses in
                // Gone already if the time has run out.
                if let index = uses.firstIndex(where: { $0.id == id }) {
                    uses.remove(at: index)
                    if !uses.contains(where: { $0.center == center }) {
                        notificationCenter.post(name: Database.suspendNotification, object: nil)
                    }
                }
            }
        }
        return try body()
    }
}
