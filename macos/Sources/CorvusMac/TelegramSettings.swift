import AppKit
import CoreImage.CIFilterBuiltins
import CorvusCore
import SwiftUI

/// Settings → Telegram: signing in to Telegram (once) so that its sticker packs are copied into Signal.
struct TelegramSettings: View {
    @Environment(AppModel.self) private var model
    @State private var apiId = ""
    @State private var apiHash = ""
    @State private var phone = ""
    @State private var code = ""
    @State private var password = ""
    @AppStorage(TelegramStickerSync.showSetsKey) private var showSets = true
    @State private var query = ""
    @State private var found: [TelegramStickerSync.Found] = []
    @State private var searching = false
    @State private var shown: TelegramSetSheet.Item?

    var body: some View {
        let sync = model.telegram
        Form {
            Section {
                switch sync.login {
                case .off, .failed:
                    if case .failed(let e) = sync.login {
                        Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                    if !sync.needsOwnCredentials {
                        Button("Connect Telegram") { sync.connect() }
                    } else {
                        TextField("api_id", text: $apiId)
                        TextField("api_hash", text: $apiHash)
                        HStack {
                            Link("Get them at my.telegram.org", destination: URL(string: "https://my.telegram.org/apps")!)
                            Spacer()
                            Button("Connect") { sync.connect(apiId: apiId, apiHash: apiHash) }
                                .disabled(Int(apiId.trimmingCharacters(in: .whitespaces)) == nil
                                          || apiHash.trimmingCharacters(in: .whitespaces).count < 16)
                        }
                    }
                case .starting:
                    ProgressView().controlSize(.small)
                case .qr(let link):
                    HStack(alignment: .top, spacing: 16) {
                        QRCodeImage(text: link).frame(width: 180, height: 180)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Scan with Telegram on your phone").font(TypeScale.headline)
                            Text("Settings → Devices → Link Desktop Device").foregroundStyle(.secondary)
                            Button("Use phone number instead") { sync.usePhoneNumber() }.buttonStyle(.link)
                        }
                    }
                case .phone:
                    HStack {
                        TextField("Phone number", text: $phone).onSubmit { sync.usePhoneNumber(phone) }
                        Button("Send code") { sync.usePhoneNumber(phone) }.disabled(phone.count < 5)
                    }
                    Button("Use a QR code instead") { sync.useQRCode() }.buttonStyle(.link)
                case .code:
                    HStack {
                        TextField("Code from Telegram", text: $code).onSubmit { sync.submitCode(code) }
                        Button("Sign in") { sync.submitCode(code) }.disabled(code.count < 4)
                    }
                case .password(let hint):
                    HStack {
                        SecureField(hint.isEmpty ? "Telegram password" : "Telegram password (hint: \(hint))", text: $password)
                            .onSubmit { sync.submitPassword(password) }
                        Button("Sign in") { sync.submitPassword(password) }.disabled(password.isEmpty)
                    }
                case .ready(let name):
                    LabeledContent("Signed in as", value: name.isEmpty ? "Telegram account" : name)
                    Toggle("Show Telegram sticker packs", isOn: $showSets)
                        .onChange(of: showSets) { _, on in if on { sync.refreshSets() } }
                    HStack {
                        Spacer()
                        Button("Disconnect", role: .destructive) { sync.disconnect() }
                    }
                }
                if let e = sync.stepError {
                    Text(e).foregroundStyle(.red)
                }
                if !sync.status.isEmpty {
                    Text(sync.status).foregroundStyle(.secondary)
                }
            } header: {
                Text("Telegram stickers")
            }
            if sync.isReady {
                packs(sync)
                more(sync)
            }
        }
        .formStyle(.grouped)
        .sheet(item: $shown) { TelegramSetSheet(item: $0) }
        .task(id: "\(sync.isReady)|\(query)") {
            guard sync.isReady else { return }
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(400)) }
            guard !Task.isCancelled else { return }
            searching = true
            let r = await sync.findSets(query)
            guard !Task.isCancelled else { return }
            found = r
            searching = false
        }
    }

    private func matches(_ title: String, _ name: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || title.localizedCaseInsensitiveContains(q) || name.localizedCaseInsensitiveContains(q)
    }

    @ViewBuilder private func packs(_ sync: TelegramStickerSync) -> some View {
        let sets = sync.sets.filter { !$0.stickers.isEmpty }
        let done = sets.filter { sync.syncState($0) == .inSignal }.count
        Section {
            LabeledContent("In Signal", value: "\(done) of \(sets.count)")
            if !sync.queue.isEmpty {
                LabeledContent("Waiting") {
                    HStack(spacing: 8) {
                        Text(waiting(sync)).foregroundStyle(.secondary)
                        Button("Stop") { sync.cancelAll() }
                    }
                }
            }
            HStack {
                TextField("Search sticker packs", text: $query, prompt: Text("Search sticker packs")).textFieldStyle(.roundedBorder).labelsHidden()
                if sync.refreshing { ProgressView().controlSize(.small) }
                Button("Sync all") { sync.syncAll() }
                    .disabled(done == sets.count || sets.allSatisfy { sync.syncState($0) != .notSynced && !isPartial(sync.syncState($0)) })
            }
            ForEach(sets.filter { matches($0.title, $0.name) }, id: \.id) { set in
                TelegramSetRow(set: set) { shown = .set(set) }
            }
        } header: {
            Text("Sticker packs")
        }
    }

    private func isPartial(_ s: TelegramStickerSync.SyncState) -> Bool {
        switch s { case .partly, .failed: true; default: false }
    }

    private func waiting(_ sync: TelegramStickerSync) -> String {
        let sets = Set(sync.queue.map { $0.split(separator: "#").first.map(String.init) ?? "" }).count
        let packs = sync.queue.count
        var t = packs == sets ? "\(packs) \(packs == 1 ? "pack" : "packs")" : "\(packs) packs of \(sets) sets"
        if let at = sync.nextPackAt {
            let f = DateFormatter()
            f.timeStyle = .short
            f.dateStyle = Calendar.current.isDateInToday(at) ? .none : .short
            t += ", next at \(f.string(from: at))"
        }
        return t
    }

    @ViewBuilder private func more(_ sync: TelegramStickerSync) -> some View {
        Section {
            if found.isEmpty {
                if searching { ProgressView().controlSize(.small) }
                else { Text("Nothing found").foregroundStyle(.secondary) }
            }
            ForEach(found.filter { f in !sync.sets.contains { $0.id == f.id } }) { f in
                FoundSetRow(found: f) { shown = .found(f) }
            }
        } header: {
            HStack {
                Text(query.isEmpty ? "More on Telegram" : "On Telegram")
                if searching && !found.isEmpty { ProgressView().controlSize(.mini) }
            }
        }
    }
}

/// A set of the list: its first sticker, title, size and how far it is in Signal.
struct TelegramSetRow: View {
    @Environment(AppModel.self) private var model
    let set: TelegramStickerSet
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    TelegramStickerImage(set: set, index: 0, size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(set.title.isEmpty ? set.name : set.title).lineLimit(1)
                        Text("\(set.stickers.count) stickers").font(TypeScale.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            TelegramSyncControl(set: set)
        }
    }
}

/// How far a set is in Signal, and the button that moves it on.
struct TelegramSyncControl: View {
    @Environment(AppModel.self) private var model
    let set: TelegramStickerSet

    var body: some View {
        let sync = model.telegram
        switch sync.syncState(set) {
        case .inSignal:
            Label("In Signal", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon)
                .font(TypeScale.caption).foregroundStyle(.green)
        case .uploading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Uploading").font(TypeScale.caption).foregroundStyle(.secondary)
            }
        case .waiting:
            HStack(spacing: 6) {
                Text("Waiting").font(TypeScale.caption).foregroundStyle(.secondary)
                Button { sync.cancelSync(set) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Stop")
            }
        case .partly(let done, let of):
            HStack(spacing: 6) {
                Text("\(done) of \(of) in Signal").font(TypeScale.caption).foregroundStyle(.secondary)
                Button("Sync") { sync.sync(set) }
            }
        case .failed(let e):
            HStack(spacing: 6) {
                Text("Failed").font(TypeScale.caption).foregroundStyle(.red).help(e)
                Button("Retry") { sync.sync(set) }
            }
        case .notSynced:
            Button("Sync") { sync.sync(set) }
        }
    }
}

/// A set on Telegram that is not in the list yet.
struct FoundSetRow: View {
    @Environment(AppModel.self) private var model
    let found: TelegramStickerSync.Found
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    TelegramSetCover(id: found.id)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(found.title.isEmpty ? found.name : found.title).lineLimit(1)
                        Text(found.archived ? "\(found.count) stickers · archived" : "\(found.count) stickers")
                            .font(TypeScale.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button("Add") { Task { if let s = await model.telegram.fullSet(found.id) { model.telegram.add(s) } } }
        }
    }
}

/// The first sticker of a set found on Telegram (its stickers read when first shown).
struct TelegramSetCover: View {
    @Environment(AppModel.self) private var model
    let id: String
    @State private var data: Data?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Theme.field)
            if let data { AnimatedImage(data: data) }
        }
        .frame(width: 36, height: 36)
        .task(id: id) {
            guard let set = await model.telegram.fullSet(id), !set.stickers.isEmpty else { return }
            data = await model.telegram.picture(set, 0)
        }
    }
}

/// Every sticker of a set, with its sync button.
struct TelegramSetSheet: View {
    enum Item: Identifiable {
        case set(TelegramStickerSet)
        case found(TelegramStickerSync.Found)
        var id: String {
            switch self { case .set(let s): s.id; case .found(let f): f.id }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let item: Item
    @State private var loaded: TelegramStickerSet?

    var body: some View {
        let sync = model.telegram
        let set: TelegramStickerSet? = {
            if case .set(let s) = item { return s }
            return loaded
        }()
        let inList = set.map { s in sync.sets.contains { $0.id == s.id } } ?? false
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(TypeScale.headline).lineLimit(1)
                    if let set { Text("\(set.stickers.count) stickers").font(TypeScale.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if let set {
                    if inList {
                        if sync.isAdded(set.id) {
                            Button("Remove", role: .destructive) { sync.remove(set); dismiss() }
                        }
                        TelegramSyncControl(set: set)
                    } else {
                        Button("Add") { sync.add(set) }
                        Button("Add and sync") { sync.add(set); sync.sync(set) }
                    }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
            Divider()
            ScrollView {
                if let set {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], spacing: 8) {
                        ForEach(set.stickers.indices, id: \.self) { i in
                            TelegramStickerImage(set: set, index: i, size: 72)
                        }
                    }
                    .padding(14)
                } else {
                    ProgressView().padding(40)
                }
            }
        }
        .frame(width: 500, height: 520)
        .task {
            if case .found(let f) = item { loaded = await sync.fullSet(f.id) }
        }
    }

    private var title: String {
        switch item {
        case .set(let s): s.title.isEmpty ? s.name : s.title
        case .found(let f): f.title.isEmpty ? f.name : f.title
        }
    }
}

/// A QR code of `text`, drawn sharp.
struct QRCodeImage: View {
    let text: String

    var body: some View {
        if let img = Self.image(text) {
            Image(nsImage: img).interpolation(.none).resizable().scaledToFit()
                .padding(8).background(Color.white).clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            Color.clear
        }
    }

    static func image(_ text: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        // Scaled up as pixels (each module a 12 px square): scaling the tiny image when drawn blurs it.
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
