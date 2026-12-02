import AppKit
import CorvusCore
import SwiftUI

/// Inline "add sticker pack" field of the sticker picker: a signal.art link installs the pack, a Telegram
/// link (t.me/addstickers/…) is copied into a new Signal pack through the Telegram account connected in
/// Settings → Telegram. A link on the clipboard is filled in, and a pasted text is reduced to its link.
struct AddStickerPackField: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    let finished: () -> Void
    @State private var text = ""
    @State private var error: String?
    @State private var busy = false
    @FocusState private var focused: Bool

    var body: some View {
        let link = StickerPackLink.find(in: text)
        let telegram = link == nil ? TelegramStickerLink.name(text) : nil
        let telegramReady = model.telegram.isReady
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
                        .disabled((link == nil && telegram == nil) || !model.connected || (telegram != nil && !telegramReady))
                }
            }
            if telegram != nil && !telegramReady {
                HStack(spacing: 4) {
                    Text("Telegram is not connected.").font(TypeScale.caption).foregroundStyle(.secondary)
                    Button("Connect …") { openSettings() }.buttonStyle(.link).font(TypeScale.caption)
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
            if let s = NSPasteboard.general.string(forType: .string) {
                if let l = StickerPackLink.find(in: s) { text = l.uri }
                else if let n = TelegramStickerLink.name(s) { text = "https://t.me/addstickers/\(n)" }
            }
            focused = true
        }
    }

    private func submit(_ link: StickerPackLink?, _ telegram: String?) {
        guard !busy, model.connected else { return }
        if let link {
            busy = true
            Task {
                let e = await model.addStickerPack(link)
                busy = false
                if let e { error = e } else { text = ""; finished() }
            }
        } else if let telegram, model.telegram.isReady {
            // Runs in the background; the window's status line reports it.
            model.telegram.importLink(telegram)
            model.showFlash("Importing the Telegram sticker set …", seconds: 4)
            text = ""
            finished()
        }
    }
}
