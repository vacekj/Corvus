import XCTest
@testable import CorvusCore

/// CORVUS_STICKER_BENCH=<folder of .tgs/.webp/.webm files>: converts each like the Telegram import and
/// prints the time per file (run with `swift test -c release --filter StickerConvertBench`).
final class StickerConvertBench: XCTestCase {
    func testConvertFolder() throws {
        guard let dir = ProcessInfo.processInfo.environment["CORVUS_STICKER_BENCH"] else { throw XCTSkip("no folder") }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir).sorted()
        var total = 0.0
        for f in files {
            let ext = (f as NSString).pathExtension
            let format: TelegramStickerSet.Format? = ext == "tgs" ? .tgs : ext == "webm" ? .webm : ext == "webp" ? .webp : nil
            guard let format, let data = FileManager.default.contents(atPath: dir + "/" + f) else { continue }
            let t = CACurrentMediaTime()
            let out = TelegramStickerConverter.convert(TelegramStickerSet.Sticker(fileId: 0, emoji: "🙂", format: format), data: data, thumbnail: nil)
            let ms = (CACurrentMediaTime() - t) * 1000
            total += ms
            print(String(format: "bench %@ %.0f ms %d KB animated=%@", f, ms, (out?.data.count ?? 0) / 1024, out.map { "\($0.animated)" } ?? "failed"))
        }
        print(String(format: "bench total %.0f ms for %d files", total, files.count))
    }
}
