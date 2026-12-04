import Foundation

/// The scheme, host and port of a web address, read so strictly that every URL parser agrees
/// on where it goes.
///
/// Foundation's `URL` and the WHATWG parser an agent's fetch tool uses read some addresses
/// differently: `https://evil.example\@allowed.example/` goes to `evil.example` in a
/// browser-style parser but has the host `allowed.example` in Foundation. A grant or a host
/// policy that trusts one parser's host while the agent uses the other's lets a fetch reach a
/// site nobody allowed. So an address is read only when nothing about it is ambiguous, and
/// anything else has no origin: whoever asks then asks the person.
///
/// It is read only when it is `http` or `https` followed by `://`; it is printable ASCII with
/// no backslash, whitespace or control character anywhere; its authority has no user name or
/// password, no percent-encoding and no IPv6 literal; its host is ASCII letters, digits,
/// hyphens and dots (an internationalized name in its `xn--` form), or a plain dotted IPv4
/// address; and Foundation reads the same host and port from it.
public struct AgentWebOrigin: Hashable, Sendable {
    /// `http` or `https`.
    public var scheme: String
    /// The host, lowercased.
    public var host: String
    /// The port: the address's own, else the scheme's default.
    public var port: Int
    /// Whether the address names no port, or its scheme's default one.
    public var hasDefaultPort: Bool { port == (scheme == "https" ? 443 : 80) }

    /// The longest address read.
    static let maxLength = 8192

    /// The origin of `url`, or nil when the address is anything but plainly unambiguous.
    public init?(_ url: String) {
        guard !url.isEmpty, url.utf8.count <= Self.maxLength,
              url.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F && $0 != UInt8(ascii: "\\") }) else { return nil }
        let lower = url.lowercased()
        let scheme: String
        if lower.hasPrefix("https://") { scheme = "https" } else if lower.hasPrefix("http://") { scheme = "http" } else { return nil }
        let rest = url.dropFirst(scheme.count + 3)
        let authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !authority.isEmpty, !authority.contains(where: { "@%[]".contains($0) }) else { return nil }
        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let host = Self.host(String(parts[0])) else { return nil }
        var port = scheme == "https" ? 443 : 80
        if parts.count == 2 {
            let digits = parts[1]
            guard !digits.isEmpty, digits.count <= 5, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(digits), (1...65535).contains(value) else { return nil }
            port = value
        }
        // A second parser must agree, so no reading of the address is left to chance.
        guard let components = URLComponents(string: url), components.user == nil, components.password == nil,
              components.scheme?.lowercased() == scheme, components.host?.lowercased() == host,
              (components.port ?? (scheme == "https" ? 443 : 80)) == port else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    /// `text` as a host, lowercased, when it is a plain DNS name or dotted IPv4 address; nil
    /// otherwise, as for a name with characters outside ASCII letters, digits, `-` and `.`, an
    /// empty label, or a number a parser could read as an address in another form (`0x7f.1`).
    public static func host(_ text: String) -> String? {
        let host = text.lowercased()
        guard !host.isEmpty, host.utf8.count <= 253,
              host.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D || $0 == 0x2E }) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 }), let last = labels.last else { return nil }
        // A last label that is a number makes a WHATWG parser read the host as an IPv4
        // address, in decimal, octal or hex: only the plain dotted form reads the same everywhere.
        let numeric = last.allSatisfy { $0.isASCII && $0.isNumber } || last.hasPrefix("0x")
        guard numeric else { return host }
        guard labels.count == 4, labels.allSatisfy({ label in
            label.allSatisfy { $0.isASCII && $0.isNumber } && (label == "0" || !label.hasPrefix("0"))
                && label.count <= 3 && (Int(label) ?? 256) <= 255
        }) else { return nil }
        return host
    }
}
