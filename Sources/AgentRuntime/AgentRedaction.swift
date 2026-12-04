import Foundation

/// Hides secrets in text bound for logs and failure messages, such as a provider's stderr.
///
/// It replaces API keys and tokens of well-known shapes, `Authorization` headers, bearer
/// tokens, private key blocks, passwords in URLs, `NAME=value` pairs whose name says they hold
/// a secret, and `NAME: value` ones whose value also looks like one, with `[REDACTED]`, and
/// leaves the rest as it was. It is idempotent.
enum AgentRedaction {
    /// What a secret is replaced with.
    static let placeholder = "[REDACTED]"

    private struct Rule {
        let expression: NSRegularExpression
        /// The replacement, which may name the expression's groups.
        let template: String
    }

    /// Names that say a variable or field holds a secret.
    private static let secretName = #"(?:API[_-]?KEY|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIALS?|PRIVATE[_-]?KEY)"#

    /// Applied in order: whole blocks and labelled values before bare tokens.
    private static let rules: [Rule] = [
        rule(#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"#, placeholder),
        rule(#"(?i)\b((?:proxy-)?authorization["']?\s*[:=]\s*["']?)(?:(?:bearer|basic|token)\s+)?[^\s"',;]+"#, "$1\(placeholder)"),
        rule(#"(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]{8,}"#, "$1\(placeholder)"),
        rule(#"\bsk-(?:ant-)?[A-Za-z0-9_-]{16,}"#, placeholder),
        rule(#"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"#, placeholder),
        rule(#"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, placeholder),
        rule(#"\bAIza[0-9A-Za-z_-]{35}"#, placeholder),
        rule(#"\bxox[abprs]-[A-Za-z0-9-]{10,}"#, placeholder),
        rule(#"\bxai-[A-Za-z0-9]{20,}"#, placeholder),
        rule(#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, placeholder),
        rule(#"(://)[^\s/@:]+:[^\s/@]+@"#, "$1\(placeholder)@"),
        rule(#"\bya29\.[0-9A-Za-z_-]{20,}"#, placeholder),
        rule(#"\b[sr]k_(?:live|test)_[0-9A-Za-z]{16,}"#, placeholder),
        // An assignment, `NAME=value`, always holds the value; `NAME: value` is often prose
        // ("Token: expired", "password: incorrect"), so only a value with a digit, or a long
        // one, is taken for a secret there.
        rule(#"(?i)\b([A-Z0-9_.-]*\#(secretName)["']?\s*=\s*["']?)(?!\[REDACTED\])[^\s"',;&]+"#,
             "$1\(placeholder)"),
        rule(#"(?i)\b([A-Z0-9_.-]*\#(secretName)["']?\s*:\s*["']?)(?!\[REDACTED\])(?=[^\s"',;&]*[0-9]|[^\s"',;&]{20})[^\s"',;&]+"#,
             "$1\(placeholder)"),
    ].compactMap { $0 }

    /// `text` with every secret it recognises replaced by `placeholder`.
    static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for rule in rules {
            let range = NSRange(result.startIndex..., in: result)
            result = rule.expression.stringByReplacingMatches(in: result, range: range, withTemplate: rule.template)
        }
        return result
    }

    private static func rule(_ pattern: String, _ template: String) -> Rule? {
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            assertionFailure("Invalid redaction pattern: \(pattern)")
            return nil
        }
        return Rule(expression: expression, template: template)
    }
}
