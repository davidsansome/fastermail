import Foundation
import GRDB
import SQLite3
import Synchronization

/// Cross-process-safe SQLite database wrapper for Fastermail.
///
/// - **Main app mode (`openMainApp`)**: opens a GRDB `DatabasePool` in WAL mode with
///   `observesSuspensionNotifications = true`, runs schema migrations, applies
///   `NSFileProtectionCompleteUntilFirstUserAuthentication` on iOS, and optionally
///   observes `DarwinNotifier` (`com.davidsansome.fastermail.dbDidChange`) to refresh
///   in-process `ValueObservation` streams when the NSE commits (deferring and replaying
///   notifications that arrive while the main app is suspended).
/// - **NSE mode (`openForExtension`)**: opens a lightweight single-connection `DatabaseQueue`
///   (for the 24 MB NSE memory budget), **never** runs migrations, and verifies
///   `PRAGMA user_version == currentSchemaVersion` (throwing `StorageError.schemaVersionMismatch`
///   if mismatched so the NSE can safely skip DB writes).
public final class AppGroupDatabase: Sendable {
    public enum Mode: String, Sendable {
        case mainApp
        case `extension`
        case inMemory
    }

    private struct LifecycleState {
        var isSuspended = false
        var pendingExternalChange = false
        var darwinToken: DarwinNotificationToken?
    }

    public let mode: Mode
    public let databaseURL: URL?
    public let pool: DatabasePool?
    public let queue: DatabaseQueue?
    public let writer: any DatabaseWriter
    public let reader: any DatabaseReader
    /// Next to the database, and protected and backed up like it.
    public let draftAttachments: DraftAttachmentStore

    private let owner: ExtensionOwner
    private var notificationCenter: NotificationCenter { owner.notificationCenter }
    private let darwinNotifier: DarwinNotifier
    private let darwinNotificationName: String
    private let lifecycle = Mutex(LifecycleState())
    private let refreshQueue = DispatchQueue(
        label: "com.davidsansome.fastermail.storage.darwin-refresh",
        qos: .utility
    )

    private init(
        mode: Mode,
        databaseURL: URL?,
        pool: DatabasePool?,
        queue: DatabaseQueue?,
        writer: any DatabaseWriter,
        reader: any DatabaseReader,
        owner: ExtensionOwner,
        darwinNotifier: DarwinNotifier,
        darwinNotificationName: String
    ) {
        self.mode = mode
        self.databaseURL = databaseURL
        self.pool = pool
        self.queue = queue
        self.writer = writer
        self.reader = reader
        self.draftAttachments = DraftAttachmentStore(
            directory: (databaseURL?.deletingLastPathComponent() ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent(
                    databaseURL == nil ? "DraftAttachments-\(UUID().uuidString)" : "DraftAttachments", isDirectory: true
                )
        )
        self.owner = owner
        self.darwinNotifier = darwinNotifier
        self.darwinNotificationName = darwinNotificationName
    }

    deinit {
        stopObservingDarwinNotifications()
    }

    // MARK: - Container Helpers

    /// Returns the App Group container directory URL.
    public static func appGroupContainerURL(
        appGroupIdentifier: String = StorageConstants.appGroupIdentifier,
        fileManager: FileManager = .default
    ) throws -> URL {
        guard let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) else {
            throw StorageError.appGroupContainerUnavailable(appGroupIdentifier)
        }
        return url
    }

    /// Returns `<appGroupContainer>/Database/fastermail.sqlite`.
    public static func defaultDatabaseURL(
        appGroupIdentifier: String = StorageConstants.appGroupIdentifier,
        fileName: String = StorageConstants.databaseFileName,
        fileManager: FileManager = .default
    ) throws -> URL {
        let container = try appGroupContainerURL(
            appGroupIdentifier: appGroupIdentifier,
            fileManager: fileManager
        )
        return container
            .appendingPathComponent("Database", isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    // MARK: - Main-App Mode

    /// Opens the shared database in main-app mode using the default App Group container.
    public static func openMainApp(
        appGroupIdentifier: String = StorageConstants.appGroupIdentifier,
        observesDarwinChanges: Bool = true,
        darwinNotificationName: String = StorageConstants.dbDidChangeNotificationName,
        configuration baseConfiguration: Configuration? = nil
    ) throws -> AppGroupDatabase {
        let url = try defaultDatabaseURL(appGroupIdentifier: appGroupIdentifier)
        return try openMainApp(
            at: url,
            observesDarwinChanges: observesDarwinChanges,
            darwinNotificationName: darwinNotificationName,
            configuration: baseConfiguration
        )
    }

    /// Opens the shared database in main-app mode at an explicit file URL.
    ///
    /// Configures `DatabasePool` (WAL mode), `observesSuspensionNotifications = true`,
    /// persistent WAL (`SQLITE_FCNTL_PERSIST_WAL`), iOS file protection, and runs migrations.
    ///
    /// Tests pass `observesSuspensionNotifications: false`: the extension is another process, so its
    /// suspensions never reach the app, but in one test process they would.
    public static func openMainApp(
        at databaseURL: URL,
        observesSuspensionNotifications: Bool = true,
        observesDarwinChanges: Bool = true,
        darwinNotificationName: String = StorageConstants.dbDidChangeNotificationName,
        configuration baseConfiguration: Configuration? = nil,
        darwinNotifier: DarwinNotifier = .shared
    ) throws -> AppGroupDatabase {
        let directoryURL = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: nil
        )
        try applyFileProtection(toDirectory: directoryURL)

        var configuration = baseConfiguration ?? Configuration()
        configuration.observesSuspensionNotifications = observesSuspensionNotifications
        configuration.foreignKeysEnabled = true
        if case .immediateError = configuration.busyMode {
            configuration.busyMode = .timeout(5.0)
        }
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            if !db.configuration.readonly, let conn = db.sqliteConnection {
                var flag: CInt = 1
                let code = withUnsafeMutablePointer(to: &flag) { flagPtr in
                    sqlite3_file_control(conn, nil, SQLITE_FCNTL_PERSIST_WAL, flagPtr)
                }
                guard code == SQLITE_OK else {
                    throw DatabaseError(resultCode: ResultCode(rawValue: code))
                }
            }
        }

        let pool = try DatabasePool(path: databaseURL.path, configuration: configuration)
        try Migrations.migrator.migrate(pool)
        try applyFileProtection(toDatabaseFilesAt: databaseURL)

        let database = AppGroupDatabase(
            mode: .mainApp,
            databaseURL: databaseURL,
            pool: pool,
            queue: nil,
            writer: pool,
            reader: pool,
            owner: ExtensionOwner(),
            darwinNotifier: darwinNotifier,
            darwinNotificationName: darwinNotificationName
        )

        if observesDarwinChanges {
            database.startObservingDarwinNotifications()
        }

        return database
    }

    // MARK: - Notification Service Extension (NSE) Mode

    /// Opens the shared database in lightweight NSE mode using the default App Group container.
    public static func openForExtension(
        appGroupIdentifier: String = StorageConstants.appGroupIdentifier,
        expectedSchemaVersion: Int = Migrations.currentSchemaVersion,
        darwinNotificationName: String = StorageConstants.dbDidChangeNotificationName,
        configuration baseConfiguration: Configuration? = nil,
        owner: ExtensionOwner = ExtensionOwner()
    ) throws -> AppGroupDatabase {
        let url = try defaultDatabaseURL(appGroupIdentifier: appGroupIdentifier)
        return try openForExtension(
            at: url,
            expectedSchemaVersion: expectedSchemaVersion,
            darwinNotificationName: darwinNotificationName,
            configuration: baseConfiguration,
            owner: owner
        )
    }

    /// Opens the shared database in lightweight single-connection `DatabaseQueue` mode for the NSE.
    ///
    /// - Never runs migrations.
    /// - Never creates a brand-new unmigrated database file if one does not yet exist.
    /// - Verifies `PRAGMA user_version == expectedSchemaVersion`, throwing
    ///   `StorageError.schemaVersionMismatch(expected:found:)` on mismatch.
    /// - Returns it suspended, which leaves it readable, unless another push is using the database: writes go
    ///   through ``withExtensionAccess(postDarwinNotificationOnSuccess:_:)``.
    /// - Throws `StorageError.databaseTerminallyExpired` if the time of `owner` has run out, also while opening.
    public static func openForExtension(
        at databaseURL: URL,
        expectedSchemaVersion: Int = Migrations.currentSchemaVersion,
        darwinNotificationName: String = StorageConstants.dbDidChangeNotificationName,
        configuration baseConfiguration: Configuration? = nil,
        darwinNotifier: DarwinNotifier = .shared,
        owner: ExtensionOwner = ExtensionOwner()
    ) throws -> AppGroupDatabase {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw StorageError.schemaVersionMismatch(expected: expectedSchemaVersion, found: 0)
        }

        var configuration = baseConfiguration ?? Configuration()
        configuration.observesSuspensionNotifications = owner.notificationCenter === NotificationCenter.default
        configuration.foreignKeysEnabled = true
        configuration.journalMode = .wal
        if case .immediateError = configuration.busyMode {
            configuration.busyMode = .timeout(3.0)
        }
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            // Keep extension memory footprint minimal (approx. 1 MB page cache).
            try db.execute(sql: "PRAGMA cache_size = -1024")
        }

        return try owner.use(nil) {
            let queue = try DatabaseQueue(path: databaseURL.path, configuration: configuration)
            do {
                // It listens for suspensions only now, so it missed one posted while it was being made.
                guard !owner.isExpired else { throw StorageError.databaseTerminallyExpired }
                let foundVersion = try queue.read { db in
                    try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                }
                guard foundVersion == expectedSchemaVersion else {
                    throw StorageError.schemaVersionMismatch(expected: expectedSchemaVersion, found: foundVersion)
                }
            } catch {
                try? queue.close()
                throw error
            }
            return AppGroupDatabase(
                mode: .extension,
                databaseURL: databaseURL,
                pool: nil,
                queue: queue,
                writer: queue,
                reader: queue,
                owner: owner,
                darwinNotifier: darwinNotifier,
                darwinNotificationName: darwinNotificationName
            )
        }
    }

    // MARK: - In-Memory Mode (Tests)

    /// Opens an in-memory `DatabaseQueue`, optionally running all schema migrations.
    ///
    /// Suspension is posted process-wide; a test that drives the extension's lifecycle passes its own
    /// `notificationCenter` so as not to suspend other tests' databases.
    public static func openInMemory(
        runMigrations: Bool = true,
        observesSuspensionNotifications: Bool = false,
        configuration baseConfiguration: Configuration? = nil,
        notificationCenter: NotificationCenter = .default
    ) throws -> AppGroupDatabase {
        var configuration = baseConfiguration ?? Configuration()
        configuration.observesSuspensionNotifications = observesSuspensionNotifications
        configuration.foreignKeysEnabled = true

        let queue = try DatabaseQueue(configuration: configuration)
        if runMigrations {
            try Migrations.migrator.migrate(queue)
        }

        return AppGroupDatabase(
            mode: .inMemory,
            databaseURL: nil,
            pool: nil,
            queue: queue,
            writer: queue,
            reader: queue,
            owner: ExtensionOwner(notificationCenter: notificationCenter),
            darwinNotifier: .shared,
            darwinNotificationName: StorageConstants.dbDidChangeNotificationName
        )
    }

    // MARK: - Suspension & Extension Lifecycle

    /// True once ``markTerminallyExpired()`` has been called, or the owner's time has run out.
    public var isTerminallyExpired: Bool { owner.isExpired }

    /// Permanently marks this database instance as expired (intended for NSE
    /// `serviceExtensionTimeWillExpire`) and immediately suspends SQLite connections, unless another push is
    /// using the database: then only this one's work is interrupted, and the last to finish suspends.
    /// Once marked terminally expired, ``resume()`` becomes a permanent no-op and
    /// ``withExtensionAccess(postDarwinNotificationOnSuccess:_:)`` refuses to open WAL locks.
    public func markTerminallyExpired() {
        lifecycle.withLock { $0.isSuspended = true }
        owner.expire()
    }

    /// Suspends SQLite connections by posting `Database.suspendNotification` so iOS
    /// never terminates the process with `0xdead10cc` while holding WAL/SHM locks.
    public func suspend() {
        lifecycle.withLock { $0.isSuspended = true }
        notificationCenter.post(name: Database.suspendNotification, object: self)
    }

    /// Resumes suspended SQLite connections by posting `Database.resumeNotification`.
    /// If cross-process Darwin change notifications arrived while suspended, replays
    /// a refresh so in-process `ValueObservation` streams catch up immediately.
    /// Refuses to resume once ``markTerminallyExpired()`` has been called.
    public func resume() {
        let outcome = lifecycle.withLock { state -> (allowed: Bool, needsReplay: Bool) in
            if owner.isExpired {
                return (false, false)
            }
            state.isSuspended = false
            let pending = state.pendingExternalChange
            state.pendingExternalChange = false
            return (true, pending)
        }
        guard outcome.allowed else { return }
        notificationCenter.post(name: Database.resumeNotification, object: self)

        if outcome.needsReplay {
            refreshQueue.async { [weak self] in
                guard let self else { return }
                self.attemptExternalChangeNotification()
            }
        }
    }

    /// Reference-counted lifecycle wrapper intended for Notification Service Extension
    /// `didReceive` handlers.
    ///
    /// Overlapping NSE requests in the same process safely share the process-wide
    /// `Database.resumeNotification` / `Database.suspendNotification` lifecycle:
    /// the first request to enter resumes, and the last to finish or run out of time suspends.
    /// If ``markTerminallyExpired()`` has been called, throws ``StorageError/databaseTerminallyExpired``
    /// without resuming or acquiring WAL locks.
    @discardableResult
    public func withExtensionAccess<T>(
        postDarwinNotificationOnSuccess: Bool = true,
        _ body: (any DatabaseWriter) throws -> T
    ) throws -> T {
        try owner.use(writer) {
            guard !isTerminallyExpired else {
                throw StorageError.databaseTerminallyExpired
            }

            let result = try body(writer)
            if postDarwinNotificationOnSuccess {
                postCrossProcessChangeNotification()
            }
            return result
        }
    }

    // MARK: - Cross-Process Change Notifications

    /// Posts the Darwin notification so other processes (e.g., the main app) refresh observations.
    public func postCrossProcessChangeNotification() {
        darwinNotifier.post(name: darwinNotificationName)
    }

    /// Notifies in-process GRDB `ValueObservation` subscribers that external changes
    /// were committed to the SQLite database.
    ///
    /// Uses a `.deferred` transaction inside `writeWithoutTransaction` so GRDB triggers
    /// `databaseDidCommit()` on observers without acquiring SQLite's cross-process write lock.
    public func notifyExternalChanges() throws {
        try writer.writeWithoutTransaction { db in
            try db.inTransaction(.deferred) {
                try db.notifyChanges(in: .fullDatabase)
                return .commit
            }
        }
    }

    /// Has observers read again, off the caller's thread, or on resume if suspended. For a return to the app:
    /// another process's notification may not have arrived.
    public func refreshExternalChanges() {
        refreshQueue.async { [weak self] in
            self?.attemptExternalChangeNotification()
        }
    }

    /// Reads the current SQLite `PRAGMA user_version`.
    public func schemaVersion() throws -> Int {
        try reader.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
    }

    /// Closes the underlying GRDB connection(s) and cancels Darwin observation.
    public func close() throws {
        stopObservingDarwinNotifications()
        if let pool {
            try pool.close()
        } else if let queue {
            try queue.close()
        }
    }

    private func startObservingDarwinNotifications() {
        let token = darwinNotifier.observe(name: darwinNotificationName) { [weak self] in
            guard let self else { return }
            self.refreshQueue.async { [weak self] in
                self?.attemptExternalChangeNotification()
            }
        }
        lifecycle.withLock { $0.darwinToken = token }
    }

    private func attemptExternalChangeNotification() {
        let currentlySuspended = lifecycle.withLock { state -> Bool in
            if state.isSuspended {
                state.pendingExternalChange = true
                return true
            }
            return false
        }
        guard !currentlySuspended else { return }

        do {
            try notifyExternalChanges()
        } catch let error as DatabaseError
            where error.resultCode == .SQLITE_ABORT || error.resultCode == .SQLITE_INTERRUPT
        {
            lifecycle.withLock { $0.pendingExternalChange = true }
        } catch {
            // Connection closed or transient error; ignore cleanly.
        }
    }

    private func stopObservingDarwinNotifications() {
        let token = lifecycle.withLock { state -> DarwinNotificationToken? in
            let existing = state.darwinToken
            state.darwinToken = nil
            return existing
        }
        token?.cancel()
    }

    // MARK: - iOS File Protection

    /// Applies `NSFileProtectionCompleteUntilFirstUserAuthentication` to the SQLite directory
    /// and companion `.sqlite`, `-wal`, and `-shm` files on iOS. No-op on macOS.
    public static func applyFileProtection(toDatabaseFilesAt databaseURL: URL) throws {
        try applyFileProtection(toDirectory: databaseURL.deletingLastPathComponent())
        #if os(iOS)
        let fm = FileManager.default
        let paths = [
            databaseURL.path,
            databaseURL.path + "-wal",
            databaseURL.path + "-shm",
        ]
        for path in paths where fm.fileExists(atPath: path) {
            try fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: path
            )
        }
        #endif
    }

    private static func applyFileProtection(toDirectory directoryURL: URL) throws {
        #if os(iOS)
        let fm = FileManager.default
        if fm.fileExists(atPath: directoryURL.path) {
            try fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directoryURL.path
            )
        }
        #endif
    }
}
