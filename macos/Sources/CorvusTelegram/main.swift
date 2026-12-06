import CoreGraphics
import Darwin
import Foundation
import ImageIO

// corvus-telegram: TDLib (libtdjson) in a process of its own, for Corvus's Telegram sticker packs.
// Corvus writes TDLib requests to stdin as JSON lines and reads answers and updates from stdout. A fault in
// TDLib ends this process, never Corvus; when Corvus closes stdin (it quits), TDLib is closed and this
// process exits without running TDLib's global destructors, which crashed when threads were still running.

typealias CreateClientId = @convention(c) () -> Int32
typealias Send = @convention(c) (Int32, UnsafePointer<CChar>) -> Void
typealias Receive = @convention(c) (Double) -> UnsafePointer<CChar>?
typealias Execute = @convention(c) (UnsafePointer<CChar>) -> UnsafePointer<CChar>?

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("corvus-telegram: \(message)\n".utf8))
    _exit(1)
}

let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()

// `corvus-telegram lottie <animation.json> <output folder> <still: 0|1>`: renders a Telegram animated sticker
// with rlottie, 512 px square, up to 2.9 s at about 15 frames a second (or only the middle frame), as
// 0000.png … and delays.txt in the folder. A sticker that crashes rlottie ends only this process.
if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "lottie" {
    renderLottie(json: CommandLine.arguments[2], out: CommandLine.arguments[3], still: CommandLine.arguments[4] == "1")
}

func renderLottie(json: String, out: String, still: Bool) -> Never {
    typealias FromData = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) -> OpaquePointer?
    typealias TotalFrame = @convention(c) (OpaquePointer) -> Int
    typealias FrameRate = @convention(c) (OpaquePointer) -> Double
    typealias Render = @convention(c) (OpaquePointer, Int, UnsafeMutablePointer<UInt32>, Int, Int, Int) -> Void
    let path = ProcessInfo.processInfo.environment["CORVUS_RLOTTIE"].flatMap { $0.isEmpty ? nil : $0 }
        ?? exeDir.appendingPathComponent("../Frameworks/librlottie.0.dylib").standardized.path
    guard let h = dlopen(path, RTLD_NOW | RTLD_LOCAL),
          let a = dlsym(h, "lottie_animation_from_data"), let c = dlsym(h, "lottie_animation_get_totalframe"),
          let d = dlsym(h, "lottie_animation_get_framerate"), let e = dlsym(h, "lottie_animation_render"),
          let text = try? String(contentsOfFile: json, encoding: .utf8) else { fail("cannot render") }
    let fromData = unsafeBitCast(a, to: FromData.self), totalFrame = unsafeBitCast(c, to: TotalFrame.self)
    let frameRate = unsafeBitCast(d, to: FrameRate.self), render = unsafeBitCast(e, to: Render.self)
    guard let anim = text.withCString({ t in "k".withCString { k in "".withCString { fromData(t, k, $0) } } }) else { fail("not an animation") }
    let total = totalFrame(anim), rate = frameRate(anim), side = 512
    guard total > 0, rate > 0 else { fail("empty animation") }
    let frames: [Int], delay: Double
    if still {
        frames = [total / 2]
        delay = 0
    } else {
        let step = max(1, Int((rate / 15).rounded()))
        frames = Array(stride(from: 0, to: min(total, Int(2.9 * rate)), by: step))
        delay = Double(step) / rate
    }
    var buffer = [UInt32](repeating: 0, count: side * side)
    for (n, f) in frames.enumerated() {
        for i in buffer.indices { buffer[i] = 0 }
        buffer.withUnsafeMutableBufferPointer { render(anim, f, $0.baseAddress!, side, side, side * 4) }
        let data = buffer.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData),
              let img = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                                         | CGImageAlphaInfo.premultipliedFirst.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out).appendingPathComponent(String(format: "%04d.png", n)) as CFURL,
                                                         "public.png" as CFString, 1, nil) else { fail("cannot write") }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { fail("cannot write") }
    }
    try? Array(repeating: String(delay), count: frames.count).joined(separator: "\n")
        .write(toFile: URL(fileURLWithPath: out).appendingPathComponent("delays.txt").path, atomically: true, encoding: .utf8)
    _exit(0)
}
let libPath = ProcessInfo.processInfo.environment["CORVUS_TDJSON"].flatMap { $0.isEmpty ? nil : $0 }
    ?? exeDir.appendingPathComponent("../Frameworks/libtdjson.1.8.71.dylib").standardized.path
guard let lib = dlopen(libPath, RTLD_NOW | RTLD_LOCAL) else { fail("cannot load \(libPath)") }
func sym<T>(_ name: String, _: T.Type) -> T {
    guard let p = dlsym(lib, name) else { fail("missing \(name)") }
    return unsafeBitCast(p, to: T.self)
}
let createClientId = sym("td_create_client_id", CreateClientId.self)
let send = sym("td_send", Send.self)
let receive = sym("td_receive", Receive.self)
let execute = sym("td_execute", Execute.self)

signal(SIGPIPE, SIG_IGN)
_ = #"{"@type":"setLogVerbosityLevel","new_verbosity_level":1}"#.withCString { execute($0) }
let client = createClientId()

/// Set once stdin closed: the next authorizationStateClosed ends the process.
nonisolated(unsafe) var closing = false

let receiver = Thread {
    while true {
        guard let p = receive(1.0) else { continue }
        let line = String(cString: p)
        // An answer that cannot be written means Corvus is gone.
        let data = Data((line + "\n").utf8)
        let ok = data.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = write(STDOUT_FILENO, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        if !ok || (closing && line.contains("\"authorizationStateClosed\"")) { _exit(0) }
    }
}
receiver.stackSize = 8 << 20
receiver.start()

// Requests, one JSON object per line, until Corvus closes stdin.
while let line = readLine(strippingNewline: true) {
    if line.isEmpty { continue }
    line.withCString { send(client, $0) }
}
closing = true
#"{"@type":"close"}"#.withCString { send(client, $0) }
// TDLib closes its databases in about a second; never wait long.
Thread.sleep(forTimeInterval: 5)
_exit(0)
