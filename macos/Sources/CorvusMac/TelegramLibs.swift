import AppKit
import CorvusCore
import Foundation

/// TDLib and rlottie (scripts/fetch-telegram-libs.sh) are loaded when the Telegram sticker import first needs
/// them: from the app's Frameworks, or from .build/vendor/lib in development builds.
enum TelegramLibs {
    private static let devDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("../../.build/vendor/lib").standardized

    static func open(_ name: String) -> UnsafeMutableRawPointer? {
        let candidates = [Bundle.main.privateFrameworksURL?.appendingPathComponent(name), devDir.appendingPathComponent(name)]
        for case let url? in candidates where FileManager.default.fileExists(atPath: url.path) {
            if let h = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) { return h }
        }
        return nil
    }

    static func symbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String, as: T.Type) -> T? {
        guard let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }
}

/// TDLib's JSON interface: requests go out as JSON objects, answers and updates come back on a thread of
/// their own and are handed to the main actor.
final class TDJSON: @unchecked Sendable {
    private typealias CreateClientId = @convention(c) () -> Int32
    private typealias Send = @convention(c) (Int32, UnsafePointer<CChar>) -> Void
    private typealias Receive = @convention(c) (Double) -> UnsafePointer<CChar>?
    private typealias Execute = @convention(c) (UnsafePointer<CChar>) -> UnsafePointer<CChar>?

    private let createClientId: CreateClientId
    private let sendFn: Send
    private let receiveFn: Receive
    private let executeFn: Execute

    static let shared: TDJSON? = {
        guard let h = TelegramLibs.open("libtdjson.1.8.71.dylib"),
              let c = TelegramLibs.symbol(h, "td_create_client_id", as: CreateClientId.self),
              let s = TelegramLibs.symbol(h, "td_send", as: Send.self),
              let r = TelegramLibs.symbol(h, "td_receive", as: Receive.self),
              let e = TelegramLibs.symbol(h, "td_execute", as: Execute.self) else { return nil }
        let td = TDJSON(c, s, r, e)
        _ = td.execute(["@type": "setLogVerbosityLevel", "new_verbosity_level": 1])
        return td
    }()

    private init(_ c: CreateClientId, _ s: @escaping Send, _ r: @escaping Receive, _ e: @escaping Execute) {
        createClientId = c
        sendFn = s
        receiveFn = r
        executeFn = e
    }

    func newClient() -> Int32 { createClientId() }

    func send(_ client: Int32, _ o: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else { return }
        s.withCString { sendFn(client, $0) }
    }

    /// The next answer or update of any client, or nil after `timeout` seconds.
    func receive(_ timeout: Double) -> [String: Any]? {
        guard let p = receiveFn(timeout) else { return nil }
        let s = String(cString: p) // valid until the next call
        return (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
    }

    func execute(_ o: [String: Any]) -> [String: Any]? {
        guard let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else { return nil }
        return s.withCString { q in
            executeFn(q).flatMap { (try? JSONSerialization.jsonObject(with: Data(String(cString: $0).utf8))) as? [String: Any] }
        }
    }
}

struct TelegramError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// One TDLib client: requests with an answer (`call`), updates to `onUpdate`.
@MainActor
final class TDClient {
    private let td: TDJSON
    private let id: Int32
    private var pending: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var counter = 0
    var onUpdate: ([String: Any]) -> Void = { _ in }
    private static var receiverStarted = false
    private static var clients: [Int32: TDClient] = [:]

    init?() {
        guard let td = TDJSON.shared else { return nil }
        self.td = td
        id = td.newClient()
        Self.clients[id] = self
        Self.startReceiver(td)
        // TDLib starts sending updates once the client got its first request.
        td.send(id, ["@type": "getOption", "name": "version"])
    }

    /// One thread receives for all clients.
    private static func startReceiver(_ td: TDJSON) {
        guard !receiverStarted else { return }
        receiverStarted = true
        let t = Thread {
            while true {
                guard let o = td.receive(10) else { continue }
                nonisolated(unsafe) let obj = o
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let clientId = (obj["@client_id"] as? Int).map(Int32.init) ?? -1
                        clients[clientId]?.received(obj)
                    }
                }
            }
        }
        t.name = "corvus.tdlib"
        t.start()
    }

    private func received(_ o: [String: Any]) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CORVUS_TD_TRACE"] != nil {
            let state = (o["authorization_state"] as? [String: Any])?["@type"] as? String ?? ""
            FileHandle.standardError.write(Data("td: \(o["@type"] ?? "?") \(state) \(o["@extra"] ?? "") \(o["message"] ?? "")\n".utf8))
        }
        #endif
        if let extra = o["@extra"] as? String, let c = pending.removeValue(forKey: extra) {
            if o["@type"] as? String == "error" {
                c.resume(throwing: TelegramError(message: o["message"] as? String ?? "Telegram error"))
            } else {
                c.resume(returning: o)
            }
            return
        }
        onUpdate(o)
    }

    func send(_ o: [String: Any]) { td.send(id, o) }

    @discardableResult
    func call(_ o: [String: Any]) async throws -> [String: Any] {
        counter += 1
        let extra = "q\(counter)"
        var q = o
        q["@extra"] = extra
        return try await withCheckedThrowingContinuation { c in
            pending[extra] = c
            td.send(id, q)
        }
    }

    /// Fails what still waits (the client was closed).
    func cancelAll() {
        for c in pending.values { c.resume(throwing: TelegramError(message: "Telegram was disconnected.")) }
        pending.removeAll()
    }

    func forget() {
        cancelAll()
        Self.clients[id] = nil
    }
}

/// rlottie: renders a Lottie animation (a Telegram animated sticker) to pictures.
enum RLottie {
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

    static var available: Bool { lib != nil }

    /// Up to `maxSeconds` of the animation at about `fps` frames a second, `side` pixels square. With `still`,
    /// only the middle frame.
    static func render(json: Data, side: Int = StickerRules.side, maxSeconds: Double = 2.9, fps: Double = 15,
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
