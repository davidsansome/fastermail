import Foundation

public enum ProvisioningProfile {
    /// The entitlements in an `embedded.mobileprovision`, a property list inside a signed (CMS) envelope.
    public static func entitlements(in data: Data) -> [String: Any]? {
        guard let raw = String(data: data, encoding: .isoLatin1),
              let start = raw.range(of: "<?xml"),
              let end = raw.range(of: "</plist>", range: start.lowerBound..<raw.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                from: Data(raw[start.lowerBound..<end.upperBound].utf8), format: nil
              ) as? [String: Any]
        else { return nil }
        return plist["Entitlements"] as? [String: Any]
    }
}
