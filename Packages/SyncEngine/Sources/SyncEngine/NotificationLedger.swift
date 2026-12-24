import Foundation
import GRDB
import Storage

/// What the extension leaves in a notification's `userInfo` for the app, and for its own later runs.
public enum NotificationKey {
    public static let accountId = "accountId"
    public static let threadId = "threadId"
    public static let emailId = "emailId"
    /// On the summary of several emails, which opens the Inbox.
    public static let openInbox = "openInbox"
    /// On the summary: when the newest email it stands for was received.
    public static let cutoff = "cutoff"
    /// On one that alerts nobody by itself.
    public static let quiet = "fmQuiet"
}

/// What one push announces: the newest new emails on their own, and one summary for the rest.
public struct NotificationPlan: Sendable, Equatable {
    /// Enough to see what came in without filling Notification Center.
    public static let individualLimit = 5
    /// The category of a notification about one email, whose actions the app registers.
    public static let emailCategory = "EMAIL_NOTIFICATION"

    /// Newest first. The first becomes the push's own notification.
    public let individual: [EmailRecord]
    public let summarised: [EmailRecord]
    /// There is more new mail than was fetched, so it can't be counted.
    public let hasUnknownMore: Bool

    public init(candidates: [EmailRecord], hasUnknownMore: Bool = false, limit: Int = individualLimit) {
        let sorted = candidates.sorted(by: Self.isNewer)
        individual = Array(sorted.prefix(limit))
        summarised = Array(sorted.dropFirst(limit))
        self.hasUnknownMore = hasUnknownMore && !candidates.isEmpty
    }

    static func isNewer(_ a: EmailRecord, than b: EmailRecord) -> Bool {
        (a.receivedAt, a.id) > (b.receivedAt, b.id)
    }

    /// The plan when there is no ledger to consult, only what is still showing. Errs towards silence.
    public static func withoutLedger(
        _ fetched: [EmailRecord], isTruncated: Bool, shown: ShownNotifications
    ) -> NotificationPlan {
        let new = fetched.filter { !shown.covers($0) }
        let oldest = fetched.max(by: isNewer)
        return NotificationPlan(candidates: new, hasUnknownMore: isTruncated && new.contains { $0.id == oldest?.id })
    }

    public enum Announcement: Sendable, Equatable {
        case email(EmailRecord)
        /// `count` is `nil` when it isn't known. `newest` is the newest email the summary stands for.
        case more(count: Int?, emailIds: [String], newest: EmailRecord)

        /// The emails this has told the user about once it is posted.
        public var emailIds: [String] {
            switch self {
            case .email(let email): [email.id]
            case .more(_, let emailIds, _): emailIds
            }
        }
    }

    /// Everything but the newest, in the order to post it: the summary, then oldest to newest, so that the
    /// newest ends up on top.
    public var earlier: [Announcement] {
        var announcements: [Announcement] = []
        if !summarised.isEmpty || hasUnknownMore, let newest = summarised.first ?? individual.last {
            announcements.append(.more(
                count: hasUnknownMore ? nil : summarised.count,
                emailIds: summarised.map(\.id),
                newest: newest
            ))
        }
        return announcements + individual.dropFirst().reversed().map { .email($0) }
    }

    /// The same email always gets the same identifier, so posting it again replaces it.
    public static func identifier(emailId: String, accountId: String) -> String {
        "mail|\(accountId)|\(emailId)"
    }

    /// There is only ever one summary: a newer one replaces it.
    public static func identifier(of announcement: Announcement, accountId: String) -> String {
        switch announcement {
        case .email(let email): identifier(emailId: email.id, accountId: accountId)
        case .more: "mail-more|\(accountId)"
        }
    }

    /// Posts ``earlier``, confirming each once posted. Stops when cancelled; one that fails or was never
    /// reached is left for the next push.
    public func postEarlier(
        post: (Announcement) async throws -> Void,
        confirm: (Announcement) -> Void
    ) async {
        for announcement in earlier {
            if Task.isCancelled { return }
            do {
                try await post(announcement)
                confirm(announcement)
            } catch {}
        }
    }
}

/// What the account's notifications still in Notification Center have told the user. It stands in for the
/// ledger where that has no record: a post never confirmed, or one made without the database.
public struct ShownNotifications: Sendable, Equatable {
    public var emailIds: Set<String> = []
    /// The newest email a summary stands for.
    public var summaryCutoff: Double?

    public init() {}

    public init(userInfos: [[AnyHashable: Any]], accountId: String) {
        for userInfo in userInfos where userInfo[NotificationKey.accountId] as? String == accountId {
            if let emailId = userInfo[NotificationKey.emailId] as? String { emailIds.insert(emailId) }
            if let cutoff = userInfo[NotificationKey.cutoff] as? Double { summaryCutoff = max(summaryCutoff ?? cutoff, cutoff) }
        }
    }

    public func covers(_ email: EmailRecord) -> Bool {
        emailIds.contains(email.id) || summaryCutoff.map { email.receivedAt <= $0 } == true
    }
}

/// Which emails have been announced, shared by overlapping extension runs through the database.
///
/// An email is first claimed by one run, then marked announced once its notification is posted.
/// `accounts.lastNotifiedReceivedAt` never passes an email that is claimed or still owed.
public enum NotificationLedger {
    /// Mail this much older than the newest announced is still announced: deliveries close together
    /// don't always become visible in the order of their `receivedAt`.
    public static let lateArrivalGrace: TimeInterval = 10 * 60
    /// A claim this old was left by a run that died; the extension lives 30 seconds at most.
    public static let claimLifetime: TimeInterval = 40

    /// The `after` of the query for new mail, or `nil` before there is a watermark.
    static func searchStart(accountId: String, in db: Database) throws -> Double? {
        guard let watermark = try watermark(accountId: accountId, in: db) else { return nil }
        let floor = try floor(accountId: accountId, in: db)
        return max(watermark - lateArrivalGrace, floor ?? 0)
    }

    /// Claims for `claim` those of `candidates` (unread Inbox mail just fetched) that nobody has
    /// announced or is announcing.
    ///
    /// - Parameters:
    ///   - isTruncated: the server has more mail matching the query than it returned.
    ///   - askedById: owed emails the server was also asked for by id.
    ///   - onlyById: those of `candidates` that the query did not return.
    ///   - cachedIds: emails that were on the phone before this fetch.
    static func claim(
        _ candidates: [EmailRecord],
        isTruncated: Bool,
        askedById: Set<String> = [],
        onlyById: Set<String> = [],
        cachedIds: Set<String>,
        shown: ShownNotifications,
        accountId: String,
        claim: String,
        now: TimeInterval,
        in db: Database
    ) throws -> NotificationPlan {
        guard let account = try Row.fetchOne(
            db,
            sql: "SELECT lastNotifiedReceivedAt, lastFullSyncAt FROM accounts WHERE accountId = ?",
            arguments: [accountId]
        ) else { return NotificationPlan(candidates: []) }
        let watermark: Double? = account["lastNotifiedReceivedAt"]
        let lastFullSyncAt: Double? = account["lastFullSyncAt"]
        // The first sync hasn't finished: what is new isn't known yet, and the app is open.
        guard watermark != nil || lastFullSyncAt != nil else { return NotificationPlan(candidates: []) }
        let floor = try floor(accountId: accountId, in: db)

        let rows = try Row.fetchAll(
            db,
            sql: "SELECT emailId, receivedAt, isAnnounced, claimedAt FROM notification_ledger WHERE accountId = ?",
            arguments: [accountId]
        )
        var announced = Set<String>()
        var claimed = Set<String>()
        var owed: [String: Double] = [:]
        for row in rows {
            let emailId: String = row["emailId"]
            let claimedAt: Double? = row["claimedAt"]
            if row["isAnnounced"] {
                announced.insert(emailId)
            } else if (claimedAt ?? 0) > now - claimLifetime {
                claimed.insert(emailId)
            } else {
                owed[emailId] = row["receivedAt"]
            }
        }
        // Posted, but not recorded.
        for email in candidates where !announced.contains(email.id) && shown.covers(email) {
            try db.execute(
                sql: """
                    INSERT INTO notification_ledger (accountId, emailId, receivedAt, isAnnounced)
                    VALUES (?, ?, ?, 1)
                    ON CONFLICT (accountId, emailId) DO UPDATE SET isAnnounced = 1, claimedBy = NULL, claimedAt = NULL
                """,
                arguments: [accountId, email.id, email.receivedAt]
            )
            announced.insert(email.id)
            claimed.remove(email.id)
            owed[email.id] = nil
        }
        let eligible = candidates.filter { email in
            guard !announced.contains(email.id), !claimed.contains(email.id) else { return false }
            guard let watermark else { return !cachedIds.contains(email.id) }
            if owed[email.id] != nil { return true }
            return email.receivedAt >= watermark - lateArrivalGrace && floor.map { email.receivedAt > $0 } != false
        }

        // Owed mail that is no longer new (read, or gone from the Inbox) stops holding the watermark back.
        // A full query says nothing about what lies beyond it.
        let oldest = candidates.filter { !onlyById.contains($0.id) }.max(by: NotificationPlan.isNewer)
        let eligibleIds = Set(eligible.map(\.id))
        for (emailId, receivedAt) in owed where !eligibleIds.contains(emailId) {
            let isGone = !isTruncated || askedById.contains(emailId)
                || oldest.map { receivedAt > $0.receivedAt } == true
                || floor.map { $0 >= receivedAt } == true
            guard isGone else { continue }
            try db.execute(
                sql: "DELETE FROM notification_ledger WHERE accountId = ? AND emailId = ?",
                arguments: [accountId, emailId]
            )
        }
        for email in eligible {
            try db.execute(
                sql: """
                    INSERT INTO notification_ledger (accountId, emailId, receivedAt, isAnnounced, claimedBy, claimedAt)
                    VALUES (?, ?, ?, 0, ?, ?)
                    ON CONFLICT (accountId, emailId) DO UPDATE
                    SET isAnnounced = 0, claimedBy = excluded.claimedBy, claimedAt = excluded.claimedAt
                """,
                arguments: [accountId, email.id, email.receivedAt, claim, now]
            )
        }
        try advance(accountId: accountId, now: now, in: db)

        // If the oldest fetched is already dealt with, so is whatever lies beyond it.
        let hasUnknownMore = isTruncated && eligible.contains { $0.id == oldest?.id }
        return NotificationPlan(candidates: eligible, hasUnknownMore: hasUnknownMore)
    }

    /// Records a posted notification.
    ///
    /// - Parameter coveringOlder: set for a summary of mail that couldn't all be fetched: the newest email it
    ///   stands for. Nothing that old is announced again.
    static func confirm(
        _ emailIds: [String], coveringOlder newestCovered: String?, accountId: String, now: TimeInterval,
        in db: Database
    ) throws {
        for emailId in emailIds {
            try db.execute(
                sql: """
                    UPDATE notification_ledger SET isAnnounced = 1, claimedBy = NULL, claimedAt = NULL
                    WHERE accountId = ? AND emailId = ?
                """,
                arguments: [accountId, emailId]
            )
        }
        if let newestCovered {
            try db.execute(
                sql: "UPDATE notification_ledger SET coversOlder = 1 WHERE accountId = ? AND emailId = ?",
                arguments: [accountId, newestCovered]
            )
        }
        try advance(accountId: accountId, now: now, in: db)
    }

    /// Mail up to here was covered by a summary that couldn't count it.
    private static func floor(accountId: String, in db: Database) throws -> Double? {
        try Double.fetchOne(
            db,
            sql: "SELECT MAX(receivedAt) FROM notification_ledger WHERE accountId = ? AND coversOlder = 1",
            arguments: [accountId]
        )
    }

    /// Moves the watermark up to the newest announced email, but not past one still claimed or owed, and
    /// drops the rows it has left behind.
    private static func advance(accountId: String, now: TimeInterval, in db: Database) throws {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT MAX(receivedAt) FILTER (WHERE isAnnounced = 1) AS newest,
                       MIN(receivedAt) FILTER (WHERE isAnnounced = 0) AS owed
                FROM notification_ledger WHERE accountId = ?
            """,
            arguments: [accountId]
        ), let newest: Double = row["newest"] else { return }
        let owed: Double? = row["owed"]
        let reached = min(newest, owed ?? newest)
        let current = try watermark(accountId: accountId, in: db)
        let updated = max(current ?? reached, reached)
        if updated != current {
            try db.execute(
                sql: "UPDATE accounts SET lastNotifiedReceivedAt = ?, updatedAt = ? WHERE accountId = ?",
                arguments: [updated, now, accountId]
            )
        }
        // Older mail is never looked at again.
        try db.execute(
            sql: "DELETE FROM notification_ledger WHERE accountId = ? AND isAnnounced = 1 AND receivedAt < ?",
            arguments: [accountId, updated - lateArrivalGrace]
        )
    }

    /// Gives up what `claim` has not announced, so the next push can.
    static func release(claim: String, accountId: String, in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE notification_ledger SET claimedBy = NULL, claimedAt = NULL
                WHERE accountId = ? AND claimedBy = ?
            """,
            arguments: [accountId, claim]
        )
    }

    /// Records the mail already there when the first bootstrap sets the watermark, so that
    /// ``lateArrivalGrace`` doesn't reach back and announce it.
    static func recordExisting(accountId: String, upTo watermark: TimeInterval, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO notification_ledger (accountId, emailId, receivedAt, isAnnounced)
                SELECT accountId, id, receivedAt, 1 FROM emails
                WHERE accountId = ? AND receivedAt BETWEEN ? AND ?
            """,
            arguments: [accountId, watermark - lateArrivalGrace, watermark]
        )
    }

    private static func watermark(accountId: String, in db: Database) throws -> Double? {
        try Double.fetchOne(
            db,
            sql: "SELECT lastNotifiedReceivedAt FROM accounts WHERE accountId = ?",
            arguments: [accountId]
        )
    }
}
