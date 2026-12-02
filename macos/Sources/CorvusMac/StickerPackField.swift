import AppKit
import CorvusCore
import SwiftUI

/// Inline "add sticker pack" field of the sticker picker: a signal.art link installs the pack, a Telegram
/// link (t.me/addstickers/…) imports the set as a new Signal pack (with a Telegram bot token, asked for once
/// and kept in the keychain). A link on the clipboard is filled in, and a pasted text is reduced to its link.
struct AddStickerPackField: View {
    @Environment(AppModel.self) private var model
    let finished: () -> Void
    @State private var text = ""
    @State private var token = ""
    @State private var savedToken = ""
    @State private var error: String?
    @State private var busy = false
    @State private var progress: AppModel.TelegramImportProgress?
    @FocusState private var focused: Bool

    var body: some View {
        let link = StickerPackLink.find(in: text)
        let telegram = link == nil ? TelegramStickerLink.name(text) : nil
        let needsToken = telegram != nil && savedToken.isEmpty
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("Paste a signal.art or t.me/addstickers link", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit { submit(link, telegram) }
                    .onChange(of: text) { _, new in
                        error = nil
                        // A pasted message: keep just the link.
                        if let l = StickerPackLink.find(in: new), StickerPackLink.parse(new) == nil { text = l.uri }
                        else if let n = TelegramStickerLink.name(new), new != "https://t.me/addstickers/\(n)" {
                            text = "https://t.me/addstickers/\(n)"
                        }
                    }
                    .disabled(busy)
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Button(telegram != nil ? "Import" : "Add") { submit(link, telegram) }
                        .disabled((link == nil && telegram == nil) || !model.connected
                                  || (needsToken && token.trimmingCharacters(in: .whitespaces).isEmpty))
                }
            }
            if needsToken {
                HStack(spacing: 6) {
                    SecureField("Telegram bot token", text: $token)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { submit(link, telegram) }
                        .disabled(busy)
                    Link("Get one from @BotFather", destination: URL(string: "https://t.me/BotFather")!)
                        .font(TypeScale.caption)
                }
            }
            if let progress {
                if progress.total > 0 && progress.done < progress.total {
                    ProgressView(value: Double(progress.done), total: Double(progress.total)) {
                        Text("\(progress.phase) \(progress.done) of \(progress.total)").font(TypeScale.caption)
                    }
                } else {
                    Text(progress.phase).font(TypeScale.caption).foregroundStyle(.secondary)
                }
            }
            if let error {
                Text(error).font(TypeScale.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if !text.isEmpty && link == nil && telegram == nil {
                Text("Not a sticker pack link (signal.art/addstickers/… or t.me/addstickers/…).")
                    .font(TypeScale.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(minWidth: 300)
        .onAppear {
            savedToken = model.loadTelegramBotToken()
            if let s = NSPasteboard.general.string(forType: .string) {
                if let l = StickerPackLink.find(in: s) { text = l.uri }
                else if let n = TelegramStickerLink.name(s) { text = "https://t.me/addstickers/\(n)" }
            }
            focused = true
        }
    }

    private func submit(_ link: StickerPackLink?, _ telegram: String?) {
        guard !busy, model.connected else { return }
        if let link { add(link) } else if let telegram { importTelegram(telegram) }
    }

    private func add(_ link: StickerPackLink) {
        busy = true
        Task {
            let e = await model.addStickerPack(link)
            busy = false
            if let e { error = e } else { text = ""; finished() }
        }
    }

    private func importTelegram(_ name: String) {
        let t = savedToken.isEmpty ? token.trimmingCharacters(in: .whitespacesAndNewlines) : savedToken
        guard !t.isEmpty else { return }
        busy = true
        error = nil
        if savedToken.isEmpty {
            model.saveTelegramBotToken(t)
            savedToken = t
        }
        Task {
            let e = await model.importTelegramStickers(name: name, token: t) { progress = $0 }
            busy = false
            progress = nil
            if let e {
                error = e
                // Telegram refused the token: it is asked for again.
                if e.contains("Unauthorized") || e.contains("Not Found") {
                    model.saveTelegramBotToken("")
                    savedToken = ""
                    token = ""
                }
            } else {
                text = ""
                finished()
            }
        }
    }
}
