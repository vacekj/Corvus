#if DEBUG
import AppKit
import CorvusCore
import SwiftUI

/// Debug builds only: a tiny command channel for unattended UI checks against tests/mock-signal-cli.py.
/// Set SIGNAL_CLI_MAC_DEBUG_COMMANDS=<file>; every line appended to it is executed:
///   open <conversation key> | type <text> | send | reply-last | react-last <emoji> | edit-last <text>
///   search <text> | archived on|off | view-image | play-video [viewer] | copy-image | clipboard <file> | snapshot <png path> | quit
@MainActor
enum DebugHooks {
    private static var offset: UInt64 = 0
    /// Messages that got past the catch-up silence in alertIncoming (sound / notification attempts).
    static var alertCount = 0
    private static var timer: Timer?

    static func start(_ model: AppModel) {
        guard let path = ProcessInfo.processInfo.environment["SIGNAL_CLI_MAC_DEBUG_COMMANDS"] else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            MainActor.assumeIsolated { poll(path, model) }
        }
    }

    private static func poll(_ path: String, _ model: AppModel) {
        guard let h = FileHandle(forReadingAtPath: path) else { return }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        let data = h.readDataToEndOfFile()
        guard let nl = data.lastIndex(of: 0x0A) else { return }
        let chunk = data[data.startIndex...nl]
        offset += UInt64(chunk.count)
        for line in String(decoding: chunk, as: UTF8.self).split(separator: "\n") {
            run(String(line), model)
        }
    }

    private static func run(_ line: String, _ model: AppModel) {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        let last = model.currentConversation?.msgs.last
        FileHandle.standardError.write(Data("debug: \(line)\n".utf8))
        switch parts.first ?? "" {
        case "open": model.openConversation(arg)
        case "type": model.composerText = arg; model.composerEdited() // as if typed
        case "send": model.sendMessage()
        case "reply-last": if let last { model.startReply(last.id) }
        case "react-last": if let last { model.sendReaction(last.id, arg) }
        case "edit-last":
            if model.editLastMessage() {
                model.composerText = arg
                model.sendMessage()
            }
        case "search":
            model.openSearch()
            model.searchText = arg
        case "archived": model.showArchived = arg == "on"
        case "sticker":
            let k = arg.split(separator: ":").map(String.init)
            if k.count == 2, let id = Int(k[1]) { model.sendSticker(packId: k[0], stickerId: id) }
        case "poll":
            // poll <question>|<option>|<option>…
            let f = arg.split(separator: "|").map(String.init)
            if f.count >= 3 { model.createPoll(question: f[0], options: Array(f.dropFirst()), allowMultiple: true) }
        case "vote-last": if let last { model.votePoll(last.id, options: arg.split(separator: ",").compactMap { Int($0) }) }
        case "gallery": model.galleryShown = arg != "off"
        case "stories": model.storiesShown = arg != "off"
        case "safety": model.safetyNumberKey = arg.isEmpty ? nil : arg
        case "forward-last": if let last { model.forward(messageId: last.id, to: [arg]) }
        case "forward-sheet": model.forwardMessageId = arg == "off" ? nil : last?.id
        case "viewonce":
            if let m = model.currentConversation?.msgs.first(where: { $0.viewOnce && !$0.viewOnceConsumed }) { model.openViewOnce(m.id) }
        case "poll-sheet": model.pollComposerShown = arg != "off"
        case "callevent":
            if let d = arg.data(using: .utf8), let o = (try? JSONSerialization.jsonObject(with: d)) as? JSON { model.onCallEvent(o) }
        case "accept": if let k = model.current { model.acceptRequest(k) }
        case "block": if let k = model.current { Task { await model.setBlocked(k, arg != "off") } }
        case "group-info", "info": model.infoPanelShown = arg != "off"
        case "new-group": model.newGroupShown = arg != "off"
        case "view-image":
            if let m = model.currentConversation?.msgs.last(where: { $0.attachments.contains(where: \.isImage) }),
               let i = m.attachments.firstIndex(where: \.isImage) { model.openMediaViewer(m, i) }
        case "play-video":
            // play-video [viewer]: the last video of the open chat, inline or in the media viewer
            if let m = model.currentConversation?.msgs.last(where: { $0.attachments.contains(where: \.isVideo) }),
               let i = m.attachments.firstIndex(where: \.isVideo) {
                if arg == "viewer" { model.openMediaViewer(m, i) } else { model.openAttachment(m, i) }
            }
        case "player-state":
            // player-state <file>: the media viewer's player: item status (1 ready, 2 failed), seconds, rate
            let p = ImageViewerWindow.shared.item?.player, item = p?.currentItem
            let line = "status=\(item?.status.rawValue ?? -1) time=\(String(format: "%.2f", p?.currentTime().seconds ?? -1)) "
                + "duration=\(String(format: "%.2f", item?.duration.seconds ?? -1)) rate=\(p?.rate ?? -1) "
                + "error=\(item?.error?.localizedDescription ?? "none")\n"
            try? line.write(toFile: arg, atomically: true, encoding: .utf8)
        case "copy-image": ImageViewerWindow.shared.copyCurrent()
        case "clipboard":
            // One line per pasteboard type: "<type> <byte count>".
            let item = ImageClipboard.pasteboard.pasteboardItems?.first
            let lines = (item?.types ?? []).map { "\($0.rawValue) \(item?.data(forType: $0)?.count ?? 0)" }
            try? (lines.joined(separator: "\n") + "\n").write(toFile: arg, atomically: true, encoding: .utf8)
        case "snapshot": snapshot(to: arg)
        case "table-dump": try? MessageTableController.debugDump().write(toFile: arg, atomically: true, encoding: .utf8)
        case "window-size":
            // window-size <width>x<height>: resizes the main window (keeps its top left corner)
            let wh = arg.split(separator: "x").compactMap { Double($0) }
            if wh.count == 2, let w = MainWindowTracker.shared.window {
                var f = w.frame
                f.origin.y += f.height - wh[1]
                f.size = NSSize(width: wh[0], height: wh[1])
                w.setFrame(f, display: true)
            }
        case "agents": model.agentAccess.enabled = arg != "off"
        case "counts":
            // counts <file>: messages and unread per chat, alerts so far, catch-up state
            var lines = model.chats.convs.values.sorted { $0.key < $1.key }.map { "\($0.key) msgs=\($0.msgs.count) unread=\($0.unread)" }
            lines.append("alerts=\(alertCount) catchingUp=\(model.catchingUp) buffered=\(model.earlyEnvelopes.count)")
            try? (lines.joined(separator: "\n") + "\n").write(toFile: arg, atomically: true, encoding: .utf8)
        case "agent-panel":
            // agent-panel allow | deny | all | select <key> | snapshot <png>
            guard let p = AgentPanel.current else { break }
            let a = arg.split(separator: " ", maxSplits: 1).map(String.init)
            switch a.first ?? "" {
            case "allow": p.state.decide(true)
            case "deny": p.state.decide(false)
            case "all": p.state.allChats = true
            case "select": if a.count > 1 { p.state.selected.insert(a[1]) }
            case "snapshot": if a.count > 1 { write(p.panel, a[1]) }
            default: break
            }
        case "agent-settings":
            // Renders Settings → Agents into a PNG.
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            w.alphaValue = 0
            w.contentView = NSHostingView(rootView: AgentSettings().environment(model).font(TypeScale.body))
            w.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                write(w, arg)
                w.orderOut(nil)
            }
        case "text-views":
            // text-views <file>: classes (with superclasses) of the text views in the main window
            var out = Set<String>()
            func walk(_ v: NSView) {
                let name = String(describing: type(of: v))
                if name.localizedCaseInsensitiveContains("text") {
                    var chain = [name], c: AnyClass? = class_getSuperclass(type(of: v))
                    while let k = c, chain.count < 6 { chain.append(String(describing: k)); c = class_getSuperclass(k) }
                    out.insert(chain.joined(separator: " < "))
                }
                v.subviews.forEach(walk)
            }
            if let v = MainWindowTracker.shared.window?.contentView { walk(v) }
            try? (out.sorted().joined(separator: "\n") + "\n").write(toFile: arg, atomically: true, encoding: .utf8)
        case "person-card":
            // person-card <key> <png> [about]: the person card of a group member
            let a = arg.split(separator: " ").map(String.init)
            guard a.count >= 2 else { break }
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            w.alphaValue = 0
            w.contentView = NSHostingView(rootView: debugPersonCard(key: a[0], about: a.count > 2).environment(model)
                .font(TypeScale.body).fixedSize().background(Color(nsColor: .windowBackgroundColor)))
            w.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                write(w, a[1])
                w.orderOut(nil)
            }
        case "sticker-picker":
            // sticker-picker <png> [query]: the composer's sticker picker
            let a = arg.split(separator: " ", maxSplits: 1).map(String.init)
            guard !a.isEmpty else { break }
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 430, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
            w.alphaValue = 0
            w.contentView = NSHostingView(rootView: StickerPicker(done: {}, initialQuery: a.count > 1 ? a[1] : "")
                .environment(model).font(TypeScale.body).background(Color(nsColor: .windowBackgroundColor)))
            w.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                write(w, a[0])
                w.orderOut(nil)
            }
        case "telegram-convert":
            // telegram-convert <webp|tgs|webm> <input file> <output png>: one Telegram sticker in Signal's format
            let a = arg.split(separator: " ").map(String.init)
            guard a.count == 3, let data = FileManager.default.contents(atPath: a[1]) else { break }
            _ = model.telegram // the helper renders Lottie, as in use
            let format: TelegramStickerSet.Format = a[0] == "tgs" ? .tgs : a[0] == "webm" ? .webm : .webp
            let s = TelegramStickerSet.Sticker(fileId: 0, emoji: "🙂", format: format, thumbnailFileId: nil, thumbnailIsStill: false)
            Task.detached {
                let t = CACurrentMediaTime()
                let out = TelegramStickerConverter.convert(s, data: data, thumbnail: nil)
                try? out?.data.write(to: URL(fileURLWithPath: a[2]))
                FileHandle.standardError.write(Data(String(format: "debug: telegram-convert %@ animated=%@ bytes=%d ms=%.0f\n", a[0],
                    out.map { $0.animated ? "yes" : "no" } ?? "failed", out?.data.count ?? 0, (CACurrentMediaTime() - t) * 1000).utf8))
            }
        case "telegram-connect":
            // telegram-connect [<api_id> <api_hash>]: signs in (the built-in credentials without arguments), with
            // anything stored kept in memory; the states go to the log
            let a = arg.split(separator: " ").map(String.init)
            if a.count == 2 {
                TelegramStickerSync.debugCredentials = [:]
                model.telegram.connect(apiId: a[0], apiHash: a[1])
            } else {
                TelegramStickerSync.debugCredentials = [TelegramKeychain.apiId: TelegramStickerSync.builtInApiId,
                                                       TelegramKeychain.apiHash: TelegramStickerSync.builtInApiHash]
                model.telegram.connect()
            }
            Task {
                var last = ""
                for _ in 0..<40 {
                    let now = "\(model.telegram.login)"
                    if now != last { FileHandle.standardError.write(Data("debug: telegram login \(now.prefix(80))\n".utf8)); last = now }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        case "settings-tab":
            // settings-tab <name> <png>: one tab of Settings (general, appearance, chats, notifications,
            // privacy, agents, telegram, profile, advanced)
            let a = arg.split(separator: " ").map(String.init)
            guard a.count == 2 else { break }
            let views: [String: AnyView] = [
                "general": AnyView(GeneralSettings()), "appearance": AnyView(AppearanceSettings()),
                "chats": AnyView(ChatFolderSettings()), "notifications": AnyView(NotificationSettingsView()),
                "privacy": AnyView(PrivacySettingsView()), "agents": AnyView(AgentSettings()),
                "telegram": AnyView(TelegramSettings()), "profile": AnyView(ProfileEditor()), "advanced": AnyView(AdvancedSettings()),
            ]
            guard let v = views[a[0]] else { break }
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
            w.alphaValue = 0
            w.contentView = NSHostingView(rootView: v.environment(model).font(TypeScale.body))
            w.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                write(w, a[1])
                w.orderOut(nil)
            }
        case "telegram-settings":
            // telegram-settings <png>: Settings → Telegram as it is now
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
            w.alphaValue = 0
            w.contentView = NSHostingView(rootView: TelegramSettings().environment(model).font(TypeScale.body))
            w.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                write(w, arg)
                w.orderOut(nil)
            }
        case "telegram-fake-set":
            // telegram-fake-set <id> <png files…>: a Telegram set in the picker without Telegram
            let a = arg.split(separator: " ").map(String.init)
            guard a.count >= 2 else { break }
            model.telegram.debugAddSet(id: a[0], title: "Fake " + a[0], pictures: a.dropFirst().compactMap { FileManager.default.contents(atPath: $0) })
        case "telegram-send":
            // telegram-send <set id> <index>: as a click on that sticker in the picker
            let a = arg.split(separator: " ").map(String.init)
            if a.count == 2, let i = Int(a[1]), let set = model.telegram.sets.first(where: { $0.id == a[0] }), let chat = model.current {
                model.telegram.send(set, i, to: chat)
            }
        case "telegram-pause": model.telegram.debugPause(Double(arg) ?? 0) // seconds of Signal's limit; 0 lifts it
        case "telegram-libs":
            // telegram-libs: whether TDLib and rlottie load
            let v = TelegramHelper.available ? "helper" : "missing"
            FileHandle.standardError.write(Data("debug: tdlib=\(v) rlottie=\(RLottie.available)\n".utf8))
        case "reaction-bar":
            // reaction-bar <png>: the context menu's reaction bar, with 👍 as the own reaction
            try? MessageContextMenu.barPNG(mine: "👍")?.write(to: URL(fileURLWithPath: arg))
        case "context-menu":
            // context-menu <file>: the items of the last message's context menu (titles; a view item as [view])
            if #available(macOS 15, *), let last {
                let menu = NSHostingMenu(rootView: MessageMenu(message: last).environment(model))
                menu.update()
                let bar = NSMenuItem()
                bar.view = NSView()
                menu.insertItem(bar, at: 0)
                menu.update()
                let lines = menu.items.map { $0.view != nil ? "[view]" : $0.isSeparatorItem ? "---" : $0.title }
                try? (lines.joined(separator: "\n") + "\n").write(toFile: arg, atomically: true, encoding: .utf8)
            }
        case "captcha-solve": if let token = model.captchaChallenge { Task { _ = await model.submitCaptcha(arg, challenge: token) } }
        case "quit": NSApp.terminate(nil)
        default: break
        }
    }

    private static func snapshot(to path: String) {
        guard let window = MainWindowTracker.shared.window else { return }
        write(window, path)
        // Sheets and the call window are windows of their own.
        if let sheet = window.attachedSheet { write(sheet, path.replacingOccurrences(of: ".png", with: "-sheet.png")) }
        if let call = NSApp.windows.first(where: { $0.title == "Voice call" && $0.isVisible }) {
            write(call, path.replacingOccurrences(of: ".png", with: "-call.png"))
        }
    }

    private static func write(_ window: NSWindow, _ path: String) {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
#endif
