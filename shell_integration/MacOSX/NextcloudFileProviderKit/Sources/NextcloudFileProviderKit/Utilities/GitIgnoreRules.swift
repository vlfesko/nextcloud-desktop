//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// The rules of one ignore file in the format of `.gitignore`: comments, `!` to take a path back, a trailing `/` for folders only, a `/` elsewhere to tie the pattern to the file's own folder, `*`, `?`, `[a-z]` and `**`.
///
/// Letter case does not matter, as on the Mac's file system.
///
struct GitIgnoreRules: Sendable {
    private struct Rule: Sendable {
        let regex: NSRegularExpression
        let negated: Bool
        let directoryOnly: Bool
    }

    private let rules: [Rule]

    var isEmpty: Bool {
        rules.isEmpty
    }

    init(text: String) {
        rules = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.compactMap { Self.rule(from: String($0)) }
    }

    ///
    /// What the last rule matching `path` says: `true` to ignore it, `false` to take it back, `nil` when no rule matches.
    ///
    /// - Parameter path: The path relative to the folder of the ignore file, without a leading or trailing slash.
    ///
    func decision(for path: String, isDirectory: Bool) -> Bool? {
        let range = NSRange(path.startIndex..., in: path)

        for rule in rules.reversed() where isDirectory || !rule.directoryOnly {
            if rule.regex.firstMatch(in: path, range: range) != nil {
                return !rule.negated
            }
        }

        return nil
    }

    ///
    /// Whether the rule files above a path ignore it.
    ///
    /// As in git, a path below an ignored folder cannot be taken back, and the file nearest to a path decides before those above it.
    ///
    /// - Parameters:
    ///   - path: The path relative to the root of the synchronized tree.
    ///   - ruleSets: The rules of each ignore file with the path of its folder relative to that root, `""` for the root itself.
    ///
    static func isIgnored(_ path: String, isDirectory: Bool, by ruleSets: [(folder: String, rules: GitIgnoreRules)]) -> Bool {
        let components = path.split(separator: "/")
        let nearestFirst = ruleSets.sorted { $0.folder.count > $1.folder.count }

        for count in 1 ... max(components.count, 1) where count <= components.count {
            let prefix = components.prefix(count).joined(separator: "/")
            let prefixIsDirectory = count < components.count || isDirectory

            for (folder, rules) in nearestFirst {
                guard folder.isEmpty || prefix.hasPrefix(folder + "/") else {
                    continue
                }

                let relative = folder.isEmpty ? prefix : String(prefix.dropFirst(folder.count + 1))

                if let ignored = rules.decision(for: relative, isDirectory: prefixIsDirectory) {
                    if ignored {
                        return true
                    }

                    break
                }
            }
        }

        return false
    }

    private static func rule(from line: String) -> Rule? {
        var pattern = Substring(line)

        // Trailing spaces do not count unless a backslash precedes them.
        while pattern.hasSuffix(" "), !pattern.dropLast().hasSuffix("\\") {
            pattern = pattern.dropLast()
        }

        guard !pattern.isEmpty, !pattern.hasPrefix("#") else {
            return nil
        }

        let negated = pattern.hasPrefix("!")

        if negated {
            pattern = pattern.dropFirst()
        }

        let directoryOnly = pattern.hasSuffix("/")

        if directoryOnly {
            pattern = pattern.dropLast()
        }

        // A slash at the start or in the middle ties the pattern to the folder of the file.
        let anchored = pattern.contains("/")

        if pattern.hasPrefix("/") {
            pattern = pattern.dropFirst()
        }

        guard !pattern.isEmpty, let body = regexBody(of: Array(pattern)) else {
            return nil
        }

        let expression = (anchored ? "^" : "^(?:.*/)?") + body + "$"

        guard let regex = try? NSRegularExpression(pattern: expression, options: [.caseInsensitive]) else {
            return nil
        }

        return Rule(regex: regex, negated: negated, directoryOnly: directoryOnly)
    }

    /// The pattern as a regular expression, or `nil` for a pattern which ends in a lone backslash.
    private static func regexBody(of pattern: [Character]) -> String? {
        var body = ""
        var index = 0

        func escaped(_ character: Character) -> String {
            NSRegularExpression.escapedPattern(for: String(character))
        }

        while index < pattern.count {
            let character = pattern[index]

            switch character {
                case "\\":
                    guard index + 1 < pattern.count else {
                        return nil
                    }

                    body += escaped(pattern[index + 1])
                    index += 2
                case "*":
                    guard index + 1 < pattern.count, pattern[index + 1] == "*" else {
                        body += "[^/]*"
                        index += 1
                        continue
                    }

                    let afterSlash = index == 0 || pattern[index - 1] == "/"
                    let atEnd = index + 2 == pattern.count
                    let beforeSlash = index + 2 < pattern.count && pattern[index + 2] == "/"

                    if afterSlash, beforeSlash {
                        // `**/`: any number of folders, none included.
                        body += "(?:.*/)?"
                        index += 3
                    } else if afterSlash, atEnd, index > 0 {
                        // `/**`: everything inside.
                        body += ".+"
                        index += 2
                    } else {
                        body += "[^/]*"
                        index += 2
                    }
                case "?":
                    body += "[^/]"
                    index += 1
                case "[":
                    guard let end = pattern[(index + 2)...].firstIndex(of: "]"), index + 2 < pattern.count else {
                        body += escaped(character)
                        index += 1
                        continue
                    }

                    var members = Array(pattern[(index + 1) ..< end])
                    let negated = members.first == "!" || members.first == "^"

                    if negated {
                        members.removeFirst()
                    }

                    let set = members.map { $0 == "-" ? "-" : escaped($0) }.joined()
                    body += negated ? "[^/\(set)]" : "(?!/)[\(set)]"
                    index = end + 1
                default:
                    body += escaped(character)
                    index += 1
            }
        }

        return body
    }
}
