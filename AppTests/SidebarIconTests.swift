import SwiftUI
import Testing
import UIKit
@testable import Fastermail

@Suite("Sidebar Icon Assets")
struct SidebarIconTests {
    @Test("Every asset-backed sidebar icon resolves to a bundled template image")
    @MainActor
    func everyAssetResolvesAsTemplate() throws {
        for asset in SidebarAsset.allCases {
            let image = try #require(
                UIImage(named: asset.assetName),
                "Missing sidebar icon asset '\(asset.assetName)' in Assets.xcassets/SidebarIcons"
            )
            #expect(
                image.renderingMode == .alwaysTemplate,
                "Sidebar icon '\(asset.assetName)' must use template rendering so it inherits the text colour"
            )
        }
    }

    @Test("Asset names are unique and use the fm- prefix")
    func assetNamesAreUniqueAndPrefixed() {
        let names = SidebarAsset.allCases.map(\.assetName)
        #expect(Set(names).count == names.count)
        #expect(names.allSatisfy { $0.hasPrefix("fm-") })
    }

    @Test("Custom SF Symbols resolve when valid and fall back to search when invalid")
    func customSymbolValidation() {
        #expect(SidebarIcon.symbol("bookmark").resolved == .symbol("bookmark"))
        #expect(SidebarIcon.symbol("definitely-not-a-real-symbol-name").resolved == .search)
        #expect(SidebarIcon.inbox.resolved == .inbox)
    }
}
