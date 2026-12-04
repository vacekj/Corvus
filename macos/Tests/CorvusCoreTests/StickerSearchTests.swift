import XCTest
@testable import CorvusCore

final class StickerSearchTests: XCTestCase {
    let keywords = ["❤": "emotion | heart | love | red | red heart",
                    "😍": "eye | face | heart-eyes | love | smile",
                    "🐱": "cat | face | pet",
                    "👍": "+1 | hand | thumb | up"]

    func testKeywordFindsEmoji() {
        let w = StickerSearch.words("love")
        XCTAssertTrue(StickerSearch.matches(emoji: "❤️", words: w, keywords: keywords))
        XCTAssertTrue(StickerSearch.matches(emoji: "😍", words: w, keywords: keywords))
        XCTAssertFalse(StickerSearch.matches(emoji: "🐱", words: w, keywords: keywords))
    }

    func testPrefixAndAllWords() {
        XCTAssertTrue(StickerSearch.matches(emoji: "😍", words: StickerSearch.words("lov"), keywords: keywords))
        XCTAssertTrue(StickerSearch.matches(emoji: "❤️", words: StickerSearch.words("red love"), keywords: keywords))
        XCTAssertFalse(StickerSearch.matches(emoji: "😍", words: StickerSearch.words("red love"), keywords: keywords))
    }

    func testEmojiQuerySkinToneAndTitle() {
        XCTAssertTrue(StickerSearch.matches(emoji: "👍🏽", words: ["👍"], keywords: keywords))
        XCTAssertTrue(StickerSearch.matches(emoji: "👍", words: ["thumb"], keywords: keywords))
        XCTAssertTrue(StickerSearch.matches(emoji: "👍", title: "Office Cats", words: ["cats"], keywords: keywords))
        XCTAssertTrue(StickerSearch.matches(emoji: "👍", words: [], keywords: keywords))
    }

    func testTelegramLinks() {
        XCTAssertEqual(TelegramStickerLink.name("https://t.me/addstickers/HotCherry"), "HotCherry")
        XCTAssertEqual(TelegramStickerLink.name("look: t.me/addstickers/Cats_2024?x=1 nice"), "Cats_2024")
        XCTAssertEqual(TelegramStickerLink.name("tg://addstickers?set=Animals"), "Animals")
        XCTAssertNil(TelegramStickerLink.name("https://t.me/addstickers/../x"))
        XCTAssertNil(TelegramStickerLink.name("https://signal.art/addstickers/#pack_id=1"))
    }

    func testTelegramSetParsing() {
        let o: [String: Any] = ["@type": "stickerSet", "id": "123456789012", "title": "Cats!", "name": "Cats", "stickers": [
            ["emoji": "😺", "format": ["@type": "stickerFormatWebp"], "sticker": ["id": 11]],
            ["emoji": "❤️", "format": ["@type": "stickerFormatTgs"], "sticker": ["id": 12],
             "thumbnail": ["format": ["@type": "thumbnailFormatWebp"], "file": ["id": 13]]],
            ["emoji": "👍", "format": ["@type": "stickerFormatWebm"], "sticker": ["id": 14],
             "thumbnail": ["format": ["@type": "thumbnailFormatTgs"], "file": ["id": 15]]],
        ]]
        let set = TelegramStickerSet.parse(o)!
        XCTAssertEqual(set.id, "123456789012")
        XCTAssertEqual(set.stickers.map(\.format), [.webp, .tgs, .webm])
        XCTAssertEqual(set.stickers[1].thumbnailFileId, 13)
        XCTAssertTrue(set.stickers[1].thumbnailIsStill)
        XCTAssertFalse(set.stickers[2].thumbnailIsStill)
        XCTAssertNil(TelegramStickerSet.parse(["@type": "error"]))
    }

    func testSplitting() {
        XCTAssertEqual(StickerPackSplit.parts(count: 120), [0..<120])
        XCTAssertEqual(StickerPackSplit.parts(count: 200), [0..<200])
        XCTAssertEqual(StickerPackSplit.parts(count: 201), [0..<101, 101..<201])
        XCTAssertEqual(StickerPackSplit.parts(count: 599).map(\.count), [200, 200, 199])
        XCTAssertEqual(StickerPackSplit.title("Cats", part: 0, of: 1), "Cats")
        XCTAssertEqual(StickerPackSplit.title("Cats", part: 1, of: 3), "Cats (2/3)")
        XCTAssertEqual(StickerPackSplit.title(String(repeating: "x", count: 50), part: 0, of: 2).count, 40)
    }

    func testGzip() {
        // gzip -c of "hello lottie" (with the file name field set)
        let gz = Data(base64Encoded: "H4sICAAAAAAA/2EAy0jNyclXyMkvKclMBQDlZuSZDAAAAA==")!
        XCTAssertEqual(Gzip.decompress(gz).map { String(decoding: $0, as: UTF8.self) }, "hello lottie")
        XCTAssertNil(Gzip.decompress(Data("plain".utf8)))
    }

    func testRateLimitRetryAfter() {
        XCTAssertEqual(SignalRateLimit.retryAfter("Could not upload the pack: Rate limit exceeded: retry after PT4320S"), 4320)
        XCTAssertEqual(SignalRateLimit.retryAfter("Rate limit exceeded: retry after PT1H12M"), 4320)
        XCTAssertEqual(SignalRateLimit.retryAfter("Rate limit exceeded"), 3600)
        XCTAssertNil(SignalRateLimit.retryAfter("Could not upload the pack: timed out"))
    }
}
