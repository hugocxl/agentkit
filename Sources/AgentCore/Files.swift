import Foundation

/// A file operation inside a server project. Paths are relative to the
/// project folder, or to `root` when given; the empty path is the folder itself.
public struct FilesRequest: Hashable, Codable, Sendable {
    /// The project whose folder the paths are relative to.
    public var project: ProjectId
    /// An absolute folder that stands in for the project's, such as one the host opened
    /// outside any project. Servers that predate it ignore it.
    public var root: ServerPath?
    /// What to do with the files.
    public var action: FilesAction

    /// A request to perform `action` in `project`, or in `root` when given.
    public init(project: ProjectId, root: ServerPath? = nil, action: FilesAction) {
        self.project = project
        self.root = root
        self.action = action
    }
}

/// What a `FilesRequest` asks of a project's files.
public enum FilesAction: Hashable, Codable, Sendable {
    /// Lists a folder's entries.
    case list(ServerPath)
    /// Reads a UTF-8 text file.
    case read(ServerPath)
    /// Reads any file, such as an image, as it is on disk.
    case readBytes(ServerPath)
    /// A bounded chunk for conversation media; `readBytes` keeps its existing limit.
    case readRange(path: ServerPath, offset: UInt64, length: UInt32, expectedRevision: String?)
    /// Writes UTF-8 text, replacing the file; `createParents` makes missing folders first.
    case write(path: ServerPath, content: String, createParents: Bool = false)
    /// Writes bytes, replacing the file.
    case writeBytes(path: ServerPath, bytes: Data)
    /// Describes one file without reading it.
    case stat(ServerPath)
    /// Makes a folder.
    case mkdir(ServerPath)
    /// Renames within the same folder; `name` is one path component.
    case rename(path: ServerPath, name: ServerPath)
    /// Moves files and folders into another folder, keeping their names.
    case move(paths: [ServerPath], into: ServerPath)
    /// Deletes files and folders.
    case delete([ServerPath])
    /// Replaces this connection's file watch with the project's folder.
    case watch
    /// Ends this connection's file watch.
    case unwatch
    /// Every file in the project (`rg --files`, else `git ls-files`), for Go to File.
    case searchFiles(limit: UInt32)
    /// Find in Files with `rg`.
    case searchContent(ContentSearchQuery)

    /// Reads an action by its `type` tag; an unknown tag throws, as a newer client's action can't be performed.
    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "list": self = .list(try c("path"))
        case "read": self = .read(try c("path"))
        case "readBytes": self = .readBytes(try c("path"))
        case "readRange": self = .readRange(path: try c("path"), offset: try c("offset"), length: try c("length"), expectedRevision: try c("expectedRevision"))
        case "write": self = .write(path: try c("path"), content: try c("content"), createParents: try c("createParents", default: false))
        case "writeBytes": self = .writeBytes(path: try c("path"), bytes: try c("bytes"))
        case "stat": self = .stat(try c("path"))
        case "mkdir": self = .mkdir(try c("path"))
        case "rename": self = .rename(path: try c("path"), name: try c("name"))
        case "move": self = .move(paths: try c("paths"), into: try c("into"))
        case "delete": self = .delete(try c("paths"))
        case "watch": self = .watch
        case "unwatch": self = .unwatch
        case "searchFiles": self = .searchFiles(limit: try c("limit"))
        case "searchContent": self = .searchContent(try c("query"))
        default: throw unknownCase(c.type, decoder)
        }
    }

    /// Writes the action with its `type` tag.
    public func encode(to encoder: Encoder) throws {
        switch self {
        case .list(let path):
            var c = try TaggedEncoding(encoder, "list")
            try c(path, "path")
        case .read(let path):
            var c = try TaggedEncoding(encoder, "read")
            try c(path, "path")
        case .readBytes(let path):
            var c = try TaggedEncoding(encoder, "readBytes")
            try c(path, "path")
        case .readRange(let path, let offset, let length, let revision):
            var c = try TaggedEncoding(encoder, "readRange")
            try c(path, "path")
            try c(offset, "offset")
            try c(length, "length")
            try c(revision, "expectedRevision")
        case .write(let path, let content, let createParents):
            var c = try TaggedEncoding(encoder, "write")
            try c(path, "path")
            try c(content, "content")
            if createParents { try c(true, "createParents") }
        case .writeBytes(let path, let bytes):
            var c = try TaggedEncoding(encoder, "writeBytes")
            try c(path, "path")
            try c(bytes, "bytes")
        case .stat(let path):
            var c = try TaggedEncoding(encoder, "stat")
            try c(path, "path")
        case .mkdir(let path):
            var c = try TaggedEncoding(encoder, "mkdir")
            try c(path, "path")
        case .rename(let path, let name):
            var c = try TaggedEncoding(encoder, "rename")
            try c(path, "path")
            try c(name, "name")
        case .move(let paths, let into):
            var c = try TaggedEncoding(encoder, "move")
            try c(paths, "paths")
            try c(into, "into")
        case .delete(let paths):
            var c = try TaggedEncoding(encoder, "delete")
            try c(paths, "paths")
        case .watch: try TaggedEncoding(encoder, "watch")
        case .unwatch: try TaggedEncoding(encoder, "unwatch")
        case .searchFiles(let limit):
            var c = try TaggedEncoding(encoder, "searchFiles")
            try c(limit, "limit")
        case .searchContent(let query):
            var c = try TaggedEncoding(encoder, "searchContent")
            try c(query, "query")
        }
    }
}

/// One file or folder in a listing.
public struct FileEntry: Hashable, Codable, Sendable {
    /// The entry's own name, one path component.
    public var name: ServerPath
    /// Its path, relative to the listed root.
    public var path: ServerPath
    /// Whether it is a folder.
    public var isDirectory: Bool
    /// Ignored by Git.
    public var isIgnored: Bool

    /// An entry; `isIgnored` defaults to false, as from servers that don't report it.
    public init(name: ServerPath, path: ServerPath, isDirectory: Bool, isIgnored: Bool = false) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isIgnored = isIgnored
    }
}

/// What is known about one file without reading it.
public struct FileInfo: Hashable, Codable, Sendable {
    /// The file's own name, one path component.
    public var name: ServerPath
    /// Its path, relative to the project's folder or the request's root.
    public var path: ServerPath
    /// Whether it is a folder.
    public var isDirectory: Bool
    /// Its size in bytes; a folder's is what the file system reports.
    public var size: UInt64
    /// Last modification, in seconds since 1970. Older servers omit it.
    public var modifiedAt: Double?

    /// What is known about the file at `path`.
    public init(name: ServerPath, path: ServerPath, isDirectory: Bool, size: UInt64, modifiedAt: Double? = nil) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

/// A text file's content, as read.
public struct FileContent: Hashable, Codable, Sendable {
    /// The file that was read.
    public var path: ServerPath
    /// Its text, decoded as UTF-8.
    public var content: String
    /// Bytes on disk.
    public var size: UInt64

    /// The content of the text file at `path`.
    public init(path: ServerPath, content: String, size: UInt64) {
        self.path = path
        self.content = content
        self.size = size
    }
}

/// A file's bytes, as read.
public struct FileBytes: Hashable, Codable, Sendable {
    /// The file that was read.
    public var path: ServerPath
    /// Its bytes, unchanged.
    public var bytes: Data

    /// The bytes of the file at `path`.
    public init(path: ServerPath, bytes: Data) {
        self.path = path
        self.bytes = bytes
    }
}

/// Bytes from one observed file revision, suitable for bounded media streaming.
public struct FileByteRange: Hashable, Codable, Sendable {
    /// The largest chunk a `readRange` answers with, whatever length it asked for.
    public static let maximumChunkBytes = 256 * 1024
    /// The file the chunk comes from.
    public var path: ServerPath
    /// Where the chunk starts, in bytes from the start of the file.
    public var offset: UInt64
    /// The whole file's size, so a reader knows when it has everything.
    public var totalSize: UInt64
    /// Identifies the version of the file read; a later chunk asks for the same one so a file changed in between isn't stitched together.
    public var revision: String
    /// The chunk's bytes.
    public var bytes: Data

    /// A chunk of `path` from `offset`, of the file version `revision`.
    public init(path: ServerPath, offset: UInt64, totalSize: UInt64, revision: String, bytes: Data) {
        self.path = path; self.offset = offset; self.totalSize = totalSize
        self.revision = revision; self.bytes = bytes
    }
}

/// A search of a project's files' contents.
public struct ContentSearchQuery: Hashable, Codable, Sendable {
    /// The text, or pattern when `regex` is set, to find.
    public var query: String
    /// Whether letter case must match.
    public var caseSensitive: Bool
    /// The query is a regular expression rather than literal text.
    public var regex: Bool
    /// Matches kept per file.
    public var maxMatchesPerFile: UInt32

    /// A search for `query`, keeping at most `maxMatchesPerFile` matches in each file.
    public init(query: String, caseSensitive: Bool = false, regex: Bool = false,
                maxMatchesPerFile: UInt32 = UInt32(AgentLimits.maxMatchesPerFile)) {
        self.query = query
        self.caseSensitive = caseSensitive
        self.regex = regex
        self.maxMatchesPerFile = maxMatchesPerFile
    }
}

/// The project's files, relative to its folder.
public struct FileList: Hashable, Codable, Sendable {
    /// The files' paths, relative to the project's folder.
    public var paths: [String]
    /// More files exist than the limit allowed.
    public var truncated: Bool

    /// A list of `paths`, cut short when `truncated`.
    public init(paths: [String], truncated: Bool = false) {
        self.paths = paths
        self.truncated = truncated
    }
}

/// One line a content search matched.
public struct ContentMatch: Hashable, Codable, Sendable {
    /// One-based line.
    public var line: UInt32
    /// One-based character column of the match start.
    public var column: UInt32
    /// The matching line.
    public var preview: String
    /// Character ranges of the matches within `preview`, end exclusive.
    public var ranges: [MatchRange]

    /// A match on `line` at `column`, with its line as `preview`.
    public init(line: UInt32, column: UInt32, preview: String, ranges: [MatchRange] = []) {
        self.line = line
        self.column = column
        self.preview = preview
        self.ranges = ranges
    }
}

/// Where in a line a match is.
public struct MatchRange: Hashable, Codable, Sendable {
    /// The first character of the match, counted from zero.
    public var start: UInt32
    /// The character after the match.
    public var end: UInt32

    /// The characters from `start` up to, not including, `end`.
    public init(start: UInt32, end: UInt32) {
        self.start = start
        self.end = end
    }
}

/// A file's matches in a content search.
public struct FileMatches: Hashable, Codable, Sendable {
    /// The file, relative to the project's folder.
    public var path: String
    /// The lines that matched in it, in order.
    public var matches: [ContentMatch]

    /// The `matches` found in the file at `path`.
    public init(path: String, matches: [ContentMatch]) {
        self.path = path
        self.matches = matches
    }
}

/// What a content search found, and whether it stopped short.
public struct ContentSearchResult: Hashable, Codable, Sendable {
    /// The files with matches, each with its own.
    public var files: [FileMatches]
    /// Some matches were left out to stay within limits.
    public var truncated: Bool

    /// What a search found, cut short when `truncated`.
    public init(files: [FileMatches], truncated: Bool = false) {
        self.files = files
        self.truncated = truncated
    }
}

/// The answer to a `FilesRequest`.
public enum FilesReply: Hashable, Codable, Sendable {
    /// A folder's entries, answering `list`.
    case entries([FileEntry])
    /// A text file's content, answering `read`.
    case content(FileContent)
    /// A file's bytes, answering `readBytes`.
    case bytes(FileBytes)
    /// A chunk of a file, answering `readRange`.
    case byteRange(FileByteRange)
    /// A file's details, answering `stat`.
    case info(FileInfo)
    /// Where a created or renamed file now is.
    case path(ServerPath)
    /// Where moved files now are.
    case paths([ServerPath])
    /// The action was performed and has nothing to report.
    case done
    /// The project's files, answering `searchFiles`.
    case fileList(FileList)
    /// The matches, answering `searchContent`.
    case searchResults(ContentSearchResult)

    /// Reads a reply by its `type` tag; an unknown tag throws.
    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "entries": self = .entries(try c("entries"))
        case "content": self = .content(try c("file"))
        case "bytes": self = .bytes(try c("file"))
        case "byteRange": self = .byteRange(try c("file"))
        case "info": self = .info(try c("info"))
        case "path": self = .path(try c("path"))
        case "paths": self = .paths(try c("paths"))
        case "done": self = .done
        case "fileList": self = .fileList(try c("list"))
        case "searchResults": self = .searchResults(try c("results"))
        default: throw unknownCase(c.type, decoder)
        }
    }

    /// Writes the reply with its `type` tag.
    public func encode(to encoder: Encoder) throws {
        switch self {
        case .entries(let entries):
            var c = try TaggedEncoding(encoder, "entries")
            try c(entries, "entries")
        case .content(let file):
            var c = try TaggedEncoding(encoder, "content")
            try c(file, "file")
        case .bytes(let file):
            var c = try TaggedEncoding(encoder, "bytes")
            try c(file, "file")
        case .byteRange(let file):
            var c = try TaggedEncoding(encoder, "byteRange")
            try c(file, "file")
        case .info(let info):
            var c = try TaggedEncoding(encoder, "info")
            try c(info, "info")
        case .path(let path):
            var c = try TaggedEncoding(encoder, "path")
            try c(path, "path")
        case .paths(let paths):
            var c = try TaggedEncoding(encoder, "paths")
            try c(paths, "paths")
        case .done: try TaggedEncoding(encoder, "done")
        case .fileList(let list):
            var c = try TaggedEncoding(encoder, "fileList")
            try c(list, "list")
        case .searchResults(let results):
            var c = try TaggedEncoding(encoder, "searchResults")
            try c(results, "results")
        }
    }
}

/// Paths that changed in a watched project, relative to its folder.
public struct FileChanges: Hashable, Codable, Sendable {
    /// The changed paths, empty when `rescan` is set.
    public var paths: [ServerPath]
    /// Too much changed to list; read everything again.
    public var rescan: Bool
    /// The watch's `FilesRequest.root`, which `paths` are relative to;
    /// `nil` for the project's folder.
    public var root: ServerPath?

    /// Changes to `paths`, or a request to read everything again when `rescan`.
    public init(paths: [ServerPath] = [], rescan: Bool = false, root: ServerPath? = nil) {
        self.paths = paths
        self.rescan = rescan
        self.root = root
    }

    /// Adds `other`, turning into a rescan past `AgentLimits.maxFileChanges` paths.
    public mutating func merge(_ other: FileChanges) {
        if rescan || other.rescan {
            rescan = true
            paths.removeAll()
            return
        }
        for path in other.paths where !paths.contains(path) {
            paths.append(path)
            if paths.count > AgentLimits.maxFileChanges {
                rescan = true
                paths.removeAll()
                return
            }
        }
    }
}
