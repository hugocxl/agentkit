import Foundation

/// Watches files and folders with the kernel's vnode events and says which of them changed,
/// so settings learn of a sign-in, an install or an edit made elsewhere the moment it lands
/// instead of asking again on a timer.
///
/// A path that exists is watched itself: a file for writes, a folder for entries added,
/// removed or renamed in it. Saving by replacing a file ends the watch on the old one, so the
/// path is watched again after every delete or rename. A path that doesn't exist yet is
/// watched through its nearest folder that does, and counts as changed once it appears.
/// Events that land close together are told once, `delay` after the last.
public final class AgentPathWatcher: @unchecked Sendable {
    /// The paths watched, as given.
    public let paths: [String]
    private let queue: DispatchQueue
    private let delay: DispatchTimeInterval
    private let onChange: @Sendable (Set<String>) -> Void
    // Touched only on `queue`.
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var pending: Set<String> = []
    private var generation = 0
    private var cancelled = false

    /// Starts watching `paths`; `onChange` runs on a private queue with the ones that changed.
    public init(paths: [String], delay: DispatchTimeInterval = .milliseconds(300),
                onChange: @escaping @Sendable (Set<String>) -> Void) {
        self.paths = Array(Set(paths.map(Self.standardized))).sorted()
        self.delay = delay
        self.onChange = onChange
        queue = DispatchQueue(label: "AgentKit.AgentPathWatcher", qos: .utility)
        queue.async { [self] in for path in self.paths { arm(path) } }
    }

    deinit {
        for source in sources.values { source.cancel() }
    }

    /// Stops watching; no change is told after it returns.
    public func cancel() {
        queue.sync {
            cancelled = true
            for source in sources.values { source.cancel() }
            sources = [:]
            pending = []
        }
    }

    private static func standardized(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    /// Watches `path`, or its nearest existing folder while it is missing.
    private func arm(_ path: String) {
        guard !cancelled else { return }
        sources[path]?.cancel()
        sources[path] = nil
        let exists = FileManager.default.fileExists(atPath: path)
        let target = exists ? path : Self.nearestExistingAncestor(of: path)
        guard let target else { return }
        let descriptor = open(target, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                               eventMask: [.write, .extend, .attrib, .delete, .rename, .link, .revoke],
                                                               queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source, !self.cancelled else { return }
            let event = source.data
            if exists {
                // A replaced or removed file is a new one to watch, if it comes back.
                if !event.isDisjoint(with: [.delete, .rename, .revoke]) { self.arm(path) }
                self.note(path)
            } else if FileManager.default.fileExists(atPath: path) {
                self.arm(path)
                self.note(path)
            } else if !event.isDisjoint(with: [.delete, .rename, .revoke, .link, .write]) {
                // A folder on the way may have appeared or gone: watch the nearest again.
                self.arm(path)
            }
        }
        source.setCancelHandler { close(descriptor) }
        sources[path] = source
        source.resume()
    }

    private func note(_ path: String) {
        pending.insert(path)
        generation += 1
        let expected = generation
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.cancelled, self.generation == expected, !self.pending.isEmpty else { return }
            let changed = self.pending
            self.pending = []
            self.onChange(changed)
        }
    }

    static func nearestExistingAncestor(of path: String) -> String? {
        var current = (path as NSString).deletingLastPathComponent
        while !current.isEmpty {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: current, isDirectory: &directory), directory.boolValue { return current }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { return nil }
            current = parent
        }
        return nil
    }
}
