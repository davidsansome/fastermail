import Foundation

/// Debug-only launch configuration parsed from `ProcessInfo.processInfo.arguments`
/// so simulator tests and local development can boot directly against `FakeJMAPServer`.
///
/// In Release builds, all fields are always `nil`/`false` regardless of launch arguments.
public struct LaunchConfiguration: Sendable, Equatable {
    public let jmapSessionURL: URL?
    public let apiToken: String?
    public let imageProxyBaseURL: URL?
    public let deviceProxyKey: String?
    public let rollingWindowDays: Int?
    public let resetLocalCache: Bool
    public let disableAnimations: Bool

    public init(
        jmapSessionURL: URL? = nil,
        apiToken: String? = nil,
        imageProxyBaseURL: URL? = nil,
        deviceProxyKey: String? = nil,
        rollingWindowDays: Int? = nil,
        resetLocalCache: Bool = false,
        disableAnimations: Bool = false
    ) {
        self.jmapSessionURL = jmapSessionURL
        self.apiToken = apiToken
        self.imageProxyBaseURL = imageProxyBaseURL
        self.deviceProxyKey = deviceProxyKey
        self.rollingWindowDays = rollingWindowDays
        self.resetLocalCache = resetLocalCache
        self.disableAnimations = disableAnimations
    }

    public static func fromProcessInfo(_ processInfo: ProcessInfo = .processInfo) -> LaunchConfiguration {
        #if DEBUG
        return parse(arguments: processInfo.arguments)
        #else
        return LaunchConfiguration()
        #endif
    }

    /// Parses Fastermail debug launch arguments:
    /// `-jmapSessionURL <url>`, `-apiToken <token>`, `-imageProxyBaseURL <url>`,
    /// `-deviceProxyKey <key>`, `-resetLocalCache`, `-disableAnimations`.
    public static func parse(arguments: [String]) -> LaunchConfiguration {
        var jmapSessionURL: URL?
        var apiToken: String?
        var imageProxyBaseURL: URL?
        var deviceProxyKey: String?
        var rollingWindowDays: Int?
        var resetLocalCache = false
        var disableAnimations = false

        var index = 0
        while index < arguments.count {
            let arg = arguments[index]

            func nextValue() -> String? {
                let nextIndex = index + 1
                guard nextIndex < arguments.count else { return nil }
                let candidate = arguments[nextIndex]
                guard !candidate.hasPrefix("-") else { return nil }
                index = nextIndex
                return candidate
            }

            func parseBoolFlag() -> Bool {
                let nextIndex = index + 1
                if nextIndex < arguments.count {
                    let next = arguments[nextIndex].lowercased()
                    if next == "true" || next == "1" || next == "yes" {
                        index = nextIndex
                        return true
                    }
                    if next == "false" || next == "0" || next == "no" {
                        index = nextIndex
                        return false
                    }
                }
                return true
            }

            switch arg {
            case "-jmapSessionURL":
                if let raw = nextValue()?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    jmapSessionURL = URL(string: raw)
                }
            case "-apiToken":
                if let raw = nextValue()?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    apiToken = raw
                }
            case "-imageProxyBaseURL":
                if let raw = nextValue()?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    imageProxyBaseURL = URL(string: raw)
                }
            case "-deviceProxyKey":
                if let raw = nextValue()?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    deviceProxyKey = raw
                }
            case "-rollingWindowDays":
                if let raw = nextValue(), let days = Int(raw), days > 0 {
                    rollingWindowDays = days
                }
            case "-resetLocalCache":
                resetLocalCache = parseBoolFlag()
            case "-disableAnimations":
                disableAnimations = parseBoolFlag()
            default:
                break
            }

            index += 1
        }

        return LaunchConfiguration(
            jmapSessionURL: jmapSessionURL,
            apiToken: apiToken,
            imageProxyBaseURL: imageProxyBaseURL,
            deviceProxyKey: deviceProxyKey,
            rollingWindowDays: rollingWindowDays,
            resetLocalCache: resetLocalCache,
            disableAnimations: disableAnimations
        )
    }
}
