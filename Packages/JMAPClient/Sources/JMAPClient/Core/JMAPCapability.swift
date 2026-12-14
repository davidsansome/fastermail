import Foundation

/// Standard JMAP capability URN identifiers defined in RFC 8620, RFC 8621, and RFC 9610.
public enum JMAPCapability: Sendable {
    public static let core = "urn:ietf:params:jmap:core"
    public static let mail = "urn:ietf:params:jmap:mail"
    public static let submission = "urn:ietf:params:jmap:submission"
    public static let vacationResponse = "urn:ietf:params:jmap:vacationresponse"
    public static let contacts = "urn:ietf:params:jmap:contacts"
    public static let blob = "urn:ietf:params:jmap:blob"
    public static let webSocket = "urn:ietf:params:jmap:websocket"
}
