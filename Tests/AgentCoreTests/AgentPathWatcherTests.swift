import XCTest
@testable import AgentCore

final class AgentPathWatcherTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentPathWatcherTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A file that appears right after the watcher is made, before the kernel watches it,
    /// is still told: a sign-in that lands in that moment must not go unnoticed.
    func testAChangeBeforeTheWatchIsArmedIsTold() throws {
        for _ in 0..<20 {
            let file = try folder().appendingPathComponent("auth.json")
            let told = expectation(description: "told")
            told.assertForOverFulfill = false
            let watcher = AgentPathWatcher(paths: [file.path], delay: .milliseconds(20)) { changed in
                if changed.contains(file.path) { told.fulfill() }
            }
            try Data("{}".utf8).write(to: file)
            wait(for: [told], timeout: 30)
            watcher.cancel()
        }
    }

    /// A file written after the watch is armed is told as before.
    func testALaterWriteIsTold() throws {
        let file = try folder().appendingPathComponent("settings.json")
        try Data("{}".utf8).write(to: file)
        let told = expectation(description: "told")
        told.assertForOverFulfill = false
        let watcher = AgentPathWatcher(paths: [file.path], delay: .milliseconds(20)) { _ in told.fulfill() }
        // Armed once the watcher's queue has run its first block.
        Thread.sleep(forTimeInterval: 0.2)
        try Data("{\"a\":1}".utf8).write(to: file)
        wait(for: [told], timeout: 30)
        watcher.cancel()
    }
}
