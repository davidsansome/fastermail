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

    /// Process-wide reference count of active `withExtensionAccess` scopes so overlapping
    /// NSE `didReceive` invocations never prematurely post `Database.suspendNotification`
    /// while another request is still writing.
    private static let activeExtensionAccessCount = Mutex(0)

    private struct LifecycleState {
        var isSuspended = false
        var isTerminallyExpired = false
        var pendingExternalChange = false
        var darwinToken: DarwinNotificationToken?
    }

    public let mode: Mode
    public let databaseURL: URL?
    public let pool: DatabasePool?
    public let queue: DatabaseQueue?
    public let writer: any DatabaseWriter
    public let reader: any DatabaseReader

    private let notificationCenter: NotificationCenter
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
        notificationCenter: NotificationCenter,
        darwinNotifier: DarwinNotifier,
        darwinNotificationName: String
    ) {
        self.mode = mode
        self.databaseURL = databaseURL
        self.pool = pool
        self.queue = queue
        self.writer = writer
        self.reader = reader
        self.notificationCenter = notificationCenter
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
            notificationCenter: .default,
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
        configuration baseConfiguration: Configuration? = nil
    ) throws -> AppGroupDatabase {
        let url = try defaultDatabaseURL(appGroupIdentifier: appGroupIdentifier)
        return try openForExtension(
            at: url,
            expectedSchemaVersion: expectedSchemaVersion,
            darwinNotificationName: darwinNotificationName,
            configuration: baseConfiguration
        )
    }

    /// Opens the shared database in lightweight single-connection `DatabaseQueue` mode for the NSE.
    ///
    /// - Never runs migrations.
    /// - Never creates a brand-new unmigrated database file if one does not yet exist.
    /// - Verifies `PRAGMA user_version == expectedSchemaVersion`, throwing
    ///   `StorageError.schemaVersionMismatch(expected:found:)` on mismatch.
    public static func openForExtension(
        at databaseURL: URL,
        expectedSchemaVersion: Int = Migrations.currentSchemaVersion,
        darwinNotificationName: String = StorageConstants.dbDidChangeNotificationName,
        configuration baseConfiguration: Configuration? = nil,
        darwinNotifier: DarwinNotifier = .shared
    ) throws -> AppGroupDatabase {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw StorageError.schemaVersionMismatch(expected: expectedSchemaVersion, found: 0)
        }

        var configuration = baseConfiguration ?? Configuration()
        configuration.observesSuspensionNotifications = true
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

        let queue = try DatabaseQueue(path: databaseURL.path, configuration: configuration)
        let foundVersion: Int
        do {
            foundVersion = try queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
        } catch {
            try? queue.close()
            throw error
        }

        guard foundVersion == expectedSchemaVersion else {
            try? queue.close()
            throw StorageError.schemaVersionMismatch(
                expected: expectedSchemaVersion,
                found: foundVersion
            )
        }

        return AppGroupDatabase(
            mode: .extension,
            databaseURL: databaseURL,
            pool: nil,
            queue: queue,
            writer: queue,
            reader: queue,
            notificationCenter: .default,
            darwinNotifier: darwinNotifier,
            darwinNotificationName: darwinNotificationName
        )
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
            notificationCenter: notificationCenter,
            darwinNotifier: .shared,
            darwinNotificationName: StorageConstants.dbDidChangeNotificationName
        )
    }

    // MARK: - Suspension & Extension Lifecycle

    /// True once ``markTerminallyExpired()`` has been called on this instance.
    public var isTerminallyExpired: Bool {
        lifecycle.withLock { $0.isTerminallyExpired }
    }

    /// Permanently marks this database instance as expired (intended for NSE
    /// `serviceExtensionTimeWillExpire`) and immediately suspends SQLite connections.
    /// Once marked terminally expired, ``resume()`` becomes a permanent no-op and
    /// ``withExtensionAccess(postDarwinNotificationOnSuccess:_:)`` refuses to open WAL locks.
    public func markTerminallyExpired() {
        lifecycle.withLock { state in
            state.isTerminallyExpired = true
            state.isSuspended = true
        }
        notificationCenter.post(name: Database.suspendNotification, object: self)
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
            if state.isTerminallyExpired {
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
    /// `resume()` is posted when the first request enters, and `suspend()` is posted
    /// only when the last active request finishes (or on `serviceExtensionTimeWillExpire`).
    /// If ``markTerminallyExpired()`` has been called, throws ``StorageError/databaseTerminallyExpired``
    /// without resuming or acquiring WAL locks.
    @discardableResult
    public func withExtensionAccess<T>(
        postDarwinNotificationOnSuccess: Bool = true,
        _ body: (any DatabaseWriter) throws -> T
    ) throws -> T {
        guard !isTerminallyExpired else {
            throw StorageError.databaseTerminallyExpired
        }

        // Counting and posting are one step: otherwise an access that is ending can suspend the database
        // after another has begun. The observers (GRDB's) only set a flag and interrupt, so they can't
        // come back for this lock.
        Self.activeExtensionAccessCount.withLock { count in
            count += 1
            if count == 1 {
                resume()
            }
        }

        defer {
            Self.activeExtensionAccessCount.withLock { count in
                count = max(0, count - 1)
                if count == 0 {
                    suspend()
                }
            }
        }

        guard !isTerminallyExpired else {
            throw StorageError.databaseTerminallyExpired
        }

        let result = try body(writer)
        if postDarwinNotificationOnSuccess {
            postCrossProcessChangeNotification()
        }
        return result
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
