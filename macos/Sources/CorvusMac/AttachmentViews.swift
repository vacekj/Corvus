import AppKit
import AVKit
import CorvusCore
import SwiftUI

/// One attachment inside a bubble: inline image / GIF, inline video, audio player or a file row.
struct AttachmentView: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let index: Int
    let attachment: Attachment
    let foreground: Color
    /// Photo-only bubbles: the image fills the bubble, which clips it.
    var edgeToEdge = false
    @Environment(\.conversationKey) private var conversationKey

    var body: some View {
        let att = attachment
        let token = model.attachmentToken(message, index)
        let side: CGFloat = edgeToEdge ? 340 : 300, corner: CGFloat = edgeToEdge ? 0 : 10
        Group {
            if att.isSticker {
                StickerView(attachment: att)
            } else if att.isVideo {
                VideoAttachment(message: message, index: index, token: token, attachment: att, foreground: foreground,
                                maxSide: side) { model.openAttachment(message, index) }
            } else if att.isAudio {
                VoiceNoteView(message: message, index: index, attachment: att, foreground: foreground)
            } else if att.isImage {
                FullImageView(conversation: conversationKey, message: message, index: index,
                              maxSide: side, cornerRadius: corner)
            } else {
                FileRow(attachment: att, foreground: foreground) { model.openAttachment(message, index) }
            }
        }
    }
}

private struct FileRow: View {
    let attachment: Attachment
    let foreground: Color
    let open: () -> Void

    var body: some View {
        let kind = FileKind.of(filename: attachment.filename, contentType: attachment.contentType)
        Button(action: open) {
            HStack(spacing: 10) {
                FileKindIcon(kind: kind)
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment.filename.isEmpty ? "Attachment" : attachment.filename)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(FileKind.detail(filename: attachment.filename, contentType: attachment.contentType, size: attachment.size))
                        .font(TypeScale.caption)
                        .opacity(0.75)
                }
            }
            .foregroundStyle(foreground)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open or save …")
    }
}

/// A document-shaped icon per kind of file (PDF, archive, audio, …), coloured like the file type.
struct FileKindIcon: View {
    let kind: FileKind

    var body: some View {
        let (symbol, color) = FileKindIcon.style(kind)
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color)
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white)
        }
        .frame(width: 36, height: 40)
    }

    static func style(_ kind: FileKind) -> (String, Color) {
        switch kind {
        case .pdf: return ("doc.richtext.fill", Color(red: 0.86, green: 0.24, blue: 0.20))
        case .archive: return ("doc.zipper", Color(red: 0.55, green: 0.45, blue: 0.33))
        case .audio: return ("waveform", Color(red: 0.93, green: 0.36, blue: 0.47))
        case .video: return ("film.fill", Color(red: 0.49, green: 0.34, blue: 0.84))
        case .image: return ("photo.fill", Color(red: 0.16, green: 0.62, blue: 0.56))
        case .code: return ("chevron.left.forwardslash.chevron.right", Color(red: 0.30, green: 0.36, blue: 0.45))
        case .text: return ("doc.plaintext.fill", Color(red: 0.45, green: 0.50, blue: 0.56))
        case .document: return ("doc.text.fill", Color(red: 0.17, green: 0.42, blue: 0.82))
        case .spreadsheet: return ("tablecells.fill", Color(red: 0.13, green: 0.55, blue: 0.29))
        case .presentation: return ("play.rectangle.fill", Color(red: 0.90, green: 0.47, blue: 0.13))
        case .generic: return ("doc.fill", Color(red: 0.52, green: 0.55, blue: 0.60))
        }
    }
}

private struct VideoAttachment: View {
    @Environment(AppModel.self) private var model
    @Environment(\.conversationKey) private var conversationKey
    @Environment(\.displayScale) private var displayScale
    let message: Message
    let index: Int
    let token: String
    let attachment: Attachment
    let foreground: Color
    let maxSide: CGFloat
    let load: () -> Void
    @State private var player: AVPlayer?
    @State private var poster: NSImage?

    var body: some View {
        // Shaped like the video (rotation applied); the poster is its first frame.
        let size = AppModel.mediaFrame(width: poster.map { Int($0.size.width) } ?? attachment.width,
                                       height: poster.map { Int($0.size.height) } ?? attachment.height, maxSide: maxSide)
        Group {
            if let player {
                PlayerView(player: player, controls: .inline)
            } else {
                Button(action: load) {
                    ZStack {
                        if let poster {
                            Image(nsImage: poster).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                        } else {
                            Rectangle().fill(Color.black.opacity(0.6))
                        }
                        if model.videoLoading.contains(token) {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "play.circle.fill").font(.system(size: 40)).foregroundStyle(.white).shadow(radius: 4)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(attachment.filename)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: token) {
            if poster == nil, !conversationKey.isEmpty {
                poster = await model.videoPoster(conversationKey, message, index, maxPixel: Int(maxSide * max(displayScale, 2)))
            }
        }
        .onChange(of: model.videoURLs[token]) { _, url in
            guard let url else { return }
            let p = MediaDecode.videoPlayer(url, contentType: attachment.contentType)
            player = p
            p.play()
        }
        .onAppear {
            if player == nil, let url = model.videoURLs[token] { player = MediaDecode.videoPlayer(url, contentType: attachment.contentType) }
        }
        .onDisappear { player?.pause() }
    }
}

/// Animated GIF or sticker (NSImageView animates the data by itself), playing only while it can be seen.
struct AnimatedImage: NSViewRepresentable {
    let data: Data

    func makeNSView(context: Context) -> NSImageView {
        let v = VisibleAnimatingImageView()
        v.imageScaling = .scaleProportionallyUpOrDown
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        v.image = NSImage(data: data)
        return v
    }

    func updateNSView(_ v: NSImageView, context: Context) {
        if context.coordinator.data != data {
            context.coordinator.data = data
            v.image = NSImage(data: data)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(data: data) }
    final class Coordinator {
        var data: Data
        init(data: Data) { self.data = data }
    }
}

/// An image view that animates only while someone can see it. NSImageView keeps animating in a hidden view,
/// scrolled out of sight and in a window that is covered, minimized or on another Space, and each animation
/// costs about as much there as on screen (measured: 5% of a core for one 480 px GIF). Message rows are kept
/// when they leave the screen and whole lists when another chat is opened, so every GIF and animated sticker
/// seen since launch went on playing. Here they play in the active app, in a visible window, on screen.
final class VisibleAnimatingImageView: NSImageView {
    private static let all = NSHashTable<VisibleAnimatingImageView>.weakObjects()
    private static var observing = false
    private static var pending = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        animates = false
        Self.all.add(self)
        Self.observe()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func observe() {
        guard !observing else { return }
        observing = true
        let nc = NotificationCenter.default
        // Scrolling (a clip view's bounds), windows covered and uncovered, the app in front or not.
        for name in [NSView.boundsDidChangeNotification, NSWindow.didChangeOcclusionStateNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSScrollView.didEndLiveScrollNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { refreshSoon() } }
        }
    }

    /// Looks again at which images can be seen, once per pass of the run loop however often it is asked.
    static func refreshSoon() {
        guard !pending, all.count > 0 else { return }
        pending = true
        DispatchQueue.main.async {
            pending = false
            for v in all.allObjects { v.refresh() }
        }
    }

    private func refresh() {
        // The list it scrolls in tells when it scrolls (a clip view posts that only when asked to).
        if let clip = enclosingScrollView?.contentView, !clip.postsBoundsChangedNotifications {
            clip.postsBoundsChangedNotifications = true
        }
        let on = window.map { $0.occlusionState.contains(.visible) && !$0.isMiniaturized } == true && NSApp.isActive
            && !isHiddenOrHasHiddenAncestor && !visibleRect.intersection(bounds).isEmpty // not clipped to its bounds by itself
        if animates != on { animates = on }
    }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); Self.refreshSoon() }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); Self.refreshSoon() }
    override func viewDidHide() { super.viewDidHide(); Self.refreshSoon() }
    override func viewDidUnhide() { super.viewDidUnhide(); Self.refreshSoon() }
    override func layout() { super.layout(); Self.refreshSoon() }
}
