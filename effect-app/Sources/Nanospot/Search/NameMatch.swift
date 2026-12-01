import Foundation

/// The core's fuzzy name scorer (`core/src/match.zig`), ported because the C ABI only exposes file search.
/// Scores bytes with ASCII case folding, so app and file scores stay comparable.
enum NameMatch {
    static let scoreMatch = 16
    static let bonusBoundary = 8
    static let bonusNameStart = 12
    static let bonusCamel = 7
    static let bonusConsecutive = 5
    static let bonusInName = 3
    static let penaltyGapStart = 3
    static let penaltyGapExtend = 1
    static let bonusExactName = 120
    static let bonusNamePrefix = 40

    /// Lowercased space-separated terms, as `core.search.Query.parse` splits them.
    static func terms(_ query: String) -> [[UInt8]] {
        query.split(separator: " ").map { Array($0.utf8).map(lower) }
    }

    /// Sum of every term's score against `name`, or nil when a term does not match.
    static func score(_ name: String, terms: [[UInt8]]) -> Int? {
        let hay = Array(name.utf8)
        var total = 0
        for term in terms {
            guard let score = score(hay, term) else { return nil }
            total += score
        }
        return total
    }

    static func score(_ hay: [UInt8], _ needle: [UInt8]) -> Int? {
        if needle.isEmpty { return 0 }
        guard needle.count <= hay.count, let (start, end) = window(hay, needle) else { return nil }
        var total = 0
        var previous: Int?
        var matched = 0
        for index in start...end where lower(hay[index]) == needle[matched] {
            var bonus = 0
            if index == 0 {
                bonus = bonusNameStart
            } else if isSeparator(hay[index - 1]) {
                bonus = bonusBoundary
            } else if isUpper(hay[index]) && isLower(hay[index - 1]) {
                bonus = bonusCamel
            }
            if matched == 0 { bonus *= 2 }
            var score = scoreMatch + bonus + bonusInName
            if let previous {
                let gap = index - previous - 1
                score += gap == 0 ? bonusConsecutive : -(penaltyGapStart + (min(gap, 32) - 1) * penaltyGapExtend)
            }
            total += score
            previous = index
            matched += 1
            if matched == needle.count { break }
        }
        return total + nameBonus(hay, needle)
    }

    private static func nameBonus(_ name: [UInt8], _ needle: [UInt8]) -> Int {
        guard name.count >= needle.count, zip(name, needle).allSatisfy({ lower($0) == $1 }) else { return 0 }
        return name.count == needle.count || name[needle.count] == UInt8(ascii: ".") ? bonusExactName : bonusNamePrefix
    }

    private static func window(_ hay: [UInt8], _ needle: [UInt8]) -> (Int, Int)? {
        var matched = 0
        var first = 0
        var end: Int?
        for (index, byte) in hay.enumerated() where lower(byte) == needle[matched] {
            if matched == 0 { first = index }
            matched += 1
            if matched == needle.count { end = index; break }
        }
        guard let end else { return nil }
        var start = first
        if needle.count > 1 {
            matched = needle.count
            for index in stride(from: end, through: 0, by: -1) where lower(hay[index]) == needle[matched - 1] {
                matched -= 1
                if matched == 0 { start = index; break }
            }
        }
        return (start, end)
    }

    private static func lower(_ byte: UInt8) -> UInt8 { isUpper(byte) ? byte + 32 : byte }
    private static func isUpper(_ byte: UInt8) -> Bool { byte >= 65 && byte <= 90 }
    private static func isLower(_ byte: UInt8) -> Bool { byte >= 97 && byte <= 122 }
    private static func isSeparator(_ byte: UInt8) -> Bool { "/-_. ".utf8.contains(byte) }
}
