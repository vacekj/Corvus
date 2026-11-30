import AppKit
import AVKit
import CoreImage
import ImageIO
import CorvusCore
import SwiftUI

// MARK: - Stickers

/// Sticker in a bubble (no bubble background, like the official clients).
struct StickerView: View {
    @Environment(AppModel.self) private var model
    let attachment: Attachment
    var size: CGFloat = 160

    var body: some View {
        let k = AppModel.stickerKey(attachment.stickerPackId, attachment.stickerId)
        Group {
            if let data = model.stickerImages[k], StickerView.decodes(data, k) {
                AnimatedImage(data: data)
            } else if !attachment.thumb.isEmpty, StickerView.decodes(attachment.thumb, "thumb:" + k) {
                AnimatedImage(data: attachment.thumb) // imported from Signal Desktop: the sticker itself
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .onAppear { model.loadSticker(packId: attachment.stickerPackId, stickerId: attachment.stickerId) }
        .help("Sticker")
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: 12).fill(Theme.field)
            .overlay(Image(systemName: "face.smiling").font(.system(size: 30)).foregroundStyle(.secondary))
    }

    /// Whether the data is an image, checked once per sticker (AnimatedImage decodes it for display).
    private static var decodable: [String: Bool] = [:]
    private static func decodes(_ data: Data, _ key: String) -> Bool {
        let k = "\(key)#\(data.count)"
        if let ok = decodable[k] { return ok }
        let ok = CGImageSourceCreateWithData(data as CFData, nil).map { CGImageSourceGetCount($0) > 0 } ?? false
        decodable[k] = ok
        return ok
    }
}

struct StickerPicker: View {
    @Environment(AppModel.self) private var model
    let done: () -> Void
    @State private var packIndex = 0
    @State private var adding = false

    var body: some View {
        VStack(spacing: 0) {
            if adding {
                AddStickerPackField { adding = false }
                    .padding(10)
                Divider()
            }
            if model.stickerPacks.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "face.smiling").font(.system(size: 34)).foregroundStyle(.secondary)
                    Text("No sticker packs installed").font(TypeScale.headline)
                    Text("Install packs on your phone (they sync to Corvus) or add one from a signal.art link.")
                        .font(TypeScale.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if !adding { Button("Add sticker pack …") { adding = true } }
                }
                .padding(20)
                .frame(width: 320, height: 220)
            } else {
                let pack = model.stickerPacks[min(packIndex, model.stickerPacks.count - 1)]
                HStack {
                    Picker("Pack", selection: $packIndex) {
                        ForEach(Array(model.stickerPacks.enumerated()), id: \.offset) { i, p in
                            Text(p.title.isEmpty ? "Sticker pack" : p.title).tag(i)
                        }
                    }
                    .labelsHidden()
                    Spacer()
                    Button { adding.toggle() } label: { Image(systemName: adding ? "xmark" : "plus") }
                        .buttonStyle(.borderless)
                        .iconHelp(adding ? "Cancel" : "Add sticker pack", tooltip: adding ? "Cancel" : "Add sticker pack …")
                }
                .padding(10)
                Divider()
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(72), spacing: 8), count: 5), spacing: 8) {
                        ForEach(pack.stickers) { st in
                            Button {
                                model.sendSticker(packId: pack.id, stickerId: st.id)
                                done()
                            } label: {
                                StickerView(attachment: Attachment.sticker(packId: pack.id, stickerId: st.id), size: 72)
                            }
                            .buttonStyle(.plain)
                            .help(st.emoji)
                        }
                    }
                    .padding(10)
                }
                .frame(width: 420, height: 320)
            }
        }
        .onAppear {
            if model.stickerPacks.isEmpty { model.loadStickerPacks() }
            if model.stickerPackAddPending { adding = true; model.stickerPackAddPending = false }
        }
    }
}

// MARK: - Polls

struct PollView: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let foreground: Color

    var body: some View {
        let poll = message.poll
        let mine = Set(poll.votes[model.account] ?? [])
        let total = max(poll.totalVoters, 1)
        VStack(alignment: .leading, spacing: 8) {
            Label(poll.ended ? "Poll · ended" : (poll.allowMultiple ? "Poll · select one or more" : "Poll"),
                  systemImage: "chart.bar.xaxis")
                .font(TypeScale.caption.weight(.semibold))
                .opacity(0.8)
            Text(poll.question).font(.inter(NSFont.systemFontSize + 2, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(poll.options.enumerated()), id: \.offset) { i, option in
                let voters = poll.voters(for: i)
                Button { toggle(i, mine: mine) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Image(systemName: mine.contains(i) ? (poll.allowMultiple ? "checkmark.square.fill" : "largecircle.fill.circle")
                                    : (poll.allowMultiple ? "square" : "circle"))
                            Text(option).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Text("\(voters.count)").monospacedDigit().opacity(0.75)
                        }
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(foreground.opacity(0.15))
                                Capsule().fill(foreground.opacity(0.6))
                                    .frame(width: g.size.width * CGFloat(voters.count) / CGFloat(total))
                            }
                        }
                        .frame(height: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(poll.ended || !model.connected)
                .help(voters.isEmpty ? "No votes" : voters.map(model.displayName).joined(separator: ", "))
            }
            Text(poll.totalVoters == 1 ? "1 vote" : "\(poll.totalVoters) votes").font(TypeScale.caption).opacity(0.7)
            if message.outgoing && !poll.ended {
                Button("End poll") { model.endPoll(message.id) }
                    .buttonStyle(.link)
                    .font(TypeScale.caption)
            }
        }
        .foregroundStyle(foreground)
        .frame(width: 300, alignment: .leading)
    }

    private func toggle(_ i: Int, mine: Set<Int>) {
        var chosen = mine
        if message.poll.allowMultiple {
            if chosen.contains(i) { chosen.remove(i) } else { chosen.insert(i) }
        } else {
            chosen = mine.contains(i) ? [] : [i]
        }
        model.votePoll(message.id, options: chosen.sorted())
    }
}

struct PollComposerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var options = ["", ""]
    @State private var allowMultiple = false

    var body: some View {
        let valid = !question.trimmingCharacters(in: .whitespaces).isEmpty
            && options.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count >= 2
        VStack(alignment: .leading, spacing: 12) {
            Text("New poll").font(TypeScale.title3.weight(.semibold))
            TextField("Question", text: $question).textFieldStyle(.roundedBorder)
            ForEach(options.indices, id: \.self) { i in
                HStack {
                    TextField("Option \(i + 1)", text: $options[i]).textFieldStyle(.roundedBorder)
                    if options.count > 2 {
                        Button { options.remove(at: i) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                    }
                }
            }
            if options.count < 10 {
                Button { options.append("") } label: { Label("Add option", systemImage: "plus") }.buttonStyle(.borderless)
            }
            Toggle("Allow multiple answers", isOn: $allowMultiple)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Send") {
                    model.createPoll(question: question, options: options, allowMultiple: allowMultiple)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

// MARK: - View Once

struct ViewOnceBubbleContent: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let foreground: Color

    var body: some View {
        let isVideo = message.attachments.first?.isVideo == true
        let consumed = message.viewOnceConsumed
        Button { model.openViewOnce(message.id) } label: {
            HStack(spacing: 8) {
                Image(systemName: consumed ? "circle.dashed" : "1.circle")
                    .font(.system(size: 20))
                Text(consumed ? (message.outgoing ? "View once media" : "Viewed") : (isVideo ? "View once video" : "View once photo"))
            }
            .foregroundStyle(foreground)
            .opacity(consumed ? 0.65 : 1)
        }
        .buttonStyle(.plain)
        .disabled(consumed)
        .help(consumed ? "" : "Opens once; afterwards the media is gone")
    }
}

// MARK: - Safety number

struct SafetyNumberSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: String
    @State private var info: IdentityInfo?
    @State private var loading = true

    var body: some View {
        let title = model.chats.convs[key]?.title ?? key
        VStack(spacing: 14) {
            Text("Safety number with \(title)").font(TypeScale.title3.weight(.semibold))
            if loading {
                ProgressView().padding(30)
            } else if let info, !info.safetyNumber.isEmpty {
                if let qr = SafetyNumberSheet.qrImage(info.scannable) {
                    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 180, height: 180)
                        .padding(8).background(Color.white).clipShape(RoundedRectangle(cornerRadius: 8))
                }
                Grid(horizontalSpacing: 14, verticalSpacing: 6) {
                    ForEach(0..<3, id: \.self) { row in
                        GridRow {
                            ForEach(0..<4, id: \.self) { col in
                                let i = row * 4 + col
                                Text(i < info.blocks.count ? info.blocks[i] : "").font(.system(.title3, design: .monospaced))
                            }
                        }
                    }
                }
                .textSelection(.enabled)
                Label(info.isVerified ? "Verified" : (info.trustLevel == "UNTRUSTED" ? "Safety number changed – not trusted" : "Not verified"),
                      systemImage: info.isVerified ? "checkmark.seal.fill" : "exclamationmark.shield")
                    .foregroundStyle(info.isVerified ? .green : .secondary)
                Text("Compare these numbers with \(title), in person or over a trusted channel, or scan the code with their phone. "
                     + "If they match, mark the contact as verified.")
                    .font(TypeScale.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if info.isVerified {
                        Button("Clear verification") { Task { if await model.trustKnownKeys(key) { await reload() } } }
                    } else {
                        Button("Mark as verified") { Task { if await model.markVerified(key, info) { await reload() } } }
                            .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text("No safety number is known for this contact yet. Exchange a message first.")
                    .foregroundStyle(.secondary)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 420)
        .task { await reload() }
    }

    private func reload() async {
        loading = info == nil
        info = await model.loadIdentity(key)
        loading = false
    }

    static func qrImage(_ base64: String) -> NSImage? {
        guard let data = Data(base64Encoded: base64), !data.isEmpty, let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(data, forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

// MARK: - Forward

struct ForwardSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let messageId: String
    @State private var selected: [String] = []
    @State private var filter = ""
    @State private var index = 0
    @State private var keyboard = false     // highlight only once the arrow keys or typing are used

    var body: some View {
        let q = filter.trimmingCharacters(in: .whitespaces)
        // Filter on the title as shown ("Note to Self"), like the chat list.
        let list = (model.chats.sortedConversations(archived: false) + model.chats.sortedConversations(archived: true))
            .filter { q.isEmpty || model.title($0).localizedCaseInsensitiveContains(q) || $0.key.localizedCaseInsensitiveContains(q) }
        VStack(alignment: .leading, spacing: 10) {
            Text("Forward to …").font(TypeScale.title3.weight(.semibold))
            SearchField(text: $filter, prompt: "Search chats")
                .modifier(PickerKeys(count: list.count, index: $index) {
                    if list.indices.contains(index) { toggle(list[index].key) }
                })
                .onChange(of: filter) { index = 0; keyboard = true }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(list.enumerated()), id: \.element.key) { i, c in
                            let on = selected.contains(c.key)
                            HStack(spacing: 10) {
                                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(on ? Theme.signalBlue : .secondary)
                                AvatarView(image: model.avatarImage(c), size: 28)
                                Text(model.title(c)).lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 7)
                                .fill(keyboard && i == index ? Theme.signalBlue.opacity(0.22) : .clear))
                            .contentShape(Rectangle())
                            .opacity(!on && selected.count >= AppModel.maxForwardTargets ? 0.5 : 1)
                            .id(c.key)
                            .onTapGesture { index = i; toggle(c.key) }
                        }
                    }
                }
                .onChange(of: index) { keyboard = true; if list.indices.contains(index) { proxy.scrollTo(list[index].key) } }
            }
            .frame(height: 300)
            .overlay {
                if list.isEmpty { Text("No chats match “\(q)”").foregroundStyle(.secondary) }
            }
            HStack {
                Text("\(selected.count) of \(AppModel.maxForwardTargets) chats · ↑↓ Return to select, ⌘Return to forward")
                    .font(TypeScale.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Forward") {
                    // Several messages when the sheet was opened from the selection bar.
                    let batch = MessageSelection.shared.forwardIds
                    if batch.contains(messageId) {
                        model.forward(messageIds: batch, to: selected)
                        MessageSelection.shared.end()
                    } else {
                        model.forward(messageId: messageId, to: selected)
                    }
                    dismiss()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onDisappear { MessageSelection.shared.forwardIds = [] }
    }

    private func toggle(_ key: String) {
        if selected.contains(key) {
            selected.removeAll { $0 == key }
        } else if selected.count < AppModel.maxForwardTargets {
            selected.append(key)
        }
    }
}

// MARK: - Media gallery

/// The gallery as a resizable sheet with a Done button.
struct MediaGallerySheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        MediaGalleryView {
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .frame(minWidth: 480, idealWidth: 680, maxWidth: .infinity, minHeight: 360, idealHeight: 520, maxHeight: .infinity)
    }
}

/// Media, audio, files and links of the open chat; fills whatever space it gets.
struct MediaGalleryView<Accessory: View>: View {
    @Environment(AppModel.self) private var model
    @State private var tab = 0
    @ViewBuilder var accessory: Accessory

    @State private var gallery = MediaGallery()
    @State private var loaded = false

    /// Changes when the conversation's messages do (cheap to compare, unlike the messages).
    private var source: String {
        guard let c = model.currentConversation else { return "" }
        return "\(c.key)|\(c.msgs.count)|\(c.msgs.last?.id ?? "")"
    }

    var body: some View {
        let (media, audio, files, links) = (gallery.media, gallery.audio, gallery.files, gallery.links)

        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $tab) {
                    Text("Media (\(media.count))").tag(0)
                    Text("Audio (\(audio.count))").tag(1)
                    Text("Files (\(files.count))").tag(2)
                    Text("Links (\(links.count))").tag(3)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                accessory
            }
            .padding(12)
            Divider()
            ScrollView {
                switch tab {
                case 0:
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110, maximum: 180), spacing: 6)], spacing: 6) {
                        ForEach(media) { it in
                            Button { model.openFromGallery(it.message, it.index) } label: { GalleryTile(message: it.message, index: it.index) }
                                .buttonStyle(.plain)
                                .help(it.message.time.formatted())
                        }
                    }
                    .padding(12)
                case 1, 2:
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(tab == 1 ? audio : files) { it in
                            HStack(spacing: 10) {
                                Image(systemName: tab == 1 ? "waveform" : "doc.fill").frame(width: 28)
                                VStack(alignment: .leading) {
                                    Text(it.attachment.filename.isEmpty ? "Attachment" : it.attachment.filename).lineLimit(1)
                                    Text([it.message.time.formatted(date: .abbreviated, time: .shortened),
                                          it.attachment.size > 0 ? Media.humanSize(it.attachment.size) : ""]
                                            .filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(TypeScale.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button { model.openAttachment(it.message, it.index) } label: {
                                    Image(systemName: tab == 1 ? "play.circle" : "arrow.up.forward.square")
                                }
                                .buttonStyle(.borderless)
                                Button { model.saveAttachment(it.message, it.index) } label: { Image(systemName: "square.and.arrow.down") }
                                    .buttonStyle(.borderless)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                default:
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(links) { l in
                            HStack {
                                Image(systemName: "link").frame(width: 28)
                                VStack(alignment: .leading) {
                                    Link(l.url.absoluteString, destination: l.url).lineLimit(1)
                                    Text(l.message.time.formatted(date: .abbreviated, time: .shortened)).font(TypeScale.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                }
                if loaded && [media.count, audio.count, files.count, links.count][tab] == 0 {
                    Text("Nothing here yet").foregroundStyle(.secondary).padding(40)
                }
            }
        }
        .task(id: source) {
            let msgs = model.currentConversation?.msgs ?? []
            gallery = await Task.detached(priority: .userInitiated) { MediaGallery(msgs) }.value
            loaded = true
        }
    }

}

extension MediaGalleryView where Accessory == EmptyView {
    init() { self.init { EmptyView() } }
}

struct TextStory: View {
    let story: Story

    var body: some View {
        ZStack {
            if story.gradient.count >= 2 {
                LinearGradient(colors: story.gradient.map { Color(hexARGB: $0) ?? .gray }, startPoint: .top, endPoint: .bottom)
            } else {
                Color(hexARGB: story.backgroundColor) ?? Color(red: 0.2, green: 0.3, blue: 0.6)
            }
            VStack(spacing: 10) {
                Text(story.text).font(.inter(28, weight: .semibold)).multilineTextAlignment(.center)
                    .foregroundStyle(Color(hexARGB: story.textColor) ?? .white)
                if let u = URL(string: story.previewUrl), !story.previewUrl.isEmpty { Link(story.previewUrl, destination: u) }
            }
            .padding(30)
        }
    }
}

extension Color {
    /// "#AARRGGBB", "#RRGGBB", "AARRGGBB" or a decimal ARGB integer.
    init?(hexARGB s: String) {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("#") { t.removeFirst() }
        var v: UInt64 = 0
        if t.count == 6 || t.count == 8, let x = UInt64(t, radix: 16) {
            v = t.count == 6 ? (0xFF00_0000 | x) : x
        } else if let d = Int64(t) {
            v = UInt64(bitPattern: d) & 0xFFFF_FFFF
        } else {
            return nil
        }
        self.init(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255, opacity: Double((v >> 24) & 0xFF) / 255)
    }
}

// MARK: - Voice message recording

struct RecordingBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(.red).frame(width: 10, height: 10)
            TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                let t = Int(ctx.date.timeIntervalSince(model.recordingStarted ?? ctx.date))
                Text(String(format: "%d:%02d", t / 60, t % 60)).monospacedDigit()
            }
            Text("Recording voice message …").foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") { model.stopRecording(send: false) }
            Button { model.stopRecording(send: true) } label: {
                Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 32, height: 32).background(Circle().fill(Theme.signalBlue))
            }
            .buttonStyle(.borderless)
            .iconHelp("Send voice message")
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Theme.field))
    }
}

/// A square tile of the media gallery, decoded from the original picture or video.
struct GalleryTile: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let index: Int
    var size: CGFloat?      // nil: fills the grid cell
    @State private var image: NSImage?

    var body: some View {
        let a = message.attachments[index]
        Color.clear.aspectRatio(1, contentMode: .fit).overlay { ZStack {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(Theme.field)
                Image(systemName: a.isVideo ? "film" : "photo").font(TypeScale.title2).foregroundStyle(.secondary)
            }
            if a.isVideo {
                Image(systemName: "play.circle.fill").font(.system(size: 28)).foregroundStyle(.white).shadow(radius: 3)
            }
        } }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .task(id: "\(message.id)#\(index)") {
            guard let key = model.current else { return }
            image = a.isVideo ? await model.videoPoster(key, message, index, maxPixel: 300)
                : await model.displayImage(key, a, maxPixel: 300)
        }
    }
}
