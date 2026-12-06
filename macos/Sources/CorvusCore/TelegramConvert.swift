import CoreGraphics
import Foundation

/// TDLib and rlottie (scripts/fetch-telegram-libs.sh) are loaded when the Telegram sticker import first needs
/// them: from the app's Frameworks, or from .build/vendor/lib in development builds.
public enum TelegramLibs {
    private static let devDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("../../.build/vendor/lib").standardized

    /// Development and tests: another folder to look in.
    nonisolated(unsafe) public static var extraDirectory: URL?

    /// Where library `name` is, if anywhere.
    public static func path(_ name: String) -> String? {
        let candidates = [Bundle.main.privateFrameworksURL?.appendingPathComponent(name), extraDirectory?.appendingPathComponent(name),
                          devDir.appendingPathComponent(name)]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }?.path
    }

    public static func open(_ name: String) -> UnsafeMutableRawPointer? {
        let candidates = [Bundle.main.privateFrameworksURL?.appendingPathComponent(name), extraDirectory?.appendingPathComponent(name),
                          devDir.appendingPathComponent(name)]
        for case let url? in candidates where FileManager.default.fileExists(atPath: url.path) {
            if let h = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) { return h }
        }
        return nil
    }

    public static func symbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String, as: T.Type) -> T? {
        guard let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }
}

/// rlottie: renders a Lottie animation (a Telegram animated sticker) to pictures.
public enum RLottie {
    private typealias FromData = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) -> OpaquePointer?
    private typealias Destroy = @convention(c) (OpaquePointer) -> Void
    private typealias TotalFrame = @convention(c) (OpaquePointer) -> Int
    private typealias FrameRate = @convention(c) (OpaquePointer) -> Double
    private typealias Render = @convention(c) (OpaquePointer, Int, UnsafeMutablePointer<UInt32>, Int, Int, Int) -> Void

    private struct Lib: @unchecked Sendable {
        let fromData: FromData, destroy: Destroy, totalFrame: TotalFrame, frameRate: FrameRate, render: Render
    }

    private static let lib: Lib? = {
        guard let h = TelegramLibs.open("librlottie.0.dylib"),
              let a = TelegramLibs.symbol(h, "lottie_animation_from_data", as: FromData.self),
              let b = TelegramLibs.symbol(h, "lottie_animation_destroy", as: Destroy.self),
              let c = TelegramLibs.symbol(h, "lottie_animation_get_totalframe", as: TotalFrame.self),
              let d = TelegramLibs.symbol(h, "lottie_animation_get_framerate", as: FrameRate.self),
              let e = TelegramLibs.symbol(h, "lottie_animation_render", as: Render.self) else { return nil }
        return Lib(fromData: a, destroy: b, totalFrame: c, frameRate: d, render: e)
    }()

    public static var available: Bool { lib != nil }

    /// Up to `maxSeconds` of the animation at about `fps` frames a second, `side` pixels square. With `still`,
    /// only the middle frame.
    public static func render(json: Data, side: Int = StickerRules.side, maxSeconds: Double = 2.9, fps: Double = 15,
                       still: Bool = false) -> (images: [CGImage], delays: [Double])? {
        guard let lib, let text = String(data: json, encoding: .utf8) else { return nil }
        let key = UUID().uuidString
        guard let anim = text.withCString({ t in key.withCString { k in "".withCString { lib.fromData(t, k, $0) } } }) else { return nil }
        defer { lib.destroy(anim) }
        let total = lib.totalFrame(anim)
        let rate = lib.frameRate(anim)
        guard total > 0, rate > 0 else { return nil }
        let frames: [Int]
        let delay: Double
        if still {
            frames = [total / 2]
            delay = 0
        } else {
            let shown = min(total, Int(maxSeconds * rate))
            let step = max(1, Int((rate / fps).rounded()))
            frames = Array(stride(from: 0, to: shown, by: step))
            delay = Double(step) / rate
        }
        var buffer = [UInt32](repeating: 0, count: side * side)
        var images: [CGImage] = []
        for f in frames {
            for i in buffer.indices { buffer[i] = 0 }
            buffer.withUnsafeMutableBufferPointer { lib.render(anim, f, $0.baseAddress!, side, side, side * 4) }
            let data = buffer.withUnsafeBytes { Data($0) }
            guard let provider = CGDataProvider(data: data as CFData),
                  let img = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                                             | CGImageAlphaInfo.premultipliedFirst.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { return nil }
            images.append(img)
        }
        return (images, Array(repeating: delay, count: images.count))
    }
}

/// One Telegram sticker in Signal's format (off the main thread).
public enum TelegramStickerConverter {
    /// Renders a Lottie animation (JSON; `still`: only its middle frame). In-process rlottie by default; the
    /// app renders in its helper process instead, since the animations come from other people.
    nonisolated(unsafe) public static var lottieRenderer: (Data, Bool) -> (images: [CGImage], delays: [Double])? = { json, still in
        RLottie.render(json: json, still: still)
    }

    public static func convert(_ s: TelegramStickerSet.Sticker, data: Data?, thumbnail: Data?) -> StickerImageConverter.Output? {
        switch s.format {
        case .webp:
            if let data, let out = try? StickerImageConverter.convert(data) { return out }
        case .tgs:
            if let data, let json = Gzip.decompress(data) {
                if let r = lottieRenderer(json, false), let out = try? StickerImageConverter.convert(images: r.images, delays: r.delays) {
                    return out
                }
                // Too big as an animation: its middle frame.
                if let r = lottieRenderer(json, true), let out = try? StickerImageConverter.convert(images: r.images) {
                    return out
                }
            }
        case .webm:
            if let data {
                if let apng = VideoSticker.animatedPNG(fromWebM: data), let out = try? StickerImageConverter.convert(apng) { return out }
                if let still = VideoSticker.animatedPNG(fromWebM: data, still: true), let out = try? StickerImageConverter.convert(still) {
                    return out
                }
            }
        }
        if let thumbnail { return try? StickerImageConverter.convert(thumbnail) }
        return nil
    }
}

/// WebM video stickers → animated PNG (at most 3 s, 512 px), through ffmpeg if it is installed.
public enum VideoSticker {
    public static let ffmpeg: String? = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    public static func animatedPNG(fromWebM data: Data, still: Bool = false) -> Data? {
        guard let ffmpeg else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corvus-tgsticker-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("in.webm"), output = dir.appendingPathComponent("out.png")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: input)
        } catch { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        // libvpx-vp9 keeps the transparency of the video; 12 frames a second keeps the PNG small.
        let scale = "scale=512:512:force_original_aspect_ratio=decrease"
        p.arguments = ["-v", "error", "-y", "-c:v", "libvpx-vp9", "-i", input.path]
            + (still ? ["-vf", scale, "-frames:v", "1", "-f", "apng", output.path]
                     : ["-t", "2.9", "-vf", "fps=12," + scale, "-plays", "0", "-f", "apng", output.path])
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? try? Data(contentsOf: output) : nil
    }
}
