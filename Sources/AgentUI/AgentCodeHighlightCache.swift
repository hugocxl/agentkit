import Foundation

/// The highlighting of long code blocks, kept across rows: scrolling a long answer back into
/// view mounts its blocks again without tokenizing them again. Blocks this long are also
/// highlighted off the main thread when they first appear, showing their text plain until
/// the colors are ready.
@MainActor
final class AgentCodeHighlightCache {
    static let shared = AgentCodeHighlightCache(capacity: 24)

    /// Blocks with at least this many lines are cached and highlighted in the background.
    static let longBlockLines = 400

    private struct Key: Hashable {
        let language: SyntaxLanguage
        let source: String
    }

    let capacity: Int
    private var entries: [Key: (snapshot: SyntaxHighlighter.Snapshot, use: UInt64)] = [:]
    private var clock: UInt64 = 0
    /// Highlightings made, on any thread, for tests.
    private(set) var highlightCount = 0

    init(capacity: Int) { self.capacity = max(1, capacity) }

    static func isLong(lineCount: Int) -> Bool { lineCount >= longBlockLines }

    func snapshot(_ source: String, language: SyntaxLanguage) -> SyntaxHighlighter.Snapshot? {
        let key = Key(language: language, source: source)
        guard let entry = entries[key] else { return nil }
        clock += 1
        entries[key] = (entry.snapshot, clock)
        return entry.snapshot
    }

    func store(_ snapshot: SyntaxHighlighter.Snapshot, source: String, language: SyntaxLanguage) {
        clock += 1
        entries[Key(language: language, source: source)] = (snapshot, clock)
        if entries.count > capacity, let oldest = entries.min(by: { $0.value.use < $1.value.use })?.key {
            entries[oldest] = nil
        }
    }

    /// Highlights `source` off the main thread.
    func highlight(_ source: String, language: SyntaxLanguage) async -> SyntaxHighlighter.Snapshot {
        highlightCount += 1
        let snapshot = await Task.detached(priority: .userInitiated) {
            SyntaxHighlighter.snapshot(of: source, language: language)
        }.value
        store(snapshot, source: source, language: language)
        return snapshot
    }

    /// Highlights `source` now, through the cache.
    func highlightNow(_ source: String, language: SyntaxLanguage) -> SyntaxHighlighter.Snapshot {
        if let cached = snapshot(source, language: language) { return cached }
        highlightCount += 1
        let snapshot = SyntaxHighlighter.snapshot(of: source, language: language)
        store(snapshot, source: source, language: language)
        return snapshot
    }

    func removeAll() {
        entries.removeAll()
        highlightCount = 0
    }
}
