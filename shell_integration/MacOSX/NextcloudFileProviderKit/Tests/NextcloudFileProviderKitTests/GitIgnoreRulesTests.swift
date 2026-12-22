//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

@testable import NextcloudFileProviderKit
import Testing

/// The cases follow the PATTERN FORMAT section of git's own gitignore documentation.
struct GitIgnoreRulesTests {
    private func ignored(_ path: String, directory: Bool = false, _ text: String, in folder: String = "") -> Bool {
        GitIgnoreRules.isIgnored(path, isDirectory: directory, by: [(folder, GitIgnoreRules(text: text))])
    }

    @Test func aNameMatchesAtAnyDepthAndEverythingBelowIt() {
        #expect(ignored("node_modules", directory: true, "node_modules"))
        #expect(ignored("app/node_modules/pako/index.js", "node_modules"))
        #expect(!ignored("app/node_modules_old/index.js", "node_modules"))
        #expect(ignored("Sub/NODE_MODULES", directory: true, "node_modules"), "Letter case does not matter on a Mac.")
    }

    @Test func commentsBlankLinesAndTrailingSpaces() {
        let text = "# comment\n\n*.log   \nname\\ \n\\#literal\n\\!literal\r\n"
        #expect(ignored("a.log", text))
        #expect(!ignored("# comment", text))
        #expect(ignored("name ", text))
        #expect(!ignored("name", text))
        #expect(ignored("#literal", text))
        #expect(ignored("!literal", text))
    }

    @Test func aTrailingSlashMeansFoldersOnly() {
        #expect(ignored("build", directory: true, "build/"))
        #expect(!ignored("build", "build/"))
        #expect(ignored("x/build/out.o", "build/"))
    }

    @Test func aSlashElsewhereTiesThePatternToTheFolderOfTheFile() {
        #expect(ignored("build", directory: true, "/build"))
        #expect(!ignored("sub/build", directory: true, "/build"))
        #expect(ignored("doc/frotz", directory: true, "doc/frotz/"))
        #expect(!ignored("a/doc/frotz", directory: true, "doc/frotz/"))
        #expect(ignored("a/frotz", directory: true, "frotz/"))
    }

    @Test func wildcards() {
        #expect(ignored("a.txt", "[abc].txt"))
        #expect(!ignored("d.txt", "[abc].txt"))
        #expect(ignored("d.txt", "[!abc].txt"))
        #expect(ignored("file1.o", "file?.o"))
        #expect(!ignored("dir/x.o", "/*.o"), "A star does not cross a slash.")
        #expect(ignored("x.o", "/*.o"))
        #expect(ignored("a[1]", "a\\[1\\]"))
    }

    @Test func doubleStars() {
        #expect(ignored("a/b/foo", "**/foo"))
        #expect(ignored("foo", "**/foo"))
        #expect(ignored("abc/x/y", "abc/**"))
        #expect(!ignored("abc", directory: true, "abc/**"))
        for path in ["a/b", "a/x/b", "a/x/y/b"] {
            #expect(ignored(path, "a/**/b"))
        }
        #expect(!ignored("ab", "a/**/b"))
    }

    @Test func aLaterRuleTakesAPathBackButNotFromAnIgnoredFolder() {
        #expect(!ignored("important.log", "*.log\n!important.log"))
        #expect(ignored("other.log", "*.log\n!important.log"))
        #expect(ignored("logs/keep.txt", "logs/\n!logs/keep.txt"), "The folder itself is ignored, so nothing in it comes back.")
        #expect(!ignored("logs/keep.txt", "logs/*\n!logs/keep.txt"))
    }

    @Test func theNearestFileDecidesFirst() {
        let sets = [("", GitIgnoreRules(text: "*.txt\nsecret")), ("sub", GitIgnoreRules(text: "!notes.txt\n/local"))]
        #expect(!GitIgnoreRules.isIgnored("sub/notes.txt", isDirectory: false, by: sets))
        #expect(GitIgnoreRules.isIgnored("sub/other.txt", isDirectory: false, by: sets))
        #expect(GitIgnoreRules.isIgnored("notes.txt", isDirectory: false, by: sets))
        #expect(GitIgnoreRules.isIgnored("sub/local", isDirectory: true, by: sets))
        #expect(!GitIgnoreRules.isIgnored("sub/deep/local", isDirectory: true, by: sets), "Tied to the folder of its own file.")
        #expect(GitIgnoreRules.isIgnored("sub/deep/secret", isDirectory: false, by: sets))
        #expect(!GitIgnoreRules.isIgnored("subway/local", isDirectory: true, by: sets))
    }

    @Test func brokenPatternsIgnoreNothing() {
        #expect(GitIgnoreRules(text: "\\\n!\n/\n#x").isEmpty)
        #expect(ignored("a[b", "a[b"))
        for pattern in ["a[", "[", "[]", "[!", "a[]b", "**", "/**/"] {
            _ = ignored("a[", pattern)
        }
        #expect(ignored("a[", "a["), "An open bracket without its end is a plain character.")
    }
}
