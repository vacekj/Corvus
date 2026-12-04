import Compression
import Foundation

/// A Telegram sticker set as TDLib describes it (`stickerSet`: title, name, stickers with their file and format).
public struct TelegramStickerSet: Equatable, Sendable, Codable {
    public enum Format: String, Equatable, Sendable, Codable { case webp, tgs, webm }

    public struct Sticker: Equatable, Sendable, Codable {
        public var fileId: Int
        public var emoji: String
        public var format: Format
        /// A small still picture (webp, jpeg or png), if TDLib has one.
        public var thumbnailFileId: Int?
        public var thumbnailIsStill: Bool

        public init(fileId: Int, emoji: String, format: Format, thumbnailFileId: Int? = nil, thumbnailIsStill: Bool = false) {
            self.fileId = fileId
            self.emoji = emoji
            self.format = format
            self.thumbnailFileId = thumbnailFileId
            self.thumbnailIsStill = thumbnailIsStill
        }
    }

    public var id: String
    public var name: String
    public var title: String
    public var stickers: [Sticker]

    public init(id: String, name: String, title: String, stickers: [Sticker]) {
        self.id = id
        self.name = name
        self.title = title
        self.stickers = stickers
    }

    public static func parse(_ o: [String: Any]) -> TelegramStickerSet? {
        guard o["@type"] as? String == "stickerSet" else { return nil }
        let stickers = (o["stickers"] as? [[String: Any]] ?? []).compactMap { s -> Sticker? in
            guard let file = s["sticker"] as? [String: Any], let fileId = file["id"] as? Int else { return nil }
            let format: Format
            switch (s["format"] as? [String: Any])?["@type"] as? String {
            case "stickerFormatTgs": format = .tgs
            case "stickerFormatWebm": format = .webm
            default: format = .webp
            }
            let thumb = s["thumbnail"] as? [String: Any]
            let thumbFormat = (thumb?["format"] as? [String: Any])?["@type"] as? String ?? ""
            return Sticker(fileId: fileId, emoji: s["emoji"] as? String ?? "", format: format,
                           thumbnailFileId: (thumb?["file"] as? [String: Any])?["id"] as? Int,
                           thumbnailIsStill: ["thumbnailFormatWebp", "thumbnailFormatJpeg", "thumbnailFormatPng"].contains(thumbFormat))
        }
        return TelegramStickerSet(id: idString(o["id"]), name: o["name"] as? String ?? "", title: o["title"] as? String ?? "",
                                  stickers: stickers)
    }

    /// TDLib's int64 values are JSON strings.
    public static func idString(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
}

/// Signal packs hold at most 200 stickers: a bigger set becomes several packs, "Title (1/2)", "Title (2/2)".
public enum StickerPackSplit {
    public static func parts(count: Int, max: Int = StickerRules.maxStickers) -> [Range<Int>] {
        guard count > 0, max > 0 else { return [] }
        let n = (count + max - 1) / max
        let size = (count + n - 1) / n // even parts rather than one full and one tiny
        return stride(from: 0, to: count, by: size).map { $0..<min($0 + size, count) }
    }

    public static func title(_ title: String, part: Int, of total: Int, maxLength: Int = StickerRules.maxTitleLength) -> String {
        let suffix = total > 1 ? " (\(part + 1)/\(total))" : ""
        let base = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(base.prefix(max(1, maxLength - suffix.count))) + suffix
    }
}

/// Gzip (a .tgs sticker is a gzipped Lottie animation).
public enum Gzip {
    public static func decompress(_ data: Data) -> Data? {
        let b = [UInt8](data)
        guard b.count > 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
        let flags = b[3]
        var i = 10
        if flags & 4 != 0 { guard i + 2 <= b.count else { return nil }; i += 2 + Int(b[i]) | Int(b[i + 1]) << 8 }
        if flags & 8 != 0 { while i < b.count && b[i] != 0 { i += 1 }; i += 1 }
        if flags & 16 != 0 { while i < b.count && b[i] != 0 { i += 1 }; i += 1 }
        if flags & 2 != 0 { i += 2 }
        guard i < b.count - 8 else { return nil }
        let size = Int(b[b.count - 4]) | Int(b[b.count - 3]) << 8 | Int(b[b.count - 2]) << 16 | Int(b[b.count - 1]) << 24
        let capacity = max(size, 1) // ISIZE: the original size modulo 2^32
        guard capacity < 64 << 20 else { return nil }
        var out = [UInt8](repeating: 0, count: capacity)
        let body = Array(b[i..<(b.count - 8)])
        let n = compression_decode_buffer(&out, capacity, body, body.count, nil, COMPRESSION_ZLIB)
        guard n == size else { return nil }
        return Data(out[0..<n])
    }
}

/// Signal's answer when an account asks too often (e.g. for new sticker packs: a burst, then one every 72
/// minutes): "Rate limit exceeded: retry after PT4320S".
public enum SignalRateLimit {
    /// "Rate limit exceeded: retry after PT4320S" → seconds.
    public static func retryAfter(_ text: String) -> TimeInterval? {
        guard text.contains("Rate limit") || text.contains("rate limit") || text.contains("429") else { return nil }
        guard let r = text.range(of: #"PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?"#, options: .regularExpression) else { return 3600 }
        let d = String(text[r]).dropFirst(2)
        var total: TimeInterval = 0, number = ""
        for ch in d {
            if ch.isNumber || ch == "." { number.append(ch); continue }
            let v = Double(number) ?? 0
            number = ""
            total += ch == "H" ? v * 3600 : ch == "M" ? v * 60 : v
        }
        return total > 0 ? total : 3600
    }

}
