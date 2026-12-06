import AppKit
import CorvusCore
import Foundation

/// TDLib runs in its own process (corvus-telegram, next to the app's executable): requests go to its stdin
/// as JSON lines, answers and updates come back on its stdout and are handed to the main actor. A fault in
/// TDLib ends that process, never Corvus; at quit it closes TDLib by itself once its stdin closes.
enum TelegramHelper {
    static var executable: URL? {
        let url = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("corvus-telegram")
        return url.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
    }

    /// TDLib itself: in the app's Frameworks, or in .build/vendor/lib in development builds.
    static var library: String? { TelegramLibs.path("libtdjson.1.8.71.dylib") }

    static var available: Bool { executable != nil && library != nil }

    /// Lottie animations are rendered by the helper too (`corvus-telegram lottie`): they come from other
    /// people, and a fault in rlottie must not end Corvus. Set once at launch.
    static func renderLottieInHelper() {
        guard let exe = executable, let rlottie = TelegramLibs.path("librlottie.0.dylib") else { return }
        TelegramStickerConverter.lottieRenderer = { json, still in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corvus-lottie-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try json.write(to: dir.appendingPathComponent("in.json"))
            } catch { return nil }
            let p = Process()
            p.executableURL = exe
            p.arguments = ["lottie", dir.appendingPathComponent("in.json").path, dir.path, still ? "1" : "0"]
            p.environment = ["CORVUS_RLOTTIE": rlottie]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return nil }
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            let delays = ((try? String(contentsOf: dir.appendingPathComponent("delays.txt"), encoding: .utf8)) ?? "")
                .split(separator: "\n").compactMap { Double($0) }
            var images: [CGImage] = []
            for i in 0..<delays.count {
                let url = dir.appendingPathComponent(String(format: "%04d.png", i))
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
                images.append(img)
            }
            return images.isEmpty ? nil : (images, delays)
        }
    }
}

struct TelegramError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// One TDLib client in its own process: requests with an answer (`call`), updates to `onUpdate`, and
/// `onExit` when the process ends by itself (TDLib failed).
@MainActor
final class TDClient {
    private let process = Process()
    private let input: FileHandle
    private let output: FileHandle
    private var pending: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var counter = 0
    private var buffer = Data()
    private var closed = false
    var onUpdate: ([String: Any]) -> Void = { _ in }
    var onExit: () -> Void = {}
    private static var all: [ObjectIdentifier: TDClient] = [:]

    init?() {
        guard let exe = TelegramHelper.executable, let lib = TelegramHelper.library else { return nil }
        signal(SIGPIPE, SIG_IGN) // a write to a helper that just ended must not end Corvus
        let stdin = Pipe(), stdout = Pipe()
        process.executableURL = exe
        process.environment = ["CORVUS_TDJSON": lib]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        output.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            // End of file: FileHandle would go on calling with nothing.
            if chunk.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.read(chunk) } }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended() } }
        }
        do { try process.run() } catch { return nil }
        Self.all[ObjectIdentifier(self)] = self
        // TDLib starts sending updates once the client got its first request.
        send(["@type": "getOption", "name": "version"])
    }

    private func read(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        buffer.append(chunk)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer = Data(buffer[buffer.index(after: nl)...])
            if let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { received(o) }
        }
    }

    private func ended() {
        output.readabilityHandler = nil
        Self.all[ObjectIdentifier(self)] = nil
        cancelAll()
        if !closed { onExit() }
    }

    /// At quit: every helper is told to close TDLib (its stdin ends) and waited for briefly.
    static func stopReceiving() {
        for c in all.values { c.forget() }
        let deadline = Date().addingTimeInterval(2)
        while all.values.contains(where: { $0.process.isRunning }), Date() < deadline { usleep(20_000) }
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

    func send(_ o: [String: Any]) {
        guard !closed, process.isRunning, var d = try? JSONSerialization.data(withJSONObject: o) else { return }
        d.append(0x0A)
        try? input.write(contentsOf: d)
    }

    @discardableResult
    func call(_ o: [String: Any]) async throws -> [String: Any] {
        guard !closed, process.isRunning else { throw TelegramError(message: "Telegram is not running.") }
        counter += 1
        let extra = "q\(counter)"
        var q = o
        q["@extra"] = extra
        return try await withCheckedThrowingContinuation { c in
            pending[extra] = c
            send(q)
        }
    }

    /// Fails what still waits (the client was closed).
    func cancelAll() {
        for c in pending.values { c.resume(throwing: TelegramError(message: "Telegram was disconnected.")) }
        pending.removeAll()
    }

    /// Ends this client: TDLib is closed and its process exits.
    func forget() {
        guard !closed else { return }
        closed = true
        cancelAll()
        try? input.close()
    }
}
