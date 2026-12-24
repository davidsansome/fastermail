import Foundation
import JMAPClient
import Storage

extension Sequence<EmailAddressValue> {
    /// Each address once, as it was first given, without blanks around it.
    public func withoutDuplicates() -> [EmailAddressValue] {
        var seen = Set<String>()
        return compactMap { address in
            let email = address.email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !email.isEmpty, seen.insert(MailAddress.key(email)).inserted else { return nil }
            return EmailAddressValue(name: address.name, email: email)
        }
    }
}
