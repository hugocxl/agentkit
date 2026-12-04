import AgentCore
import Foundation

/// A value the host may replace from any thread while the runtime's own queues read it.
final class AgentLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    /// Reads and changes the value in one step, holding the lock throughout.
    func withValue<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock { try body(&stored) }
    }
}

/// Reads records an older or newer build saved, giving up only the parts this build can't
/// read instead of the whole record.
///
/// Decoding is `WireJSON`'s, so missing keys with a natural empty value read as that value.
/// When a value still can't be read, as an enum case a newer build added, the record is
/// repaired one failure at a time: a value with a `fallbacks` entry takes it; otherwise the
/// value is left out, and when its type requires it, the object holding it, up to the first
/// optional value or array element. Arrays named in `losses` say what happens to an element
/// that has to go. Each repair is reported, so the caller can keep the original.
struct AgentRecordSalvage {
    /// What happens to an array element that can't be read.
    enum Loss {
        /// It is left out.
        case drop
        /// It must stay: the whole record is unreadable instead.
        case keep
        /// It is replaced by what the closure makes of its JSON.
        case replace((Any) -> Any)
    }

    /// An array whose elements are repaired one by one before the record as a whole, so a
    /// record with many unreadable elements costs one small decode each.
    struct Elements {
        let pattern: String
        let check: (Data) throws -> Void

        init<Element: Decodable>(_ pattern: String, _ type: Element.Type) {
            self.pattern = pattern
            check = { _ = try WireJSON.decode(Element.self, from: $0) }
        }
    }

    /// Values standing in for unreadable ones, by path pattern: object keys joined by `.`,
    /// with `*` for any array index, as `snapshot.items.*.kind`.
    var fallbacks: [String: Any] = [:]
    /// What happens to elements of the arrays at these path patterns; others are dropped.
    var losses: [String: Loss] = [:]
    var elements: [Elements] = []
    /// Repairs tried on one record or element before it counts as unreadable.
    var limit = 64

    /// The record in `data`, with the path patterns of what had to be repaired to read it;
    /// throws when it can't be read even so.
    func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> (value: Value, repairs: [String]) {
        do { return (try WireJSON.decode(Value.self, from: data), []) }
        catch let error as DecodingError {
            guard var json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { throw error }
            var repairs: [String] = []
            for elements in elements { try repairElements(elements, in: &json, repairs: &repairs) }
            let value = try repaired(&json, prefix: [], repairs: &repairs) {
                try WireJSON.decode(Value.self, from: $0)
            }
            return (value, repairs)
        }
    }

    // MARK: - Repairs

    /// Repairs each element of the array `elements` names on its own.
    private func repairElements(_ elements: Elements, in json: inout Any, repairs: inout [String]) throws {
        let path = elements.pattern.split(separator: ".").map { Component.key(String($0)) }
        guard let array = Self.value(json, at: path[...]) as? [Any] else { return }
        // Most arrays read whole; only one that doesn't is taken apart.
        if let data = try? JSONSerialization.data(withJSONObject: array), (try? elements.check(data)) != nil { return }
        var kept: [Any] = []
        for original in array {
            var element = original
            do {
                try repaired(&element, prefix: path.map(\.pattern) + ["*"], repairs: &repairs) {
                    try elements.check($0)
                }
                kept.append(element)
            } catch {
                switch losses[elements.pattern] ?? .drop {
                case .drop: repairs.append(elements.pattern + ".*")
                case .keep: throw error
                case .replace(let replacement):
                    repairs.append(elements.pattern + ".*")
                    kept.append(replacement(original))
                }
            }
        }
        json = Self.replacing(json, at: path[...]) { _ in kept }
    }

    /// `decode`'s result once `json` reads, repairing it as needed. `prefix` is the pattern of
    /// where `json` sits in the whole record, which fallbacks and losses are named by.
    private func repaired<Result>(_ json: inout Any, prefix: [String], repairs: inout [String],
                                  decode: (Data) throws -> Result) throws -> Result {
        var lastError: Error?
        for _ in 0...limit {
            let data = try JSONSerialization.data(withJSONObject: json, options: [.fragmentsAllowed])
            do { return try decode(data) } catch let error as DecodingError {
                lastError = error
                guard let repair = repair(for: error, in: json, prefix: prefix) else { throw error }
                json = repair.json
                repairs.append(repair.pattern)
            }
        }
        throw lastError ?? AgentRuntimeError("The record could not be repaired.")
    }

    /// `json` with the value `error` is about repaired, and that value's path pattern; nil
    /// when nothing smaller than the whole of `json` can be given up.
    private func repair(for error: DecodingError, in json: Any, prefix: [String]) -> (json: Any, pattern: String)? {
        let keys: [CodingKey]
        switch error {
        case .keyNotFound(let key, let context): keys = context.codingPath + [key]
        case .valueNotFound(_, let context), .typeMismatch(_, let context), .dataCorrupted(let context): keys = context.codingPath
        @unknown default: return nil
        }
        let path = Self.resolve(keys, in: json)
        let pattern = (prefix + path.map(\.pattern)).joined(separator: ".")
        let current = Self.value(json, at: path[...])
        if let fallback = fallbacks[pattern], !(current.map { ($0 as AnyObject).isEqual(fallback) } ?? false) {
            return (Self.replacing(json, at: path[...]) { _ in fallback }, pattern)
        }
        // A value that is there goes; a missing one takes the object that requires it along.
        let target = current != nil ? path : Array(path.dropLast())
        guard let last = target.last else { return nil }
        guard case .index = last else {
            return (Self.replacing(json, at: target[...]) { _ in nil }, (prefix + target.map(\.pattern)).joined(separator: "."))
        }
        let arrayPattern = (prefix + target.dropLast().map(\.pattern)).joined(separator: ".")
        switch losses[arrayPattern] ?? .drop {
        case .drop: return (Self.replacing(json, at: target[...]) { _ in nil }, arrayPattern + ".*")
        case .keep: return nil
        case .replace(let replacement):
            return (Self.replacing(json, at: target[...]) { $0.map(replacement) }, arrayPattern + ".*")
        }
    }

    // MARK: - JSON paths

    private enum Component {
        case key(String), index(Int)

        var pattern: String {
            switch self {
            case .key(let key): key
            case .index: "*"
            }
        }
    }

    /// `keys` as steps through `json`: an index where it holds an array, else a key.
    private static func resolve(_ keys: [CodingKey], in json: Any) -> [Component] {
        var node: Any? = json
        return keys.map { key in
            if let array = node as? [Any], let index = key.intValue {
                node = array.indices.contains(index) ? array[index] : nil
                return .index(index)
            }
            node = (node as? [String: Any])?[key.stringValue]
            return .key(key.stringValue)
        }
    }

    private static func value(_ json: Any, at path: ArraySlice<Component>) -> Any? {
        guard let first = path.first else { return json is NSNull ? nil : json }
        switch first {
        case .key(let key): return (json as? [String: Any])?[key].flatMap { value($0, at: path.dropFirst()) }
        case .index(let index):
            guard let array = json as? [Any], array.indices.contains(index) else { return nil }
            return value(array[index], at: path.dropFirst())
        }
    }

    /// `json` with the value at `path` replaced by `transform`'s result; nil removes it.
    private static func replacing(_ json: Any, at path: ArraySlice<Component>, with transform: (Any?) -> Any?) -> Any {
        guard let first = path.first else { return transform(json) ?? NSNull() }
        switch first {
        case .key(let key):
            guard var object = json as? [String: Any] else { return json }
            if path.count == 1 { object[key] = transform(object[key]) }
            else if let child = object[key] { object[key] = replacing(child, at: path.dropFirst(), with: transform) }
            return object
        case .index(let index):
            guard var array = json as? [Any], array.indices.contains(index) else { return json }
            if path.count > 1 { array[index] = replacing(array[index], at: path.dropFirst(), with: transform) }
            else if let replacement = transform(array[index]) { array[index] = replacement }
            else { array.remove(at: index) }
            return array
        }
    }
}

/// Keeps files the runtime can't read out of its way without losing them, as
/// `AgentDraftStore` does for drafts: each moves into a folder of its own under a name
/// that says when, and nothing is ever written over it.
enum AgentQuarantine {
    /// The folder in a conversation store that unreadable records move to.
    static let folder = "unreadable"

    /// Moves `file` into `folder` as `<name>.<when>.json`, or with a counter when that is
    /// taken; returns where it went.
    static func moveAside(_ file: URL, into folder: URL, name: String, at date: Date) throws -> URL {
        try place(file, into: folder, name: name, at: date) { source, target in
            guard rename(source.path, target.path) == 0 else { throw Self.renameError(errno, source) }
        }
    }

    /// Copies `file` into `folder` the same way, leaving `file` where it is.
    static func copyAside(_ file: URL, into folder: URL, name: String, at date: Date) throws -> URL {
        try place(file, into: folder, name: name, at: date) { source, target in
            try FileManager.default.copyItem(at: source, to: target)
        }
    }

    private static func place(_ file: URL, into folder: URL, name: String, at date: Date,
                              _ transfer: (URL, URL) throws -> Void) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = name + "." + formatter.string(from: date)
        for attempt in 0..<100 {
            let target = folder.appendingPathComponent(stamp + (attempt == 0 ? "" : "-\(attempt)") + ".json")
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            try transfer(file, target)
            return target
        }
        throw AgentRuntimeError("Too many unreadable copies of \(name) are already kept.")
    }

    private static func renameError(_ code: Int32, _ file: URL) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: file.path])
    }
}

/// Which save of a conversation is the latest one asked for, so the writer skips saves a
/// later one already supersedes: under a slow disk, a streaming conversation is encoded
/// once per write the disk can take rather than once per change.
final class AgentSaveSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [SessionId: UInt64] = [:]

    /// Numbers a new save of `session`.
    func next(_ session: SessionId) -> UInt64 {
        lock.withLock {
            let next = (latest[session] ?? 0) &+ 1
            latest[session] = next
            return next
        }
    }

    /// Whether no save of `session` was asked for after `sequence`.
    func isLatest(_ sequence: UInt64, of session: SessionId) -> Bool {
        lock.withLock { latest[session] == sequence }
    }
}

extension AgentSessions {
    /// Reads saved conversation records. Values a newer build added fall back to ones that
    /// are safe here: an unknown status is idle, an unknown access mode asks, an unknown item
    /// kind shows as a notice, and a queued prompt in an unknown state waits for review. An
    /// item that can't be read at all shows a notice in its place, and the rest of the
    /// conversation still loads. A turn is never left out, as checkpoints are kept by turn.
    static var savedRecords: AgentRecordSalvage {
        AgentRecordSalvage(
            fallbacks: ["snapshot.status": AgentChatStatus.idle.rawValue,
                        "snapshot.accessMode": AgentAccessMode.ask.rawValue,
                        "snapshot.items.*.kind": AgentChatItem.Kind.notice.rawValue,
                        "snapshot.items.*.tool.category": AgentToolActivity.Category.other.rawValue,
                        "snapshot.items.*.tool.status": AgentToolActivity.Status.completed.rawValue,
                        "snapshot.turns.*.status": AgentChatStatus.idle.rawValue,
                        "snapshot.queuedPrompts.*.state": AgentQueuedPrompt.State.uncertain.rawValue],
            losses: ["snapshot.items": .replace(unreadableItem), "snapshot.turns": .keep],
            elements: [.init("snapshot.items", AgentChatItem.self), .init("snapshot.turns", AgentChatTurn.self),
                       .init("snapshot.subagents", AgentSubagent.self), .init("snapshot.queuedPrompts", AgentQueuedPrompt.self)])
    }

    /// What stands in for a transcript item that can't be read, keeping its ID.
    private static func unreadableItem(_ json: Any) -> Any {
        let id = (json as? [String: Any])?["id"] as? String ?? UUID().uuidString
        return ["id": id, "kind": AgentChatItem.Kind.notice.rawValue, "isComplete": true,
                "text": "This part of the conversation was saved by a newer version and can't be shown here."] as [String: Any]
    }
}
