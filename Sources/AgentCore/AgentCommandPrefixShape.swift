import Foundation

/// A command a prefix grant may name, and the options its later words may use.
///
/// A prefix grant trusts every argument a command may be given after it, and many commands
/// take options that write files, run other programs or load configuration: `git log
/// --output=~/.zshenv`, `rg --pre=sh`, `npm test --script-shell=/tmp/x`, `make -f`. A list of
/// what to refuse would never be complete, so prefix grants are offered only for the shapes
/// below, each with the options known to only read, report or select. Anything else, the
/// launchers and wrappers that run what follows them (`env`, `xargs`, `arch`, `xcrun`, `npx`,
/// `npm exec`, `swift run`, `make`, shells and interpreters) included, can only be granted as
/// the exact command. A program with subcommands is never granted by its name alone.
struct AgentCommandPrefixShape: Sendable {
    /// What later words may be.
    enum Options: Sendable {
        /// Any plain word: the program has no option that writes, runs or loads anything.
        case any
        /// Operands, `flags`, and `valued` options with their value attached (`--name=value`)
        /// or in the next word; after `--`, operands only. Without `operands`, no operand. `numeric` also allows `-<n>` and
        /// the listed single-letter options with a number attached, such as `-n20` or `-U3`.
        case only(flags: Set<String>, valued: Set<String>, numeric: Set<Character> = [], operands: Bool = true)
        /// Operands and, after `--`, anything plain: what follows `--` goes to a script the
        /// person already trusts by granting it, and options before it configure the
        /// package manager, which can name a shell to run the script with.
        case passthrough
    }

    /// The program and subcommand words a grant's prefix must start with, such as `git log`.
    let words: [String]
    /// How many words the prefix needs at least, such as three for `npm run <script>`.
    let minimumWords: Int
    let options: Options

    init(_ words: String, minimumWords: Int? = nil, _ options: Options) {
        self.words = words.split(separator: " ").map(String.init)
        self.minimumWords = minimumWords ?? self.words.count
        self.options = options
    }

    /// The shape `words`, a command's words in order, begins with.
    static func matching(_ words: [String]) -> AgentCommandPrefixShape? {
        shapes.first { shape in
            words.count >= shape.minimumWords && words.count >= shape.words.count && Array(words.prefix(shape.words.count)) == shape.words
        }
    }

    /// Whether `arguments`, the words after the shape's own, are all allowed.
    func allows(_ arguments: [String]) -> Bool {
        switch options {
        case .any:
            return true
        case .passthrough:
            guard let separator = arguments.firstIndex(of: "--") else { return !arguments.contains { $0.hasPrefix("-") } }
            return !arguments[..<separator].contains { $0.hasPrefix("-") }
        case .only(let flags, let valued, let numeric, let operands):
            var index = arguments.startIndex
            while index < arguments.endIndex {
                let word = arguments[index]
                index += 1
                // Past `--` every word is an operand, such as a path, even one starting with `-`.
                if word == "--" { return operands }
                guard word.hasPrefix("-") else {
                    if !operands { return false }
                    continue
                }
                if flags.contains(word) { continue }
                if let equals = word.firstIndex(of: "=") {
                    guard valued.contains(String(word[..<equals])) else { return false }
                    continue
                }
                if valued.contains(word) {
                    // The value is the next word, which mustn't be an option itself.
                    guard index < arguments.endIndex, !arguments[index].hasPrefix("-") else { return false }
                    index += 1
                    continue
                }
                if Self.isNumeric(word, letters: numeric) { continue }
                return false
            }
            return true
        }
    }

    /// `-<digits>`, or `-<letter><digits>` for one of `letters`.
    private static func isNumeric(_ word: String, letters: Set<Character>) -> Bool {
        var rest = word.dropFirst()
        if let letter = rest.first, letters.contains(letter) { rest = rest.dropFirst() }
        return !rest.isEmpty && rest.allSatisfy { $0.isASCII && $0.isNumber }
    }

    // MARK: The shapes

    /// Options of `git diff`, `git log` and `git show` that only choose what to show and how.
    /// Left out on purpose: `--output` (writes a file), `--ext-diff` and `--textconv` (run
    /// configured programs), `-O`/`--open-files-in-pager`, and everything before the
    /// subcommand (`-c`, `-C`, `--git-dir`, `--exec-path`), which the prefix itself fixes.
    private static let gitHistoryFlags: Set<String> = [
        "-p", "--patch", "-s", "--no-patch", "--stat", "--shortstat", "--numstat", "--name-only", "--name-status", "--summary",
        "--raw", "--check", "--oneline", "--graph", "--decorate", "--no-decorate", "--all", "--branches", "--tags", "--remotes",
        "--cached", "--staged", "--reverse", "--follow", "--merges", "--no-merges", "--first-parent", "--abbrev-commit",
        "--no-abbrev-commit", "--full-history", "--date-order", "--topo-order", "--no-renames", "--find-renames", "-M", "-R",
        "--minimal", "--histogram", "--patience", "--ignore-all-space", "-w", "--ignore-space-change", "-b", "--word-diff",
        "--color", "--no-color", "--no-ext-diff", "--no-textconv", "--exit-code", "--quiet", "-q", "--relative", "--full-index",
        "--binary", "--left-right", "--cherry-pick", "--boundary", "--source", "--show-signature", "--no-walk", "--root"]
    private static let gitHistoryValued: Set<String> = [
        "-n", "--max-count", "--skip", "--since", "--after", "--until", "--before", "--author", "--committer", "--grep",
        "--format", "--pretty", "--date", "--abbrev", "-U", "--unified", "--color", "--color-moved", "--word-diff",
        "--diff-filter", "--relative", "--diff-algorithm", "--stat", "--decorate", "-L", "--find-renames"]

    private static let shapes: [AgentCommandPrefixShape] = [
        .init("git status", .only(flags: ["-s", "--short", "-b", "--branch", "--porcelain", "--long", "-v", "--verbose", "--ignored",
                                          "--show-stash", "--ahead-behind", "--no-ahead-behind", "-z", "-uno", "-unormal", "-uall",
                                          "--no-renames"],
                                  valued: ["--porcelain", "--untracked-files", "--ignored", "--find-renames"])),
        .init("git diff", .only(flags: gitHistoryFlags, valued: gitHistoryValued, numeric: ["U"])),
        .init("git log", .only(flags: gitHistoryFlags, valued: gitHistoryValued, numeric: ["n", "U"])),
        .init("git show", .only(flags: gitHistoryFlags, valued: gitHistoryValued, numeric: ["U"])),
        // Listing only: an operand would create a branch, and `-d`, `-m` and `-f` change them.
        .init("git branch", .only(flags: ["--list", "-l", "-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose",
                                          "--show-current", "--no-color", "--color"],
                                  valued: ["--sort", "--contains", "--merged", "--no-merged", "--format"], operands: false)),
        .init("git rev-parse", .only(flags: ["--show-toplevel", "--show-prefix", "--git-dir", "--is-inside-work-tree", "--abbrev-ref",
                                             "--short", "--verify", "--symbolic-full-name", "-q", "--quiet"],
                                     valued: ["--short"])),
        .init("git ls-files", .only(flags: ["-c", "--cached", "-m", "--modified", "-o", "--others", "-d", "--deleted",
                                            "--exclude-standard", "-z", "-s", "--stage", "-u", "--unmerged", "--full-name"],
                                    valued: [])),
        .init("git blame", .only(flags: ["-w", "-s", "-e", "-l", "-t", "-n", "--porcelain", "--line-porcelain", "--show-email", "-M", "-C"],
                                 valued: ["-L", "--since"])),
        // Single-purpose programs whose every option only reads or reports.
        .init("ls", .any), .init("pwd", .any), .init("cat", .any), .init("head", .any), .init("tail", .any), .init("wc", .any),
        .init("du", .any), .init("df", .any), .init("which", .any), .init("grep", .any), .init("egrep", .any), .init("fgrep", .any),
        // Not `--pre` (runs a program on each file) or `-z` (runs decompressors).
        .init("rg", .only(flags: ["-n", "--line-number", "-N", "--no-line-number", "-i", "--ignore-case", "-s", "--case-sensitive",
                                  "-S", "--smart-case", "-l", "--files-with-matches", "--files-without-match", "-c", "--count",
                                  "-w", "--word-regexp", "-x", "--line-regexp", "-F", "--fixed-strings", "-v", "--invert-match",
                                  "--hidden", "--no-ignore", "-u", "-uu", "--files", "--json", "--heading", "--no-heading",
                                  "-H", "--with-filename", "--no-filename", "-o", "--only-matching", "--sort-files", "-P", "--pcre2",
                                  "-U", "--multiline", "--column", "--vimgrep", "-L", "--follow", "--stats", "-q", "--quiet"],
                          valued: ["-e", "--regexp", "-g", "--glob", "-t", "--type", "-T", "--type-not", "-A", "--after-context",
                                   "-B", "--before-context", "-C", "--context", "-m", "--max-count", "--max-depth", "-d", "--sort",
                                   "--max-filesize", "--color", "-j", "--threads"],
                          numeric: ["A", "B", "C", "m"])),
        // Building and testing the package runs its manifest and code, which granting them
        // trusts; these options don't reach outside it (no `-X…` flags, `--package-path`,
        // `--scratch-path` or `--disable-sandbox`).
        .init("swift build", .only(flags: ["-v", "--verbose", "--very-verbose", "-q", "--quiet", "--build-tests", "--show-bin-path",
                                           "--enable-code-coverage"],
                                   valued: ["-c", "--configuration", "--target", "--product", "-j", "--jobs"])),
        .init("swift test", .only(flags: ["-v", "--verbose", "--very-verbose", "-q", "--quiet", "--parallel", "--no-parallel",
                                          "--enable-code-coverage", "--list-tests", "--skip-build"],
                                  valued: ["-c", "--configuration", "--filter", "--skip", "-j", "--jobs", "--num-workers"])),
        .init("npm test", .passthrough), .init("npm run", minimumWords: 3, .passthrough),
        .init("pnpm test", .passthrough), .init("pnpm run", minimumWords: 3, .passthrough),
        .init("yarn test", .passthrough), .init("yarn run", minimumWords: 3, .passthrough),
        .init("cargo build", .only(flags: ["--release", "--all-targets", "--workspace", "--lib", "--bins", "--tests", "-q", "--quiet",
                                           "-v", "--verbose", "--locked", "--offline", "--all-features", "--no-default-features"],
                                   valued: ["-p", "--package", "--features", "--bin", "--test", "-j", "--jobs"])),
        .init("cargo test", .only(flags: ["--release", "--all-targets", "--workspace", "--lib", "--bins", "--tests", "--doc", "-q",
                                          "--quiet", "-v", "--verbose", "--locked", "--offline", "--all-features", "--no-default-features",
                                          "--no-fail-fast"],
                                  valued: ["-p", "--package", "--features", "--bin", "--test", "-j", "--jobs"])),
        .init("cargo check", .only(flags: ["--release", "--all-targets", "--workspace", "-q", "--quiet", "-v", "--verbose", "--locked",
                                           "--offline", "--all-features"],
                                   valued: ["-p", "--package", "--features"])),
        // Not `-exec`, `-toolexec`, `-ldflags` or `-o`.
        .init("go test", .only(flags: ["-v", "-race", "-short", "-cover", "-failfast", "-json"], valued: ["-run", "-count", "-timeout", "-skip"])),
        .init("go build", .only(flags: ["-v", "-race"], valued: [])),
        .init("go vet", .only(flags: [], valued: [])),
    ]
}
