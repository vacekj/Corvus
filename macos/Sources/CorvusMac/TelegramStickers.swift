import AppKit
import CorvusCore
import Foundation
import os

/// Telegram sticker packs in Signal: Corvus signs in to the user's Telegram account as a Telegram client
/// (TDLib; a QR code scanned with the phone, once) and shows every installed sticker set in the sticker
/// picker, kept up to date while it runs. A t.me/addstickers link adds any set.
///
/// Signal lets an account create only a few sticker packs, then one every 72 minutes, so a set becomes a
/// Signal pack only when a sticker of it is first sent: then the set (its part of at most 200 stickers) is
/// uploaded and installed, and the sticker goes out as a Signal sticker. While Signal's limit holds, the
/// sticker goes out as a picture, and the part is uploaded once Signal allows it.
///
/// Every sticker format converts (kept on disk once converted): WebP stills directly, Lottie animations
/// (.tgs) with rlottie, WebM videos with ffmpeg (Homebrew) — each as an animated PNG within Signal's 300 KB,
/// or a still frame when that cannot be made small enough.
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
    /// Telegram set id → the Signal packs made of it.
    private(set) var imported: [String: Record] = [:]
    /// The sets shown in the sticker picker: the installed ones in Telegram's order, then those added by link.
    private(set) var sets: [TelegramStickerSet] = []

    struct Record: Codable, Equatable {
        var title: String
        /// Part number → signal.art link, and the set's sticker indices in that pack (its stickers in order).
        var packs: [Int: String] = [:]
        var stickers: [Int: [Int]] = [:]
    }

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var client: TDClient?
    /// Parts waiting to become Signal packs ("<set id>#<part>"), in order, kept across launches.
    private static let waitingKey = "telegram.waitingParts"
    private(set) var queue: [String] = UserDefaults.standard.stringArray(forKey: TelegramStickerSync.waitingKey) ?? [] {
        didSet { UserDefaults.standard.set(queue, forKey: Self.waitingKey) }
    }
    @ObservationIgnored private var working = false
    /// Parts being uploaded now.
    private(set) var uploading: Set<String> = []
    /// Set id → why its last upload failed (other than Signal's limit).
    private(set) var failures: [String: String] = [:]

    private static let log = Logger(subsystem: "io.github.corvus.mac", category: "telegram")
    /// Signal limits how many sticker packs an account creates (a burst, then one every 72 minutes): until
    /// this time no pack is uploaded, and the queue waits (kept across launches).
    private static let pausedUntilKey = "telegram.uploadPausedUntil"
    private var pausedUntil: Date? {
        get { (UserDefaults.standard.object(forKey: Self.pausedUntilKey) as? Date).flatMap { $0 > Date() ? $0 : nil } }
        set { UserDefaults.standard.set(newValue, forKey: Self.pausedUntilKey); nextPackAt = newValue }
    }
    /// When Signal allows the next pack, while it holds them back.
    private(set) var nextPackAt: Date?
    @ObservationIgnored private var resumeTask: Task<Void, Never>?
    private static let connectedKey = "telegram.connected"
    static let showSetsKey = "telegram.showSets"
    private var showSets: Bool { UserDefaults.standard.object(forKey: Self.showSetsKey) as? Bool ?? true }

    init(model: AppModel) {
        self.model = model
        TelegramHelper.renderLottieInHelper()
        imported = Self.loadRecords()
        sets = Self.loadSets()
        nextPackAt = pausedUntil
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
    static var librariesAvailable: Bool { TelegramHelper.available }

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

    // MARK: Network

    /// TDLib holds a connection to Telegram and takes every update of the account (each new message in
    /// each chat) for as long as it thinks there is a network. Corvus needs Telegram only to read sticker
    /// sets: after `idleSeconds` without a request TDLib is told the network is gone, which closes its
    /// connections, and the next request brings it back.
    private static let idleSeconds = 45.0
    @ObservationIgnored private var networkOn = true
    @ObservationIgnored private var idleTask: Task<Void, Never>?

    /// The client for a request, with its network on.
    private func active() -> TDClient? {
        guard let client else { return nil }
        if !networkOn {
            networkOn = true
            client.send(["@type": "setNetworkType", "type": ["@type": "networkTypeOther"]])
        }
        restAfterIdle()
        return client
    }

    private func restAfterIdle() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleSeconds))
            guard !Task.isCancelled, let self, let client = self.client else { return }
            // Not during sign-in, a download or an import: those end with a request of their own or call again.
            guard self.isReady, self.inFlight.isEmpty, !self.refreshing, !self.working else { self.restAfterIdle(); return }
            self.networkOn = false
            client.send(["@type": "setNetworkType", "type": ["@type": "networkTypeNone"]])
        }
    }

    private func start() {
        guard client == nil else { return }
        networkOn = true
        guard let c = TDClient() else {
            login = .failed("The Telegram library is missing from this build.")
            return
        }
        login = .starting
        client = c
        c.onUpdate = { [weak self] in self?.update($0) }
        c.onExit = { [weak self] in self?.helperEnded() }
    }

    @ObservationIgnored private var restarts: [Date] = []

    /// TDLib's process ended by itself (a fault in TDLib): Corvus goes on, and Telegram starts again, a few
    /// times an hour at most.
    private func helperEnded() {
        Self.log.error("the Telegram process ended unexpectedly")
        client = nil
        restarts = restarts.filter { $0.timeIntervalSinceNow > -3600 } + [Date()]
        guard UserDefaults.standard.bool(forKey: Self.connectedKey), restarts.count <= 5 else {
            login = .failed("Telegram stopped working. Connect again to retry.")
            return
        }
        login = .starting
        Task {
            try? await Task.sleep(for: .seconds(Double(restarts.count) * 3))
            if client == nil { start() }
        }
    }

    /// Signs out of Telegram and forgets its local data (the imported packs stay in Signal).
    func disconnect() {
        UserDefaults.standard.set(false, forKey: Self.connectedKey)
        guard let client = active() else { login = .off; return }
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
            if isReady { refreshSets() }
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
                restAfterIdle()
                refreshSets()
                if !queue.isEmpty, !working { working = true; await work() }
            }
        case "authorizationStateLoggingOut":
            login = .off
        case "authorizationStateClosed":
            client.forget()
            self.client = nil
            idleTask?.cancel()
            if !UserDefaults.standard.bool(forKey: Self.connectedKey) {
                // Signed out: TDLib's data is of no use any more.
                try? FileManager.default.removeItem(at: AppPaths.dataDir.appendingPathComponent("telegram", isDirectory: true))
                if case .failed = login {} else { login = .off }
            }
        default:
            break
        }
    }

    // MARK: Sets

    /// Telegram set ids added by link (shown after the installed ones).
    private static let linkedKey = "telegram.linkedSets"
    /// The sets are being read from Telegram.
    private(set) var refreshing = false

    /// The installed sets (stickers, masks, custom emoji) and the linked ones, read again from Telegram.
    func refreshSets() {
        guard isReady, showSets, !refreshing, let client = active() else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            var ids: [String] = []
            var sizes: [String: Int] = [:]
            for type in ["stickerTypeRegular", "stickerTypeMask", "stickerTypeCustomEmoji"] {
                guard let r = try? await client.call(["@type": "getInstalledStickerSets", "sticker_type": ["@type": type]]) else { continue }
                for info in r["sets"] as? [[String: Any]] ?? [] {
                    let id = TelegramStickerSet.idString(info["id"])
                    guard !id.isEmpty else { continue }
                    ids.append(id)
                    if let n = info["size"] as? Int { sizes[id] = n }
                }
            }
            for id in UserDefaults.standard.stringArray(forKey: Self.linkedKey) ?? [] where !ids.contains(id) { ids.append(id) }
            let known = Dictionary(sets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var out: [TelegramStickerSet] = []
            for id in ids {
                // A set whose author added or removed stickers is read again (its pictures with it).
                if let s = known[id], sizes[id] == nil || sizes[id] == s.stickers.count { out.append(s); continue }
                if known[id] != nil { forgetPictures(id) }
                if let o = try? await client.call(["@type": "getStickerSet", "set_id": id]), let s = TelegramStickerSet.parse(o) { out.append(s) }
            }
            sets = out
            Self.saveSets(out)
        }
    }

    /// A t.me/addstickers link's set: shown with the others (not installed in Telegram).
    func addLink(_ name: String) {
        guard isReady, let client = active() else { return }
        Task {
            guard let o = try? await client.call(["@type": "searchStickerSet", "name": name]), let set = TelegramStickerSet.parse(o) else {
                model?.showFlash("Telegram has no sticker set “\(name)”.", seconds: 6)
                return
            }
            add(set)
            model?.showFlash("“\(set.title)” is in the sticker picker.", seconds: 5)
        }
    }

    /// A set from Telegram shown with the others (not installed in Telegram).
    func add(_ set: TelegramStickerSet) {
        var linked = UserDefaults.standard.stringArray(forKey: Self.linkedKey) ?? []
        if !linked.contains(set.id) { linked.append(set.id) }
        UserDefaults.standard.set(linked, forKey: Self.linkedKey)
        if !sets.contains(where: { $0.id == set.id }) {
            sets.append(set)
            Self.saveSets(sets)
        }
    }

    /// Sets added here or by link, rather than installed in Telegram.
    func isAdded(_ id: String) -> Bool { (UserDefaults.standard.stringArray(forKey: Self.linkedKey) ?? []).contains(id) }

    /// Removes a set added here or by link (its Signal packs stay).
    func remove(_ set: TelegramStickerSet) {
        var linked = UserDefaults.standard.stringArray(forKey: Self.linkedKey) ?? []
        linked.removeAll { $0 == set.id }
        UserDefaults.standard.set(linked, forKey: Self.linkedKey)
        queue.removeAll { Self.setId(of: $0) == set.id }
        sets.removeAll { $0.id == set.id }
        Self.saveSets(sets)
    }

    // MARK: More sets

    /// A set on Telegram that is not among `sets` (archived, trending or found by a search).
    struct Found: Identifiable, Equatable, Hashable {
        var id: String
        var name: String
        var title: String
        var count: Int
        var archived: Bool
    }

    @ObservationIgnored private var fullSets: [String: TelegramStickerSet] = [:]

    /// Sets on Telegram that are not shown yet: archived and trending ones for an empty query, else those
    /// whose name or title matches it (a t.me/addstickers link finds its set).
    func findSets(_ query: String) async -> [Found] {
        guard isReady, let client = active() else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [Found] = []
        func take(_ r: [String: Any]?) {
            for info in r?["sets"] as? [[String: Any]] ?? [] {
                let id = TelegramStickerSet.idString(info["id"])
                guard !id.isEmpty, !out.contains(where: { $0.id == id }) else { continue }
                out.append(Found(id: id, name: info["name"] as? String ?? "", title: info["title"] as? String ?? "",
                                 count: info["size"] as? Int ?? 0, archived: info["is_archived"] as? Bool ?? false))
            }
        }
        let regular: [String: Any] = ["@type": "stickerTypeRegular"]
        if q.isEmpty {
            take(try? await client.call(["@type": "getArchivedStickerSets", "sticker_type": regular,
                                         "offset_sticker_set_id": "0", "limit": 100]))
            take(try? await client.call(["@type": "getTrendingStickerSets", "sticker_type": regular, "offset": 0, "limit": 50]))
        } else {
            let name = TelegramStickerLink.name(q) ?? (q.contains(" ") ? nil : q)
            if let name, let o = try? await client.call(["@type": "searchStickerSet", "name": name]),
               let set = TelegramStickerSet.parse(o) {
                fullSets[set.id] = set
                out.append(Found(id: set.id, name: set.name, title: set.title, count: set.stickers.count, archived: false))
            }
            take(try? await client.call(["@type": "searchStickerSets", "sticker_type": regular, "query": q]))
        }
        let shown = Set(sets.map(\.id))
        return out.filter { !shown.contains($0.id) }
    }

    /// A found set with its stickers.
    func fullSet(_ id: String) async -> TelegramStickerSet? {
        if let s = sets.first(where: { $0.id == id }) ?? fullSets[id] { return s }
        guard isReady, let client = active(),
              let o = try? await client.call(["@type": "getStickerSet", "set_id": id]), let s = TelegramStickerSet.parse(o) else { return nil }
        fullSets[id] = s
        return s
    }

    // MARK: Sync status

    enum SyncState: Equatable {
        case notSynced
        case partly(done: Int, of: Int)
        case waiting
        case uploading
        case failed(String)
        case inSignal
    }

    private static func setId(of part: String) -> String { String(part.split(separator: "#").first ?? "") }

    func syncState(_ set: TelegramStickerSet) -> SyncState {
        let total = StickerPackSplit.parts(count: set.stickers.count).count
        let done = imported[set.id]?.packs.count ?? 0
        if uploading.contains(where: { Self.setId(of: $0) == set.id }) { return .uploading }
        if queue.contains(where: { Self.setId(of: $0) == set.id }) { return .waiting }
        if total > 0, done >= total { return .inSignal }
        if let e = failures[set.id] { return .failed(e) }
        return done > 0 ? .partly(done: done, of: total) : .notSynced
    }

    /// Makes Signal packs of a set now (or as soon as Signal allows): ahead of the sets waiting from "Sync all".
    func sync(_ set: TelegramStickerSet) { enqueue(set, front: true) }

    /// Makes Signal packs of every shown set, one after another as Signal allows.
    func syncAll() {
        for set in sets where !set.stickers.isEmpty { enqueue(set, front: false, start: false) }
        startWork()
    }

    /// Stops waiting to make packs of a set (a pack being uploaded finishes).
    func cancelSync(_ set: TelegramStickerSet) { queue.removeAll { Self.setId(of: $0) == set.id } }
    func cancelAll() { queue.removeAll() }

    private func enqueue(_ set: TelegramStickerSet, front: Bool, start: Bool = true) {
        failures[set.id] = nil
        let parts = StickerPackSplit.parts(count: set.stickers.count).indices
            .filter { imported[set.id]?.packs[$0] == nil }.map { "\(set.id)#\($0)" }
        queue.removeAll { parts.contains($0) }
        if front { queue.insert(contentsOf: parts, at: 0) } else { queue.append(contentsOf: parts) }
        if start { startWork() }
    }

    private func startWork() {
        if let until = pausedUntil { waitForSignal(until) }
        else if !working, isReady, !queue.isEmpty { working = true; Task { await work() } }
    }

    /// Signal packs made of Telegram sets: the picker shows those as the Telegram sets they came from.
    var signalPackIds: Set<String> {
        Set(imported.values.flatMap { $0.packs.values }.compactMap { StickerPackLink.find(in: $0)?.packId })
    }

    // MARK: Pictures

    @ObservationIgnored private var inFlight: [String: Task<Data?, Never>] = [:]
    @ObservationIgnored private let memory: NSCache<NSString, NSData> = { let c = NSCache<NSString, NSData>(); c.totalCostLimit = 64 << 20; return c }()

    private static var cacheDir: URL { AppPaths.dataDir.appendingPathComponent("telegram-stickers", isDirectory: true) }
    private static func cacheFile(_ setId: String, _ index: Int) -> URL {
        cacheDir.appendingPathComponent(setId, isDirectory: true).appendingPathComponent("\(index).png")
    }

    /// Sticker `index` of a set in Signal's format: from memory, from disk, or downloaded and converted now.
    func picture(_ set: TelegramStickerSet, _ index: Int) async -> Data? {
        let key = "\(set.id):\(index)"
        if let d = memory.object(forKey: key as NSString) { return d as Data }
        if let t = inFlight[key] { return await t.value }
        let file = Self.cacheFile(set.id, index)
        let task = Task<Data?, Never> { @MainActor [weak self] in
            if let d = await Task.detached(priority: .userInitiated, operation: { try? Data(contentsOf: file) }).value { return d }
            guard let self, index < set.stickers.count, let client = self.active() else { return nil }
            let s = set.stickers[index]
            let main = await self.download(s.fileId, client: client)
            var out = await Self.convert(s, data: main, thumbnail: nil)
            if out == nil, s.thumbnailIsStill, let id = s.thumbnailFileId, let thumb = await self.download(id, client: client) {
                out = await Self.convert(s, data: nil, thumbnail: thumb)
            }
            guard let data = out?.data else { return nil }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
            return data
        }
        inFlight[key] = task
        let data = await task.value
        inFlight[key] = nil
        if let data { memory.setObject(data as NSData, forKey: key as NSString, cost: data.count) }
        return data
    }

    /// A set's pictures on disk and in memory (the set changed).
    private func forgetPictures(_ setId: String) {
        try? FileManager.default.removeItem(at: Self.cacheDir.appendingPathComponent(setId, isDirectory: true))
        memory.removeAllObjects()
    }

    private func download(_ fileId: Int, client: TDClient) async -> Data? {
        guard let f = try? await client.call(["@type": "downloadFile", "file_id": fileId, "priority": 16,
                                              "offset": 0, "limit": 0, "synchronous": true]),
              let path = (f["local"] as? [String: Any])?["path"] as? String, !path.isEmpty else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// Conversions use every core and no more (each keeps one busy).
    private static let converters: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount)
        q.qualityOfService = .userInitiated
        return q
    }()

    private static func convert(_ s: TelegramStickerSet.Sticker, data: Data?, thumbnail: Data?) async -> StickerImageConverter.Output? {
        await withCheckedContinuation { c in
            converters.addOperation { c.resume(returning: TelegramStickerConverter.convert(s, data: data, thumbnail: thumbnail)) }
        }
    }

    // MARK: Sending

    /// Sends sticker `index` of a Telegram set to `chat`: as a Signal sticker when its pack exists or can be
    /// made now, else as a picture (and its pack is made once Signal allows it).
    func send(_ set: TelegramStickerSet, _ index: Int, to chat: String) {
        guard let model else { return }
        let parts = StickerPackSplit.parts(count: set.stickers.count)
        guard let part = parts.firstIndex(where: { $0.contains(index) }) else { return }
        /// The sticker shows at once in the chat: its picture is already here.
        func sendSticker(_ sticker: Attachment) async {
            let key = AppModel.stickerKey(sticker.stickerPackId, sticker.stickerId)
            if model.stickerImages[key] == nil, let d = await picture(set, index) { model.stickerImages[key] = d }
            model.sendMessage(sticker: sticker, chat: chat)
        }
        Task {
            if let sticker = signalSticker(set.id, part: part, index: index) {
                await sendSticker(sticker)
                return
            }
            if pausedUntil == nil {
                status = "Making “\(set.title)” a Signal sticker pack …"
                let e = await uploadOnce(set, part: part, range: parts[part])
                status = ""
                if e == nil, let sticker = signalSticker(set.id, part: part, index: index) {
                    await sendSticker(sticker)
                    return
                }
                if let e, SignalRateLimit.retryAfter(e) == nil {
                    Self.log.error("pack of set \(set.id, privacy: .public) failed: \(e, privacy: .public)")
                }
            }
            // Signal's limit (or a failed upload): the sticker as a picture now, the pack later.
            waitFor(set.id, part: part)
            guard let data = await picture(set, index) else {
                model.showFlash("Could not convert this sticker.", seconds: 5)
                return
            }
            let file = AppPaths.tempDir.appendingPathComponent("sticker-\(UUID().uuidString.prefix(8)).png")
            do { try data.write(to: file) } catch { return }
            _ = await model.sendMessage(files: [file.path], chat: chat)?.value
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// The Signal sticker of a Telegram sticker whose pack exists.
    private func signalSticker(_ setId: String, part: Int, index: Int) -> Attachment? {
        guard let r = imported[setId], let uri = r.packs[part], let link = StickerPackLink.find(in: uri),
              let position = r.stickers[part]?.firstIndex(of: index) else { return nil }
        return Attachment.sticker(packId: link.packId, stickerId: position)
    }

    /// Parts being uploaded: a second sticker of the same new set waits for the first upload (each new pack
    /// spends one of Signal's few pack creations).
    @ObservationIgnored private var uploads: [String: Task<String?, Never>] = [:]

    private func uploadOnce(_ set: TelegramStickerSet, part: Int, range: Range<Int>) async -> String? {
        let key = "\(set.id)#\(part)"
        if let t = uploads[key] { return await t.value }
        if imported[set.id]?.packs[part] != nil { return nil }
        let t = Task { @MainActor in await self.upload(set, part: part, range: range) }
        uploads[key] = t
        uploading.insert(key)
        let e = await t.value
        uploads[key] = nil
        uploading.remove(key)
        if let e, SignalRateLimit.retryAfter(e) == nil { failures[set.id] = e } else if e == nil { failures[set.id] = nil }
        return e
    }

    /// Converts and uploads one part of a set as a Signal pack, and installs it; an error text or nil.
    private func upload(_ set: TelegramStickerSet, part: Int, range: Range<Int>) async -> String? {
        guard let model else { return "Corvus is not ready." }
        if let until = pausedUntil { return "Rate limit: retry after PT\(Int(until.timeIntervalSinceNow))S" }
        var converted: [Int: Data] = [:]
        await withTaskGroup(of: (Int, Data?).self) { group in
            for i in range { group.addTask { @MainActor in (i, await self.picture(set, i)) } }
            for await (i, d) in group { if let d { converted[i] = d } }
        }
        let order = range.filter { converted[$0] != nil }
        guard !order.isEmpty else { return "none of its stickers could be converted" }
        var images: [String: Data] = [:]
        var drafts: [StickerDraft] = []
        for i in order {
            let file = "\(drafts.count).png"
            images[file] = converted[i]!
            let e = set.stickers[i].emoji.trimmingCharacters(in: .whitespaces)
            drafts.append(StickerDraft(file: file, emoji: e.isEmpty ? "🙂" : String(e.prefix(1))))
        }
        let parts = StickerPackSplit.parts(count: set.stickers.count).count
        let manifest = StickerManifest(title: StickerPackSplit.title(set.title.isEmpty ? set.name : set.title, part: part, of: parts),
                                       author: "Telegram", stickers: drafts)
        switch await model.uploadStickerPack(manifest, images: images) {
        case .failure(let e):
            if let wait = SignalRateLimit.retryAfter(e.text) {
                Self.log.info("Signal limits new sticker packs: waiting \(Int(wait), privacy: .public) s")
                pausedUntil = Date().addingTimeInterval(wait)
            }
            return e.text
        case .success(let link):
            if let e = await model.addStickerPack(link, quiet: true) { return e }
            var record = imported[set.id] ?? Record(title: set.title)
            record.packs[part] = link.uri
            record.stickers[part] = order
            imported[set.id] = record
            saveRecords()
            queue.removeAll { $0 == "\(set.id)#\(part)" }
            Self.log.info("made a Signal pack of set \(set.id, privacy: .public) part \(part, privacy: .public)")
            return nil
        }
    }

    /// A part to upload once Signal allows it.
    private func waitFor(_ setId: String, part: Int) {
        let id = "\(setId)#\(part)"
        if !queue.contains(id) { queue.append(id) }
        startWork()
    }

    /// Uploads the waiting parts, one at a time, as Signal's limit allows.
    private func work() async {
        defer { working = false }
        while !queue.isEmpty, isReady {
            if let until = pausedUntil { waitForSignal(until); return }
            let id = queue[0]
            let bits = id.split(separator: "#")
            guard bits.count == 2, let part = Int(bits[1]), let set = sets.first(where: { $0.id == String(bits[0]) }) else {
                queue.removeAll { $0 == id }
                continue
            }
            let parts = StickerPackSplit.parts(count: set.stickers.count)
            guard part < parts.count, imported[set.id]?.packs[part] == nil else { queue.removeAll { $0 == id }; continue }
            status = "Making “\(set.title)” a Signal sticker pack …"
            let e = await uploadOnce(set, part: part, range: parts[part])
            status = ""
            if let e, SignalRateLimit.retryAfter(e) == nil {
                Self.log.error("pack of set \(set.id, privacy: .public) failed: \(e, privacy: .public)")
                queue.removeAll { $0 == id } // not retried forever; sending a sticker of it asks again
            }
        }
        if queue.isEmpty { status = "" }
    }

    /// Resumes the waiting parts when Signal allows the next pack.
    private func waitForSignal(_ until: Date) {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = Calendar.current.isDateInToday(until) ? .none : .short
        status = "Signal allows the next sticker pack at \(f.string(from: until)); \(queue.count) waiting"
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, until.timeIntervalSinceNow) + 5))
            guard !Task.isCancelled, let self, !self.working, !self.queue.isEmpty else { return }
            self.working = true
            await self.work()
        }
    }

    #if DEBUG
    /// UI checks: a set whose stickers are the given pictures (already converted), and Signal's limit.
    func debugAddSet(id: String, title: String, pictures: [Data]) {
        for (i, d) in pictures.enumerated() {
            let f = Self.cacheFile(id, i)
            try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: f)
        }
        let stickers = pictures.indices.map { TelegramStickerSet.Sticker(fileId: $0, emoji: ["❤️", "😺", "👍"][$0 % 3], format: .webp) }
        sets.append(TelegramStickerSet(id: id, name: id, title: title, stickers: stickers))
    }

    func debugPause(_ seconds: TimeInterval) { pausedUntil = seconds > 0 ? Date().addingTimeInterval(seconds) : nil }
    #endif

    // MARK: Sets on disk

    private static var setsURL: URL { AppPaths.dataDir.appendingPathComponent("telegram-sets.json") }

    private static func loadSets() -> [TelegramStickerSet] {
        guard let d = try? Data(contentsOf: setsURL) else { return [] }
        return (try? JSONDecoder().decode([TelegramStickerSet].self, from: d)) ?? []
    }

    private static func saveSets(_ s: [TelegramStickerSet]) {
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: setsURL, options: .atomic) }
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


