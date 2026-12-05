import AppKit
import CorvusCore
import Foundation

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

    /// The receiving thread's stop flag, read on that thread and set on the main one at quit.
    private final class Receiver: @unchecked Sendable {
        private let lock = NSLock()
        private var stopping = false
        let ended = DispatchSemaphore(value: 0)
        var isStopping: Bool { lock.lock(); defer { lock.unlock() }; return stopping }
        func stop() { lock.lock(); stopping = true; lock.unlock() }
    }
    private static let receiver = Receiver()

    /// One thread receives for all clients.
    private static func startReceiver(_ td: TDJSON) {
        guard !receiverStarted else { return }
        receiverStarted = true
        let receiver = receiver
        let t = Thread {
            while !receiver.isStopping {
                guard let o = td.receive(10) else { continue }
                nonisolated(unsafe) let obj = o
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let clientId = (obj["@client_id"] as? Int).map(Int32.init) ?? -1
                        clients[clientId]?.received(obj)
                    }
                }
            }
            receiver.ended.signal()
        }
        t.name = "corvus.tdlib"
        t.start()
    }

    /// At quit: ends the receiving thread before the process exits. TDLib's client manager is a C++ static
    /// that is destroyed at exit, and a `td_receive` still waiting then read through it: every quit with
    /// Telegram connected ended in a segmentation fault and a crash report.
    static func stopReceiving() {
        guard receiverStarted, let td = TDJSON.shared else { return }
        receiver.stop()
        // Any answer (an error for a client that is gone, too) ends the thread's wait.
        td.send(clients.keys.first ?? 1, ["@type": "getOption", "name": "version"])
        _ = receiver.ended.wait(timeout: .now() + 2)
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

