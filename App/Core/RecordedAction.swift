import Storage
import SyncEngine

/// A reason an action was not carried out, worded for the user.
struct ActionRefusal: Error {
    let message: String
}

extension AppRouter {
    /// Records a user's action in the outbox, then says how that went and sends it. `onRecorded`,
    /// where success is shown, runs only if something was written. The write is local, so it is
    /// worth waiting for; the send is not waited for.
    ///
    /// - Parameters:
    ///   - action: completes "Couldn't …".
    ///   - report: where a message goes instead of the banner, for sheets that cover it.
    ///   - write: returns what the outbox recorded. Nothing recorded is not an error.
    @discardableResult
    func perform(
        _ action: String,
        engine: SyncEngine,
        report: (@MainActor (String) -> Void)? = nil,
        write: @MainActor (MutationOutbox) async throws -> [PendingMutationRecord?],
        onRecorded: @MainActor () -> Void = {}
    ) async -> Bool {
        // Also after an error: an action made of several writes may have recorded some.
        defer { Task { _ = try? await engine.flushOutbox() } }

        let message: String
        var systemImage = "exclamationmark.triangle.fill"
        do {
            if try await write(engine.outbox).contains(where: { $0 != nil }) {
                onRecorded()
                return true
            }
            message = "Nothing to change"
            systemImage = "info.circle"
        } catch let refusal as ActionRefusal {
            message = refusal.message
        } catch SyncEngineError.mailboxNotFound(let role) {
            let name = ["inbox": "Inbox", "archive": "Archive", "trash": "Trash", "junk": "Spam"][role]
            message = "Couldn't \(action): no \(name.map { "\($0) " } ?? "")mailbox found."
        } catch {
            message = "Couldn't \(action). Please try again."
        }

        if let report {
            report(message)
        } else {
            showUndoBanner(message: message, systemImage: systemImage, duration: 4)
        }
        return false
    }
}
