import Foundation
import GRDB

/// Gives `onChange` what `fetch` reads, at once and after each write to what it read, until the task is
/// canceled. `AppGroupDatabase` reports the writes of other processes.
///
/// Writes made while `onChange` runs are answered by one more call, with the newest value.
///
/// - Parameter isDuplicate: A value equal to the one before is not passed on. Where something else also
///   shows what is read here, pass `false` and compare with what is shown: a change and its reversal
///   can reach here as one unchanged value.
/// - Parameter regions: The writes that are answered, if not all to what `fetch` reads.
@MainActor
func follow<Value: Equatable & Sendable>(
    _ reader: any DatabaseReader,
    isDuplicate: @escaping @Sendable (Value, Value) -> Bool = { $0 == $1 },
    regions: [any DatabaseRegionConvertible]? = nil,
    fetch: @escaping @Sendable (Database) throws -> Value,
    onChange: (Value) async -> Void
) async {
    // The latest one is kept, so that one posted before it is waited for isn't missed.
    let (resumes, resumed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    let token = NotificationCenter.default.addObserver(
        forName: Database.resumeNotification, object: nil, queue: nil
    ) { _ in
        resumed.yield()
    }
    defer { NotificationCenter.default.removeObserver(token) }
    var delay = Duration.milliseconds(250)
    while !Task.isCancelled {
        do {
            let observation = regions.map { ValueObservation.tracking(regions: $0, fetch: fetch) }
                ?? ValueObservation.tracking(fetch)
            let values = observation
                .removeDuplicates(by: isDuplicate)
                .values(in: reader, bufferingPolicy: .bufferingNewest(1))
            for try await value in values {
                delay = .milliseconds(250)
                await onChange(value)
            }
            return
        } catch {
            // An error ends an observation. A suspended database is left alone until it resumes.
            let code = (error as? DatabaseError)?.resultCode
            if code == .SQLITE_ABORT || code == .SQLITE_INTERRUPT {
                for await _ in resumes { break }
                delay = .milliseconds(250)
            } else {
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, .seconds(5))
            }
        }
    }
}
