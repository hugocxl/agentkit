import AgentCore
import XCTest

final class AgentPermissionPolicyTests: XCTestCase {
    private func request(_ kind: AgentPermissionRequest.Kind, paths: [String] = [], directory: String = "/work/app") -> AgentPermissionRequest {
        AgentPermissionRequest(provider: .claude, tool: "Read", kind: kind, paths: paths, workingDirectory: directory)
    }

    func testPathsAreInsideResolvesRelativePathsAndRefusesEscapes() {
        XCTAssertTrue(request(.read, paths: ["/work/app/Sources/A.swift", "README.md"]).pathsAreInside())
        XCTAssertTrue(request(.read, paths: ["/work/app"]).pathsAreInside())
        XCTAssertFalse(request(.read, paths: ["../other/secret"]).pathsAreInside())
        XCTAssertFalse(request(.read, paths: ["/work/app/../../etc/passwd"]).pathsAreInside())
        XCTAssertFalse(request(.read, paths: ["/work/application/file"]).pathsAreInside(), "A sibling sharing the prefix is outside")
        XCTAssertFalse(request(.read, paths: ["/work/app/a", "/etc/hosts"]).pathsAreInside(), "Every path must be inside")
        XCTAssertFalse(request(.read).pathsAreInside(), "No path is no proof")
        XCTAssertTrue(request(.read, paths: ["/tmp/x/y"]).pathsAreInside("/tmp/x"))
    }

    func testADenyAlwaysCarriesAReasonAndPoliciesCompose() {
        let silent = AgentPermissionPolicy { _ in .deny(reason: "  ") }
        XCTAssertEqual(silent.decide(request(.read)), .deny(reason: "The app's permission policy doesn't allow this."))
        let network = AgentPermissionPolicy { $0.kind == .network ? .deny(reason: "Offline.") : .ask }
        let reads = AgentPermissionPolicy { $0.kind == .read ? .allow : .ask }
        let both = AgentPermissionPolicy.first(network, then: reads)
        XCTAssertEqual(both.decide(request(.network)), .deny(reason: "Offline."))
        XCTAssertEqual(both.decide(request(.read)), .allow)
        XCTAssertEqual(both.decide(request(.command)), .ask)
        XCTAssertEqual(network, network)
        XCTAssertNotEqual(network, reads)
    }
}
