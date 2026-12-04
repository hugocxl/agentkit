import AgentCore
import Foundation
import XCTest

final class AgentConnectionConveniencesTests: XCTestCase {
    private final class Backend: @unchecked Sendable {
        let lock = NSLock()
        var requests: [AgentChatRequest] = []
        var revision: UInt64 = 1
        var continuation: AsyncStream<AgentConversationChange>.Continuation?
    }

    func testTheConveniencesSendTheRequestsTheyName() async throws {
        let backend = Backend(), session = SessionId(), project = ProjectId()
        let (changes, continuation) = AsyncStream<AgentConversationChange>.makeStream()
        backend.continuation = continuation
        var connection = AgentConnection(session: session, project: project, provider: .codex, request: { request in
            backend.lock.withLock {
                backend.requests.append(request)
                return AgentChatSnapshot(session: session, project: project, provider: .codex, revision: backend.revision)
            }
        }, observe: { changes })
        connection.providerID = "work"
        try await connection.send("Hello", model: "gpt-5")
        try await connection.interrupt()
        try await connection.approve("item-1", allow: false, reason: "Not now")
        let current = try await connection.snapshot()
        XCTAssertEqual(current.revision, 1)
        XCTAssertEqual(backend.lock.withLock { backend.requests }, [
            .send(session: session, text: "Hello", model: "gpt-5", reasoningEffort: nil, provider: .codex, attachments: nil, providerID: "work"),
            .interrupt(session: session),
            .approve(session: session, request: "item-1", allow: false, always: nil, reason: "Not now"),
            .read(session: session),
        ])

        var revisions: [UInt64] = []
        for try await snapshot in connection.snapshots() {
            revisions.append(snapshot.revision)
            if revisions.count == 1 {
                backend.lock.withLock { backend.revision = 2 }
                continuation.yield(.init(session: session, revision: 2))
                continuation.finish()
            }
        }
        XCTAssertEqual(revisions, [1, 2])
    }
}
