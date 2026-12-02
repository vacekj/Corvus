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

    func testTelegramSetParsing() throws {
        let json = """
        {"ok":true,"result":{"name":"Cats","title":"Cats!","sticker_type":"regular","stickers":[
          {"file_id":"A","emoji":"😺","is_animated":false,"is_video":false},
          {"file_id":"B","emoji":"❤️","is_animated":true,"is_video":false,"thumbnail":{"file_id":"BT"}},
          {"file_id":"C","emoji":"👍","is_animated":false,"is_video":true}]}}
        """
        let set = try TelegramStickerSet.parse(Data(json.utf8)).get()
        XCTAssertEqual(set.title, "Cats!")
        XCTAssertEqual(set.stickers.map(\.kind), [.still, .animated, .video])
        XCTAssertEqual(set.stickers[1].thumbnailId, "BT")
        let bad = TelegramStickerSet.parse(Data(#"{"ok":false,"description":"Bad Request: STICKERSET_INVALID"}"#.utf8))
        XCTAssertEqual(bad, .failure(TelegramAPIError(text: "Telegram: Bad Request: STICKERSET_INVALID")))
        XCTAssertEqual(TelegramStickerSet.filePath(Data(#"{"ok":true,"result":{"file_path":"stickers/file_1.webp"}}"#.utf8)),
                       "stickers/file_1.webp")
    }
}
