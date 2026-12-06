import AppKit
import CorvusCore
import SwiftUI

/// The composer's sticker picker: every installed pack and the connected Telegram account's sets in one list
/// (the bar under it jumps to a pack and follows the scrolling), a search over the stickers' emoji keywords and
/// pack titles, and adding packs from signal.art or Telegram links.
struct StickerPicker: View {
    @Environment(AppModel.self) private var model
    let done: () -> Void
    var initialQuery = ""
    @State private var adding = false
    @State private var query = ""
    @State private var visiblePack: String?

    private static let columns = Array(repeating: GridItem(.fixed(72), spacing: 8), count: 5)

    /// A pack of the picker: a Signal pack, or a Telegram set (sent as a Signal sticker once its pack exists).
    enum Source: Identifiable {
        case signal(StickerPack)
        case telegram(TelegramStickerSet)

        var id: String {
            switch self {
            case .signal(let p): p.id
            case .telegram(let s): "tg:" + s.id
            }
        }
        var title: String {
            switch self {
            case .signal(let p): p.title.isEmpty ? "Sticker pack" : p.title
            case .telegram(let s): s.title.isEmpty ? s.name : s.title
            }
        }
        var count: Int {
            switch self {
            case .signal(let p): p.stickers.count
            case .telegram(let s): s.stickers.count
            }
        }
        func emoji(_ i: Int) -> String {
            switch self {
            case .signal(let p): p.stickers[i].emoji
            case .telegram(let s): s.stickers[i].emoji
            }
        }
    }

    /// Signal packs (without those made of Telegram sets: those show as their sets), then the Telegram sets.
    private var packs: [Source] {
        let telegram = model.telegram
        let fromTelegram = telegram.signalPackIds
        // Only while signed in: their pictures come from Telegram until each was shown once.
        let showTelegram = (UserDefaults.standard.object(forKey: TelegramStickerSync.showSetsKey) as? Bool ?? true) && telegram.isReady
        return model.stickerPacks.filter { !fromTelegram.contains($0.id) }.map(Source.signal)
            + (showTelegram ? telegram.sets.filter { !$0.stickers.isEmpty }.map(Source.telegram) : [])
    }

    var body: some View {
        VStack(spacing: 0) {
            if adding {
                AddStickerPackField { adding = false }
                    .padding(10)
                Divider()
            }
            if packs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "face.smiling").font(.system(size: 34)).foregroundStyle(.secondary)
                    Text("No sticker packs installed").font(TypeScale.headline)
                    if !adding { Button("Add sticker pack …") { adding = true } }
                }
                .padding(20)
                .frame(width: 420, height: 220)
            } else {
                HStack(spacing: 8) {
                    SearchField(text: $query, prompt: "Search stickers", autofocus: true)
                    Button { adding.toggle() } label: { Image(systemName: adding ? "xmark" : "plus") }
                        .buttonStyle(.borderless)
                        .iconHelp(adding ? "Cancel" : "Add sticker pack", tooltip: adding ? "Cancel" : "Add sticker pack …")
                }
                .padding(10)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        if query.trimmingCharacters(in: .whitespaces).isEmpty {
                            allPacks
                        } else {
                            results
                        }
                    }
                    .modifier(TrackVisiblePack(order: packs.map(\.id), visible: $visiblePack))
                    .frame(width: 430, height: 340)
                    if query.trimmingCharacters(in: .whitespaces).isEmpty && packs.count > 1 {
                        Divider()
                        packBar(proxy)
                    }
                }
            }
        }
        .onAppear {
            model.telegram.refreshSets() // Telegram is not followed while idle: sets added there show now
            if query.isEmpty { query = initialQuery }
            if packs.isEmpty { model.loadStickerPacks() }
            if model.stickerPackAddPending { adding = true; model.stickerPackAddPending = false }
        }
    }

    private var allPacks: some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(packs) { pack in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        if case .telegram = pack { Image(systemName: "paperplane").font(.system(size: 9)) }
                        Text(pack.title)
                    }
                    .font(TypeScale.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
                    LazyVGrid(columns: Self.columns, spacing: 8) {
                        ForEach(0..<pack.count, id: \.self) { i in tile(pack, i) }
                    }
                }
                .padding(.bottom, 8)
                .id(pack.id)
            }
        }
        .padding(10)
        .scrollTargetLayout()
    }

    @ViewBuilder private var results: some View {
        let words = StickerSearch.words(query)
        let hits = packs.flatMap { pack in
            (0..<pack.count).filter {
                StickerSearch.matches(emoji: pack.emoji($0), title: pack.title, words: words, keywords: EmojiCatalog.keywords)
            }.map { (pack, $0) }
        }
        if hits.isEmpty {
            Text("No stickers for “\(query.trimmingCharacters(in: .whitespaces))”")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        } else {
            LazyVGrid(columns: Self.columns, spacing: 8) {
                ForEach(hits.map { (pack: $0.0, index: $0.1, key: "\($0.0.id):\($0.1)") }, id: \.key) { hit in
                    tile(hit.pack, hit.index)
                }
            }
            .padding(10)
        }
    }

    private func tile(_ pack: Source, _ i: Int) -> some View {
        Button {
            switch pack {
            case .signal(let p): model.sendSticker(packId: p.id, stickerId: p.stickers[i].id)
            case .telegram(let s): if let chat = model.current { model.telegram.send(s, i, to: chat) }
            }
            done()
        } label: {
            image(pack, i, size: 72)
        }
        .buttonStyle(.plain)
        .help(pack.emoji(i))
    }

    @ViewBuilder private func image(_ pack: Source, _ i: Int, size: CGFloat) -> some View {
        switch pack {
        case .signal(let p): StickerView(attachment: Attachment.sticker(packId: p.id, stickerId: p.stickers[i].id), size: size)
        case .telegram(let s): TelegramStickerImage(set: s, index: i, size: size)
        }
    }

    /// One button per pack (its first sticker): a click scrolls to the pack; the pack in view is marked.
    private func packBar(_ proxy: ScrollViewProxy) -> some View {
        ScrollViewReader { bar in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(packs) { pack in
                        Button {
                            visiblePack = pack.id
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(pack.id, anchor: .top) }
                        } label: {
                            Group {
                                if pack.count > 0 {
                                    image(pack, 0, size: 30)
                                } else {
                                    Image(systemName: "face.smiling")
                                }
                            }
                            .frame(width: 36, height: 36)
                            .background(RoundedRectangle(cornerRadius: 7)
                                .fill(visiblePack == pack.id ? Color.accentColor.opacity(0.22) : .clear))
                        }
                        .buttonStyle(.plain)
                        .help(pack.title)
                        .id(pack.id)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
            .frame(width: 430)
            .onChange(of: visiblePack) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.15)) { bar.scrollTo(id) } }
            }
        }
        .onAppear { if visiblePack == nil { visiblePack = packs.first?.id } }
    }
}

/// The topmost pack in view of the list (macOS 15; before that only clicks in the bar mark a pack).
private struct TrackVisiblePack: ViewModifier {
    let order: [String]
    @Binding var visible: String?

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content
                .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.05) { ids in
                    if let first = order.first(where: ids.contains), first != visible { visible = first }
                }
        } else {
            content
        }
    }
}

/// A Telegram sticker in the picker: converted when first shown (kept on disk afterwards).
struct TelegramStickerImage: View {
    @Environment(AppModel.self) private var model
    let set: TelegramStickerSet
    let index: Int
    let size: CGFloat
    @State private var data: Data?

    var body: some View {
        Group {
            if let data {
                AnimatedImage(data: data)
            } else {
                RoundedRectangle(cornerRadius: 10).fill(Theme.field)
            }
        }
        .frame(width: size, height: size)
        .task(id: "\(set.id):\(index)") { data = await model.telegram.picture(set, index) }
    }
}
