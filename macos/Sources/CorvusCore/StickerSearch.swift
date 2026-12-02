import Foundation

/// Finding stickers by words: a sticker carries an emoji, and the emoji's Unicode CLDR keywords
/// (resources/emoji-keywords.json: "❤" → "emotion | heart | love | red | red heart") say what it is about,
/// so "love" finds the stickers marked ❤️, 😍 or 😘.
public enum StickerSearch {
    /// The emoji without variation selectors and skin tones (the form the keyword table is keyed by).
    public static func base(_ emoji: String) -> String {
        String(String.UnicodeScalarView(emoji.unicodeScalars.filter { s in
            s.value != 0xFE0F && !(0x1F3FB...0x1F3FF).contains(s.value)
        }))
    }

    /// The query's words, lowercased.
    public static func words(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
    }

    /// Whether a sticker marked `emoji` matches every word of the query: a word matches the emoji itself, or
    /// the start of a word of one of its keywords ("lov" finds "love" and "lover"); `title` (the pack's) counts
    /// as more keywords.
    public static func matches(emoji: String, title: String = "", words: [String], keywords: [String: String]) -> Bool {
        guard !words.isEmpty else { return true }
        let emojis = emoji.map { base(String($0)) }.filter { !$0.isEmpty }
        var vocabulary: [Substring] = []
        for e in emojis {
            if let k = keywords[e] { vocabulary += k.split(whereSeparator: { $0 == "|" || $0 == " " || $0 == "-" }) }
        }
        let lowerTitle = title.lowercased()
        vocabulary += lowerTitle.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return words.allSatisfy { w in
            let bw = base(w)
            return emojis.contains(bw) || vocabulary.contains { $0.hasPrefix(w) }
        }
    }
}

/// A Telegram sticker set link: https://t.me/addstickers/<name>, tg://addstickers?set=<name>, or the bare name.
public enum TelegramStickerLink {
    public static func name(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var name = ""
        if let r = t.range(of: "t.me/addstickers/", options: .caseInsensitive)
            ?? t.range(of: "telegram.me/addstickers/", options: .caseInsensitive) {
            name = String(t[r.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" && !$0.isWhitespace })
        } else if let r = t.range(of: "tg://addstickers?set=", options: .caseInsensitive) {
            name = String(t[r.upperBound...].prefix { $0 != "&" && !$0.isWhitespace })
        } else {
            return nil
        }
        // Telegram set names: letters, digits and underscores, starting with a letter.
        guard let first = name.first, first.isASCII, first.isLetter, name.count <= 64,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return nil }
        return name
    }
}

