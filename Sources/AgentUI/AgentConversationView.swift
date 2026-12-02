import SwiftUI

/// Embeds an existing native conversation controller in SwiftUI without recreating its session.
/// It takes whatever room the host proposes, as an inspector or split view column does, and
/// reflows to it; give each conversation its own `.id` so a new one replaces the view.
@MainActor
public struct AgentConversationView: NSViewControllerRepresentable {
    public let controller: AgentConversationViewController
    public init(controller: AgentConversationViewController) { self.controller = controller }
    public func makeNSViewController(context: Context) -> AgentConversationViewController { controller }
    public func updateNSViewController(_ controller: AgentConversationViewController, context: Context) {}

    /// The proposal, not the controller's fitting size: native content reflows to the host's column.
    public func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: AgentConversationViewController,
                             context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}
