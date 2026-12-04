import XCTest
import AgentCore

final class ThemeCatalogTests: XCTestCase {
    func testBundledThemesShowAsAgentKitButKeepTheirSavedNames() {
        XCTAssertEqual(ThemeCatalog.defaultDark, "Tab", "Hosts saved this name; it must keep resolving")
        XCTAssertEqual(ThemeCatalog.defaultLight, "Tab Light")
        XCTAssertEqual(ThemeEntry(name: ThemeCatalog.defaultDark, scheme: AgentColorScheme()).displayName, "AgentKit")
        XCTAssertEqual(ThemeEntry(name: ThemeCatalog.defaultLight, scheme: AgentColorScheme()).displayName, "AgentKit Light")
        XCTAssertEqual(ThemeEntry(name: "Dracula", scheme: AgentColorScheme()).displayName, "Dracula")
        XCTAssertNotNil(ThemeCatalog.load(customDirectory: nil).find(ThemeCatalog.defaultDark), "The saved name still finds the bundled theme")
    }
}
