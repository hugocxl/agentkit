import AgentCore
import Darwin
import Foundation
import os

/// The provider process groups this host launched and hasn't seen end, kept on disk so the
/// next launch can end those a crash left running.
///
/// A host that exits normally ends every provider group it started (`AgentProcess`), but one
/// that crashes or is killed leaves them: the CLI usually exits once its input closes, and the
/// dev servers, shells and MCP servers it started run on, reparented to launchd, holding ports
/// and changing files. Each host launch keeps one record file in the store's `processes`
/// folder naming the groups it runs, each by its id and its leader's start time, and how
/// recently the host was alive. On the next launch `endOrphans(in:)` reads the records of
/// hosts that are gone and ends what is left of their groups.
///
/// Process ids are reused, so nothing is signalled on the strength of a number alone:
/// - a leader that still runs is taken for the provider only when its start time is the one
///   recorded and it still leads its group;
/// - when the leader is gone, a member of its group is taken for something the provider
///   started only when it started after the provider and no later than the host was last
///   known alive. The system never gives a new process the id of a group that still has
///   members, so a group with that id formed later would have started after the record's
///   host had gone, and is left alone.
///
/// Records are bounded, and so is the cleanup: at most `maxRecords` groups per file, a short
/// grace before a kill, and files too old to trust are dropped without signalling anything.
///
/// Nothing is signalled on a record that can't be trusted. A record whose host's start time
/// is unknown can't tell a live host, such as another app sharing the store, from a gone
/// one, so it is left alone. And records are read only from a folder and files the user
/// owns that no one else may write, never through a link, since whoever could write one
/// could name any process for the next launch to end. A live leader must also still run the
/// program recorded for it. That narrows, but can't close, what a writer running as the same
/// user could forge: such a writer can read the id, start time and program of the user's
/// other processes. Signing records with a key kept in the Keychain would close it, at the
/// cost of Keychain prompts for unsigned hosts and tests; instead, keep the store out of any
/// folder an agent may write, as the default Application Support store is.
final class AgentProcessLedger: @unchecked Sendable, Equatable {
    static func == (lhs: AgentProcessLedger, rhs: AgentProcessLedger) -> Bool { lhs === rhs }

    struct Group: Codable, Equatable {
        /// The group's id, which is its leader's pid.
        var id: Int32
        /// The leader's start time, in microseconds since 1970.
        var leaderStart: UInt64
        /// The leader's program, by path; nil in records from before it was kept.
        var executable: String?
    }

    struct Record: Codable {
        var hostPID: Int32
        var hostStart: UInt64
        /// When the host was last known alive; it refreshes it while groups run.
        var aliveAt: Date
        var groups: [Group]
    }

    /// How often a host with groups running notes that it is alive.
    static let heartbeat: TimeInterval = 60
    static let maxRecords = 256
    /// Records older than this are dropped unsignalled: too much may have reused their ids.
    static let maxAge: TimeInterval = 14 * 24 * 3600

    let directory: URL
    let file: URL
    private let queue = DispatchQueue(label: "agentkit.process-ledger", qos: .utility)
    private var groups: [Group] = []
    private var timer: DispatchSourceTimer?
    private let now: @Sendable () -> Date

    /// The ledger of this host launch in `directory`, the store's `processes` folder.
    init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
        let host = getpid()
        file = directory.appendingPathComponent("\(host)-\(Self.startTime(of: host) ?? 0)-\(UUID().uuidString.prefix(8)).json")
    }

    /// Notes a group the host just launched.
    func launched(_ group: AgentProcessGroup) {
        guard group.isGroup, let start = Self.startTime(of: group.leader) else { return }
        let executable = Self.executable(of: group.leader)
        queue.async {
            guard self.groups.count < Self.maxRecords else { return }
            self.groups.append(Group(id: group.leader, leaderStart: start, executable: executable))
            self.save()
        }
    }

    /// Forgets a group: it ended, or was ended.
    func ended(_ group: AgentProcessGroup) {
        queue.async {
            guard let index = self.groups.firstIndex(where: { $0.id == group.leader }) else { return }
            self.groups.remove(at: index)
            self.save()
        }
    }

    /// The groups recorded now; for tests.
    var recorded: [Group] { queue.sync { groups } }

    private func save() {
        if groups.isEmpty {
            timer?.cancel(); timer = nil
            try? FileManager.default.removeItem(at: file)
            return
        }
        write()
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.heartbeat, repeating: Self.heartbeat, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in self?.write() }
        timer.resume()
        self.timer = timer
    }

    private func write() {
        let host = getpid()
        // Without its own start time a record can't show the host is alive, so a sibling
        // reading it would have to leave it alone anyway: none is written.
        guard let start = Self.startTime(of: host) else {
            return AgentLog.error("Provider process ledger unavailable: the host's start time is unknown.")
        }
        let record = Record(hostPID: host, hostStart: start, aliveAt: now(), groups: groups)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(record).write(to: file, options: .atomic)
        } catch {
            AgentLog.error("Provider process ledger unavailable: \(error.localizedDescription)")
        }
    }

    deinit { timer?.cancel() }

    // MARK: Cleanup

    /// What `endOrphans` did.
    struct Cleanup: Equatable {
        /// Processes it asked to end, the leaders' groups and the members it identified.
        var signalled: [Int32] = []
        /// Records of hosts that are gone that it read and removed.
        var records = 0
    }

    /// Ends the provider groups that hosts which are no longer running left in `directory`,
    /// then removes their records. Leaves the records of hosts that still run, such as
    /// another process sharing the folder. Blocks for up to `grace` while what it asked to
    /// end exits, then kills what didn't; call it off the main thread.
    @discardableResult
    static func endOrphans(in directory: URL, grace: TimeInterval = 2, now: Date = Date()) -> Cleanup {
        var cleanup = Cleanup()
        guard ownedPrivately(directory.path, kind: S_IFDIR) else {
            if FileManager.default.fileExists(atPath: directory.path) {
                AgentLog.error("Provider process records in \(directory.path) were left alone: others may write to the folder.")
            }
            return cleanup
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.prefix(64)
        var targets: [(pid: Int32, start: UInt64, group: Bool)] = []
        let host = getpid()
        for file in files {
            // Not read, and not removed: it may not be ours to touch.
            guard ownedPrivately(file.path, kind: S_IFREG) else { continue }
            guard let data = readPrivately(file.path),
                  let record = try? JSONDecoder().decode(Record.self, from: data) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            // A record that can't show whether its host still runs is never acted on; once
            // too old to matter it goes.
            guard record.hostPID > 0, record.hostStart != 0 else {
                if now.timeIntervalSince(record.aliveAt) > maxAge { try? FileManager.default.removeItem(at: file) }
                continue
            }
            // A host that still runs keeps its groups; this one's own are its business.
            if record.hostPID == host || startTime(of: record.hostPID) == record.hostStart { continue }
            cleanup.records += 1
            try? FileManager.default.removeItem(at: file)
            guard now.timeIntervalSince(record.aliveAt) <= maxAge else { continue }
            // Started no later than the host was last known alive, with room for the heartbeat.
            let latest = UInt64(max(0, record.aliveAt.timeIntervalSince1970 + heartbeat * 2) * 1_000_000)
            for group in record.groups.prefix(maxRecords) where group.id > 1 && group.id != getpgrp() {
                if let leader = info(of: group.id) {
                    // Still the program recorded, when the record names one: a record naming
                    // another live group by its id and start time must name its program too.
                    if leader.start == group.leaderStart, leader.pgid == group.id,
                       group.executable.map({ $0 == executable(of: group.id) }) ?? true {
                        targets.append((group.id, leader.start, true))
                    }
                    // A live process with that id that isn't the provider: its group isn't the provider's.
                    continue
                }
                for member in members(of: group.id) {
                    guard let found = info(of: member), found.pgid == group.id,
                          found.start >= group.leaderStart, found.start <= latest else { continue }
                    targets.append((member, found.start, false))
                }
            }
        }
        guard !targets.isEmpty else { return cleanup }
        for target in targets {
            _ = kill(target.group ? -target.pid : target.pid, SIGTERM)
            cleanup.signalled.append(target.pid)
            AgentLog.logger.info("orphaned_provider_ended pid=\(target.pid, privacy: .public) group=\(target.group, privacy: .public)")
        }
        let deadline = Date().addingTimeInterval(grace)
        func alive(_ target: (pid: Int32, start: UInt64, group: Bool)) -> Bool {
            if target.group { return kill(-target.pid, 0) == 0 && (info(of: target.pid).map { $0.start == target.start } ?? true) }
            return info(of: target.pid)?.start == target.start
        }
        while targets.contains(where: alive), Date() < deadline { usleep(20_000) }
        for target in targets where alive(target) {
            // Checked again just before: the process is still the one identified.
            if target.group {
                if info(of: target.pid).map({ $0.start == target.start && $0.pgid == target.pid }) ?? true { _ = kill(-target.pid, SIGKILL) }
            } else if info(of: target.pid)?.start == target.start {
                _ = kill(target.pid, SIGKILL)
            }
        }
        return cleanup
    }

    /// Whether `path` is a `kind` (a folder or a regular file, not a link) the user owns that
    /// no one else may write.
    static func ownedPrivately(_ path: String, kind: mode_t) -> Bool {
        var status = stat()
        guard lstat(path, &status) == 0 else { return false }
        return status.st_mode & S_IFMT == kind && status.st_uid == getuid() && status.st_mode & (S_IWGRP | S_IWOTH) == 0
    }

    /// The contents of regular file `path`, opened without following a link and checked as
    /// opened, so it can't be swapped between the check and the read; nil past 1 MiB, or
    /// when it isn't the user's alone.
    static func readPrivately(_ path: String) -> Data? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid(),
              status.st_mode & (S_IWGRP | S_IWOTH) == 0, status.st_size <= 1 << 20 else { return nil }
        return try? handle.read(upToCount: 1 << 20) ?? Data()
    }

    /// The path of the program process `pid` runs, or nil when it is gone.
    static func executable(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// A process's start time in microseconds since 1970 and its group, or nil when it is gone.
    static func info(of pid: Int32) -> (start: UInt64, pgid: Int32)? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        // A zombie keeps its entry until it is reaped; it runs nothing.
        guard info.pbi_status != UInt32(SZOMB) else { return nil }
        return (info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec, Int32(bitPattern: info.pbi_pgid))
    }

    static func startTime(of pid: Int32) -> UInt64? { info(of: pid)?.start }

    /// The processes in group `id`, bounded.
    static func members(of id: Int32) -> [Int32] {
        var members = [pid_t](repeating: 0, count: 512)
        let bytes = members.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(id), buffer.baseAddress, Int32(buffer.count))
        }
        guard bytes > 0 else { return [] }
        return members.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }
}
