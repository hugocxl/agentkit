import Darwin
import Foundation
import os

/// A provider's process group: the CLI and every shell, dev server and MCP server it starts.
///
/// Foundation starts each child as the leader of a group of its own, so signalling the group
/// reaches what the provider spawned, which signalling its pid alone would orphan. Programs
/// that start a session of their own (`setsid`) leave the group and are out of reach.
///
/// A group's id is free for reuse once its last member is gone, so the group is signalled
/// only while it can still be this provider's: never after it was seen empty, and never
/// longer than `reach` after the leader exited, by which time whatever the provider left was
/// asked to end and then killed. A provider that crashed hours before the app quits can't
/// have its old id signal another program's group that took the number since.
final class AgentProcessGroup: @unchecked Sendable {
    /// The provider's pid, which is also the group's id when it leads one.
    let leader: pid_t
    /// Whether `leader` leads a group of its own, never the host's.
    let isGroup: Bool
    /// When the leader was reaped, and whether the group was seen empty or another's since.
    private let state = OSAllocatedUnfairLock<(leaderExitedAt: Date?, gone: Bool)>(initialState: (nil, false))
    /// How long after the leader exits its group may still be signalled: the grace a stop
    /// gives, then the kill that follows it, with room to spare.
    static var reach: TimeInterval { AgentProcess.stopGrace + 2 }

    /// The group of `leader`, read right after launch, while it can't yet have been reaped.
    init(leader: pid_t) {
        self.leader = leader
        isGroup = leader > 0 && getpgid(leader) == leader && leader != getpgrp()
    }

    /// Notes that the leader exited and was reaped, which starts the time its group stays in reach.
    func leaderExited(at date: Date = Date()) {
        state.withLock { if $0.leaderExitedAt == nil { $0.leaderExitedAt = date } }
    }

    /// Whether the group may still be this provider's, so signalling it reaches only its processes.
    var inReach: Bool {
        guard isGroup else { return false }
        return state.withLock { state in
            guard !state.gone else { return false }
            guard let exited = state.leaderExitedAt else { return true }
            return Date().timeIntervalSince(exited) <= Self.reach
        }
    }

    /// Whether any process is left in the group, the leader included until it is reaped.
    var hasMembers: Bool {
        guard inReach else { return false }
        if kill(-leader, 0) == 0 { return true }
        // Gone (ESRCH), or now another user's (EPERM): either way, never this provider's again.
        state.withLock { $0.gone = true }
        return false
    }

    /// Sends `signal` to the whole group while it is in reach or, when the leader leads none,
    /// to the leader while `leaderRunning` says it is still there to receive it.
    func send(_ signal: Int32, leaderRunning: Bool) {
        if isGroup {
            if inReach { _ = kill(-leader, signal) }
        } else if leaderRunning, leader > 0 {
            _ = kill(leader, signal)
        }
    }

    /// Whether the group `leader` leads has members besides it: processes the provider
    /// started that would end with it.
    static func hasOtherMembers(leader: pid_t) -> Bool {
        guard leader > 0, getpgid(leader) == leader, leader != getpgrp() else { return false }
        var members = [pid_t](repeating: 0, count: 512)
        let bytes = members.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(leader), buffer.baseAddress, Int32(buffer.count))
        }
        guard bytes > 0 else { return false }
        return members.prefix(Int(bytes) / MemoryLayout<pid_t>.size).contains { $0 > 0 && $0 != leader }
    }
}
