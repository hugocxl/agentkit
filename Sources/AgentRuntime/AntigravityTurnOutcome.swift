import Foundation
import SQLite3

/// An upstream failure `agy acp` reported as an ordinary reply followed by
/// `stopReason: "end_turn"`, read from the session's own SQLite log, read-only.
internal struct AntigravityTurnFailure: Equatable, Sendable {
    var message: String
    var isRateLimit: Bool
    var verificationURL: String?
}

internal enum AntigravityTurnOutcome {
    private static let errorStepType = 17
    private static let maxPayloadBytes = 16_384

    /// Where `agy acp` keeps each session's SQLite log.
    static var defaultConversationsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-acp/conversations", isDirectory: true)
    }

    static func databaseURL(sessionID: String, in directory: URL) -> URL? {
        guard !sessionID.isEmpty,
              sessionID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        let url = directory.appendingPathComponent("\(sessionID).db", isDirectory: false)
        // Never follow symlinks to foreign files.
        if let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
            return nil
        }
        return url
    }

    /// The highest `idx` in `steps` before a prompt begins, or `-1` if the log doesn't exist yet.
    static func lastStepIndex(sessionID: String, in directory: URL = defaultConversationsDirectory) -> Int? {
        guard let url = databaseURL(sessionID: sessionID, in: directory) else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else { return -1 }
        return withReadOnlyDatabase(at: url) { db in
            guard hasStepsTable(db) else { return -1 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT max(idx) FROM steps", -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
            return sqlite3_column_type(stmt, 0) == SQLITE_NULL ? -1 : Int(sqlite3_column_int64(stmt, 0))
        }
    }

    /// Inspects the last step added after `previousIndex`; returns a failure if it is an error step.
    static func detectError(sessionID: String, after previousIndex: Int,
                            in directory: URL = defaultConversationsDirectory) -> AntigravityTurnFailure? {
        guard let url = databaseURL(sessionID: sessionID, in: directory),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return withReadOnlyDatabase(at: url) { db -> AntigravityTurnFailure? in
            guard hasStepsTable(db) else { return nil }
            var stmt: OpaquePointer?
            let sql = "SELECT step_type, substr(step_payload, 1, ?) FROM steps WHERE idx > ? ORDER BY idx DESC LIMIT 1"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(maxPayloadBytes))
            sqlite3_bind_int64(stmt, 2, Int64(previousIndex))
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let stepType = Int(sqlite3_column_int(stmt, 0))
            guard stepType == errorStepType else { return nil }
            let text: String
            if let bytes = sqlite3_column_blob(stmt, 1) {
                let count = Int(sqlite3_column_bytes(stmt, 1))
                text = String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self)
            } else if let cString = sqlite3_column_text(stmt, 1) {
                text = String(cString: cString)
            } else {
                text = ""
            }
            return parseErrorPayload(text)
        }
    }

    static func parseErrorPayload(_ text: String) -> AntigravityTurnFailure {
        if text.contains("VALIDATION_REQUIRED") {
            let url = firstMatch(#"validation_url["\s:=]+(https?://[^\s"\\\}]+)"#, in: text, group: 1)
            let suffix = url.map { " (\($0))" } ?? ""
            return AntigravityTurnFailure(
                message: "Antigravity requires account verification before continuing\(suffix).",
                isRateLimit: false,
                verificationURL: url
            )
        }
        if let match = matchGroups(#"Error (\d{3}), Message: ((?:(?!, Status: |Error \d{3}, Message: ).)+), Status: ([A-Z_]+|\d{3}[^,\n]*)"#, in: text),
           match.count >= 4 {
            let code = match[1]
            let detail = match[2].trimmingCharacters(in: .whitespacesAndNewlines)
            let status = match[3].trimmingCharacters(in: .whitespacesAndNewlines)
            let rateLimited = code == "429" || status == "RESOURCE_EXHAUSTED" || text.contains("QUOTA_EXHAUSTED")
            return AntigravityTurnFailure(message: detail.isEmpty ? "Antigravity API error (\(code) \(status))." : detail,
                                          isRateLimit: rateLimited, verificationURL: nil)
        }
        if let match = matchGroups(#"(?<![A-Z_])([A-Z_]+) \(code (\d{3})\): ([^\n\r]+)"#, in: text),
           match.count >= 4 {
            let status = match[1]
            let code = match[2]
            let detail = match[3].trimmingCharacters(in: .whitespacesAndNewlines)
            let rateLimited = code == "429" || status == "RESOURCE_EXHAUSTED" || text.contains("QUOTA_EXHAUSTED")
            return AntigravityTurnFailure(message: detail.isEmpty ? "Antigravity API error (\(code) \(status))." : detail,
                                          isRateLimit: rateLimited, verificationURL: nil)
        }
        if text.contains("QUOTA_EXHAUSTED") || text.contains("RESOURCE_EXHAUSTED") {
            return AntigravityTurnFailure(message: "Antigravity hit a rate or quota limit.",
                                          isRateLimit: true, verificationURL: nil)
        }
        return AntigravityTurnFailure(message: "Antigravity stopped this turn because of an upstream error.",
                                      isRateLimit: false, verificationURL: nil)
    }

    // MARK: SQLite helpers

    private static func withReadOnlyDatabase<T>(at url: URL, _ body: (OpaquePointer) -> T?) -> T? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)
        return body(db)
    }

    private static func hasStepsTable(_ db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'steps'", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func firstMatch(_ pattern: String, in text: String, group: Int) -> String? {
        guard let groups = matchGroups(pattern, in: text), groups.indices.contains(group) else { return nil }
        return groups[group]
    }

    private static func matchGroups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0 ..< match.numberOfRanges).map { index in
            let range = match.range(at: index)
            return range.location == NSNotFound ? "" : ns.substring(with: range)
        }
    }
}
