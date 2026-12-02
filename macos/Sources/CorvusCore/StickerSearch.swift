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

/// A sticker set as the Telegram Bot API's `getStickerSet` describes it.
public struct TelegramStickerSet: Equatable {
    public enum Kind: Equatable { case still, animated, video }

    public struct Sticker: Equatable {
        public var fileId: String
        public var emoji: String
        public var kind: Kind
        /// A small still picture of an animated sticker (webp or jpeg), if any.
        public var thumbnailId: String?
    }

    public var name: String
    public var title: String
    public var stickers: [Sticker]

    /// From the API's answer (`{"ok": true, "result": {...}}`); the error description otherwise.
    public static func parse(_ data: Data) -> Result<TelegramStickerSet, TelegramAPIError> {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(TelegramAPIError(text: "Telegram sent an answer Corvus could not read."))
        }
        guard root["ok"] as? Bool == true, let r = root["result"] as? [String: Any] else {
            return .failure(TelegramAPIError(text: (root["description"] as? String).map { "Telegram: \($0)" } ?? "Telegram refused the request."))
        }
        let stickers = (r["stickers"] as? [[String: Any]] ?? []).compactMap { s -> Sticker? in
            guard let id = s["file_id"] as? String, !id.isEmpty else { return nil }
            let kind: Kind = s["is_video"] as? Bool == true ? .video : s["is_animated"] as? Bool == true ? .animated : .still
            let thumb = ((s["thumbnail"] ?? s["thumb"]) as? [String: Any])?["file_id"] as? String
            return Sticker(fileId: id, emoji: s["emoji"] as? String ?? "", kind: kind, thumbnailId: thumb)
        }
        return .success(TelegramStickerSet(name: r["name"] as? String ?? "", title: r["title"] as? String ?? "", stickers: stickers))
    }

    /// `getFile`'s answer: the path to download the file from.
    public static func filePath(_ data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], root["ok"] as? Bool == true,
              let path = (root["result"] as? [String: Any])?["file_path"] as? String, !path.isEmpty,
              !path.contains("..") else { return nil }
        return path
    }
}

public struct TelegramAPIError: Error, Equatable {
    public let text: String
    public init(text: String) { self.text = text }
}
