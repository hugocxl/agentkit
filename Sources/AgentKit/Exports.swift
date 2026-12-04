// `import AgentKit` brings in the whole package: the conversation models and transport
// (AgentCore), local CLI conversations (AgentRuntime) and the native interface (AgentUI).
@_exported import AgentCore
@_exported import AgentRuntime
@_exported import AgentUI
import SwiftUI

// The package's old names for these, kept deprecated for code that imports its modules
// directly, would otherwise make SwiftUI's ambiguous: a module's own declarations shadow
// those of the modules it imports, so beside `import AgentKit` these names are SwiftUI's.
public typealias ColorScheme = SwiftUI.ColorScheme
public typealias ScrollView<Content: View> = SwiftUI.ScrollView<Content>
