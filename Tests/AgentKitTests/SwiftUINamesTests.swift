import AgentKit
import SwiftUI
import XCTest

/// Ordinary SwiftUI written beside `import AgentKit` (review 4 M3): no name the package
/// exports may make a common SwiftUI type ambiguous. This file only has to compile.
private struct HostView: View {
    @Environment(\.colorScheme) private var scheme: ColorScheme
    @State private var on = false

    var body: some View {
        ScrollView {
            VStack {
                Text("Agent").font(Font.headline).foregroundStyle(Color.accentColor)
                Label("Settings", systemImage: "gear")
                Toggle("On", isOn: $on)
                Button("Go") {}
                Image(systemName: "bubble")
                Link("Docs", destination: URL(fileURLWithPath: "/"))
                List { Section("Recent") { Text("One") } }
                Menu("More") { Button("Copy") {} }
                ProgressView()
                Divider()
                Spacer()
            }
        }
        .background(scheme == .dark ? Color.black : Color.white)
    }
}

final class SwiftUINamesTests: XCTestCase {
    @MainActor
    func testOrdinarySwiftUICompilesBesideAgentKit() {
        let scheme: ColorScheme = .dark
        XCTAssertEqual(scheme, SwiftUI.ColorScheme.dark)
        let view: ScrollView<Text> = ScrollView { Text("x") }
        XCTAssertNotNil(view)
        XCTAssertNotNil(HostView().body)
        // AgentKit's own types keep their names.
        XCTAssertNotNil(AgentColorScheme.parse(""))
        XCTAssertTrue(AgentScrollView.isSubclass(of: NSScrollView.self))
    }
}
