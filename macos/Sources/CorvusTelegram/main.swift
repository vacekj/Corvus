import Darwin
import Foundation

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
