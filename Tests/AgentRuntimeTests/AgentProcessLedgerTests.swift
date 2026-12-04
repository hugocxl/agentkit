import AgentCore
import Darwin
import Foundation
import XCTest
@testable import AgentRuntime

/// Provider process groups a crashed host left running end on its next launch, and nothing
/// else does, however its ids were reused since.
final class AgentProcessLedgerTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agent-ledger-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A process group like a provider's: `script` run by a shell that leads its own group.
    private func group(_ script: String) throws -> (process: Process, input: Pipe, output: Pipe) {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let pid = process.processIdentifier
        addTeardownBlock {
            // What is left of the group, then the shell itself while it is still this one.
            _ = kill(-pid, SIGKILL)
            if process.isRunning { _ = kill(pid, SIGKILL) }
            try? input.fileHandleForWriting.close()
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning, Date() < deadline { usleep(10_000) }
        }
        return (process, input, output)
    }

    /// A record left by a host that is gone: its pid is a process that exited, its start a time no process has.
    private func writeRecord(in directory: URL, groups: [AgentProcessLedger.Group], aliveAt: Date = Date()) throws {
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let record = AgentProcessLedger.Record(hostPID: gone.processIdentifier, hostStart: 1, aliveAt: aliveAt, groups: groups)
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("\(gone.processIdentifier)-1.json"))
    }

    private func line(from pipe: Pipe) throws -> String {
        var data = Data()
        while !data.contains(10), let byte = try pipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty { data.append(byte) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func alive(_ pid: Int32) -> Bool { AgentProcessLedger.info(of: pid) != nil }

    func testAGroupACrashedHostLeftRunningIsEnded() async throws {
        let directory = try folder()
        let fixture = try group("sleep 300 & echo $!; wait")
        let leader = fixture.process.processIdentifier
        let child = try XCTUnwrap(Int32(try line(from: fixture.output)))
        let start = try XCTUnwrap(AgentProcessLedger.startTime(of: leader))
        try writeRecord(in: directory, groups: [.init(id: leader, leaderStart: start)])

        let cleanup = AgentProcessLedger.endOrphans(in: directory)
        XCTAssertEqual(cleanup.signalled, [leader])
        XCTAssertEqual(cleanup.records, 1)
        try await eventually { !fixture.process.isRunning }
        try await eventually { !alive(child) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty, "Its record is gone")
    }

    func testTheServiceEndsWhatACrashedLaunchLeftAsItOpens() async throws {
        let root = try folder()
        let processes = root.appendingPathComponent("processes", isDirectory: true)
        try FileManager.default.createDirectory(at: processes, withIntermediateDirectories: true)
        let fixture = try group("sleep 300 & wait")
        let leader = fixture.process.processIdentifier
        try writeRecord(in: processes, groups: [.init(id: leader, leaderStart: try XCTUnwrap(AgentProcessLedger.startTime(of: leader)))])
        let service = try AgentRuntimeService(storageDirectory: root, checkpoints: AgentCheckpointStore(), projectDirectory: { _ in root })
        defer { service.shutdown() }
        XCTAssertEqual(service.processLedger.directory, processes)
        try await eventually { !fixture.process.isRunning }
    }

    func testARecycledLeaderIdIsNeverSignalled() throws {
        let directory = try folder()
        let fixture = try group("read x")
        let pid = fixture.process.processIdentifier
        let start = try XCTUnwrap(AgentProcessLedger.startTime(of: pid))
        // The record names the same id, started at another time: another program's now.
        try writeRecord(in: directory, groups: [.init(id: pid, leaderStart: start - 5_000_000)])
        let cleanup = AgentProcessLedger.endOrphans(in: directory, grace: 0.2)
        XCTAssertEqual(cleanup.signalled, [])
        XCTAssertTrue(fixture.process.isRunning)
    }

    /// Review 4 L8: a leader whose program isn't the one recorded is never signalled, so a
    /// record naming another live group by its id and start time ends nothing.
    func testALeaderRunningAnotherProgramThanRecordedIsNeverSignalled() async throws {
        let directory = try folder()
        let fixture = try group("read x")
        let pid = fixture.process.processIdentifier
        let start = try XCTUnwrap(AgentProcessLedger.startTime(of: pid))
        try writeRecord(in: directory, groups: [.init(id: pid, leaderStart: start, executable: "/usr/local/bin/claude")])
        let cleanup = AgentProcessLedger.endOrphans(in: directory, grace: 0.2)
        XCTAssertEqual(cleanup.signalled, [])
        XCTAssertTrue(fixture.process.isRunning)

        let recorded = try XCTUnwrap(AgentProcessLedger.executable(of: pid))
        XCTAssertTrue(recorded.hasPrefix("/"), recorded)
        try writeRecord(in: directory, groups: [.init(id: pid, leaderStart: start, executable: recorded)])
        XCTAssertEqual(AgentProcessLedger.endOrphans(in: directory, grace: 0.2).signalled, [pid], "The program recorded is ended")
        try await eventually { !fixture.process.isRunning }
    }

    func testWhatALeaderLeftIsEndedOnlyWhenItStartedWhileTheHostLived() async throws {
        for (hostAlive, ended) in [(true, true), (false, false)] {
            let directory = try folder()
            let fixture = try group("sleep 300 & echo $!; read x")
            let leader = fixture.process.processIdentifier
            let child = try XCTUnwrap(Int32(try line(from: fixture.output)))
            let start = try XCTUnwrap(AgentProcessLedger.startTime(of: leader))
            // The leader exits, as a CLI does when its host's pipe closes; its child runs on.
            try fixture.input.fileHandleForWriting.close()
            try await eventually { !fixture.process.isRunning }
            XCTAssertTrue(alive(child))
            let childStart = try XCTUnwrap(AgentProcessLedger.startTime(of: child))
            // A host last alive well before the child started can't have left it.
            let aliveAt = hostAlive ? Date() : Date(timeIntervalSince1970: Double(childStart) / 1e6 - 3600)
            try writeRecord(in: directory, groups: [.init(id: leader, leaderStart: start)], aliveAt: aliveAt)
            let cleanup = AgentProcessLedger.endOrphans(in: directory, grace: 0.5)
            XCTAssertEqual(cleanup.signalled, ended ? [child] : [])
            if ended { try await eventually { !alive(child) } } else { XCTAssertTrue(alive(child)) }
            _ = kill(child, SIGKILL)
        }
    }

    func testARunningHostsRecordsAreLeftAlone() throws {
        let directory = try folder()
        let fixture = try group("read x")
        let pid = fixture.process.processIdentifier
        let start = try XCTUnwrap(AgentProcessLedger.startTime(of: pid))
        let own = AgentProcessLedger.Record(hostPID: getpid(), hostStart: try XCTUnwrap(AgentProcessLedger.startTime(of: getpid())),
                                            aliveAt: Date(), groups: [.init(id: pid, leaderStart: start)])
        try JSONEncoder().encode(own).write(to: directory.appendingPathComponent("own.json"))
        try Data("not json".utf8).write(to: directory.appendingPathComponent("broken.json"))
        let cleanup = AgentProcessLedger.endOrphans(in: directory, grace: 0.2)
        XCTAssertEqual(cleanup.signalled, [])
        XCTAssertTrue(fixture.process.isRunning)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["own.json"], "An unreadable record is dropped")
    }

    // MARK: Review 3 L4

    /// A record whose host start time is unknown can't tell a live host from a gone one, so
    /// it is never acted on: the host may be a sibling whose own start time read failed.
    func testARecordWithoutAHostStartIsNeverActedOn() throws {
        let directory = try folder()
        let fixture = try group("read x")
        let pid = fixture.process.processIdentifier
        let start = try XCTUnwrap(AgentProcessLedger.startTime(of: pid))
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        for hostStart: UInt64 in [0] {
            let record = AgentProcessLedger.Record(hostPID: gone.processIdentifier, hostStart: hostStart, aliveAt: Date(),
                                                   groups: [.init(id: pid, leaderStart: start)])
            try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("zero-\(hostStart).json"))
        }
        let unknownHost = AgentProcessLedger.Record(hostPID: 0, hostStart: 5, aliveAt: Date(), groups: [.init(id: pid, leaderStart: start)])
        try JSONEncoder().encode(unknownHost).write(to: directory.appendingPathComponent("no-host.json"))
        let cleanup = AgentProcessLedger.endOrphans(in: directory, grace: 0.2)
        XCTAssertEqual(cleanup.signalled, [])
        XCTAssertTrue(fixture.process.isRunning)
    }

    /// Two hosts sharing one store, each with its ledger and a provider running, and a third
    /// that opens it: none ends another's live provider.
    func testHostsSharingAStoreNeverEndEachOthersProviders() async throws {
        let directory = try folder()
        let first = AgentProcessLedger(directory: directory), second = AgentProcessLedger(directory: directory)
        var processes: [AgentProcess] = []
        for ledger in [first, second] {
            processes.append(try AgentProcess(launch: .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 300 & wait"],
                                                            environment: ["PATH": "/usr/bin:/bin"]),
                                              directory: directory.path, ledger: ledger, onLine: { _ in }, onExit: { _, _ in }))
        }
        defer { processes.forEach { $0.stop() } }
        try await eventually { first.recorded.count == 1 && second.recorded.count == 1 }
        try await eventually { (try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) == 2 }
        // Another live host's record, as a second app sharing the storage root writes it.
        let sibling = try group("read x"), provider = try group("read x")
        let siblingStart = try XCTUnwrap(AgentProcessLedger.startTime(of: sibling.process.processIdentifier))
        let providerStart = try XCTUnwrap(AgentProcessLedger.startTime(of: provider.process.processIdentifier))
        let record = AgentProcessLedger.Record(hostPID: sibling.process.processIdentifier, hostStart: siblingStart, aliveAt: Date(),
                                               groups: [.init(id: provider.process.processIdentifier, leaderStart: providerStart)])
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("sibling.json"))
        let cleanup = AgentProcessLedger.endOrphans(in: directory, grace: 0.2)
        XCTAssertEqual(cleanup.signalled, [])
        XCTAssertEqual(cleanup.records, 0)
        XCTAssertTrue(processes.allSatisfy(\.isRunning))
        XCTAssertTrue(provider.process.isRunning)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 3, "every live host keeps its record")
    }

    /// Records anyone else could have written are never read: a folder or file others can
    /// write, a file another user owns, or a link.
    func testRecordsOthersCouldWriteAreNeverRead() throws {
        let fixture = try group("read x")
        let pid = fixture.process.processIdentifier
        let start = try XCTUnwrap(AgentProcessLedger.startTime(of: pid))
        // A record others may write.
        let open = try folder()
        try writeRecord(in: open, groups: [.init(id: pid, leaderStart: start)])
        for file in try FileManager.default.contentsOfDirectory(at: open, includingPropertiesForKeys: nil) {
            XCTAssertEqual(chmod(file.path, 0o666), 0)
        }
        XCTAssertEqual(AgentProcessLedger.endOrphans(in: open, grace: 0.2).signalled, [])
        // A folder others may write.
        let shared = try folder()
        XCTAssertEqual(chmod(shared.path, 0o777), 0)
        try writeRecord(in: shared, groups: [.init(id: pid, leaderStart: start)])
        XCTAssertEqual(AgentProcessLedger.endOrphans(in: shared, grace: 0.2).signalled, [])
        // A link to a record elsewhere.
        let linked = try folder(), elsewhere = try folder()
        try writeRecord(in: elsewhere, groups: [.init(id: pid, leaderStart: start)])
        let target = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: elsewhere, includingPropertiesForKeys: nil).first)
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("link.json"), withDestinationURL: target)
        XCTAssertEqual(AgentProcessLedger.endOrphans(in: linked, grace: 0.2).signalled, [])
        XCTAssertTrue(fixture.process.isRunning)
    }

    func testAProviderIsRecordedWhileItsGroupRunsAndForgottenOnceItEnds() async throws {
        let directory = try folder()
        let ledger = AgentProcessLedger(directory: directory)
        let process = try AgentProcess(launch: .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 300 & wait"],
                                                     environment: ["PATH": "/usr/bin:/bin"]),
                                       directory: directory.path, ledger: ledger, onLine: { _ in }, onExit: { _, _ in })
        try await eventually { ledger.recorded.count == 1 }
        XCTAssertEqual(ledger.recorded.first?.id, process.processIdentifier)
        let record = try JSONDecoder().decode(AgentProcessLedger.Record.self, from: Data(contentsOf: ledger.file))
        XCTAssertEqual(record.hostPID, getpid())
        XCTAssertEqual(record.groups, ledger.recorded)
        process.stop()
        try await eventually { ledger.recorded.isEmpty }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.file.path))
    }
}
