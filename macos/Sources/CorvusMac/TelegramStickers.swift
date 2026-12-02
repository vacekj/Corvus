import AppKit
import CorvusCore
import Foundation

/// Importing a Telegram sticker set: the set is read with the Telegram Bot API (`getStickerSet`, `getFile`;
/// it needs a bot token, made with @BotFather), every sticker is converted to Signal's format, and the result
/// is uploaded as a new Signal sticker pack and installed.
///
/// Still stickers (WebP) convert directly. Video stickers (WebM) become animated PNGs with ffmpeg when it is
/// installed (Homebrew). Animated stickers (Lottie) cannot be drawn here: their still thumbnail is used.
extension AppModel {
    struct TelegramImportProgress {
        var done = 0
        var total = 0
        var phase = ""
    }

    func loadTelegramBotToken() -> String { (try? TelegramBotTokenStore.load()) ?? "" }

    func saveTelegramBotToken(_ token: String) {
        do { try TelegramBotTokenStore.save(token) } catch {
            showFlash("Could not save the Telegram bot token: \(error.localizedDescription)", seconds: 8)
        }
    }

    /// Imports set `name`; returns an error text, or nil once the pack is installed.
    func importTelegramStickers(name: String, token: String,
                                progress: @escaping @MainActor (TelegramImportProgress) -> Void) async -> String? {
        let api = TelegramBotAPI(token: token)
        var p = TelegramImportProgress(phase: "Reading the sticker set …")
        progress(p)
        let set: TelegramStickerSet
        switch await api.stickerSet(name) {
        case .success(let s): set = s
        case .failure(let e): return e.text
        }
        let stickers = Array(set.stickers.prefix(StickerRules.maxStickers))
        guard !stickers.isEmpty else { return "This sticker set has no stickers." }
        p.total = stickers.count
        p.phase = "Converting stickers …"
        progress(p)

        // A few at a time: each is a download and a conversion.
        var converted = [Int: (Data, Bool, String)]()
        var skipped = 0
        await withTaskGroup(of: (Int, StickerImageConverter.Output?).self) { group in
            var next = 0
            func start() {
                guard next < stickers.count else { return }
                let i = next, s = stickers[i]
                next += 1
                group.addTask { (i, await Self.convertTelegramSticker(s, api: api)) }
            }
            for _ in 0..<6 { start() }
            for await (i, out) in group {
                if let out { converted[i] = (out.data, out.animated, stickers[i].emoji) } else { skipped += 1 }
                p.done += 1
                progress(p)
                start()
            }
        }
        guard !converted.isEmpty else { return "None of the stickers could be converted." }

        var images: [String: Data] = [:]
        var drafts: [StickerDraft] = []
        for i in converted.keys.sorted() {
            let (data, animated, emoji) = converted[i]!
            let file = "\(drafts.count).png"
            images[file] = data
            let e = emoji.trimmingCharacters(in: .whitespaces)
            drafts.append(StickerDraft(file: file, emoji: e.isEmpty ? "🙂" : String(e.prefix(1)), animated: animated))
        }
        let title = String((set.title.isEmpty ? set.name : set.title).prefix(StickerRules.maxTitleLength))
        let manifest = StickerManifest(title: title, author: "Telegram", stickers: drafts)
        p.phase = "Uploading to Signal …"
        progress(p)
        switch await uploadStickerPack(manifest, images: images) {
        case .failure(let e): return e.text
        case .success(let link):
            if let e = await addStickerPack(link) { return e }
            if skipped > 0 { showFlash("Sticker pack imported; \(skipped) sticker\(skipped == 1 ? "" : "s") could not be converted.", seconds: 8) }
            return nil
        }
    }

    /// Downloads and converts one sticker; nil if that fails.
    nonisolated private static func convertTelegramSticker(_ s: TelegramStickerSet.Sticker, api: TelegramBotAPI) async -> StickerImageConverter.Output? {
        switch s.kind {
        case .still:
            guard let data = await api.download(s.fileId) else { return nil }
            return try? StickerImageConverter.convert(data)
        case .video:
            if let data = await api.download(s.fileId), let apng = await VideoSticker.animatedPNG(fromWebM: data),
               let out = try? StickerImageConverter.convert(apng) {
                return out
            }
            fallthrough
        case .animated:
            guard let id = s.thumbnailId, let data = await api.download(id) else { return nil }
            return try? StickerImageConverter.convert(data)
        }
    }
}

/// The few Telegram Bot API calls the import needs.
struct TelegramBotAPI: Sendable {
    let token: String

    private func url(_ method: String, _ query: [URLQueryItem]) -> URL? {
        var c = URLComponents(string: "https://api.telegram.org")!
        c.path = "/bot\(token)/\(method)"
        c.queryItems = query
        return c.url
    }

    func stickerSet(_ name: String) async -> Result<TelegramStickerSet, TelegramAPIError> {
        guard let u = url("getStickerSet", [URLQueryItem(name: "name", value: name)]) else {
            return .failure(TelegramAPIError(text: "The bot token is not valid."))
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: u)
            return TelegramStickerSet.parse(data)
        } catch {
            return .failure(TelegramAPIError(text: "Could not reach Telegram: \(error.localizedDescription)"))
        }
    }

    /// A file's bytes (at most 20 MB, the Bot API's limit), or nil.
    func download(_ fileId: String) async -> Data? {
        guard let u = url("getFile", [URLQueryItem(name: "file_id", value: fileId)]),
              let (meta, _) = try? await URLSession.shared.data(from: u),
              let path = TelegramStickerSet.filePath(meta) else { return nil }
        var c = URLComponents(string: "https://api.telegram.org")!
        c.path = "/file/bot\(token)/\(path)"
        guard let f = c.url, let (data, response) = try? await URLSession.shared.data(from: f),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }
}

/// WebM video stickers → animated PNG (at most 3 s, 512 px), through ffmpeg if it is installed.
enum VideoSticker {
    static let ffmpeg: String? = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    static func animatedPNG(fromWebM data: Data) async -> Data? {
        guard let ffmpeg else { return nil }
        let dir = AppPaths.tempDir.appendingPathComponent("tgsticker-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("in.webm"), output = dir.appendingPathComponent("out.png")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: input)
        } catch { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        // libvpx-vp9 keeps the transparency of the video; 12 frames a second keeps the PNG small.
        p.arguments = ["-v", "error", "-y", "-c:v", "libvpx-vp9", "-i", input.path, "-t", "2.9",
                       "-vf", "fps=12,scale=512:512:force_original_aspect_ratio=decrease",
                       "-plays", "0", "-f", "apng", output.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { cont in
            p.terminationHandler = { proc in
                cont.resume(returning: proc.terminationStatus == 0 ? try? Data(contentsOf: output) : nil)
            }
            do { try p.run() } catch { p.terminationHandler = nil; cont.resume(returning: nil) }
        }
    }
}
