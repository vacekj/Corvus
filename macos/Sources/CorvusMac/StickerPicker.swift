import AppKit
import CorvusCore
import SwiftUI

/// The composer's sticker picker: every installed pack in one list (the bar under it jumps to a pack and
/// follows the scrolling), a search over the stickers' emoji keywords and pack titles, and adding packs from
/// signal.art or Telegram links.
struct StickerPicker: View {
    @Environment(AppModel.self) private var model
    let done: () -> Void
    var initialQuery = ""
    @State private var adding = false
    @State private var query = ""
    @State private var visiblePack: String?

    private static let columns = Array(repeating: GridItem(.fixed(72), spacing: 8), count: 5)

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
                    .modifier(TrackVisiblePack(order: model.stickerPacks.map(\.id), visible: $visiblePack))
                    .frame(width: 430, height: 340)
                    if query.trimmingCharacters(in: .whitespaces).isEmpty && model.stickerPacks.count > 1 {
                        Divider()
                        packBar(proxy)
                    }
                }
            }
        }
        .onAppear {
            if query.isEmpty { query = initialQuery }
            if model.stickerPacks.isEmpty { model.loadStickerPacks() }
            if model.stickerPackAddPending { adding = true; model.stickerPackAddPending = false }
        }
    }

    private var allPacks: some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(model.stickerPacks) { pack in
                VStack(alignment: .leading, spacing: 6) {
                    Text(pack.title.isEmpty ? "Sticker pack" : pack.title)
                        .font(TypeScale.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 2)
                    LazyVGrid(columns: Self.columns, spacing: 8) {
                        ForEach(pack.stickers) { st in tile(pack, st) }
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
        let hits = model.stickerPacks.flatMap { pack in
            pack.stickers.filter {
                StickerSearch.matches(emoji: $0.emoji, title: pack.title, words: words, keywords: EmojiCatalog.keywords)
            }.map { (pack, $0) }
        }
        if hits.isEmpty {
            Text("No stickers for “\(query.trimmingCharacters(in: .whitespaces))”")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        } else {
            LazyVGrid(columns: Self.columns, spacing: 8) {
                ForEach(hits, id: \.1.key) { pack, st in tile(pack, st) }
            }
            .padding(10)
        }
    }

    private func tile(_ pack: StickerPack, _ st: StickerPack.Sticker) -> some View {
        Button {
            model.sendSticker(packId: pack.id, stickerId: st.id)
            done()
        } label: {
            StickerView(attachment: Attachment.sticker(packId: pack.id, stickerId: st.id), size: 72)
        }
        .buttonStyle(.plain)
        .help(st.emoji)
    }

    /// One button per pack (its first sticker): a click scrolls to the pack; the pack in view is marked.
    private func packBar(_ proxy: ScrollViewProxy) -> some View {
        ScrollViewReader { bar in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(model.stickerPacks) { pack in
                        Button {
                            visiblePack = pack.id
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(pack.id, anchor: .top) }
                        } label: {
                            Group {
                                if let first = pack.stickers.first {
                                    StickerView(attachment: Attachment.sticker(packId: pack.id, stickerId: first.id), size: 30)
                                } else {
                                    Image(systemName: "face.smiling")
                                }
                            }
                            .frame(width: 36, height: 36)
                            .background(RoundedRectangle(cornerRadius: 7)
                                .fill(visiblePack == pack.id ? Color.accentColor.opacity(0.22) : .clear))
                        }
                        .buttonStyle(.plain)
                        .help(pack.title.isEmpty ? "Sticker pack" : pack.title)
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
        .onAppear { if visiblePack == nil { visiblePack = model.stickerPacks.first?.id } }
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
