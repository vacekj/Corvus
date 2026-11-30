import Foundation

// Quick switcher (⌘K) matching and the "Messages" search of the chat list.

public enum FuzzyMatch {
    private static func fold(_ s: String) -> [Character] {
        Array(s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil))
    }

    /// Score of `query` against `candidate`, nil when the query's characters do not all appear in order.
    /// Higher is better: a prefix beats a word start beats a match inside a word, and runs of consecutive
    /// characters beat scattered ones. Case and diacritics are ignored ("zl" finds "Žluťoučký").
    public static func score(_ query: String, _ candidate: String) -> Int? {
        let q = fold(query.trimmingCharacters(in: .whitespaces)).filter { !$0.isWhitespace }
        if q.isEmpty { return 0 }
        let c = fold(candidate)
        guard !c.isEmpty else { return nil }
        // A plain substring is the strongest signal; check it first.
        let cs = String(c), qs = String(q)
        if let r = cs.range(of: qs) {
            let at = cs.distance(from: cs.startIndex, to: r.lowerBound)
            if at == 0 { return 1000 - c.count }
            let wordStart = !c[at - 1].isLetter && !c[at - 1].isNumber
            return (wordStart ? 800 : 600) - at - c.count / 4
        }
        var score = 0, qi = 0, prev = -2
        for (i, ch) in c.enumerated() where qi < q.count && ch == q[qi] {
            let wordStart = i == 0 || (!c[i - 1].isLetter && !c[i - 1].isNumber)
            score += wordStart ? 12 : (i == prev + 1 ? 8 : 1)
            prev = i
            qi += 1
        }
        guard qi == q.count else { return nil }
        return score * 4 - c.count / 4
    }
}

/// A message found by the chat list search.
public struct MessageSearchHit: Equatable, Identifiable {
    public var key = ""          // conversation
    public var ts: Int64 = 0
    public var authorKey = ""
    public var outgoing = false
    public var sender = ""
    public var snippet = ""      // one line around the first match
    public var highlights: [NSRange] = [] // occurrences of the query in `snippet` (UTF-16)

    public init() {}

    public var id: String { "\(key)|\(ts)|\(authorKey)|\(outgoing)" }
    public var time: Date { Date(timeIntervalSince1970: TimeInterval(ts) / 1000) }
}

/// Messages of all chats whose text contains `query` (ignoring case and diacritics), newest first.
/// Pure, so the chat list runs it on a copy of the chats off the main thread.
public func searchMessages(_ convs: [String: Conversation], query: String, limit: Int = 500) -> [MessageSearchHit] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard q.count >= 2 else { return [] }
    var hits: [MessageSearchHit] = []
    for c in convs.values {
        for m in c.msgs.reversed() where !m.deleted && !m.viewOnce && !m.text.isEmpty && !m.isNotice {
            guard let r = m.text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            var h = MessageSearchHit()
            h.key = c.key
            h.ts = m.ts
            h.authorKey = m.authorKey
            h.outgoing = m.outgoing
            h.sender = m.sender
            h.snippet = snippet(m.text, around: r)
            h.highlights = SearchHighlight.nsRanges(of: q, in: h.snippet, options: SearchHighlight.listOptions, locale: nil)
            hits.append(h)
            if hits.count > limit * 4 { break } // enough candidates from one chat
        }
    }
    hits.sort { $0.ts != $1.ts ? $0.ts > $1.ts : $0.key < $1.key }
    return Array(hits.prefix(limit))
}

/// Up to ~30 characters before the match and the rest of the line, on one line.
func snippet(_ text: String, around r: Range<String.Index>) -> String {
    let lead = 30
    let start = text.index(r.lowerBound, offsetBy: -lead, limitedBy: text.startIndex) ?? text.startIndex
    var s = String(text[start...].prefix(160)).replacingOccurrences(of: "\n", with: " ")
    if start != text.startIndex {
        // start at a word boundary
        if let sp = s.firstIndex(of: " "), s.distance(from: s.startIndex, to: sp) < 12 { s = String(s[s.index(after: sp)...]) }
        s = "…" + s
    }
    return s
}

/// Order of people and chats in pickers: how well the name matches first (coarsely), then how much
/// the user has been writing with them lately.
public enum PickerRanking {
    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// 2: the name or one of its words starts with the query; 1: the query is inside the name;
    /// 0: only a scattered match (or none).
    public static func tier(_ query: String, _ name: String) -> Int {
        let q = fold(query.trimmingCharacters(in: .whitespaces))
        guard !q.isEmpty else { return 2 }
        let n = fold(name)
        if n.hasPrefix(q) { return 2 }
        if n.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(q) }) { return 2 }
        return n.contains(q) ? 1 : 0
    }

    /// Recent messaging: every message of the last 90 days counts, newer ones more (half-life 14 days),
    /// and the user's own messages count most (who the user writes to, not who writes the most).
    /// `messages` are (timestamp ms, outgoing), newest first; at most 2000 are looked at.
    public static func activity<S: Sequence>(_ messages: S, now: Int64) -> Double where S.Element == (Int64, Bool) {
        let day = 86_400_000.0, horizon = now - 90 * 86_400_000
        var sum = 0.0
        for (i, (t, outgoing)) in messages.enumerated() {
            if i >= 2000 || t < horizon { break }
            sum += (outgoing ? 1 : 0.25) * pow(0.5, max(0, Double(now - t)) / (14 * day))
        }
        return sum
    }
}
