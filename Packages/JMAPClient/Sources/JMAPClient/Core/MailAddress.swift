import Foundation

/// The two spellings of an internationalized domain, "münchen.de" and "xn--mnchen-3ya.de", are the same one.
public enum MailAddress {
    /// `domain` as the mail system knows it. One that can't be converted is returned as it is.
    public static func asciiDomain(_ domain: String) -> String {
        guard domain.utf8.contains(where: { $0 >= 0x80 }) else { return domain }
        var url = URLComponents()
        url.host = domain
        // What isn't a host name is percent-encoded instead.
        guard let ascii = url.encodedHost, !ascii.contains("%") else { return domain }
        return ascii
    }

    /// `address` as it is sent, which is in ASCII unless the part before the "@" isn't.
    public static func ascii(_ address: String) -> String {
        guard let at = address.lastIndex(of: "@") else { return address }
        return address[...at] + asciiDomain(String(address[address.index(after: at)...]))
    }

    /// The same for two spellings of one address.
    public static func key(_ address: String) -> String {
        ascii(address.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
    }
}
