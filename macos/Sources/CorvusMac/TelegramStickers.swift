import AppKit
import CorvusCore
import Foundation
import os

/// Telegram sticker packs in Signal: Corvus signs in to the user's Telegram account as a Telegram client
/// (TDLib; a QR code scanned with the phone, once), copies every installed sticker set into a Signal pack
/// and keeps doing so for sets added later, while it runs. A t.me/addstickers link imports any set.
///
/// Every sticker format converts: WebP stills directly, Lottie animations (.tgs) with rlottie, WebM videos
/// with ffmpeg (Homebrew) — each as an animated PNG within Signal's 300 KB, or a still frame when that cannot
/// be made small enough. Sets with more than 200 stickers become several packs.
@MainActor @Observable
final class TelegramStickerSync {
    enum Login: Equatable {
        case off                       // not connected
        case starting
        case qr(String)                // tg://login?token=… to scan with the phone
        case phone                     // the user chose to type a number
        case code
        case password(hint: String)
        case ready(name: String)
        case failed(String)
    }

    private(set) var login: Login = .off
    /// What the import is doing ("" when idle).
    private(set) var status = ""
    /// Telegram set id → what was imported of it.
    private(set) var imported: [String: Record] = [:]

    struct Record: Codable, Equatable {
        var title: String
        var packs: [String] = []       // signal.art links, one per part
        var parts = 1
        var complete: Bool { packs.count >= parts }
    }

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var client: TDClient?
    @ObservationIgnored private var queue: [String] = []           // set ids (or "name:<short name>")
    @ObservationIgnored private var working = false

    private static let log = Logger(subsystem: "io.github.corvus.mac", category: "telegram")
    /// Signal limits how many sticker packs an account creates (a burst, then one every 72 minutes): until
    /// this time no pack is uploaded, and the queue waits (kept across launches).
    private static let pausedUntilKey = "telegram.uploadPausedUntil"
    private var pausedUntil: Date? {
        get { (UserDefaults.standard.object(forKey: Self.pausedUntilKey) as? Date).flatMap { $0 > Date() ? $0 : nil } }
        set { UserDefaults.standard.set(newValue, forKey: Self.pausedUntilKey) }
    }
    @ObservationIgnored private var resumeTask: Task<Void, Never>?
    private static let connectedKey = "telegram.connected"
    static let autoImportKey = "telegram.autoImport"
    private var autoImport: Bool { UserDefaults.standard.object(forKey: Self.autoImportKey) as? Bool ?? true }

    init(model: AppModel) {
        self.model = model
        imported = Self.loadRecords()
    }

    #if DEBUG
    /// UI checks: credentials kept in memory instead of the keychain.
    @ObservationIgnored static var debugCredentials: [String: String]?
    #endif

    /// The credentials Telegram's open-source macOS app publishes (telegram-macos, ApiCredentials/Config.swift),
    /// used unless the user entered their own from my.telegram.org.
    static let builtInApiId = "9"
    static let builtInApiHash = "3975f648bb682ee889f35483bc618d1c"

    static func credential(_ account: String) -> String {
        #if DEBUG
        if let d = debugCredentials { return d[account] ?? "" }
        #endif
        let stored = TelegramKeychain.load(account)
        guard stored.isEmpty else { return stored }
        switch account {
        case TelegramKeychain.apiId: return builtInApiId
        case TelegramKeychain.apiHash: return builtInApiHash
        default: return ""
        }
    }

    /// Telegram refused the credentials in use: the user is asked for their own.
    private(set) var needsOwnCredentials = false

    static func setCredential(_ account: String, _ value: String) throws {
        #if DEBUG
        if debugCredentials != nil { debugCredentials?[account] = value; return }
        #endif
        try TelegramKeychain.save(account, value)
    }

    var isReady: Bool { if case .ready = login { true } else { false } }
    static var librariesAvailable: Bool { TDJSON.shared != nil }

    // MARK: Connecting

    /// At launch: reconnects if the user connected before.
    func startIfConnected() {
        guard UserDefaults.standard.bool(forKey: Self.connectedKey), client == nil else { return }
        start()
    }

    /// Signs in with the built-in credentials.
    func connect() {
        stepError = nil
        start()
    }

    /// Signs in with the user's own api_id and api_hash.
    func connect(apiId: String, apiHash: String) {
        do {
            try Self.setCredential(TelegramKeychain.apiId, apiId)
            try Self.setCredential(TelegramKeychain.apiHash, apiHash)
        } catch {
            login = .failed("Could not keep the credentials in the keychain: \(error.localizedDescription)")
            return
        }
        needsOwnCredentials = false
        start()
    }

    private func start() {
        guard client == nil else { return }
        guard let c = TDClient() else {
            login = .failed("The Telegram library is missing from this build.")
            return
        }
        login = .starting
        client = c
        c.onUpdate = { [weak self] in self?.update($0) }
    }

    /// Signs out of Telegram and forgets its local data (the imported packs stay in Signal).
    func disconnect() {
        UserDefaults.standard.set(false, forKey: Self.connectedKey)
        guard let client else { login = .off; return }
        client.send(["@type": "logOut"])
        login = .off
    }

    func usePhoneNumber() { login = .phone }

    func usePhoneNumber(_ number: String) {
        Task { await run(["@type": "setAuthenticationPhoneNumber", "phone_number": number]) }
    }

    func useQRCode() {
        Task { await run(["@type": "requestQrCodeAuthentication", "other_user_ids": [Int]()]) }
    }

    func submitCode(_ code: String) {
        Task { await run(["@type": "checkAuthenticationCode", "code": code]) }
    }

    func submitPassword(_ password: String) {
        Task { await run(["@type": "checkAuthenticationPassword", "password": password]) }
    }

    private func run(_ request: [String: Any]) async {
        guard let client else { return }
        do { try await client.call(request) } catch {
            let m = error.localizedDescription
            if m.contains("API_ID") || m.contains("API_HASH") {
                // Refused credentials (the built-in ones can be rate limited): the user's own are asked for.
                try? Self.setCredential(TelegramKeychain.apiId, "")
                try? Self.setCredential(TelegramKeychain.apiHash, "")
                UserDefaults.standard.set(false, forKey: Self.connectedKey)
                client.send(["@type": "close"])
                needsOwnCredentials = true
                login = .failed("Telegram did not accept the app credentials (\(m)). Enter your own from my.telegram.org.")
                return
            }
            let known = ["PHONE_CODE_INVALID": "Wrong code.", "PHONE_CODE_EXPIRED": "The code expired; ask for a new one.",
                         "PASSWORD_HASH_INVALID": "Wrong password.", "PHONE_NUMBER_INVALID": "Not a valid phone number.",
                         "PHONE_NUMBER_BANNED": "Telegram does not allow this phone number."]
            let text = known.first { m.contains($0.key) }?.value ?? m
            // The step stays: the user can correct what they typed.
            switch login {
            case .code, .password, .phone: showStepError(text)
            default: login = .failed(text)
            }
        }
    }

    /// An error shown under the current sign-in step.
    private(set) var stepError: String?
    private func showStepError(_ text: String) {
        stepError = text
        Task {
            try? await Task.sleep(for: .seconds(6))
            if stepError == text { stepError = nil }
        }
    }

    private func update(_ o: [String: Any]) {
        switch o["@type"] as? String {
        case "updateAuthorizationState":
            authorization(o["authorization_state"] as? [String: Any] ?? [:])
        case "error":
            // An answer to a request sent without waiting for it (the parameters): sign-in cannot go on.
            if login == .starting { login = .failed(o["message"] as? String ?? "Telegram refused to start.") }
        case "updateInstalledStickerSets":
            guard autoImport, isReady else { return }
            for id in (o["sticker_set_ids"] as? [Any] ?? []).map(TelegramStickerSet.idString) where !id.isEmpty {
                enqueue(id)
            }
        default:
            break
        }
    }

    private func authorization(_ s: [String: Any]) {
        guard let client else { return }
        switch s["@type"] as? String {
        case "authorizationStateWaitTdlibParameters":
            let dir = AppPaths.dataDir.appendingPathComponent("telegram", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var key = Self.credential(TelegramKeychain.databaseKey)
            if key.isEmpty {
                var bytes = [UInt8](repeating: 0, count: 32)
                _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
                key = Data(bytes).base64EncodedString()
                try? Self.setCredential(TelegramKeychain.databaseKey, key)
            }
            client.send(["@type": "setTdlibParameters",
                         "database_directory": dir.path, "files_directory": dir.appendingPathComponent("files").path,
                         "database_encryption_key": key,
                         "use_file_database": true, "use_chat_info_database": false, "use_message_database": false,
                         "use_secret_chats": false,
                         "api_id": Int(Self.credential(TelegramKeychain.apiId)) ?? 0,
                         "api_hash": Self.credential(TelegramKeychain.apiHash),
                         "system_language_code": Locale.current.language.languageCode?.identifier ?? "en",
                         "device_model": "Mac", "system_version": ProcessInfo.processInfo.operatingSystemVersionString,
                         "application_version": "Corvus " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")])
        case "authorizationStateWaitPhoneNumber":
            stepError = nil
            if login != .phone { useQRCode() }
        case "authorizationStateWaitOtherDeviceConfirmation":
            login = .qr(s["link"] as? String ?? "")
        case "authorizationStateWaitCode":
            stepError = nil
            login = .code
        case "authorizationStateWaitPassword":
            stepError = nil
            login = .password(hint: s["password_hint"] as? String ?? "")
        case "authorizationStateWaitEmailAddress", "authorizationStateWaitEmailCode", "authorizationStateWaitRegistration":
            login = .failed("Sign in to this Telegram account in a Telegram app first.")
        case "authorizationStateReady":
            UserDefaults.standard.set(true, forKey: Self.connectedKey)
            Task {
                let me = try? await client.call(["@type": "getMe"])
                let name = [me?["first_name"] as? String, me?["last_name"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
                login = .ready(name: name.joined(separator: " "))
                if autoImport { importInstalled() }
            }
        case "authorizationStateLoggingOut":
            login = .off
        case "authorizationStateClosed":
            client.forget()
            self.client = nil
            queue.removeAll()
            if !UserDefaults.standard.bool(forKey: Self.connectedKey) {
                // Signed out: TDLib's data is of no use any more.
                try? FileManager.default.removeItem(at: AppPaths.dataDir.appendingPathComponent("telegram", isDirectory: true))
                if case .failed = login {} else { login = .off }
            }
        default:
            break
        }
    }

    // MARK: Importing

    /// Every installed set (stickers, masks and custom emoji) not imported yet.
    func importInstalled() {
        guard let client, isReady else { return }
        Task {
            for type in ["stickerTypeRegular", "stickerTypeMask", "stickerTypeCustomEmoji"] {
                guard let r = try? await client.call(["@type": "getInstalledStickerSets", "sticker_type": ["@type": type]]) else { continue }
                for s in r["sets"] as? [[String: Any]] ?? [] {
                    let id = TelegramStickerSet.idString(s["id"])
                    if !id.isEmpty { enqueue(id) }
                }
            }
        }
    }

    /// A t.me/addstickers link's set, installed or not.
    func importLink(_ name: String) { enqueue("name:" + name, force: true) }

    private func enqueue(_ id: String, force: Bool = false) {
        if !force, imported[id]?.complete == true { return }
        guard !queue.contains(id) else { return }
        queue.append(id)
        if !working {
            working = true // before the task starts: further sets go to this one loop
            Task { await work() }
        }
    }

    /// Up to three sets at a time (a set spends most of its time waiting for downloads and uploads); none
    /// while Signal's limit on new packs holds.
    private func work() async {
        defer {
            working = false
            progress.removeAll()
            if let until = pausedUntil, !queue.isEmpty {
                waitForSignal(until)
            } else {
                status = ""
                // A set queued while the last ones finished.
                if !queue.isEmpty {
                    working = true
                    Task { await work() }
                }
            }
        }
        if let until = pausedUntil { waitForSignal(until); return }
        await withTaskGroup(of: Void.self) { group in
            var running = 0
            @MainActor func startNext() -> Bool {
                guard !queue.isEmpty, pausedUntil == nil else { return false }
                let id = queue.removeFirst()
                group.addTask { @MainActor in await self.importOne(id) }
                return true
            }
            while running < 3, startNext() { running += 1 }
            while running > 0 {
                await group.next()
                running -= 1
                while running < 3, startNext() { running += 1 } // the queue may have grown meanwhile
            }
        }
    }

    /// Resumes the queue when Signal allows the next pack.
    private func waitForSignal(_ until: Date) {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = Calendar.current.isDateInToday(until) ? .none : .short
        status = "Signal allows the next sticker pack at \(f.string(from: until)); \(queue.count) pack\(queue.count == 1 ? "" : "s") waiting"
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, until.timeIntervalSinceNow) + 5))
            guard !Task.isCancelled, let self, !self.working, !self.queue.isEmpty else { return }
            self.working = true
            await self.work()
        }
    }

    private func importOne(_ id: String) async {
        guard let client, let model else { return }
        let request: [String: Any] = id.hasPrefix("name:")
            ? ["@type": "searchStickerSet", "name": String(id.dropFirst(5))]
            : ["@type": "getStickerSet", "set_id": id]
        guard let o = try? await client.call(request), let set = TelegramStickerSet.parse(o) else {
            if id.hasPrefix("name:") { model.showFlash("Telegram has no sticker set “\(id.dropFirst(5))”.", seconds: 6) }
            return
        }
        if imported[set.id]?.complete == true {
            if id.hasPrefix("name:") { model.showFlash("“\(set.title)” is already imported.", seconds: 5) }
            return
        }
        if pausedUntil != nil {
            queue.insert(id, at: 0) // another set ran into Signal's limit meanwhile
            progress[set.id] = nil
            return
        }
        if let e = await importSet(set, client: client, model: model) {
            if let wait = SignalRateLimit.retryAfter(e) {
                // Signal's limit: this set and the rest wait; nothing is lost.
                Self.log.info("Signal limits new sticker packs: waiting \(Int(wait), privacy: .public) s")
                if pausedUntil == nil { pausedUntil = Date().addingTimeInterval(wait) }
                queue.insert(id, at: 0)
            } else {
                Self.log.error("import of set \(set.id, privacy: .public) failed: \(e, privacy: .public)")
                model.showFlash("Could not import “\(set.title)” from Telegram: \(e)", seconds: 10)
            }
        } else {
            Self.log.info("imported set \(set.id, privacy: .public) (\(set.stickers.count) stickers)")
            model.showFlash("Imported “\(set.title)” from Telegram.", seconds: 5)
        }
        progress[set.id] = nil
        refreshStatus()
    }

    /// Sets being imported: title, stickers converted, stickers in all.
    @ObservationIgnored private var progress: [String: (title: String, done: Int, total: Int)] = [:]

    private func refreshStatus() {
        guard !progress.isEmpty else { status = ""; return }
        if progress.count == 1, let p = progress.values.first {
            status = p.done < p.total ? "Importing “\(p.title)”: \(p.done) of \(p.total)" : "Uploading “\(p.title)” to Signal …"
        } else {
            let done = progress.values.reduce(0) { $0 + $1.done }, total = progress.values.reduce(0) { $0 + $1.total }
            status = "Importing \(progress.count) packs: \(done) of \(total) stickers"
        }
    }

    /// Conversions use every core and no more (each keeps one busy), whichever sets they belong to.
    private static let converters: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount)
        q.qualityOfService = .utility
        return q
    }()

    private static func convert(_ s: TelegramStickerSet.Sticker, data: Data?, thumbnail: Data?) async -> StickerImageConverter.Output? {
        await withCheckedContinuation { c in
            converters.addOperation { c.resume(returning: TelegramStickerConverter.convert(s, data: data, thumbnail: thumbnail)) }
        }
    }

    /// Converts and uploads `set` (in parts of at most 200 stickers); returns an error text or nil.
    private func importSet(_ set: TelegramStickerSet, client: TDClient, model: AppModel) async -> String? {
        let title = set.title.isEmpty ? set.name : set.title
        progress[set.id] = (title, 0, set.stickers.count)
        refreshStatus()
        // Every file is asked for at once: Telegram sends them in parallel while the first ones convert.
        for s in set.stickers {
            client.send(["@type": "downloadFile", "file_id": s.fileId, "priority": 16, "offset": 0, "limit": 0, "synchronous": false])
        }
        let download: @MainActor (Int) async -> Data? = { fileId in
            guard let f = try? await client.call(["@type": "downloadFile", "file_id": fileId, "priority": 16,
                                                  "offset": 0, "limit": 0, "synchronous": true]),
                  let path = (f["local"] as? [String: Any])?["path"] as? String, !path.isEmpty else { return nil }
            return try? Data(contentsOf: URL(fileURLWithPath: path))
        }
        var converted: [Int: (StickerImageConverter.Output, String)] = [:]
        await withTaskGroup(of: (Int, StickerImageConverter.Output?).self) { group in
            var next = 0
            func start() {
                guard next < set.stickers.count else { return }
                let i = next, s = set.stickers[i]
                next += 1
                group.addTask { @MainActor in
                    let main = await download(s.fileId)
                    if let out = await Self.convert(s, data: main, thumbnail: nil) { return (i, out) }
                    // The still thumbnail only when the sticker itself could not be converted.
                    guard s.thumbnailIsStill, let id = s.thumbnailFileId, let thumb = await download(id) else { return (i, nil) }
                    return (i, await Self.convert(s, data: nil, thumbnail: thumb))
                }
            }
            for _ in 0..<12 { start() }
            for await (i, out) in group {
                if let out { converted[i] = (out, set.stickers[i].emoji) }
                progress[set.id]?.done += 1
                refreshStatus()
                start()
            }
        }
        let order = converted.keys.sorted()
        guard !order.isEmpty else { return "none of its stickers could be converted" }
        let parts = StickerPackSplit.parts(count: order.count)
        var record = imported[set.id] ?? Record(title: title)
        record.parts = parts.count
        for (p, range) in parts.enumerated() where p >= record.packs.count {
            if let until = pausedUntil { return "Rate limit: retry after PT\(Int(until.timeIntervalSinceNow))S" }
            var images: [String: Data] = [:]
            var drafts: [StickerDraft] = []
            for i in order[range] {
                let (out, emoji) = converted[i]!
                let file = "\(drafts.count).png"
                images[file] = out.data
                let e = emoji.trimmingCharacters(in: .whitespaces)
                drafts.append(StickerDraft(file: file, emoji: e.isEmpty ? "🙂" : String(e.prefix(1)), animated: out.animated))
            }
            let manifest = StickerManifest(title: StickerPackSplit.title(title, part: p, of: parts.count), author: "Telegram",
                                           stickers: drafts)
            switch await model.uploadStickerPack(manifest, images: images) {
            case .failure(let e): return e.text
            case .success(let link):
                if let e = await model.addStickerPack(link, quiet: true) { return e }
                record.packs.append(link.uri)
                imported[set.id] = record
                saveRecords()
            }
        }
        return nil
    }

    // MARK: Records

    private static var recordsURL: URL { AppPaths.dataDir.appendingPathComponent("telegram-stickers.json") }

    private static func loadRecords() -> [String: Record] {
        guard let d = try? Data(contentsOf: recordsURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Record].self, from: d)) ?? [:]
    }

    private func saveRecords() {
        if let d = try? JSONEncoder().encode(imported) { try? d.write(to: Self.recordsURL, options: .atomic) }
    }
}

private extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async -> T) async -> T? {
        guard let v = self else { return nil }
        return await f(v)
    }
}

