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
    @AppStorage(TelegramStickerSync.autoImportKey) private var autoImport = true

    var body: some View {
        let sync = model.telegram
        Form {
            Section {
                switch sync.login {
                case .off, .failed:
                    if case .failed(let e) = sync.login {
                        Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                    if sync.hasCredentials {
                        Button("Connect Telegram") { sync.connect(apiId: TelegramStickerSync.credential(TelegramKeychain.apiId),
                                                                  apiHash: TelegramStickerSync.credential(TelegramKeychain.apiHash)) }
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
                    Toggle("Import new sticker packs automatically", isOn: $autoImport)
                        .onChange(of: autoImport) { _, on in if on { sync.importInstalled() } }
                    HStack {
                        Button("Import installed packs now") { sync.importInstalled() }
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
            if !sync.imported.isEmpty {
                Section("Imported") {
                    ForEach(sync.imported.sorted { $0.value.title.localizedCaseInsensitiveCompare($1.value.title) == .orderedAscending },
                            id: \.key) { _, r in
                        LabeledContent(r.title, value: r.parts > 1 ? "\(r.packs.count) of \(r.parts) packs" : (r.complete ? "✓" : "…"))
                    }
                }
            }
        }
        .formStyle(.grouped)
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
        guard let out = f.outputImage,
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
