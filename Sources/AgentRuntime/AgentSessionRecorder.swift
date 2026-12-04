import AgentCore
import Foundation

/// Where AgentKit records the raw traffic between a conversation and its provider process,
/// for reproducing a provider's behaviour offline. Off unless a host or the person turns it on.
///
/// Each provider process gets one file, `<conversation>-<time>-<provider>.agentrec.jsonl`,
/// in `directory`: a header line, then one JSON line per event, with the seconds since the
/// process launched. `"d"` says what it is: `launch` (the arguments, which carry no
/// environment), `out` (a line AgentKit wrote to the provider), `in` (a line the provider
/// wrote; `b64` replaces `line` when it isn't UTF-8), `err` (its standard error), `exit`
/// (its status) and `truncated` (the recording reached its size limit and stopped).
///
/// Lines pass through the same redaction as logs, which replaces API keys, tokens, bearer
/// headers, private keys and passwords of well-known shapes, but a recording still holds
/// the prompts, answers, file contents and paths of the conversation, so keep it private and
/// delete it once it served. The folder is made readable by its owner only, even when it
/// already existed, and so is each file. Recordings in the folder share `maxTotalBytes`,
/// the oldest deleted first.
///
/// A recording replays through the runtime against a scripted process in AgentKit's tests
/// (`AgentReplayTests`), so a provider's misbehaviour seen once can become a fixture.
public struct AgentSessionRecording: Sendable, Equatable {
    /// The folder recordings are written to.
    public var directory: URL
    /// The most a single recording may grow to; it stops, marked `truncated`, past it.
    public var maxBytes: Int
    /// The longest line kept whole; a longer one is recorded by its size alone.
    public var maxLineBytes: Int
    /// The most all recordings in `directory` may take together: as a recording starts, the
    /// oldest are deleted until a full-sized new one fits.
    public var maxTotalBytes: Int

    /// Records into `directory`, which is created when missing.
    public init(directory: URL, maxBytes: Int = 128 * 1024 * 1024, maxLineBytes: Int = 8 * 1024 * 1024,
                maxTotalBytes: Int = 1024 * 1024 * 1024) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.maxLineBytes = maxLineBytes
        self.maxTotalBytes = maxTotalBytes
    }

    /// The variable that turns recording on for a process without a host change:
    /// `AGENTKIT_RECORD_SESSIONS=/path/to/folder`. It is never passed on to the providers
    /// AgentKit starts, so what they run, such as tests of another AgentKit app, doesn't record too.
    public static let environmentVariable = "AGENTKIT_RECORD_SESSIONS"

    /// The recording `AGENTKIT_RECORD_SESSIONS` asks for, when it names an absolute folder;
    /// nil otherwise. A host's own choice takes precedence over it.
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentSessionRecording? {
        guard let path = environment[environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines),
              path.hasPrefix("/") else { return nil }
        return AgentSessionRecording(directory: URL(fileURLWithPath: path, isDirectory: true))
    }
}

/// Writes one provider process's traffic to its recording, in order, off the caller's thread.
/// Every failure to write stops the recording quietly: a recording never affects the session.
final class AgentWireRecorder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "agentkit.session-recorder", qos: .utility)
    private let started = DispatchTime.now()
    private let limits: AgentSessionRecording
    private var handle: FileHandle?
    private var written = 0
    /// The latest time written, touched only on `queue`.
    private var lastTime: Double = 0
    /// Where it records.
    let url: URL

    /// Opens a recording for a `provider` process speaking `wire`, or nil when it can't be made.
    init?(_ recording: AgentSessionRecording, session: String?, provider: String, wire: String) {
        limits = recording
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime, .withFractionalSeconds]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "")
        let safe = { (value: String) in String(value.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" }.prefix(64)) }
        let name = [session.map(safe), stamp, safe(provider), String(UUID().uuidString.prefix(8))]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "-") + ".agentrec.jsonl"
        url = recording.directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: recording.directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            // A folder that already existed keeps its own mode unless told.
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: recording.directory.path)
            Self.makeRoom(in: recording.directory, for: recording.maxBytes, total: recording.maxTotalBytes)
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return nil }
            handle = try FileHandle(forWritingTo: url)
        } catch {
            AgentLog.error("Session recording unavailable: \(error.localizedDescription)")
            return nil
        }
        append(["agentkitRecording": 1, "provider": provider, "wire": wire, "agentkit": AgentKitVersion.current,
                "startedAt": ISO8601DateFormatter().string(from: Date())], timed: false)
    }

    /// Notes the launch's arguments, redacted; the environment is never recorded.
    func launched(arguments: [String]) {
        append(["d": "launch", "arguments": arguments.map(AgentRedaction.redact)])
    }

    /// A line AgentKit wrote to the provider, without its newline.
    func wrote(_ line: Data) { record("out", line) }

    /// A line the provider wrote, without its newline.
    func read(_ line: Data) { record("in", line) }

    /// Some of the provider's standard error.
    func readError(_ chunk: Data) {
        append(["d": "err", "text": AgentRedaction.redact(String(decoding: chunk, as: UTF8.self))])
    }

    /// The provider exited with `status`; the recording ends.
    func exited(_ status: Int32) {
        append(["d": "exit", "code": Int(status)])
        queue.async { self.close() }
    }

    private func record(_ direction: String, _ line: Data) {
        guard line.count <= limits.maxLineBytes else {
            return append(["d": direction, "omitted": line.count])
        }
        // Redacted on the recorder's queue, not the provider's read path: a long line
        // takes a while, and the session mustn't wait for its recording.
        append(timed: true) {
            if let text = String(data: line, encoding: .utf8) {
                return ["d": direction, "line": AgentRedaction.redact(text)]
            }
            // Bytes that aren't UTF-8 are kept as they were, so a replay feeds the same ones,
            // unless they hold something redaction removes: then the line is kept as text,
            // with the bytes that aren't UTF-8 replaced, and says so.
            let lossy = String(decoding: line, as: UTF8.self)
            let redacted = AgentRedaction.redact(lossy)
            if redacted != lossy { return ["d": direction, "line": redacted, "lossy": true] }
            return ["d": direction, "b64": line.base64EncodedString()]
        }
    }

    private func append(_ event: [String: Any], timed: Bool = true) {
        append(timed: timed) { event }
    }

    private func append(timed: Bool, _ make: @escaping @Sendable () -> [String: Any]) {
        let elapsed = timed ? Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9 : nil
        queue.async {
            var event = make()
            if let elapsed {
                // Threads that read and write the provider time their events before they
                // queue them, so a busy machine can queue a later time first; times never
                // go back in the file, which a replay reads in order.
                let time = max((elapsed * 1000).rounded() / 1000, self.lastTime)
                self.lastTime = time
                event["t"] = time
            }
            guard let handle = self.handle,
                  var data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
            data.append(10)
            if self.written + data.count > self.limits.maxBytes {
                let marker = Data(#"{"d":"truncated"}"#.utf8) + Data([10])
                try? handle.write(contentsOf: marker)
                return self.close()
            }
            do {
                try handle.write(contentsOf: data)
                self.written += data.count
            } catch {
                AgentLog.error("Session recording stopped: \(error.localizedDescription)")
                self.close()
            }
        }
    }

    private func close() {
        try? handle?.close()
        handle = nil
    }

    /// Deletes the oldest recordings in `directory` until one of `bytes` more fits within `total`.
    static func makeRoom(in directory: URL, for bytes: Int, total: Int) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? [])
            .filter { $0.lastPathComponent.hasSuffix(".agentrec.jsonl") }
            .compactMap { url -> (url: URL, size: Int, date: Date)? in
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
                return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.date < $1.date }
        var used = files.reduce(0) { $0 + $1.size }
        for file in files where used + bytes > total {
            guard (try? FileManager.default.removeItem(at: file.url)) != nil else { continue }
            used -= file.size
        }
    }

    /// Waits until everything recorded so far is on disk; for tests.
    func flush() { queue.sync {} }
}
