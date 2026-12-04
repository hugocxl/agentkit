import AgentCore
import XCTest

final class UnifiedDiffTests: XCTestCase {
    func testDashedContentInsideAHunkIsAChangeNotAHeader() {
        let diff = """
        --- a/schema.sql
        +++ b/schema.sql
        @@ -1,3 +1,3 @@
         select 1;
        --- old note
        +++i;
         end;
        """
        XCTAssertEqual(UnifiedDiff.classify(UnifiedDiff.lines(diff)), [.header, .header, .hunk, .context, .deletion, .addition, .context])
        XCTAssertEqual(UnifiedDiff.counts(diff).additions, 1)
        XCTAssertEqual(UnifiedDiff.counts(diff).deletions, 1)
    }

    func testASecondFileHeaderFollowsACountedHunk() {
        let diff = """
        diff --git a/a.lua b/a.lua
        index 1..2 100644
        --- a/a.lua
        +++ b/a.lua
        @@ -1 +1 @@
        --- removed comment
        +++added
        diff --git a/b.lua b/b.lua
        --- a/b.lua
        +++ b/b.lua
        @@ -0,0 +1,2 @@
        +x
        +--- y
        """
        let kinds = UnifiedDiff.classify(UnifiedDiff.lines(diff))
        XCTAssertEqual(kinds, [.header, .header, .header, .header, .hunk, .deletion, .addition,
                               .header, .header, .header, .hunk, .addition, .addition])
        XCTAssertEqual(UnifiedDiff.counts(diff).additions, 3)
        XCTAssertEqual(UnifiedDiff.counts(diff).deletions, 1)
    }

    func testHeaderlessDiffsReadAsOneHunk() {
        XCTAssertEqual(UnifiedDiff.classify(["-old", "+new", " same"]), [.deletion, .addition, .context])
        // Without a `+++` after it, a leading `---` line is a removed `--` line.
        XCTAssertEqual(UnifiedDiff.classify(["--- note", "+x"]), [.deletion, .addition])
        XCTAssertEqual(UnifiedDiff.counts("--- note\n+++i\n").deletions, 1)
    }

    func testAHunkWithoutCountsRunsToTheNextFile() {
        let kinds = UnifiedDiff.classify(["@@", "--- a", "+++b", "", "\\ No newline at end of file", "diff --git a/x b/x"])
        XCTAssertEqual(kinds, [.hunk, .deletion, .addition, .context, .note, .header])
    }

    func testParseNumbersLinesFromTheHunkHeader() {
        let diff = UnifiedDiff.parse("--- a/f\n+++ b/f\n@@ -10,2 +10,2 @@\n keep\n--- gone\n+++ added\n")
        XCTAssertEqual(diff.rows.map(\.kind), [.hunk, .context, .deletion, .addition])
        XCTAssertEqual(diff.rows[1].oldLineNumber, 10)
        XCTAssertEqual(diff.rows[2].oldText, "-- gone")
        XCTAssertEqual(diff.rows[3].newLineNumber, 11)
        XCTAssertEqual(diff.rows[3].newText, "++ added")
        XCTAssertEqual(diff.additions, 1)
        XCTAssertEqual(diff.deletions, 1)
        XCTAssertEqual(UnifiedDiff.parse("+a\n+b").rows.map(\.newLineNumber), [nil, nil])
    }

    func testEveryFilesGitHeaderLinesAreHeaders() {
        let lines = ["diff --git a/a b/a", "index 1..2 100644", "--- a/a", "+++ b/a", "@@ -1 +1 @@", "-x", "+y",
                     "diff --git a/b b/c", "similarity index 90%", "rename from b", "rename to c", "new file mode 100644",
                     "index 3..4", "--- a/b", "+++ b/c", "@@ -1 +1 @@", "-p", "+q"]
        XCTAssertEqual(UnifiedDiff.classify(lines), [.header, .header, .header, .header, .hunk, .deletion, .addition,
                                                     .header, .header, .header, .header, .header, .header, .header, .header,
                                                     .hunk, .deletion, .addition])
    }

    /// A merge's combined diff has one marker column per parent: a line any parent lacks is
    /// added, one the result lacks is removed, and new lines number from the `+` range.
    func testCombinedDiffsReadEachParentsColumn() {
        let lines = ["diff --cc f", "index 1,2..3", "--- a/f", "+++ b/f", "@@@ -1,2 -1,2 +1,3 @@@", "  same", "- from one", " -from two", "++both new", " +from one kept"]
        XCTAssertEqual(UnifiedDiff.classify(lines), [.header, .header, .header, .header, .hunk, .context, .deletion, .deletion, .addition, .addition])
        let diff = UnifiedDiff.parse(lines.joined(separator: "\n"))
        XCTAssertEqual(diff.additions, 2)
        XCTAssertEqual(diff.deletions, 2)
        XCTAssertEqual(diff.rows.first { $0.kind == .addition }?.newText, "both new")
        XCTAssertEqual(diff.rows.first { $0.kind == .context }?.newLineNumber, 1)
        XCTAssertEqual(diff.rows.last?.newLineNumber, 3)
    }
}
