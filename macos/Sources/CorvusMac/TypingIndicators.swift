import AppKit
import CorvusCore
import SwiftUI

/// Who is typing in which chat (received) and what the composer told others (sent). Separate from `AppModel`:
/// typing changes often, and only the header subtitle and the bubble at the end of the list show it.
@MainActor @Observable
final class TypingIndicators {
    static let shared = TypingIndicators()

    private(set) var tracker = TypingTracker() {
        didSet { ChatListTyping.shared.update(tracker.conversations) } // the chat list rows
    }
    @ObservationIgnored private var outbox = TypingOutbox()
    @ObservationIgnored private var timer: Timer?
    /// When each group was last prepared for a send (`AppModel.prepareGroupSend`).
    @ObservationIgnored var prepared: [String: Int64] = [:]

    func typers(in key: String) -> [String] { tracker.typers(in: key) }

    fileprivate func apply(conversation key: String, typer: String, started: Bool) {
        var t = tracker
        // a repeated "started" only refreshes the timeout, but it has to be stored as well
        if t.apply(conversation: key, typer: typer, started: started, now: nowMs()) || started { tracker = t }
        ensureTimer()
    }

    fileprivate func clear(conversation key: String, typer: String) {
        var t = tracker
        if t.clear(conversation: key, typer: typer) { tracker = t }
    }

    fileprivate func outgoing(_ change: (inout TypingOutbox) -> [TypingOutbox.Action]) -> [TypingOutbox.Action] {
        let actions = change(&outbox)
        ensureTimer()
        return actions
    }

    /// One timer while anything is going on: expires received indicators and stops our own after a pause.
    private func ensureTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { TypingIndicators.shared.tick() }
        }
    }

    private func tick() {
        let now = nowMs()
        var t = tracker
        if t.expire(now: now) { tracker = t }
        let stops = outbox.tick(now: now)
        if !stops.isEmpty { onActions?(stops) }
        if tracker.isEmpty && outbox.key == nil {
            timer?.invalidate()
            timer = nil
        }
    }

    @ObservationIgnored fileprivate var onActions: (([TypingOutbox.Action]) -> Void)?
}

extension AppModel {
    /// A `typingMessage` envelope. Indicators of blocked people and of unaccepted requests are not shown.
    func handleTyping(_ e: TypingEvent) {
        let sender = chats.resolveKey(e.sender)
        guard !sender.isEmpty, sender != account else { return }
        let key = e.groupId.isEmpty ? sender : GroupInfo.key(forId: e.groupId)
        guard chats.convs[key] != nil, !(e.started && isQuiet(key, author: sender)) else { return }
        TypingIndicators.shared.apply(conversation: key, typer: sender, started: e.started)
    }

    /// A message from someone ends their typing indicator.
    func typingEnded(_ key: String, typer: String) {
        TypingIndicators.shared.clear(conversation: key, typer: typer)
    }

    /// "typing …" for the chat header; nil when nobody types.
    func typingLabel(_ key: String) -> String? {
        let who = TypingIndicators.shared.typers(in: key)
        guard !who.isEmpty else { return nil }
        guard chats.convs[key]?.isGroup == true else { return "typing …" }
        let names = who.map { memberName($0) }
        if names.count == 1 { return "\(names[0]) is typing …" }
        if names.count == 2 { return "\(names[0]) and \(names[1]) are typing …" }
        return "\(names.count) people are typing …"
    }

    /// The composer text changed: tells the chat that we are typing (only when switched on in Settings →
    /// Privacy, and not to an unaccepted request, never to blocked people).
    func composerEdited() {
        guard let key = current else { return }
        let allowed = privacy.typingIndicators && connected && mayAcknowledge(key) && !isSendLocked(key) && editKey.isEmpty
        let empty = composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sendTyping(TypingIndicators.shared.outgoing { $0.edited(conversation: key, empty: empty, allowed: allowed, now: nowMs()) })
        if !empty { prepareGroupSend(key) }
    }

    /// Typing in a group: the backend hands our sender key to the members that lack it, so the message
    /// goes out in one request when sent. Asked at most every few minutes per group (whether or not
    /// typing indicators are on).
    private func prepareGroupSend(_ key: String) {
        guard connected, let c = chats.convs[key], c.isGroup, mayAcknowledge(key), !isSendLocked(key) else { return }
        let now = nowMs()
        if let last = TypingIndicators.shared.prepared[key], now - last < 10 * 60 * 1000 { return }
        TypingIndicators.shared.prepared[key] = now
        var p: JSON = [:]
        addRecipient(&p, c)
        Task { [p] in _ = try? await cli.call("prepareGroupSend", p) } // signal-cli does not know it: no harm
    }

    /// The message was sent or the chat closed: "stopped" if "started" was sent.
    func composerTypingReset() {
        sendTyping(TypingIndicators.shared.outgoing { $0.reset() })
    }

    private func sendTyping(_ actions: [TypingOutbox.Action]) {
        TypingIndicators.shared.onActions = { [weak self] in self?.sendTyping($0) }
        for a in actions {
            let (key, stop): (String, Bool) = switch a {
            case .start(let k): (k, false)
            case .stop(let k): (k, true)
            }
            guard connected, let c = chats.convs[key] else { continue }
            var p: JSON = ["stop": stop]
            addRecipient(&p, c)
            Task { [p] in _ = try? await cli.call("sendTyping", p) }
        }
    }
}

/// "… is typing" bubble at the end of a message list.
struct TypingBubbleRow: View {
    @Environment(AppModel.self) private var model
    let key: String
    let isGroup: Bool

    var body: some View {
        let who = TypingIndicators.shared.typers(in: key)
        if !who.isEmpty {
            HStack(alignment: .bottom, spacing: 8) {
                if isGroup, let first = who.first {
                    AvatarView(image: model.avatars[first] ?? Media.placeholderAvatar(key: first, title: model.memberName(first)), size: 28)
                }
                TypingDots()
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(RoundedRectangle(cornerRadius: CGFloat(model.appearance.radius), style: .continuous)
                        .fill(model.appearance.inBgColor))
                Spacer(minLength: 0)
            }
            .padding(.top, 10)
            .accessibilityLabel(model.typingLabel(key) ?? "")
            .transition(.opacity)
        }
    }
}

private struct TypingDots: View {
    var body: some View { PulsingDots(size: 7, spacing: 4, low: 0.3) }
}

/// Three dots fading in and out one after another, animated by Core Animation: a SwiftUI animation that
/// repeats forever had the main thread render its view in every frame, also after it left the screen
/// (a kept message row), at ~10% CPU with nothing happening.
struct PulsingDots: NSViewRepresentable {
    let size: CGFloat
    let spacing: CGFloat
    let low: Float

    func makeNSView(context: Context) -> DotsView { DotsView(size: size, spacing: spacing, low: low) }
    func updateNSView(_ v: DotsView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DotsView, context: Context) -> CGSize? { nsView.intrinsicContentSize }

    final class DotsView: NSView {
        private let size: CGFloat, spacing: CGFloat, low: Float
        private var dots: [CALayer] = []

        init(size: CGFloat, spacing: CGFloat, low: Float) {
            self.size = size
            self.spacing = spacing
            self.low = low
            super.init(frame: NSRect(x: 0, y: 0, width: size * 3 + spacing * 2, height: size))
            wantsLayer = true
            for i in 0..<3 {
                let d = CALayer()
                d.frame = CGRect(x: CGFloat(i) * (size + spacing), y: 0, width: size, height: size)
                d.cornerRadius = size / 2
                d.opacity = low
                layer?.addSublayer(d)
                dots.append(d)
            }
            updateColors()
        }

        required init?(coder: NSCoder) { fatalError() }

        override var intrinsicContentSize: NSSize { NSSize(width: size * 3 + spacing * 2, height: size) }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateColors()
        }

        private func updateColors() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                for d in dots { d.backgroundColor = NSColor.secondaryLabelColor.cgColor }
            }
        }

        /// Animated only while in a window that is on screen.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                for d in dots { d.removeAllAnimations() }
                return
            }
            let now = CACurrentMediaTime()
            for (i, d) in dots.enumerated() where d.animation(forKey: "pulse") == nil {
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = low
                a.toValue = 1
                a.duration = 0.5
                a.autoreverses = true
                a.repeatCount = .infinity
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                a.beginTime = now + Double(i) * 0.18
                a.fillMode = .backwards
                d.add(a, forKey: "pulse")
            }
        }
    }
}
