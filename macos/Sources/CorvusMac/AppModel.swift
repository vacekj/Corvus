import AppKit
import AVFoundation
import Observation
import CorvusCore
import SwiftUI

/// Unsent composer state of one conversation.
struct Draft: Equatable {
    var text = ""
    var reply = Quote()
    var files: [String] = []
    var gifAnalyticsUrl: URL?
    var isEmpty: Bool { text.isEmpty && !reply.valid && files.isEmpty }
    /// "Draft: …" in the chat list.
    var preview: String? { DraftPreview.text(text, attachments: files.count) }
}

/// Everything the main window shows, plus the logic of src/MainWindow.cpp that is not pure model
/// (that part lives in CorvusCore.ChatState).
@MainActor
@Observable
final class AppModel {
    // MARK: State shown by the views

    var chats = ChatState() {
        didSet {
            chatListCache.removeAll()
            if chats.account != accountKey { accountKey = chats.account }
        }
    }
    var current: String? {          // selected conversation
        didSet {
            SidebarSelection.shared.select(current)
            if current != oldValue { NotificationCenter.default.post(name: .currentChatChanged, object: nil) }
            if let current, current != oldValue { UserDefaults.standard.set(current, forKey: Self.lastChatKey) }
            // An open chat without messages is listed while it is open (see `isListed`).
            let empty = current.flatMap { chats.convs[$0] }.map { $0.msgs.isEmpty } == true ? current : nil
            if openEmptyChat != empty {
                openEmptyChat = empty
                chatListCache.removeAll()
            }
        }
    }
    /// The open chat, while it has no messages (apart from `current`: opening any other chat must not
    /// make the chat list update).
    private var openEmptyChat: String?
    static let lastChatKey = "lastOpenChat"
    /// Chats whose message list stays built while hidden, most recently opened first (see `ChatPane`).
    var warmChats: [String] = []
    // A kept list costs memory in proportion to its chat (some 10 MB for a long one), so those not opened
    // for a while are let go (`trimWarmChats`).
    static let warmLimit = 12
    static let warmIdleSeconds = 300.0
    @ObservationIgnored private var warmUsed: [String: Date] = [:]

    /// Lets go of the kept lists of chats that were not opened (or prepared) for `warmIdleSeconds`.
    private func trimWarmChats() {
        let now = Date()
        let keep = warmChats.filter { $0 == current || now.timeIntervalSince(warmUsed[$0] ?? .distantPast) < Self.warmIdleSeconds }
        if keep.count != warmChats.count { warmChats = keep }
        warmUsed = warmUsed.filter { warmChats.contains($0.key) }
    }

    /// The chat that was open when the app was last used opens again.
    private func reopenLastChat() {
        guard current == nil, let key = UserDefaults.standard.string(forKey: Self.lastChatKey),
              let c = chats.convs[key], !c.archived else { return }
        openConversation(key)
    }

    /// The chats at the top of the list are the likely ones to open: their lists are built while idle
    /// after launch (one per run loop pass), so opening them is only a show.
    private func prewarmTopChats() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            for item in chatListItems(archived: false).prefix(3).reversed() { prewarm(item.key) }
        }
    }

    /// Prepares a chat's message list ahead of a likely open (pointer resting on it in the chat list,
    /// chats at the top of the list after launch), so opening it only has to show it.
    func prewarm(_ key: String) {
        guard chats.convs[key] != nil, !warmChats.contains(key) else { return }
        warmUsed[key] = Date()
        warmChats.insert(key, at: min(1, warmChats.count))
        if warmChats.count > Self.warmLimit { warmChats.removeLast(warmChats.count - Self.warmLimit) }
    }
    var showArchived = false
    var connected = false
    var statusText = "Not connected"
    var flash: String?              // transient status bar message
    var sendErrors: [String: String] = [:] // failed message id → why, as the user reads it
    var captchaChallenge: String?   // Signal asked for proof (a captcha) before more sends: its token
    @ObservationIgnored var awaitingCaptcha: [String: String] = [:] // message id → chat, sent again once solved
    var version = ""                // of corvus-signal, e.g. "0.1.0"
    var historyProtectionMode = ""  // "keychain" | "passphrase"
    var historyReady = false
    /// The state before the launch snapshot was shown: the full history is loaded onto it.
    private var snapshotBase: ChatState?
    /// `chats` holds the whole history (not the launch snapshot, not the empty state before unlocking).
    private(set) var historyLoaded = false
    /// Keychain protection: the history is already being decrypted while the window opens.
    private var earlyOpen: Task<Result<[String: Conversation], HistoryStoreError>, Never>?
    @ObservationIgnored private var earlySecret: String?

    var appearance = Appearance.load() { didSet { chatListCache.removeAll() } }
    var notify = NotificationSettings.load()
    var privacy = PrivacySettings.load()

    // composer (for the current conversation; other conversations keep a Draft)
    var composerText = ""
    var replyQuote = Quote()
    var pendingFiles: [String] = []
    var pendingGifAnalyticsUrl: URL?
    var editKey = ""                // message being edited (conversation); empty = not editing
    var editTs: Int64 = 0
    private var editDraft = ""
    var composerFocusRequest = 0    // incremented to put the caret into the composer
    @ObservationIgnored private var namesAsked: Set<String> = []
    @ObservationIgnored private var namesWanted: Set<String> = []
    @ObservationIgnored private var namesRequest: Task<Void, Never>?
    var composerCursorToEnd = 0
    private var drafts: [String: Draft] = [:] {
        didSet { if oldValue.mapValues(\.preview) != drafts.mapValues(\.preview) { chatListCache.removeAll() } }
    }
    let linkDraft = LinkPreviewDraft()  // preview of the link in the composer text

    // search in the current conversation
    var searchVisible = false
    var searchText = "" { didSet { if searchText != oldValue { updateSearch(selectFirst: true, debounce: true) } } }
    var searchResults: [String] = []            // ids of the matching messages, oldest first
    var searchPosition = -1
    var searchBusy = false                      // a search is taking long enough to say so
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    var scrollRequest: (id: String, serial: Int)?
    private var scrollSerial = 0

    // avatars (cached in memory only)
    var avatars: [String: NSImage] = [:] { didSet { chatListCache.removeAll(); peopleVersion &+= 1 } }
    @ObservationIgnored private var avatarTried: Set<String> = []
    @ObservationIgnored private var avatarBusy: Set<String> = []
    @ObservationIgnored private var avatarInFlight = 0
    @ObservationIgnored private var avatarDigest: [String: Int] = [:]
    @ObservationIgnored private var avatarFetchedMs: [String: Int64] = [:]

    // attachments
    @ObservationIgnored private var thumbPending: Set<String> = []
    @ObservationIgnored private var gifPending: Set<String> = []
    var animatedGifs: [String: Data] = [:]      // attachment token -> GIF data
    var videoURLs: [String: URL] = [:]          // attachment token -> local file for playback
    @ObservationIgnored var videoFiles: [String: URL] = [:] // attachment token -> fetched video file (poster, playback)
    var videoLoading: Set<String> = []

    // audio playback (VoiceNotes.swift)
    let audio = AudioPlayback()
    // transcripts of audio (Transcription.swift)
    let transcriber = Transcriber()

    // sheets
    var linkSheetShown = false
    @ObservationIgnored private var linkContinuation: CheckedContinuation<Bool, Never>?

    // stickers
    var stickerPacks: [StickerPack] = []
    var stickerImages: [String: Data] = [:]     // "packId:stickerId" -> image data
    @ObservationIgnored var stickerPending: Set<String> = []
    var stickerPackAddRequest = 0               // incremented to open the sticker picker's "add pack" field
    @ObservationIgnored var stickerPackAddPending = false

    // stories (memory only)
    var stories: [Story] = []
    var storiesShown = false

    // sheets of the new features
    var safetyNumberKey: String?               // conversation whose safety number is shown
    var forwardMessageId: String?              // message to forward (in the current conversation)
    var messageInfoId: String?                 // message whose info sheet is shown (in the current conversation)
    var galleryShown = false
    /// Telegram sticker packs copied into Signal (Settings → Telegram).
    @ObservationIgnored lazy var telegram = TelegramStickerSync(model: self)
    /// The gallery stepped aside for the media viewer and comes back when the viewer closes.
    @ObservationIgnored var galleryAfterViewer = false
    var importProgress: ImportProgress?        // Signal Desktop import sheet
    var pollComposerShown = false

    // groups, blocking and message requests (Groups.swift, MessageRequests.swift)
    var roster = Roster() { didSet { chatListCache.removeAll(); peopleVersion &+= 1 } }
    /// Which AI agents may read which chats (AgentAccess.swift).
    var agentAccess = AgentAccessSettings.load() { didSet { if agentAccess != oldValue { agentAccessChanged(oldValue) } } }
    @ObservationIgnored var agentServer: AgentServer?
    @ObservationIgnored var agentPrompts = AgentPromptQueue()
    /// Changes with the contacts and avatars (part of the ⌘K switcher's cache key).
    @ObservationIgnored var peopleVersion = 0
    /// Chat list rows (per folder), rebuilt only after a change to what they show.
    @ObservationIgnored private var chatListCache: [Int: (day: Int, items: [ChatListItem])] = [:]
    var infoPanelShown = false                 // info panel (inspector) of the open chat
    var nicknameFocusPending = false           // the info panel focuses its nickname field
    var successorPick: SuccessorPick?          // "choose a new admin" sheet while leaving a group
    @ObservationIgnored var successorContinuation: CheckedContinuation<String?, Never>?
    var newGroupShown = false

    // composer extras
    var viewOnceNext = false                    // send the single attached photo/video as View Once
    @ObservationIgnored var voiceNoteNext = false
    var isRecording = false
    var recordingStarted: Date?
    @ObservationIgnored var recorder: AVAudioRecorder?

    // voice calls
    var call: CallSession?
    var callSubscribed = false
    var callSetupMissing: [String] = []     // what voice calls still need (checked when connecting)
    @ObservationIgnored let audioBridge = CallAudioBridge()
    @ObservationIgnored var ringTimer: Timer?

    // MARK: Services

    @ObservationIgnored let cli = SignalBackend()
    @ObservationIgnored let writer = HistoryWriter()   // every history write, off the main thread and in order
    var db: HistoryDB { writer.db }
    @ObservationIgnored private var saveScheduled = false
    @ObservationIgnored private var expiryTimer: Timer?
    @ObservationIgnored var autoReconnects = 0
    @ObservationIgnored var lastAutoReconnect: Date?
    @ObservationIgnored let notifier = Notifier()
    @ObservationIgnored let sound = SoundPlayer()
    @ObservationIgnored private let networkWatch = NetworkWatch()
    @ObservationIgnored private var connectGen = 0
    @ObservationIgnored private var lastSoundMs: Int64 = 0
    @ObservationIgnored var lastInputMs: Int64 = 0
    @ObservationIgnored private var timers: [Timer] = []
    @ObservationIgnored private var flashTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored var openMainWindow: (() -> Void)?

    /// The own number, kept apart from `chats`: views showing "mine" would otherwise update on every
    /// change to any chat.
    var account: String { accountKey }
    private(set) var accountKey = ""

    init() {
        cli.onEnvelope = { [weak self] env in
            guard let self else { return }
            // Kept while the history is still being unlocked, and while the backend catches up on what the
            // server kept for us (Catchup.swift): those are shown all at once, without alerts.
            if !self.historyReady || self.catchingUp {
                self.bufferEnvelope(env)
            } else if ScrollHold.shared.scrolling {
                ScrollHold.shared.hold(env) // applied when the scroll ends (ScrollHold.swift)
            } else {
                self.onEnvelope(env)
            }
        }
        ScrollHold.shared.apply = { [weak self] items in
            guard let self else { return }
            for env in items {
                if self.historyReady && !self.catchingUp { self.onEnvelope(env) } else { self.bufferEnvelope(env) }
            }
        }
        ScrollHold.shared.start()
        cli.onSyncState = { [weak self] syncing in self?.setCatchingUp(syncing) }
        cli.onCallEvent = { [weak self] ev in self?.onCallEvent(ev) }
        cli.onRosterChanged = { [weak self] in self?.rosterChanged() }
        cli.onStopped = { [weak self] reason in
            // A quick start that did not hold: check the backend and the account properly next time.
            if let t = self?.fastStartAt, Date().timeIntervalSince(t) < 30 { self?.fullCheckNext = true }
            if self?.earlyStarted == true { self?.earlyStarted = false; self?.fullCheckNext = true }
            self?.setCatchingUp(false)
            self?.setConnected(false, info: reason)
            self?.scheduleAutoReconnect()
        }
        cli.onLogLine = { [weak self] line in self?.showFlash(line, seconds: 5) }
        notifier.onActivate = { [weak self] key in self?.activateConversation(key) }
    }

    // MARK: - Start

    func start() {
        guard !started else { return }
        started = true
        Perf.mark("start")
        updateAgentServer()
        notifier.setUp()
        networkWatch.start { [weak self] in
            guard let self else { return }
            Task { _ = try? await self.cli.call("reconnect") } // signal-cli does not know it: no harm
        }
        timers.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trimWarmChats() }
        })
        // Contacts change their picture at any time and signal-cli does not announce it: look again regularly.
        timers.append(Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.avatarTried.removeAll()
                self?.fetchMissingAvatars()
            }
        })
        startCliEarly()
        migrateSignalCliFiles()
        if startKeychainUnlock() {
            // The history is usually read by now or within a moment (`beginEarlyUnlock`), and is then shown
            // directly. The snapshot is for a slow start (cold disk, the first run after an update): if the
            // history is not there shortly, the chat list of the last run goes on screen meanwhile.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) {
                guard !self.historyReady,
                      let snapshot = LaunchSnapshot.load(account: UserDefaults.standard.string(forKey: "account") ?? "") else { return }
                self.showLaunchSnapshot(snapshot)
                DispatchQueue.main.async { Perf.mark("launch snapshot rendered") }
            }
        }
        Task {
            guard await unlockHistory() else {
                cli.stop()
                NSApp.terminate(nil)
                return
            }
            historyReady = true
            Perf.mark("history ready")
            applyCachedRoster()
            refreshMuteExpiry()
            // A chat opened from the launch snapshot is marked read now; otherwise the last one opens.
            if let key = current { openConversation(key) } else { reopenLastChat() }
            prewarmTopChats()
            KeyboardNavigation.shared.prewarm(self)
            saveLaunchSnapshot()
            if !catchingUp { flushBacklog() }
            guard await ensureBackend() else { return }
            await connectAccount()
        }
    }

    /// With a known account and an already checked backend, the backend is started while the history is
    /// being unlocked; `connectAccount` then only has to use it.
    private func startCliEarly() {
        let exe = cli.executable
        let acc = UserDefaults.standard.string(forKey: "account") ?? ""
        guard !acc.isEmpty, FileManager.default.isExecutableFile(atPath: exe),
              UserDefaults.standard.string(forKey: executableStamp(exe)) != nil else { return }
        fastStartAt = Date()
        cli.start(account: acc)
        earlyStarted = cli.isRunning
        if earlyStarted { Perf.mark("backend started early") }
    }

    /// Once: signal-cli's attachments and avatars are copied into the backend's data directory, so the media
    /// of the existing history keeps working (`SignalCliMigration`).
    private func migrateSignalCliFiles() {
        let key = "signalCliFilesCopied"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let legacy = SignalCliMigration.legacyDataDir(), dir = cli.dataDir
        Task {
            let copied = await Task.detached(priority: .utility) { SignalCliMigration.copyFiles(from: legacy, to: dir) }.value
            UserDefaults.standard.set(true, forKey: key)
            if copied > 0 {
                SignalBackend.log("copied \(copied) attachment and avatar files from signal-cli")
                avatarTried.removeAll()
                fetchMissingAvatars()
            }
        }
    }

    /// With keychain protection and a history database, reading it starts the moment the process does,
    /// long before the window is up: it is usually complete by the time there is something to show it in.
    /// Reading only (an older history file is moved into the database later, once this is the only instance).
    func beginEarlyUnlock() {
        let files = AppPaths.historyFiles
        guard earlyOpen == nil, UserDefaults.standard.string(forKey: "historyProtectionMode") == "keychain",
              HistoryDB.exists(files.db), let secret = try? HistoryKeychain.load() else { return }
        earlySecret = secret
        let db = self.db
        earlyOpen = Task.detached(priority: .userInitiated) {
            Self.openStore(db, files: files, secret: secret, keychain: true, create: false)
        }
    }

    /// The chat list from the last run, at once (`LaunchSnapshot`), while the history is unlocked.
    /// Read-only until then: nothing is written and nothing is marked read.
    /// With keychain protection the history is being read by now (off the main thread, `beginEarlyUnlock`),
    /// or starts to be; true if so.
    private func startKeychainUnlock() -> Bool {
        let files = AppPaths.historyFiles
        guard UserDefaults.standard.string(forKey: "historyProtectionMode") == "keychain", files.exists,
              let secret = earlySecret ?? (try? HistoryKeychain.load()) else { return false }
        earlySecret = nil
        if earlyOpen == nil {
            let db = self.db
            earlyOpen = Task.detached(priority: .userInitiated) {
                Self.openStore(db, files: files, secret: secret, keychain: true, create: false)
            }
        }
        RosterCache.setKey(RosterCache.deriveKey(from: secret))
        return true
    }

    private func showLaunchSnapshot(_ records: [JSON]) {
        guard !historyReady else { return }
        snapshotBase = chats
        chats.loadHistory(records)
        applyCachedRoster()
        reopenLastChat()
        listChanged()
        Perf.mark("launch snapshot shown (\(records.count) records)")
    }

    private func saveLaunchSnapshot(wait: Bool = false) {
        guard historyReady, historyProtectionMode == "keychain" else { return }
        LaunchSnapshot.save(chats, account: chats.account, wait: wait)
    }

    /// Names and groups from the previous run, until the backend answers.
    private func applyCachedRoster() {
        let acc = UserDefaults.standard.string(forKey: "account") ?? ""
        guard !acc.isEmpty, let cache = RosterCache.load(account: acc) else { return }
        chats.account = acc
        roster.load(account: acc)
        if let c = cache.contacts { applyContacts(c) }
        if let g = cache.groups { applyGroups(g) }
        appliedContacts = cache.contacts as? NSArray
        appliedGroups = cache.groups as? NSArray
        listChanged()
        Perf.mark("cached names applied")
    }

    func shutdown() {
        TDClient.stopReceiving()
        transcriber.stop()
        agentServer?.stop()
        saveLaunchSnapshot(wait: true)
        cli.stop(wait: 2)
        saveNow()
        writer.drain()
        db.close()
        try? FileManager.default.removeItem(at: AppPaths.tempDir)
    }

    func showFlash(_ text: String, seconds: Double = 10) {
        flash = text
        flashTask?.cancel()
        flashTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.flash = nil }
        }
    }

    func clearFlash() {
        flashTask?.cancel()
        flash = nil
    }

    // MARK: - Signal backend

    /// The backend ships inside the app bundle (`Contents/MacOS/corvus-signal`).
    func ensureBackend() async -> Bool {
        if FileManager.default.isExecutableFile(atPath: cli.executable) { return true }
        setConnected(false, info: "Signal backend missing")
        await Dialogs.warn("Signal backend missing",
                           "Corvus could not find its Signal backend at\n\(cli.executable)\n\nInstall Corvus again.")
        return false
    }

    /// The backend died on its own (crash, killed): start it again after 3, 10, 30, 60 s. The counter resets
    /// once a connection stayed up for two minutes, so a crash loop does not spin forever.
    @ObservationIgnored var fastStartAt: Date?
    @ObservationIgnored var earlyEnvelopes: [JSON] = []
    /// Catching up on messages kept by the server (Catchup.swift).
    var catchingUp = false
    var catchupCount = 0
    @ObservationIgnored var catchupCountScheduled = false
    @ObservationIgnored var catchupGen = 0
    /// Applying a backlog: no sound, notification or dock bounce, one chat list update at the end.
    @ObservationIgnored var quietBatch = false
    @ObservationIgnored var earlyStarted = false
    @ObservationIgnored var fullCheckNext = false

    /// Identifies the installed backend (path + modification date): its version is cached for it.
    private func executableStamp(_ exe: String) -> String {
        let mtime = ((try? FileManager.default.attributesOfItem(atPath: exe))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "cliVersion.\(exe).\(Int(mtime))"
    }

    func scheduleAutoReconnect() {
        let now = Date()
        if let since = lastAutoReconnect, now.timeIntervalSince(since) > 120 { autoReconnects = 0 }
        let delays: [Double] = [3, 10, 30, 60]
        guard autoReconnects < delays.count, !chats.account.isEmpty else { return }
        let delay = delays[autoReconnects]
        autoReconnects += 1
        lastAutoReconnect = now
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.connected else { return }
                self.reconnect()
            }
        }
    }

    func reconnect() {
        Task { await connectAccount() }
    }

    /// Everything here is asynchronous so the window never freezes while the backend starts.
    func connectAccount() async {
        guard historyReady else { return }
        connectGen += 1
        let gen = connectGen
        let keepEarly = earlyStarted && cli.isRunning && !fullCheckNext
        if !keepEarly { cli.stop() }
        setConnected(false)
        statusText = "Connecting …"

        // Quick start: with a known account and an unchanged backend, start the JSON-RPC process right
        // away. `--version` and `listAccounts` only run when something changed or the quick start failed.
        let stamp = executableStamp(cli.executable)
        let savedAccount = UserDefaults.standard.string(forKey: "account") ?? ""
        if !fullCheckNext, !savedAccount.isEmpty, let cached = UserDefaults.standard.string(forKey: stamp) {
            version = cached
            chats.account = savedAccount
            Perf.mark("account known (quick start)")
            if !(earlyStarted && cli.isRunning) {
                fastStartAt = Date()
                cli.start(account: savedAccount)
            }
            earlyStarted = false
            if cli.isRunning {
                didStartCli()
                return
            }
        }
        fullCheckNext = false
        fastStartAt = nil

        let (vr, versionLine) = await cli.queryVersion()
        guard gen == connectGen else { return }
        if !vr.ok {
            await showCliProblem("The Signal backend could not be run.", vr)
            return
        }
        version = versionLine.split(separator: " ").last.map(String.init) ?? versionLine
        UserDefaults.standard.set(version, forKey: stamp)

        let (ar, accounts) = await cli.queryAccounts()
        guard gen == connectGen else { return }
        // A failing command is NOT "no account": report what actually went wrong.
        if !ar.ok && accounts.isEmpty {
            await showCliProblem("The accounts could not be listed.", ar)
            return
        }
        if accounts.isEmpty {
            setConnected(false, info: "no account linked")
            if await Dialogs.confirm("No account", "No Signal account is linked yet.\nLink this device with your phone now?",
                                     ok: "Link device …"), gen == connectGen {
                await linkDevice()
            }
            return
        }

        var acc = UserDefaults.standard.string(forKey: "account") ?? ""
        if !accounts.contains(acc) {
            if accounts.count == 1 {
                acc = accounts[0]
            } else {
                guard let i = await Dialogs.choose("Choose account", "Account:", options: accounts) else {
                    setConnected(false, info: "no account chosen")
                    return
                }
                acc = accounts[i]
            }
            UserDefaults.standard.set(acc, forKey: "account")
        }
        guard gen == connectGen else { return } // reconnect requested while a dialog was open

        chats.account = acc
        Perf.mark("account known")
        cli.start(account: acc)
        guard cli.isRunning else { return }
        didStartCli()
    }

    private func didStartCli() {
        setConnected(true)
        loadContactsAndGroups()
        subscribeCallEvents()
        loadStickerPacks()
        telegram.startIfConnected()
    }

    private func showCliProblem(_ title: String, _ r: CliResult) async {
        setConnected(false, info: title)
        let info = r.describe() + "\n\nCommand: " + SignalBackend.maskNumbers(r.command)
            + "\n\nThis does not mean that no account is linked."
        if await Dialogs.ask(title, info, buttons: ["Retry", "Close"], style: .warning) == 0 { await connectAccount() }
    }

    func setConnected(_ on: Bool, info: String = "") {
        connected = on
        if !on { callConnectionLost() }
        if on {
            statusText = "Connected"
        } else {
            statusText = info.isEmpty ? "Not connected" : "Disconnected: \(info)"
        }
    }

    func linkDevice() async {
        connectGen += 1
        cli.stop()
        setConnected(false)
        openMainWindow?()
        let linked = await withCheckedContinuation { cont in
            linkContinuation = cont
            linkSheetShown = true
        }
        if linked {
            UserDefaults.standard.removeObject(forKey: "account")
            await connectAccount()
        }
    }

    func finishLinking(_ linked: Bool) {
        linkSheetShown = false
        linkContinuation?.resume(returning: linked)
        linkContinuation = nil
    }

    // MARK: - Contacts / groups

    /// Coalesces bursts of `rosterChanged` (a sync touches many records) into one reload.
    private var rosterReload: Task<Void, Never>?
    private func rosterChanged() {
        rosterReload?.cancel()
        rosterReload = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.loadContactsAndGroups()
        }
    }

    /// The contact and group lists as last applied: the backend sends the same lists again right after
    /// connecting (its sync with the phone), and the cached ones of the last run are usually the same too.
    @ObservationIgnored private var appliedContacts: NSArray?
    @ObservationIgnored private var appliedGroups: NSArray?

    private func loadContactsAndGroups() {
        roster.load(account: account)
        avatarTried.removeAll() // ask the backend again, avatars may have changed
        avatarBusy.removeAll()
        avatarInFlight = 0
        rememberNumbers()
        restoreChatAccountsFromDesktop()
        Task {
            do {
                let res = try await cli.call("listContacts")
                if let list = res as? NSArray, list.isEqual(appliedContacts) {
                    Perf.mark("contacts received (unchanged)")
                } else {
                    Perf.mark("contacts received")
                    applyContacts(res)
                    appliedContacts = res as? NSArray
                    RosterCache.save(contacts: res, account: account)
                }
                listChanged()
            } catch {
                showFlash("Could not load contacts: \(error.localizedDescription)", seconds: 8)
            }
        }
        Task {
            guard let res = try? await cli.call("listGroups") else { return }
            if let list = res as? NSArray, list.isEqual(appliedGroups) {
                Perf.mark("groups received (unchanged)")
            } else {
                Perf.mark("groups received")
                applyGroups(res)
                appliedGroups = res as? NSArray
                RosterCache.save(groups: res, account: account)
            }
            listChanged()
        }
    }

    /// Names, aliases and chat states from a `listContacts` result (live, or the cached one at startup).
    func applyContacts(_ res: Any) {
        noteContacts(res)
        for cv in jsonArray(res) {
            let c = jsonObject(cv)
            let number = jsonString(c["number"]), uuid = jsonString(c["uuid"])
            let key = !number.isEmpty ? number : uuid
            if key.isEmpty { continue }
            if !number.isEmpty && !uuid.isEmpty { chats.alias[uuid] = number }

            var title = jsonString(c["name"])
            if title.isEmpty { title = jsonString(c["profileName"]) }
            if !title.isEmpty { chats.contactNames[key] = title }

            // signal-cli lists every known recipient (address book, group members, …), not just people
            // we have chatted with. Only show a chat once there is one: local history, a new message,
            // or an archived chat on the phone.
            let sig = jsonBool(c["isArchived"])
            if jsonBool(c["isHidden"]) { continue }
            if chats.convs[key] == nil && !sig { continue }

            chats.ensure(key, title: key)
            let expiration = jsonInt(c["messageExpirationTime"])
            if chats.convs[key]!.expirationSeconds != expiration {
                chats.convs[key]!.expirationSeconds = expiration
                persist(Records.expiration(key, expiration))
            }
            let stored = chats.convs[key]!.storedName
            if title.isEmpty { title = stored.isEmpty ? key : stored }
            let nick = chats.convs[key]!.localNickname
            chats.convs[key]!.title = nick.isEmpty ? title : nick

            // Archive state: follow signal-cli only when *it* changed (e.g. archived on the phone);
            // otherwise keep the local state (e.g. auto-unarchived by a new message).
            if sig != chats.convs[key]!.sigArchived {
                chats.convs[key]!.sigArchived = sig
                chats.convs[key]!.archived = sig
                persist(Records.archive(key, archived: sig, sigArchived: sig))
            }
            applyPhoneMute(key, jsonInt64(c["mutedUntil"]))
            applyPhoneFlag("pin", key, jsonBool(c["isPinned"]))
            applyPhoneFlag("unread", key, jsonBool(c["isMarkedUnread"]))
        }
        mergeAliasedChats()
        syncChatAccounts()
    }

    /// The number of a UUID, learnt from a message that names both.
    func learnAlias(uuid: String, number: String) {
        guard !uuid.isEmpty, !number.isEmpty, uuid != number, chats.alias[uuid] != number else { return }
        chats.alias[uuid] = number
        mergeAliasedChats()
        // Someone wrote from the number with this account just now: it is the chat's account.
        if chats.convs[number].map({ !$0.isGroup && $0.aci != uuid }) == true, number.hasPrefix("+") {
            chats.convs[number]!.aci = uuid
        }
        syncChatAccounts()
    }

    /// Chats under a number keep their account id in the history, and the backend gets every known
    /// number → account pair (`rememberNumbers`).
    func syncChatAccounts() {
        if !chats.syncChatAccounts().isEmpty { historyChanged() }
        rememberNumbers()
    }

    /// The backend finds accounts by number from its contacts and Signal's contact discovery. Neither
    /// always knows a number the app saw someone write from (a contact that hides it, a contact record
    /// updated without it): without this, sends to a chat filed under such a number fail with "not on
    /// Signal".
    func rememberNumbers(_ numbers: [String: String]? = nil) {
        let numbers = numbers ?? chats.accountsByNumber
        guard !numbers.isEmpty else { return }
        Task { _ = try? await cli.call("rememberNumbers", ["numbers": numbers]) }
    }

    /// A chat filed under a UUID before the contact's number was known joins the chat under the number,
    /// with its draft, selection and agent access.
    func mergeAliasedChats() {
        guard historyLoaded, chats.hasAliasedChats() else { return }
        let merged = chats.mergeAliasedChats()
        var access = agentAccess
        for (from, to) in merged {
            if let d = drafts.removeValue(forKey: from), drafts[to] == nil { drafts[to] = d }
            if editKey == from { cancelEdit() }
            if current == from { current = to } // the composer keeps what is typed
            if UserDefaults.standard.string(forKey: Self.lastChatKey) == from {
                UserDefaults.standard.set(to, forKey: Self.lastChatKey)
            }
            access.rekeyChat(from, to: to)
        }
        agentAccess = access
        rewriteHistory("merge chats")
        listChanged()
    }

    /// Group chats and names from a `listGroups` result (live, or the cached one at startup).
    func applyGroups(_ res: Any) {
        noteGroups(res)
        for gv in jsonArray(res) {
            let g = jsonObject(gv)
            if g["isMember"] != nil && !jsonBool(g["isMember"]) { continue }
            let id = jsonString(g["id"])
            if id.isEmpty { continue }
            var title = jsonString(g["name"])
            if title.isEmpty { title = "Group" }
            let key = "g:" + id
            chats.ensure(key, title: title, group: true)
            chats.convs[key]!.title = title
            // Archive state from the phone, as for contacts: follow it only when it changed there.
            let sig = jsonBool(g["isArchived"])
            if sig != chats.convs[key]!.sigArchived {
                chats.convs[key]!.sigArchived = sig
                chats.convs[key]!.archived = sig
                persist(Records.archive(key, archived: sig, sigArchived: sig))
            }
            applyPhoneMute(key, jsonInt64(g["mutedUntil"]))
            applyPhoneFlag("pin", key, jsonBool(g["isPinned"]))
            applyPhoneFlag("unread", key, jsonBool(g["isMarkedUnread"]))
            if g["mentionsWhenMuted"] != nil && !jsonBool(g["mentionsWhenMuted"]) {
                PhoneFlags.quietMentions.insert(key)
            } else {
                PhoneFlags.quietMentions.remove(key)
            }
            let expiration = jsonInt(g["messageExpirationTime"])
            if chats.convs[key]!.expirationSeconds != expiration {
                chats.convs[key]!.expirationSeconds = expiration
                persist(Records.expiration(key, expiration))
            }
        }
    }

    // MARK: - Encrypted history

    private func openStore(_ secret: String, keychain: Bool, create: Bool) async -> Result<[String: Conversation], HistoryStoreError> {
        let db = self.db, files = AppPaths.historyFiles
        statusText = create ? "Creating chat history …" : "Unlocking chat history …"
        defer { statusText = "Not connected" }
        Perf.mark("open store")
        let result = await Task.detached { Self.openStore(db, files: files, secret: secret, keychain: keychain, create: create) }.value
        if case .success = result { RosterCache.setKey(RosterCache.deriveKey(from: secret)) }
        return result
    }

    /// Opens the history database and reads every chat (moving the history file of an earlier version
    /// into the database first, once).
    nonisolated private static func openStore(_ db: HistoryDB, files: HistoryFiles, secret: String, keychain: Bool,
                                              create: Bool) -> Result<[String: Conversation], HistoryStoreError> {
        do {
            return .success(try HistoryOpener.open(db, files: files, secret: secret, keychain: keychain, create: create))
        } catch let e as HistoryStoreError {
            return .failure(e)
        } catch {
            return .failure(HistoryStoreError(code: 4))
        }
    }

    private func saveProtectionMode(_ mode: String) {
        historyProtectionMode = mode
        UserDefaults.standard.set(mode, forKey: "historyProtectionMode")
        if mode != "keychain" { LaunchSnapshot.forget() } // only shown without asking for anything
    }

    /// Opens (or creates) the history; keychain or passphrase protection like the Qt app.
    func unlockHistory() async -> Bool {
        let path = AppPaths.historyFiles.db
        #if DEBUG
        // Debug builds only: unattended start for manual testing against tests/mock-signal-cli.py.
        if let pw = ProcessInfo.processInfo.environment["SIGNAL_CLI_MAC_TEST_PASSPHRASE"] {
            guard case .success(let convs) = await openStore(pw, keychain: false, create: !AppPaths.historyFiles.exists) else { return false }
            historyProtectionMode = "passphrase"
            adoptHistory(convs)
            return true
        }
        #endif
        let exists = AppPaths.historyFiles.exists
        let saved = UserDefaults.standard.string(forKey: "historyProtectionMode") ?? ""
        historyProtectionMode = saved
        if exists && saved.isEmpty { historyProtectionMode = "passphrase" }
        if !exists && saved.isEmpty {
            historyProtectionMode = "keychain"
            switch await Dialogs.ask("Protect chat history", "Choose how to protect your new chat history.",
                                     buttons: ["System keychain (recommended)", "Use a passphrase"], cancel: true) {
            case 0: break
            case 1: historyProtectionMode = "passphrase"
            default: return false
            }
        }

        // An existing history without a saved mode: try the keychain once.
        if exists && saved.isEmpty, let secret = try? HistoryKeychain.load() {
            if case .success(let convs) = await openStore(secret, keychain: true, create: false) {
                saveProtectionMode("keychain")
                adoptHistory(convs)
                return true
            }
            historyProtectionMode = "passphrase"
        }

        var error = ""
        if historyProtectionMode == "keychain" {
            if exists {
                let secret: String
                do {
                    guard let s = try HistoryKeychain.load() else {
                        throw RpcError("No history key was found in the keychain.")
                    }
                    secret = s
                } catch {
                    await Dialogs.error("Chat history", "Could not read the history key from the keychain:\n\(error.localizedDescription)")
                    return false
                }
                let opened: Result<[String: Conversation], HistoryStoreError>
                if let early = earlyOpen {
                    earlyOpen = nil
                    statusText = "Unlocking chat history …"
                    opened = await early.value
                    statusText = "Not connected"
                } else {
                    opened = await openStore(secret, keychain: true, create: false)
                }
                switch opened {
                case .success(let convs):
                    adoptHistory(convs)
                    return true
                case .failure(let e) where e == .wrongPassphrase:
                    error = "The keychain key did not unlock this history. Try its previous passphrase if protection was just changed."
                    historyProtectionMode = "passphrase"
                case .failure(let e):
                    await Dialogs.error("Chat history", e.localizedDescription)
                    return false
                }
            } else {
                let secret = HistoryKeychain.generateSecret()
                do { try HistoryKeychain.save(secret) } catch {
                    await Dialogs.error("Chat history", "Could not save the history key in the keychain:\n\(error.localizedDescription)")
                    return false
                }
                if case .failure(let e) = await openStore(secret, keychain: true, create: true) {
                    try? HistoryKeychain.clear()
                    await Dialogs.error("Chat history", e.localizedDescription)
                    return false
                }
                saveProtectionMode("keychain")
                adoptHistory([:])
                return true
            }
        }

        while true {
            guard let pw = await Dialogs.passphrase(exists ? .unlock : .create, error: error) else { return false }
            switch await openStore(pw.new, keychain: false, create: !exists) {
            case .success(let convs):
                saveProtectionMode("passphrase")
                adoptHistory(convs)
                return true
            case .failure(let e) where e == .wrongPassphrase:
                error = e.localizedDescription
            case .failure(let e):
                await Dialogs.error("Chat history", "\(e.localizedDescription)\n\nFile: \(path)\n\nMove or delete the file to start with a new history.")
                return false
            }
        }
    }

    /// The chats read from the database replace the launch snapshot (they were built off the main thread).
    private func adoptHistory(_ convs: [String: Conversation]) {
        Perf.mark("history read (\(convs.count) chats, \(convs.values.reduce(0) { $0 + $1.msgs.count }) messages, \(db.lastLoadMs) ms)")
        if db.lastLoadWasRepeated { Perf.failure("history read in parts did not add up; read again in one pass") }
        var state = snapshotBase ?? chats
        for (key, c) in convs { state.convs[key] = c }
        chats = state
        snapshotBase = nil
        historyLoaded = true
        syncChatAccounts()
        restoreChatAccountsFromDesktop()
        Perf.mark("history applied")
        listChanged()
        scheduleExpiry()
    }

    /// The history changed: the file follows. The state is written once per pass of the run loop (a
    /// change often touches it several times), off the main thread, and only what differs (`HistoryDB.sync`).
    func persist(_ record: JSON) { historyChanged() }
    func persist(_ records: [JSON]) { if !records.isEmpty { historyChanged() } }

    func historyChanged() {
        // The launch snapshot is a part of the history only: it must never be written over the file.
        guard historyReady, historyLoaded, snapshotBase == nil, !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.saveNow() } }
    }

    private func saveNow() {
        guard saveScheduled else { return }
        saveScheduled = false
        guard historyLoaded, snapshotBase == nil else { return }
        writer.sync(chats) { [weak self] error in
            guard let error else { return }
            Perf.failure("history not saved: \(error.localizedDescription)")
            self?.showFlash("Could not save message: \(error.localizedDescription)")
        }
        scheduleExpiry()
    }

    /// Writes a state that lost chats or messages on purpose (deleted, expired, imported over): unlike a
    /// routine save it may remove any number of them from the file. Never runs on the launch snapshot or
    /// before the history is loaded.
    func rewriteAll(_ done: (@MainActor (Error?) -> Void)? = nil) {
        guard historyLoaded, snapshotBase == nil else {
            done?(RpcError("The chat history is still loading."))
            return
        }
        saveScheduled = false
        writer.sync(chats, force: true, done: done)
        scheduleExpiry()
    }

    /// Removes what is gone from the state from the file as well. Runs in the background after the writes
    /// queued before it, on a snapshot of the current state; `done` gets the outcome on the main thread.
    func rewriteHistory(_ what: String, done: ((Bool) -> Void)? = nil) {
        rewriteAll { [weak self] error in
            if let error { self?.showFlash("Could not \(what): \(error.localizedDescription)") }
            done?(error == nil)
        }
    }

    /// Runs a change of the history protection after the queued writes; the caches keyed by the secret
    /// (names, launch snapshot) move to the new one.
    private func changeProtection(newSecret: String, _ change: @escaping @Sendable (HistoryDB, HistoryFiles) throws -> Void) async -> HistoryStoreError? {
        let files = AppPaths.historyFiles
        do {
            let k = try await writer.perform { db in
                try change(db, files)
                return RosterCache.deriveKey(from: newSecret)
            }
            RosterCache.forget(); RosterCache.setKey(k) // rewritten when signal-cli answers
            return nil
        } catch let e as HistoryStoreError { return e } catch {
            return HistoryStoreError(code: 5)
        }
    }

    // Settings › General › Chat history. Each returns nil on success or the message to show next to the fields.

    /// Passphrase → system keychain: the history is re-encrypted with a new random key kept in the keychain.
    func protectHistoryWithKeychain(currentPassphrase old: String) async -> String? {
        guard db.isOpen, historyProtectionMode != "keychain" else { return nil }
        guard !old.isEmpty else { return "Enter the current passphrase." }
        let newSecret = HistoryKeychain.generateSecret()
        do { try HistoryKeychain.save(newSecret) } catch { return error.localizedDescription }
        let failure = await changeProtection(newSecret: newSecret) { db, files in
            try HistoryOpener.protectWithKeychain(db, files: files, passphrase: old, newSecret: newSecret)
        }
        if let failure {
            try? HistoryKeychain.clear()
            return failure.localizedDescription
        }
        saveProtectionMode("keychain")
        return nil
    }

    /// System keychain → passphrase: the key is kept under the passphrase, then the keychain key is removed.
    func protectHistoryWithPassphrase(_ new: String, repeated: String) async -> String? {
        guard db.isOpen, historyProtectionMode == "keychain" else { return nil }
        if let p = PassphrasePolicy.problem(new: new, repeated: repeated) { return p.isEmpty ? "Enter the passphrase twice." : p }
        let oldSecret: String
        do {
            guard let s = try HistoryKeychain.load() else { throw RpcError("No history key was found in the keychain.") }
            oldSecret = s
        } catch {
            return error.localizedDescription
        }
        let failure = await changeProtection(newSecret: new) { _, files in
            try HistoryOpener.protectWithPassphrase(files: files, keychainSecret: oldSecret, passphrase: new)
        }
        if let failure { return failure.localizedDescription }
        saveProtectionMode("passphrase")
        do { try HistoryKeychain.clear() } catch {
            return "The history is now protected by your passphrase, but the old key could not be removed from the keychain: "
                + error.localizedDescription
        }
        return nil
    }

    func changeHistoryPassphrase(old: String, new: String, repeated: String) async -> String? {
        guard db.isOpen, historyProtectionMode != "keychain" else { return nil }
        guard !old.isEmpty else { return "Enter the current passphrase." }
        if let p = PassphrasePolicy.problem(new: new, repeated: repeated) { return p.isEmpty ? "Enter the new passphrase twice." : p }
        return await changeProtection(newSecret: new) { _, files in
            try HistoryOpener.changePassphrase(files: files, old: old, new: new)
        }?.localizedDescription
    }

    // MARK: - Conversations

    var currentConversation: Conversation? { current.flatMap { chats.convs[$0] } }

    var totalUnread: Int { chats.unreadTotal(now: nowMs()) } // muted chats do not count

    func displayName(_ key: String) -> String { chats.displayName(key) }
    /// Under a group's name: how many members it has, once the group's details are known.
    func groupSubtitle(_ key: String) -> String {
        let n = roster.groups[key]?.members.count ?? 0
        return n == 0 ? "Group" : "\(n) member\(n == 1 ? "" : "s")"
    }
    /// `chats.senderName`, reading `chats` only when the message came without a name: a message row that
    /// reads it is drawn again whenever any chat changes (a message elsewhere while scrolling).
    func senderName(_ m: Message) -> String {
        if !m.sender.isEmpty && !People.isServiceId(m.sender) { return m.sender }
        return chats.displayName(m.authorKey)
    }

    /// Group members the backend could not name when their messages came (a member who is not a contact,
    /// while catching up or with a slow profile server): asked for in one request, once per run each.
    func askForMissingNames(_ key: String) {
        guard let c = chats.convs[key], c.isGroup else { return }
        for m in c.msgs.suffix(500) where !m.outgoing && People.isServiceId(m.authorKey) {
            noteMissingName(m.authorKey)
        }
    }

    private func noteMissingName(_ author: String) {
        guard !namesAsked.contains(author), People.isServiceId(chats.displayName(author)) else { return }
        namesAsked.insert(author)
        namesWanted.insert(author)
        guard namesRequest == nil else { return }
        namesRequest = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            let wanted = Array(namesWanted)
            namesWanted = []
            namesRequest = nil
            guard let list = try? await cli.call("listContacts", ["recipients": wanted]) as? [Any] else { return }
            for case let e as JSON in list {
                let uuid = jsonString(e["uuid"])
                let name = People.displayName(names: [jsonString(e["profileName"]), jsonString(e["name"])], unknown: "")
                if wanted.contains(uuid), !name.isEmpty { learnName(uuid, name) }
            }
        }
    }

    /// Chat title as shown: the own number's chat is "Note to Self", like in the official clients.
    func title(_ c: Conversation) -> String { !account.isEmpty && c.key == account ? "Note to Self" : c.title }

    /// A contact is a chat in the list once there is something in it: messages, a draft, a pin, a mark,
    /// or it is the open chat. Every contact of the account is a conversation here (names, avatars and
    /// settings hang on it), and most were never written to. Groups are always listed.
    private func isListed(_ c: Conversation) -> Bool {
        !c.msgs.isEmpty || c.isGroup || c.pinned || c.markedUnread || c.key == openEmptyChat || drafts[c.key] != nil
    }

    /// Rows of the chat list, newest first. Reading it registers the same dependencies as building it.
    /// `all` includes the contacts without a chat: for the search, which finds them by name.
    func chatListItems(archived: Bool, all: Bool = false) -> [ChatListItem] {
        _ = chats.convs.count; _ = avatars.count; _ = appearance.showAvatars; _ = roster; _ = drafts; _ = openEmptyChat
        let day = Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0 // "Yesterday" changes at midnight
        let slot = (archived ? 1 : 0) + (all ? 2 : 0)
        if let c = chatListCache[slot], c.day == day { return c.items }
        var list = chats.sortedConversations(archived: archived)
        if !all { list = list.filter(isListed) }
        let items = list.map { ChatListItem($0, self) }
        chatListCache[slot] = (day, items)
        return items
    }

    /// Called after changes to the list (order, unread counters, …).
    func listChanged() {
        if showArchived && !chats.convs.values.contains(where: \.archived) { showArchived = false } // folder became empty
        updateBadge()
        fetchMissingAvatars()
    }

    func updateBadge() {
        let unread = totalUnread
        let label = unread > 0 ? "\(unread)" : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label } // the Dock redraws on every set
    }

    func learnName(_ key: String, _ name: String) {
        chats.ensure(key)
        let c = chats.convs[key]!
        if !c.storedName.isEmpty || c.isGroup { return }
        if c.title != c.key && c.title != name && c.localNickname.isEmpty { return } // a saved contact name wins
        chats.convs[key]!.storedName = name
        if c.localNickname.isEmpty { chats.convs[key]!.title = name }
        persist(Records.name(key, name))
    }

    func setNickname(_ key: String, _ nickname: String) {
        guard let c = chats.convs[key], !c.isGroup else { return }
        chats.convs[key]!.localNickname = nickname
        chats.convs[key]!.title = nickname.isEmpty
            ? (chats.contactNames[key] ?? (c.storedName.isEmpty ? key : c.storedName)) : nickname
        persist(Records.nickname(key, nickname))
        syncNicknameToSignal(key, nickname)
    }

    /// Opens the chat's info panel with the nickname field focused.
    func editNickname(_ key: String) {
        guard chats.convs[key]?.isGroup == false else { return }
        openConversation(key)
        infoPanelShown = true
        nicknameFocusPending = true
    }

    /// Archives or unarchives here and on the phone.
    func setArchived(_ key: String, _ archived: Bool) {
        guard let c = chats.convs[key], c.archived != archived else { return }
        chats.convs[key]!.archived = archived
        // The phone's state becomes this one, so a later listing does not undo it.
        chats.convs[key]!.sigArchived = archived
        persist(Records.archive(key, archived: archived, sigArchived: archived))
        listChanged()
        pushChatState(key, ["archived": archived])
    }

    func setPinned(_ key: String, _ pinned: Bool, push: Bool = true) {
        guard let c = chats.convs[key], c.pinned != pinned else { return }
        chats.convs[key]!.pinned = pinned
        persist(Records.pin(key, pinned))
        listChanged()
        if push {
            PhoneFlags.seen["pin|" + key] = pinned
            pushChatState(key, ["pinned": pinned])
        }
    }

    /// The chat list line of a chat that is not open but has an unsent draft.
    func draftPreview(_ key: String) -> String? { drafts[key]?.preview }

    /// "Mark as read" from the chat list: clears the unread counter and the "marked as unread" flag.
    func markChatRead(_ key: String) {
        guard let c = chats.convs[key] else { return }
        if c.unread > 0 {
            sendReadReceipts(key, newest: c.unread)
            chats.convs[key]!.unread = 0
            notifier.close(key)
        }
        setMarkedUnread(key, false)
        listChanged()
    }

    func setMarkedUnread(_ key: String, _ marked: Bool, push: Bool = true) {
        guard let c = chats.convs[key], c.markedUnread != marked else { return }
        chats.convs[key]!.markedUnread = marked
        persist(Records.markedUnread(key, marked))
        listChanged()
        if push {
            PhoneFlags.seen["unread|" + key] = marked
            pushChatState(key, ["markedUnread": marked])
        }
    }

    /// Local per-chat mute (signal-cli does not report mute state): no notification, no sound.
    /// Timed mutes: `setMute(_:_:)` (MuteDurations.swift).
    func setMuted(_ key: String, _ muted: Bool) { setMute(key, muted ? .always : nil) }

    static let expirationChoices: [(String, Int)] = [
        ("Off", 0), ("30 seconds", 30), ("1 minute", 60), ("5 minutes", 300), ("1 hour", 3600), ("6 hours", 6 * 3600),
        ("12 hours", 12 * 3600), ("1 day", 86400), ("1 week", 7 * 86400), ("4 weeks", 28 * 86400),
    ]

    func setExpiration(_ key: String, _ seconds: Int) {
        guard let c = chats.convs[key], seconds >= 0 else { return }
        Task {
            do {
                if c.isGroup {
                    try await cli.call("updateGroup", ["groupId": String(key.dropFirst(2)), "expiration": seconds])
                } else {
                    try await cli.call("updateContact", ["recipient": chats.resolveKey(key), "expiration": seconds])
                }
                noteTimerChange(key, seconds: seconds, by: account, ts: nowMs())
            } catch {
                showFlash("Could not change disappearing-message timer: \(error.localizedDescription)")
            }
        }
    }

    func deleteConversation(_ key: String) async {
        guard let c = chats.convs[key] else { return }
        guard await Dialogs.confirm("Delete conversation", "Delete “\(c.title)” and its stored messages from this computer?",
                                    ok: "Delete", destructive: true) else { return }
        syncDeleteForMe(key, Array(c.msgs.filter { $0.notice.kind == .none }.suffix(5)), wholeChat: true)
        removeConversation(key)
    }

    /// Drops a conversation and its stored messages without asking.
    func removeConversation(_ key: String) {
        if key == editKey { cancelEdit() }
        let removed = chats.convs.removeValue(forKey: key)
        drafts.removeValue(forKey: key)
        if key == current {
            current = nil
            composerText = ""
            replyQuote = Quote()
            pendingFiles = []
            pendingGifAnalyticsUrl = nil
        }
        rewriteHistory("update history") { [weak self] ok in
            // The file still holds the chat: show it again rather than lose it on the next start.
            guard !ok, let self, let removed, chats.convs[key] == nil else { return }
            chats.convs[key] = removed
            listChanged()
        }
        listChanged()
    }

    func newConversation() async { KeyboardNavigation.shared.showSwitcher(newChat: true) }

    func startConversation(_ key: String) {
        let r = key.trimmingCharacters(in: .whitespaces)
        guard !r.isEmpty else { return }
        chats.ensure(r)
        if chats.convs[r]!.archived { setArchived(r, false) }
        showArchived = false
        openConversation(r)
        applyDefaultExpiration(r) // a chat without messages gets the default timer (Settings → Privacy)
    }

    /// ⌥↑ / ⌥↓: the chat above or below the current one in the chat list.
    func openAdjacentChat(_ step: Int) {
        let items = ChatFolderStore.shared.visible(chatListItems(archived: showArchived), archived: showArchived, keep: current)
        guard !items.isEmpty else { return }
        let i = items.firstIndex { $0.key == current }.map { $0 + step } ?? (step > 0 ? 0 : items.count - 1)
        guard items.indices.contains(i) else { return }
        openConversation(items[i].key)
    }

    /// Selecting a chat: stashes the old chat's draft, restores this chat's draft, marks it read.
    func openConversation(_ key: String) {
        guard chats.convs[key] != nil else { return }
        warmUsed[key] = Date()
        if warmChats.first != key {
            warmChats.removeAll { $0 == key }
            warmChats.insert(key, at: 0)
            if warmChats.count > Self.warmLimit { warmChats.removeLast(warmChats.count - Self.warmLimit) }
        }
        if key != current {
            ChatScrollState.of(key).chatOpened(chats.convs[key]!) // before the unread counter is reset
            cancelEdit() // an edit in progress is dropped and the text typed before it comes back
            saveDraft()
            current = key
            loadDraft(key)
            closeSearch()
            askForMissingNames(key)
        }
        // Only real changes: any write to `chats` makes every view showing chats update.
        // From the launch snapshot nothing is marked read yet: that happens once the history is loaded.
        if historyReady && chats.convs[key]!.unread != 0 {
            sendReadReceipts(key, newest: chats.convs[key]!.unread)
            chats.convs[key]!.unread = 0
        }
        if historyReady && chats.convs[key]!.markedUnread { setMarkedUnread(key, false) }
        if historyReady && chats.hasIncomingExpirationToStart(key) { persist(chats.startIncomingExpirationTimers(key, now: nowMs())) }
        notifier.close(key) // the notification for this chat is obsolete now
        composerFocusRequest += 1
        listChanged()
    }

    private func saveDraft() {
        guard let key = current else { return }
        let d = Draft(text: composerText, reply: replyQuote, files: pendingFiles, gifAnalyticsUrl: pendingGifAnalyticsUrl)
        // Only real changes: the chat list shows drafts, and any write to `drafts` makes it update.
        if d.isEmpty { if drafts[key] != nil { drafts[key] = nil } } else if drafts[key] != d { drafts[key] = d }
    }

    private func loadDraft(_ key: String) {
        let d = drafts[key] ?? Draft() // the composer owns it while the chat is open
        if drafts[key] != nil { drafts[key] = nil }
        composerText = d.text
        replyQuote = d.reply
        pendingFiles = d.files
        pendingGifAnalyticsUrl = d.gifAnalyticsUrl
        composerCursorToEnd += 1
    }

    /// Window became key: messages that arrived in the open chat while it was covered are read now.
    func windowActivated() {
        lastInputMs = nowMs()
        if historyReady, let key = current, chats.convs[key] != nil {
            persist(chats.startIncomingExpirationTimers(key, now: nowMs()))
            if chats.convs[key]!.unread > 0 {
                sendReadReceipts(key, newest: chats.convs[key]!.unread)
                chats.convs[key]!.unread = 0
                notifier.close(key)
                listChanged()
            }
        }
        if !searchVisible { composerFocusRequest += 1 }
    }

    func activateConversation(_ key: String) {
        openMainWindow?()
        HiddenMode.activateApp()
        guard let c = chats.convs[key] else { return }
        showArchived = c.archived
        openConversation(key)
    }

    /// Window really in front of the user (not just "key" while covered by another app's window).
    func userIsLooking() -> Bool {
        guard NSApp.isActive, let w = MainWindowTracker.shared.window, w.isVisible, !w.isMiniaturized, w.isKeyWindow
        else { return false }
        if w.frame.contains(NSEvent.mouseLocation) { return true }
        return nowMs() - lastInputMs < 30_000
    }

    /// One timer for the moment the next disappearing message is due (no periodic scan of the history).
    /// Set again whenever the history changes: a new message or a started timer may be due sooner.
    private func scheduleExpiry() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        guard historyLoaded, let due = chats.nextExpiryMs() else { return }
        let wait = max(0.05, Double(due - nowMs()) / 1000)
        expiryTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.removeExpiredMessages()
                self?.scheduleExpiry()
            }
        }
    }

    private func removeExpiredMessages() {
        let now = nowMs()
        guard chats.expireMessages(now: now) else { return }
        rewriteHistory("remove expired messages")
        if let key = current, chats.convs[key] != nil { updateSearch() }
    }

    // MARK: - Search

    func openSearch() {
        searchVisible = true
        updateSearch(selectFirst: true)
    }

    func closeSearch() {
        if searchVisible { searchVisible = false } // a write alone makes every view reading it update
        if !searchText.isEmpty { searchText = "" }
        composerFocusRequest += 1
    }

    /// Searches the current conversation off the main thread (on a copy of its messages); a newer search
    /// cancels an older one. `selectFirst` jumps to the newest match, otherwise the selected match is kept.
    func updateSearch(selectFirst: Bool = false, debounce: Bool = false, prefer: String? = nil) {
        searchTask?.cancel()
        let needle = searchText.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty, let key = current, let msgs = chats.convs[key]?.msgs else {
            searchTask = nil
            if !searchResults.isEmpty { searchResults = [] }
            searchPosition = -1
            if searchBusy { searchBusy = false }
            return
        }
        let selected = prefer ?? (selectFirst ? nil : searchMatchId)
        searchTask = Task { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { ChatSearch.matches(msgs, needle) }
            let slow = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                if !Task.isCancelled { self?.searchBusy = true }
            }
            let found = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            slow.cancel()
            guard let self, !Task.isCancelled else { return }
            searchBusy = false
            guard let found, current == key else { return }
            searchResults = found
            searchPosition = ChatSearch.position(in: found, keeping: selected)
            if selectFirst || prefer != nil, searchPosition >= 0 {
                scrollToMessage(id: found[searchPosition])
                if prefer != nil { // a list that is just being created scrolls to its end first: ask again
                    let id = found[searchPosition]
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        guard let self, self.current == key, self.searchVisible, self.searchMatchId == id else { return }
                        self.scrollToMessage(id: id)
                    }
                }
            }
        }
    }

    func navigateSearch(backwards: Bool) {
        guard !searchResults.isEmpty else { return }
        searchPosition = ChatSearch.step(searchPosition, count: searchResults.count, backwards: backwards)
        scrollToMessage(id: searchResults[searchPosition])
    }

    var searchMatchId: String? {
        guard searchVisible, searchPosition >= 0, searchPosition < searchResults.count else { return nil }
        return searchResults[searchPosition]
    }

    func scrollToMessage(id: String) {
        scrollSerial += 1
        scrollRequest = (id, scrollSerial)
    }

    func scrollToMessage(index: Int) {
        guard let c = currentConversation, index >= 0, index < c.msgs.count else { return }
        scrollSerial += 1
        scrollRequest = (c.msgs[index].id, scrollSerial)
    }

    /// Clicking a quote jumps to the original message.
    func jumpToQuote(_ q: Quote) {
        guard let c = currentConversation,
              let i = chats.findMessage(c, ts: q.id, authors: q.authorKey.isEmpty ? [] : [q.authorKey])
                ?? chats.findMessage(c, ts: q.id, authors: [])
        else {
            showFlash("The quoted message is not in this chat history.", seconds: 5)
            return
        }
        scrollToMessage(index: i)
    }

    // MARK: - Receiving

    func onEnvelope(_ env: JSON) {
        if let receipt = parseReceipt(env) {
            handleReceipt(receipt)
            return
        }
        if let typing = parseTyping(env) {
            if !quietBatch { handleTyping(typing) } // long over by now
            return
        }
        let readSync = parseReadSync(env)
        if !readSync.isEmpty { handleReadSync(readSync) }
        handleDeleteForMe(env)
        learnAlias(uuid: jsonString(env["sourceUuid"]), number: jsonString(env["sourceNumber"]))
        let sent = jsonObject(jsonObject(env["syncMessage"])["sentMessage"])
        if !sent.isEmpty {
            learnAlias(uuid: jsonString(sent["destinationUuid"]), number: jsonString(sent["destinationNumber"]))
        }
        var pe = parseEnvelope(env)
        if pe.kind == .none { return }
        if !pe.mentions.isEmpty {
            let body = substituteMentions(pe.msg.text, pe.mentions, styles: pe.msg.textStyles) { m in
                let key = chats.resolveKey(m.number.isEmpty ? m.uuid : m.number)
                let n = key.isEmpty ? "" : displayName(key)
                return n.isEmpty ? (m.name.isEmpty ? m.number : m.name) : n
            }
            pe.msg.text = body.text
            pe.msg.textStyles = body.styles
            pe.msg.mentions = body.mentions
        }

        let group = !pe.groupId.isEmpty
        let srcKey = chats.resolveKey(pe.src)
        let key = group ? "g:" + pe.groupId : (pe.outgoing ? chats.resolveKey(pe.destination) : srcKey)
        if key.isEmpty { return }

        switch pe.kind {
        case .expirationUpdate:
            noteTimerChange(key, seconds: pe.expirationSeconds, by: pe.outgoing ? account : srcKey, ts: pe.msg.ts)
            return
        case .reaction:
            let reactor = pe.outgoing ? account : srcKey
            if let rec = chats.applyReaction(key, ts: pe.targetTs, authors: [pe.targetNumber, pe.targetUuid],
                                             reactor: reactor, emoji: pe.remove ? "" : pe.emoji) {
                persist(rec)
            }
            return
        case .edit:
            // Like the official clients: an edit is only applied to a known message written by the same author.
            let author = pe.outgoing ? account : srcKey
            if let rec = chats.applyEdit(key, targetTs: pe.targetTs, authors: [author], text: pe.msg.text, newTs: pe.msg.ts,
                                   styles: pe.msg.textStyles, mentions: pe.msg.mentions, linkPreview: pe.msg.linkPreview) {
                persist(rec)
            }
            return
        case .remoteDelete:
            // Like the official clients: only the author can delete a message for everyone.
            applyDelete(key, ts: pe.targetTs, authors: [pe.outgoing ? account : srcKey])
            return
        case .pollVote:
            let voter = pe.outgoing ? account : srcKey
            if let rec = chats.applyPollVote(key, targetTs: pe.targetTs, authors: [pe.targetNumber, pe.targetUuid].map(chats.resolveKey),
                                             voter: voter, options: pe.pollOptions, voteCount: pe.voteCount) {
                persist(rec)
            }
            return
        case .pollTerminate:
            if let rec = chats.applyPollTerminate(key, targetTs: pe.targetTs, authors: [pe.outgoing ? account : srcKey]) {
                persist(rec)
            }
            return
        case .story:
            receiveStory(pe, srcKey: srcKey)
            return
        case .pin, .unpin:
            handlePinEnvelope(pe, key: key)
            return
        default:
            break
        }

        var m = pe.msg
        m.outgoing = pe.outgoing
        m.authorKey = pe.outgoing ? account : srcKey
        if m.isPoll && m.outgoing { m.poll.votes = [:] }
        if m.outgoing && m.expiresInSeconds > 0 { m.expirationStartMs = m.ts }
        if m.quote.valid { m.quote.authorKey = chats.resolveKey(m.quote.authorKey) }
        if !pe.outgoing {
            var display = chats.convs[srcKey]?.title ?? ""
            if display.isEmpty || People.isServiceId(display) { display = pe.srcName.isEmpty ? pe.src : pe.srcName }
            m.sender = display
        }

        // signal-cli can publish our own message envelope before the send RPC returns.
        // Reconcile it with the visible preview so the chat never shows two bubbles.
        if pe.outgoing, let pendingId = chats.pendingSendMatching(echo: m, key: key) {
            persist(chats.finalizePendingSend(pendingId, timestamp: m.ts, echo: m))
            fetchThumbnails(key, ts: m.ts, author: m.authorKey)
            listChanged()
            return
        }

        let title = group ? "Group" : (pe.outgoing ? key : m.sender)
        guard addMessage(key, m, title: title, group: group) else { return }
        if !pe.outgoing && !pe.srcName.isEmpty { learnName(group ? srcKey : key, pe.srcName) }
        if !pe.outgoing && group && pe.srcName.isEmpty && People.isServiceId(srcKey) { noteMissingName(srcKey) }
        if !pe.outgoing {
            typingEnded(key, typer: srcKey)
            alertIncoming(key, m)
            if !group { refreshAvatar(key) } // the contact may have changed the picture
        }
        fetchThumbnails(key, ts: m.ts, author: m.authorKey)
    }

    @discardableResult
    func addMessage(_ key: String, _ m0: Message, title: String = "", group: Bool = false) -> Bool {
        var m = m0
        let looking = key == current && MainWindowTracker.shared.window?.isVisible == true
            && MainWindowTracker.shared.window?.isMiniaturized == false
        if !m.outgoing && m.expiresInSeconds > 0 && looking { m.expirationStartMs = nowMs() }
        guard let (_, recs) = chats.addMessage(key, m, title: title, group: group) else { return false } // duplicate
        persist(recs)
        // A message in the selected chat is only read while the user looks at it.
        let quiet = !m.outgoing && isQuiet(key, author: m.authorKey) // blocked sender or unaccepted request
        if !m.outgoing && !quiet && !(key == current && userIsLooking()) { chats.convs[key]!.unread += 1 }
        else if !m.outgoing && !quiet { sendReadReceipts(key, [m]) } // read right away
        if !quiet && m.attachments.contains(where: \.isAudio) { transcribeAudio(key, m) }
        if quietBatch { return true } // flushBacklog updates the list once
        if !m.outgoing && !quiet && notify.dockBounce && !NSApp.isActive && !mutedFor(key, m) && !alertSuppressed(key) {
            NSApp.requestUserAttention(.informationalRequest)
        }
        if key == current { updateSearch() }
        listChanged()
        return true
    }

    func alertIncoming(_ key: String, _ m: Message) {
        if quietBatch { return } // messages from while Corvus was away
        #if DEBUG
        DebugHooks.alertCount += 1
        #endif
        guard let c = chats.convs[key], !mutedFor(key, m), !isQuiet(key, author: m.authorKey) else { return }
        // Nothing to announce while the user is looking at this very conversation.
        if key == current && userIsLooking() { return }
        if alertSuppressed(key) { return } // notifications muted, or the chat is open in its own window

        // Notification and sound are independent switches. With notifications, the sound is the notification's:
        // macOS then silences it with the banner (Do Not Disturb, Sleep and other Focus modes). Without them,
        // Corvus plays it itself.
        let now = nowMs()
        let ping = notify.sound && now - lastSoundMs >= 700 // a burst of messages should not become a burst of noise
        if ping { lastSoundMs = now }
        if notify.notifications {
            var preview = m.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if preview.count > 240 { preview = String(preview.prefix(240)) + "…" }
            if m.isPoll { preview = "📊 " + m.poll.question }
            if m.viewOnce { preview = "View once media" }
            if preview.isEmpty, let a = m.attachments.first {
                preview = a.isSticker ? "[Sticker]" : a.isImage ? "[Image]" : a.isAudio ? "[Voice message]" : "[File] \(a.filename)"
            }
            var title = c.title, body: String
            switch notify.content {
            case .hidden:
                title = "Corvus"
                body = "New message"
            case .nameOnly:
                body = "New message"
            case .nameAndText:
                let sender = chats.senderName(m)
                body = c.isGroup && !People.isServiceId(sender) ? sender + ": " + preview : preview
            }
            // The sender's picture instead of a generic icon; not when the notification hides who wrote.
            let settings = notify
            let tone = ping ? sound.notificationSound(settings) : nil
            if ping && tone == nil { sound.play(settings) } // the file could not be prepared for macOS
            notifier.notify(key: key, title: title, body: body, icon: notify.content == .hidden ? nil : avatarImage(c),
                            kind: notify.content == .hidden ? .privateMessage : .message, sound: tone,
                            soundFallback: tone == nil ? nil : { [weak self] in self?.sound.play(settings) })
        } else if ping {
            sound.play(notify)
        }
    }

    // MARK: - Sending

    func addRecipient(_ params: inout JSON, _ c: Conversation) {
        if c.isGroup { params["groupId"] = String(c.key.dropFirst(2)) } else { params["recipient"] = [c.key] }
    }

    func message(withId id: String) -> (index: Int, message: Message)? {
        guard let c = currentConversation, let i = c.msgs.firstIndex(where: { $0.id == id }) else { return nil }
        return (i, c.msgs[i])
    }

    func startReply(_ id: String) {
        guard let c = currentConversation, let (_, m) = message(withId: id), !m.deleted else { return }
        replyQuote = Quote()
        replyQuote.valid = true
        replyQuote.id = m.latestTs // peers know an edited message by its latest timestamp
        replyQuote.authorKey = chats.effectiveAuthor(c, m)
        replyQuote.text = m.text
        if m.text.isEmpty, let a = m.attachments.first { replyQuote.attachmentNote = a.contentType }
        composerFocusRequest += 1
    }

    /// Sends the composer's text and files, or (`sticker`, `files`) just a sticker or just those files without
    /// touching the composer; `chat` sends somewhere else than the open chat (a send that waited for something).
    /// Returns the send's task, which answers an error text or nil; nil when nothing was sent.
    @discardableResult
    func sendMessage(sticker: Attachment? = nil, files sendFiles: [String]? = nil, text sendText: String? = nil,
                     chat: String? = nil) -> Task<String?, Never>? {
        let fromComposer = sticker == nil && sendFiles == nil && sendText == nil
        if !editKey.isEmpty && fromComposer {
            sendEdit(composerText.trimmingCharacters(in: .whitespacesAndNewlines))
            return nil
        }
        let text = fromComposer ? composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            : (sendText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let files = sendFiles ?? (fromComposer ? pendingFiles : [])
        guard let key = chat ?? current, let c = chats.convs[key], !(text.isEmpty && files.isEmpty && sticker == nil) else { return nil }
        guard connected else {
            showFlash("Not connected to Signal.", seconds: 5)
            return nil
        }
        guard !isSendLocked(key) else { return nil } // message request, blocked chat or left group
        if fromComposer && linkDraft.isPending(for: text) { // the link preview is still loading
            deferSendForLinkPreview()
            return nil
        }
        // The reply being written belongs to the open chat.
        // (A message sent for someone else, an agent's note or a sticker sent as a picture, is no reply.)
        let usesReply = key == current && (fromComposer || sticker != nil)
        let quote = usesReply ? replyQuote : Quote(), gifAnalytics = fromComposer ? pendingGifAnalyticsUrl : nil
        let voiceNote = voiceNoteNext && fromComposer
        if fromComposer { voiceNoteNext = false }
        // View Once: exactly one photo or video, no text (like the official clients).
        let viewOnce = viewOnceNext && fromComposer && files.count == 1 && text.isEmpty
            && ["image/", "video/"].contains { Media.mimeType(forFile: files[0]).hasPrefix($0) }
        if fromComposer { viewOnceNext = false }

        var p: JSON = [:]
        let formatted = parseMarkdownStyles(text) // **bold**, _italic_, ~strike~, `mono`, ||spoiler||
        if !text.isEmpty { p["message"] = formatted.text }
        if !formatted.styles.isEmpty { p["textStyle"] = formatted.styles.map(\.cliString) }
        let mentions = c.isGroup ? resolveMentions(text: formatted.text, candidates: mentionCandidates(key)) : []
        if !mentions.isEmpty { p["mention"] = mentions.map { "\($0.start):\($0.length):\($0.uuid)" } }
        var atts: [Attachment] = []
        for f in files {
            var a = Attachment()
            a.path = f
            a.filename = (f as NSString).lastPathComponent
            a.size = ((try? FileManager.default.attributesOfItem(atPath: f))?[.size] as? NSNumber)?.int64Value ?? 0
            a.contentType = Media.mimeType(forFile: f)
            if a.isImage, let data = FileManager.default.contents(atPath: f) {
                if let (w, h) = MediaDecode.orientedSize(data) ?? Media.pixelSize(data) {
                    a.width = w
                    a.height = h
                }
            }
            atts.append(a)
        }
        let staged = Media.stageForBackend(files)
        if !files.isEmpty { p["attachments"] = staged.paths }
        if voiceNote { p["voiceNote"] = true }
        if viewOnce { p["viewOnce"] = true }
        if let sticker { p["sticker"] = "\(sticker.stickerPackId):\(sticker.stickerId)" }
        if quote.valid && !quote.authorKey.isEmpty {
            p["quoteTimestamp"] = quote.id
            p["quoteAuthor"] = quote.authorKey
            p["quoteMessage"] = quote.text
        }
        let linkPreview = viewOnce ? nil : linkPreviewForSend(text: text, stageDir: staged.dir)
        if let linkPreview { p.merge(linkPreview.params) { $1 } }
        addRecipient(&p, c)

        // Insert a temporary local message before waiting for signal-cli. It is kept out of
        // the encrypted history until the send succeeds, so a failed send leaves no stale record.
        var preview = Message()
        preview.ts = nowMs()
        while chats.findMessage(chats.convs[key]!, ts: preview.ts, authors: []) != nil { preview.ts += 1 }
        preview.orderTs = max(preview.ts, (chats.convs[key]!.msgs.last?.sortTs ?? 0) + 1)
        preview.text = formatted.text
        preview.textStyles = formatted.styles
        preview.mentions = mentions
        preview.outgoing = true
        preview.authorKey = account
        if c.isGroup { preview.sentToKeys = groupRecipientKeys(key) }
        preview.expiresInSeconds = c.expirationSeconds
        preview.quote = quote
        preview.attachments = sticker.map { [$0] } ?? atts
        preview.viewOnce = viewOnce
        if let linkPreview { preview.linkPreview = linkPreview.preview }

        let pendingId = UUID().uuidString
        var pending = PendingSend()
        pending.conversationKey = key
        pending.temporaryTimestamp = preview.ts
        pending.message = preview
        chats.pendingSends[pendingId] = pending
        chats.convs[key]!.insertSorted(preview)

        if fromComposer {
            composerText = ""
            pendingFiles = []
            linkDraft.reset()
        }
        if usesReply { replyQuote = Quote() }
        composerTypingReset()
        if !files.isEmpty { showFlash("Sending …", seconds: 120) }
        scrollToMessage(index: chats.convs[key]!.msgs.firstIndex { $0.id == preview.id } ?? 0)

        let previewId = preview.id
        return Task { [p] () -> String? in
            var params = p
            if !files.isEmpty { params["attachments"] = await Media.prepareForSending(staged.paths, in: staged.dir) }
            var result: Any?
            var err: String?
            do { result = try await cli.call("send", params) } catch { err = error.localizedDescription }
            try? FileManager.default.removeItem(at: staged.dir)
            guard let pendingNow = chats.pendingSends[pendingId] else { return err }

            if let err, !pendingNow.echoReceived {
                // Like Signal Desktop: the message stays in the chat, marked failed, with Retry / Delete.
                if let rec = chats.failPendingSend(pendingId) { persist(rec) }
                listChanged()
                noteSendFailure(err, messageId: previewId, chat: key)
                return err
            }

            clearFlash()
            // An outgoing envelope is stronger evidence than a failed/late RPC response.
            // The preview is already confirmed and persisted in that case.
            if pendingNow.echoReceived {
                chats.pendingSends.removeValue(forKey: pendingId)
            } else {
                var ts = jsonInt64(jsonObject(result)["timestamp"])
                if ts <= 0 { ts = nowMs() }
                persist(chats.finalizePendingSend(pendingId, timestamp: ts))
                listChanged()
            }
            registerGiphyAnalytics(gifAnalytics)
            if pendingGifAnalyticsUrl == gifAnalytics { pendingGifAnalyticsUrl = nil }
            return nil
        }
    }

    // MARK: Editing

    func startEdit(_ id: String) {
        guard let c = currentConversation, let (_, m) = message(withId: id) else { return }
        guard m.canEdit(nowMs: nowMs()) else {
            showFlash("This message can no longer be edited (3 hours / 10 edits).", seconds: 6)
            return
        }
        if editKey.isEmpty { editDraft = composerText } // keep an already running edit's draft
        editKey = c.key
        editTs = m.ts
        composerText = markdownSource(text: m.text, styles: m.textStyles)
        composerCursorToEnd += 1
        composerFocusRequest += 1
    }

    /// ↑ in an empty composer edits the last own message.
    func editLastMessage() -> Bool {
        guard composerText.isEmpty, editKey.isEmpty, pendingFiles.isEmpty, let c = currentConversation else { return false }
        guard let m = c.msgs.last(where: { $0.outgoing && $0.authorKey == account && !$0.sendFailed && !chats.isPendingPreview(c.key, ts: $0.ts) })
        else { return false }
        startEdit(m.id)
        return !editKey.isEmpty // false when the message can no longer be edited
    }

    func cancelEdit(restoreDraft: Bool = true) {
        guard !editKey.isEmpty else { return }
        editKey = ""
        editTs = 0
        if restoreDraft {
            composerText = editDraft
            composerCursorToEnd += 1
        }
        editDraft = ""
    }

    private func sendEdit(_ text: String) {
        guard let c = chats.convs[editKey], let i = chats.findMessage(c, ts: editTs, authors: [account]) else {
            cancelEdit()
            return
        }
        let m = c.msgs[i]
        if text.isEmpty {
            showFlash("A message cannot be empty.", seconds: 6)
            return
        }
        let formatted = parseMarkdownStyles(text)
        if formatted.text == m.text && Set(formatted.styles) == Set(m.textStyles) { // nothing changed
            cancelEdit()
            return
        }
        guard m.canEdit(nowMs: nowMs()) else {
            showFlash("This message can no longer be edited (3 hours / 10 edits).", seconds: 6)
            cancelEdit()
            return
        }
        // signal-cli: `send --edit-timestamp <ts>`; the target is the latest revision the peers know.
        // Mentions whose text was not touched stay mentions.
        let units = Array(formatted.text.utf16), oldUnits = Array(m.text.utf16)
        let keptMentions = m.mentions.filter { r in
            r.start >= 0 && r.start + r.length <= units.count && r.start + r.length <= oldUnits.count && !r.uuid.isEmpty
                && units[r.start..<(r.start + r.length)] == oldUnits[r.start..<(r.start + r.length)]
        }
        var p: JSON = ["message": formatted.text, "editTimestamp": m.latestTs]
        if !formatted.styles.isEmpty { p["textStyle"] = formatted.styles.map(\.cliString) }
        if !keptMentions.isEmpty { p["mention"] = keptMentions.map { "\($0.start):\($0.length):\($0.uuid)" } }
        if m.quote.valid && !m.quote.authorKey.isEmpty { // an edit keeps the reply it belongs to
            p["quoteTimestamp"] = m.quote.id
            p["quoteAuthor"] = m.quote.authorKey
            p["quoteMessage"] = m.quote.text
        }
        // Like the official clients: the preview stays when its link is still in the edited text.
        let keptPreview = m.linkPreview.isValid && formatted.text.contains(m.linkPreview.url) ? m.linkPreview : LinkPreview()
        if keptPreview.isValid {
            let image = keptPreview.imageThumb.isEmpty ? nil : (try? Media.writeTemp(keptPreview.imageThumb, name: "preview.jpg"))?.path
            p.merge(LinkPreviews.sendParams(keptPreview, imagePath: image)) { $1 }
        }
        addRecipient(&p, c)
        let key = c.key, origTs = m.ts
        Task { [p] in
            do {
                let res = try await cli.call("send", p)
                clearFlash()
                var ts = jsonInt64(jsonObject(res)["timestamp"])
                if ts <= 0 { ts = nowMs() }
                if let rec = chats.applyEdit(key, targetTs: origTs, authors: [account], text: formatted.text, newTs: ts,
                                       styles: formatted.styles, mentions: keptMentions, linkPreview: keptPreview) { persist(rec) }
                if editKey == key && editTs == origTs { cancelEdit(restoreDraft: true) }
            } catch {
                // stay in edit mode with the typed text so nothing is lost
                showFlash("Editing failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Reactions, deletion

    func sendReaction(_ id: String, _ emoji: String) {
        guard let c = currentConversation, let (_, m) = message(withId: id), MessageSelectionRules.canInteract(m),
              !chats.isPendingPreview(c.key, ts: m.ts) else { return }
        let author = chats.effectiveAuthor(c, m)
        let previous = m.reactions[account] ?? ""
        let remove = previous == emoji // same emoji again = take it back; another emoji replaces it
        var p: JSON = ["emoji": emoji, "targetAuthor": author, "targetTimestamp": m.latestTs, "remove": remove]
        addRecipient(&p, c)
        let key = c.key, ts = m.ts
        // Shown at once; persisted once signal-cli has sent it, taken back if it could not.
        guard let rec = chats.applyReaction(key, ts: ts, authors: [author], reactor: account, emoji: remove ? "" : emoji) else { return }
        Task { [p] in
            do {
                try await cli.call("sendReaction", p)
                persist(rec)
            } catch {
                _ = chats.applyReaction(key, ts: ts, authors: [author], reactor: account, emoji: previous)
                showFlash("Reaction failed: \(error.localizedDescription)", seconds: 8)
            }
        }
    }

    func deleteMessage(_ id: String) async {
        guard let c = currentConversation, let (_, m) = message(withId: id) else { return }
        if chats.isPendingPreview(c.key, ts: m.ts) {
            showFlash("Wait until the message has finished sending before deleting it.", seconds: 6)
            return
        }
        let forEveryone = MessageSelectionRules.canDeleteForEveryone(m, now: nowMs())
        let r = await Dialogs.ask("Delete message",
                                  forEveryone ? "Delete this message from this device or for everyone?" : "Delete this message from this device?",
                                  buttons: forEveryone ? ["Delete for me", "Delete for everyone"] : ["Delete for me"],
                                  style: .warning, cancel: true, destructive: forEveryone ? [0, 1] : [0])
        let key = c.key, ts = m.ts
        if r == 0 {
            removeMessage(key, ts: ts)
            return
        }
        guard r == 1 else { return }
        var p: JSON = ["targetTimestamp": ts]
        if c.isGroup { p["groupIds"] = [String(key.dropFirst(2))] } else { p["recipients"] = [chats.resolveKey(key)] }
        do {
            try await cli.call("remoteDelete", p)
            // Like the official clients: a placeholder stays where the message was.
            if applyDelete(key, ts: ts, authors: []) { showFlash("Message deleted for everyone.", seconds: 5) }
        } catch {
            showFlash("Could not delete message for everyone: \(error.localizedDescription)")
        }
    }

    @discardableResult
    private func removeMessage(_ key: String, ts: Int64) -> Bool {
        guard let c = chats.convs[key], let i = chats.findMessage(c, ts: ts, authors: []) else { return false }
        let removed = chats.convs[key]!.msgs.remove(at: i)
        syncDeleteForMe(key, [removed])
        if editKey == key && editTs == removed.ts { cancelEdit() }
        rewriteAll { [weak self] error in
            guard let error, let self else { return }
            // The file still holds the message: show it again.
            if chats.convs[key] != nil, chats.findMessage(chats.convs[key]!, ts: ts, authors: []) == nil {
                _ = chats.convs[key]!.insertSorted(removed)
                updateSearch()
            }
            showFlash("Could not remove message from history: \(error.localizedDescription)")
        }
        updateSearch()
        return true
    }

    /// Delete for everyone (ours or the author's): the message turns into a placeholder.
    @discardableResult
    func applyDelete(_ key: String, ts: Int64, authors: [String]) -> Bool {
        guard let c = chats.convs[key], let i = chats.findMessage(c, ts: ts, authors: authors) else { return false }
        if editKey == key && editTs == c.msgs[i].ts && !c.msgs[i].deleted { cancelEdit() }
        guard let rec = chats.applyDelete(key, targetTs: ts, authors: authors) else { return false }
        // Rewrite instead of append: the old ciphertext of the message must not stay in the file.
        rewriteAll { [weak self] error in
            guard let error, let self else { return }
            showFlash("Could not remove message from history: \(error.localizedDescription)")
            persist(rec) // at least keep the placeholder after a restart
        }
        updateSearch()
        return true
    }

    // MARK: - Attachments

    /// Queue files for the next message (attach button, drag & drop, paste).
    func addPendingFiles(_ paths: [String]) {
        for f in paths {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: f, isDirectory: &isDir), !isDir.boolValue,
                  FileManager.default.isReadableFile(atPath: f) else { continue }
            let size = ((try? FileManager.default.attributesOfItem(atPath: f))?[.size] as? NSNumber)?.int64Value ?? 0
            if size > Media.maxAttachment {
                Task { await Dialogs.warn("Attach files", "“\((f as NSString).lastPathComponent)” is larger than 100 MB, the limit for Signal attachments.") }
                continue
            }
            let abs = (f as NSString).standardizingPath
            if !pendingFiles.contains(abs) { pendingFiles.append(abs) }
        }
        composerFocusRequest += 1
    }

    func chooseAttachments() {
        let panel = NSOpenPanel()
        panel.title = "Attach files"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { addPendingFiles(panel.urls.map(\.path)) }
    }

    /// Files or an image (e.g. a screenshot) from drag & drop / the clipboard -> pending attachments.
    /// Returns false if there was nothing to attach (normal text paste continues then).
    func attach(from pb: NSPasteboard) -> Bool {
        // 1. files (copied in Finder, dropped, or a screenshot tool that saved a file)
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            addPendingFiles(urls.map(\.path))
            return true
        }
        // 2. raw image data (screenshot copied to the clipboard). If there is real text as well
        //    (e.g. copied from a document), the text wins.
        let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard text.isEmpty, let image = NSImage(pasteboard: pb), let png = Media.pngData(image) else { return false }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        do {
            let url = try Media.writeTemp(png, name: "pasted-\(f.string(from: Date())).png")
            addPendingFiles([url.path])
            return true
        } catch {
            showFlash("The image from the clipboard could not be used.", seconds: 8)
            return false
        }
    }

    func attachmentToken(_ m: Message, _ i: Int) -> String { "\(m.id)#\(i)" }

    func fetchThumbnails(_ key: String, ts: Int64, author: String, attempt: Int = 0) {
        guard let c = chats.convs[key], let mi = chats.findMessage(c, ts: ts, authors: [author]) else { return }
        let m = c.msgs[mi]
        if m.viewOnce { return } // View Once media never gets a stored preview
        if m.longTextAttachmentIndex != nil { loadLongText(key, ts: ts, author: author) }
        fetchLinkPreviewThumbnail(key, ts: ts, author: author, attempt: attempt)
        // Pictures are shown from the original file when they come into view (MediaDisplay.swift); no copy
        // is kept in the history.
    }

    func fetchAttachmentData(_ key: String, _ att: Attachment) async throws -> Data {
        if !att.path.isEmpty, let d = FileManager.default.contents(atPath: att.path) { return d }
        if !att.encPath.isEmpty { return try await Task.detached { try DesktopImport.data(att) }.value }
        if let url = Self.backendAttachmentURL(att),
           let d = try? await Task.detached(operation: { try Data(contentsOf: url, options: .mappedIfSafe) }).value, !d.isEmpty { return d }
        guard !att.id.isEmpty, let c = chats.convs[key] else { throw RpcError("The attachment is no longer available.") }
        var p: JSON = ["id": att.id]
        addRecipient(&p, c)
        let res = try await cli.call("getAttachment", p)
        return Data(base64Encoded: jsonString(jsonObject(res)["data"])) ?? Data()
    }

    /// Animated GIFs: the stored preview is a still image, so the original is fetched on demand.
    func loadAnimatedGif(_ m: Message, _ i: Int) {
        guard let key = current, i < m.attachments.count else { return }
        let att = m.attachments[i]
        let token = attachmentToken(m, i)
        guard att.isGif, att.size <= Media.maxThumbSource, animatedGifs[token] == nil, !gifPending.contains(token) else { return }
        gifPending.insert(token)
        Task {
            defer { gifPending.remove(token) }
            if let data = try? await fetchAttachmentData(key, att), !data.isEmpty { animatedGifs[token] = data }
        }
    }

    /// A click on an attachment, following `AttachmentPolicy`: audio, video and images are shown by the app,
    /// files that can run code are never opened (only saved), everything else is opened after confirmation.
    func openAttachment(_ m: Message, _ i: Int) {
        guard let key = current, i < m.attachments.count else { return }
        let att = m.attachments[i]
        if (att.isAudio || att.isVideo)
            && AttachmentPolicy.classify(filename: att.filename, contentType: att.contentType, isMedia: true) == .risky {
            Task { await confirmAttachment(m, i, att, policy: .risky, data: nil) }
            return
        }
        if att.isAudio {
            toggleAudio(m, i)
            return
        }
        if att.isVideo {
            let token = attachmentToken(m, i)
            if videoURLs[token] != nil || videoLoading.contains(token) { return }
            videoLoading.insert(token)
            Task {
                defer { videoLoading.remove(token) }
                do {
                    videoURLs[token] = try await videoFile(key, att, token: token)
                } catch {
                    showFlash("Video playback failed: \(error.localizedDescription)")
                }
            }
            return
        }
        showFlash("Loading attachment …", seconds: 60)
        Task {
            defer { clearFlash() }
            let data: Data
            do {
                data = try await fetchAttachmentData(key, att)
            } catch {
                if att.isImage && !att.thumb.isEmpty { // fall back to the stored preview
                    ImageViewerWindow.show(data: att.thumb, title: att.filename)
                } else {
                    await Dialogs.warn("Attachment", error.localizedDescription)
                }
                return
            }
            let name = attachmentFileName(att)
            let decoded = att.isImage && NSImage(data: data) != nil
            let policy = AttachmentPolicy.classify(filename: name, contentType: att.contentType, isMedia: decoded)
            if policy == .inApp {
                openMediaViewer(m, i, data: data)
                return
            }
            clearFlash()
            await confirmAttachment(m, i, att, policy: policy, data: data)
        }
    }

    /// The name a file attachment is written under (the sender's name without any directories).
    private func attachmentFileName(_ att: Attachment) -> String {
        let name = (att.filename as NSString).lastPathComponent
        return name.isEmpty ? "attachment." + Media.preferredSuffix(forMime: att.contentType) : name
    }

    /// The dialog in front of every file that is not shown by the app itself. Risky files only offer "Save …".
    private func confirmAttachment(_ m: Message, _ i: Int, _ att: Attachment, policy: AttachmentPolicy, data: Data?) async {
        let name = attachmentFileName(att)
        let save = { [self] in
            if let data { presentSavePanel(data: data, filename: name) } else { saveAttachment(m, i) }
        }
        if policy == .risky {
            let r = await Dialogs.ask("“\(name)” can run programs on your Mac",
                                      "For your safety, Corvus never opens files of this type. You can save it and check it first.",
                                      buttons: ["Save …"], style: .warning, cancel: true)
            if r == 0 { save() }
            return
        }
        let r = await Dialogs.ask("Open “\(name)”?",
                                  "Files from others can contain malware. Only open files you expected to receive.",
                                  buttons: ["Open", "Save …"], cancel: true)
        switch r {
        case 0:
            guard let data else { return }
            do {
                NSWorkspace.shared.open(try Media.writeAttachmentTemp(data, name: name))
            } catch {
                await Dialogs.warn("Attachment", "The file could not be written.")
            }
        case 1: save()
        default: break
        }
    }

    func saveAttachment(_ m: Message, _ i: Int) {
        guard let key = current, i < m.attachments.count else { return }
        let att = m.attachments[i]
        showFlash("Loading attachment …", seconds: 60)
        Task {
            let data: Data
            do { data = try await fetchAttachmentData(key, att) } catch {
                clearFlash()
                await Dialogs.warn("Attachment", error.localizedDescription)
                return
            }
            clearFlash()
            presentSavePanel(data: data, filename: (att.filename as NSString).lastPathComponent)
        }
    }

    func copyImageAttachment(_ m: Message, _ i: Int) {
        guard let key = current, i < m.attachments.count else { return }
        let att = m.attachments[i]
        Task {
            do {
                ImageClipboard.copy(data: try await fetchAttachmentData(key, att), image: nil)
                showFlash("Image copied", seconds: 2)
            } catch {
                await Dialogs.warn("Attachment", error.localizedDescription)
            }
        }
    }

    /// Saved files are marked as downloaded, so Gatekeeper checks them when they are opened later.
    private func presentSavePanel(data: Data, filename: String) {
        let panel = NSSavePanel()
        panel.title = "Save attachment"
        panel.nameFieldStringValue = filename
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url)
            Media.quarantine(url)
        } catch {
            Task { await Dialogs.warn("Attachment", "The file could not be written.") }
        }
    }

    // MARK: - Avatars

    func avatarImage(_ c: Conversation) -> NSImage {
        avatars[c.key] ?? Media.placeholderAvatar(key: c.key, title: c.title)
    }

    /// Avatars are needed for the contact list and for notifications (unless those hide the sender).
    private var avatarsWanted: Bool {
        appearance.showAvatars || (notify.notifications && notify.content != .hidden)
    }

    func fetchMissingAvatars() {
        guard avatarsWanted else { return }
        // The backend keeps the pictures as files: read them directly (all at once, also before it has
        // started) instead of asking for each one over JSON-RPC.
        if FileManager.default.fileExists(atPath: Self.avatarDir.path) {
            loadLocalAvatars()
            return
        }
        // Only while connected (otherwise the request would just fail and never be retried).
        guard cli.isRunning else { return }
        for key in chats.convs.keys {
            if avatarInFlight >= 4 { return } // continues when a request finishes
            if avatarTried.contains(key) || avatarBusy.contains(key) { continue }
            fetchAvatar(key)
        }
    }

    nonisolated static let avatarDir: URL = SignalDataDir.avatars() // looked up once: asked on every list change

    /// The backend's file names (as signal-cli's): "contact-<number|uuid>" (address book), "profile-<number|uuid>" (own picture)
    /// and "group-<group id, URL-safe base64>".
    nonisolated static func avatarFileNames(key: String, isGroup: Bool) -> [String] {
        if isGroup {
            let id = String(key.dropFirst(2)).replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            return ["group-" + id]
        }
        return ["contact-" + key, "profile-" + key]
    }

    private func loadLocalAvatars(only keys: [String]? = nil) {
        let wanted = (keys ?? Array(chats.convs.keys)).filter { !avatarTried.contains($0) && !avatarBusy.contains($0) }
        guard !wanted.isEmpty else { return }
        let jobs = wanted.compactMap { k in chats.convs[k].map { (k, $0.isGroup) } }
        for (k, _) in jobs {
            avatarTried.insert(k)
            avatarBusy.insert(k)
            avatarFetchedMs[k] = nowMs()
        }
        Task {
            let found: [(String, Int, NSImage?)] = await Task.detached(priority: .userInitiated) {
                let dir = AppModel.avatarDir
                return jobs.map { key, isGroup in
                    for name in AppModel.avatarFileNames(key: key, isGroup: isGroup) where !name.contains("..") {
                        if let found = AvatarThumbs.avatar(file: dir.appendingPathComponent(name)) {
                            return (key, found.stamp, found.image)
                        }
                    }
                    return (key, 0, nil)
                }
            }.value
            for (key, digest, img) in found {
                avatarBusy.remove(key)
                if let img {
                    if avatarDigest[key] != digest || avatars[key] == nil {
                        avatarDigest[key] = digest
                        avatars[key] = img
                    }
                } else if avatars[key] != nil {
                    avatars.removeValue(forKey: key)
                    avatarDigest.removeValue(forKey: key)
                }
            }
        }
    }

    private func refreshAvatar(_ key: String) {
        guard avatarsWanted, !avatarBusy.contains(key) else { return }
        if nowMs() - (avatarFetchedMs[key] ?? 0) < 60_000 { return } // a burst of messages is one request
        if FileManager.default.fileExists(atPath: Self.avatarDir.path) {
            avatarTried.remove(key)
            loadLocalAvatars(only: [key])
            return
        }
        guard cli.isRunning else { return }
        fetchAvatar(key)
    }

    private func fetchAvatar(_ key: String) {
        guard let c = chats.convs[key] else { return }
        avatarTried.insert(key)
        avatarBusy.insert(key)
        avatarFetchedMs[key] = nowMs()
        avatarInFlight += 1
        let gen = connectGen
        Task {
            func dataOf(_ params: JSON) async -> Data {
                guard let res = try? await cli.call("getAvatar", params) else { return Data() }
                return Data(base64Encoded: jsonString(jsonObject(res)["data"])) ?? Data()
            }
            var data: Data
            if c.isGroup {
                data = await dataOf(["groupId": String(key.dropFirst(2))])
            } else {
                // Contact avatar first (set in the address book), then the person's own profile picture.
                data = await dataOf(["contact": key])
                if data.isEmpty { data = await dataOf(["profile": key]) }
            }
            guard gen == connectGen else { return } // reconnect in between: everything restarts anyway
            avatarInFlight = max(0, avatarInFlight - 1)
            avatarBusy.remove(key)
            if let img = data.isEmpty ? nil : NSImage(data: data) {
                let digest = data.hashValue
                if avatarDigest[key] != digest || avatars[key] == nil { // same picture: nothing to redraw
                    avatarDigest[key] = digest
                    avatars[key] = Media.roundAvatar(img)
                }
            } else if avatars[key] != nil {
                // The contact removed the picture: back to the letter placeholder.
                avatars.removeValue(forKey: key)
                avatarDigest.removeValue(forKey: key)
            }
            fetchMissingAvatars()
        }
    }

    // MARK: - Settings

    func applyAppearance(_ a: Appearance) {
        appearance = a
        a.save()
        fetchMissingAvatars()
    }

    func applyNotifications(_ n: NotificationSettings) {
        notify = n
        n.save()
        if n.notifications { Task { _ = await notifier.requestAuthorization() } }
    }

    // MARK: - Profile

    /// The own profile picture: the backend's avatar file, else asked over JSON-RPC.
    func ownAvatar() async -> NSImage? {
        guard !account.isEmpty, !account.contains("/") else { return nil }
        let file = Self.avatarDir.appendingPathComponent("profile-" + account)
        var data = (try? Data(contentsOf: file)) ?? Data()
        if data.isEmpty, cli.isRunning, let res = try? await cli.call("getAvatar", ["profile": account]) {
            data = Data(base64Encoded: jsonString(jsonObject(res)["data"])) ?? Data()
        }
        return data.isEmpty ? nil : NSImage(data: data).map { Media.roundAvatar($0, size: 128) }
    }

    // MARK: - GIPHY

    static let giphyDashboard = URL(string: "https://developers.giphy.com/dashboard/")!

    /// The saved GIPHY API key ("" when none is set).
    func loadGiphyApiKey() throws -> String { try GiphyApiKeyStore.load() }

    /// Saves the key (empty removes it); returns an error message on failure.
    func saveGiphyApiKey(_ key: String) -> String? {
        do {
            try GiphyApiKeyStore.save(key)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func sendGif(url: URL, analytics: URL?) {
        guard let key = current, url.scheme == "https" else {
            showFlash("The selected GIF could not be downloaded.", seconds: 8)
            return
        }
        showFlash("Downloading GIF …", seconds: 60)
        Task {
            var req = URLRequest(url: url)
            req.setValue("corvus", forHTTPHeaderField: "User-Agent")
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty, Int64(data.count) <= Media.maxAttachment else {
                    throw RpcError("unexpected response")
                }
                guard current == key else {
                    showFlash("GIF sending cancelled because the active conversation changed.", seconds: 8)
                    return
                }
                let file = try Media.writeTemp(data, name: "giphy-\(UUID().uuidString).gif")
                clearFlash()
                pendingGifAnalyticsUrl = analytics
                addPendingFiles([file.path])
                sendMessage()
            } catch {
                showFlash("Could not download the selected GIF: \(error.localizedDescription)")
            }
        }
    }

    private func registerGiphyAnalytics(_ url: URL?) {
        guard let url, url.scheme == "https" else { return }
        var req = URLRequest(url: url)
        req.setValue("corvus", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: - About

    func showAbout() {
        let credits = NSMutableAttributedString(
            string: "Signal client for macOS.\n\n"
                + "Signal backend: \(SignalBackend.binaryName) \(version)\nData: \(cli.dataDir.path)\n\n"
                + "Chat history (encrypted): \(AppPaths.historyPath)",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits, .applicationName: "Corvus"])
        HiddenMode.activateApp()
    }
}
