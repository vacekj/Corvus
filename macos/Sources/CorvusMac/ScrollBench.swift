import AppKit
import QuartzCore

/// Scroll benchmark for development: with CORVUS_SCROLL_BENCH set, the first open chat is scrolled up and
/// down at a steady speed, one step per display refresh, and frame timing is logged with the perf marks
/// (`log show --predicate 'subsystem == "io.github.corvus.mac"'`). A frame counts as dropped when the
/// display link missed a refresh, i.e. the main thread did not finish a frame in time.
@MainActor
final class ScrollBench: NSObject {
    static let shared = ScrollBench()
    private var link: CADisplayLink?
    private weak var scroll: NSScrollView?
    private var last: CFTimeInterval = 0
    private var deltas: [Double] = []
    private var hitches: [String] = []
    private var step: CGFloat = 0
    private var phase = 0
    private var frames = 0
    private var poll: Timer?
    /// Where the window was before the run moved it to the fastest screen (put back when done).
    private var originalFrame: (NSWindow, NSRect)?
    private var cellCounts = (0, 0)

    static let framesPerLeg = Int(ProcessInfo.processInfo.environment["CORVUS_SCROLL_BENCH_FRAMES"] ?? "") ?? 600
    static var enabled: Bool { ProcessInfo.processInfo.environment["CORVUS_SCROLL_BENCH"] != nil }

    private weak var model: AppModel?

    func arm(_ model: AppModel) {
        self.model = model
        if let n = ProcessInfo.processInfo.environment["CORVUS_OPEN_BENCH"].flatMap(Int.init) { openBench(n); return }
        if let n = ProcessInfo.processInfo.environment["CORVUS_INFO_BENCH"].flatMap(Int.init) { infoBench(n); return }
        guard Self.enabled else { return }
        poll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tryStart() }
        }
    }

    private func tryStart() {
        // Run on the fastest screen (a ProMotion panel next to a 60 Hz monitor).
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) }),
           let best = NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }),
           (window.screen?.maximumFramesPerSecond ?? 0) < best.maximumFramesPerSecond {
            Perf.mark("scroll bench: moving the window to the \(best.maximumFramesPerSecond) Hz screen")
            if originalFrame == nil { originalFrame = (window, window.frame) }
            window.setFrame(best.visibleFrame, display: true)
            return
        }
        // CORVUS_SCROLL_BENCH_CHAT: part of the title of the chat to open for the run.
        if let model, model.current == nil, let want = ProcessInfo.processInfo.environment["CORVUS_SCROLL_BENCH_CHAT"],
           let c = (want == "largest" ? model.chats.convs.values.max(by: { $0.msgs.count < $1.msgs.count }) : nil)
               ?? model.chats.convs.values.first(where: { model.title($0).caseInsensitiveCompare(want) == .orderedSame })
               ?? model.chats.convs.values.first(where: { model.title($0).localizedCaseInsensitiveContains(want) }) {
            model.openConversation(c.key)
            return
        }
        if model?.current == nil { Perf.mark("scroll bench: waiting for an open chat") }
        guard link == nil, let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let sv = Self.scrollViews(window.contentView!)
                  .filter({ !$0.isHiddenOrHasHiddenAncestor && $0.convert($0.bounds, to: nil).minX > 200 }) // not a kept, hidden list
                  .max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
              (sv.documentView?.frame.height ?? 0) > sv.contentView.bounds.height * 3 else { return }
        poll?.invalidate()
        scroll = sv
        let speed = Double(ProcessInfo.processInfo.environment["CORVUS_SCROLL_BENCH"] ?? "") ?? 3000 // points per second
        step = CGFloat(speed / Double(window.screen?.maximumFramesPerSecond ?? 120))
        cellCounts = (MessageCellView.layouts, MessageCellView.configured)
        MessageCellView.stats = [[Double]](repeating: [0, 0], count: 4)
        Perf.mark("scroll bench: start, \(Int(speed)) pt/s, screen \(window.screen?.maximumFramesPerSecond ?? 0) Hz")
        let l = sv.displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        ScrollHold.shared.began() // as a live scroll with the trackpad
    }

    @objc private func tick(_ l: CADisplayLink) {
        if last > 0 {
            let d = (l.timestamp - last) * 1000
            deltas.append(d)
            if d > 12, let sv = scroll { hitches.append(String(format: "%.0fms@%.0f", d, sv.contentView.bounds.origin.y)) }
        }
        last = l.timestamp
        guard let sv = scroll, let doc = sv.documentView else { finish(l); return }
        frames += 1
        let clip = sv.contentView
        let maxY = max(0, doc.frame.height - clip.bounds.height)
        var y = clip.bounds.origin.y
        let flipped = doc.isFlipped
        // phase 0: towards older messages, phase 1: back towards the newest
        let up = phase == 0
        y += (up == flipped ? -step : step)
        let limitHit = y <= 0 || y >= maxY
        y = min(max(y, 0), maxY)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        sv.reflectScrolledClipView(clip)
        if limitHit || frames > Self.framesPerLeg {
            phase += 1
            frames = 0
            if phase > 1 { finish(l) }
        }
    }

    private func finish(_ l: CADisplayLink) {
        l.invalidate()
        link = nil
        ScrollHold.shared.ended()
        let screen = scroll?.window?.screen
        if let (window, frame) = originalFrame { window.setFrame(frame, display: true) } // after reading its screen
        let d = deltas.sorted()
        guard !d.isEmpty, let screen else { return }
        let period = 1000 / Double(screen.maximumFramesPerSecond)
        Perf.mark("scroll bench: ran on \(screen.localizedName) at \(screen.maximumFramesPerSecond) Hz")
        let dropped = deltas.reduce(0) { $0 + max(0, Int(($1 / period).rounded()) - 1) }
        let p = { (q: Double) in d[min(d.count - 1, Int(Double(d.count) * q))] }
        Self.logHitches(hitches)
        Perf.mark(String(format: "scroll bench: %d frames, %d dropped (%.1f%%), p50 %.1f ms, p95 %.1f ms, p99 %.1f ms, max %.1f ms",
                         deltas.count, dropped, 100 * Double(dropped) / Double(deltas.count + dropped), p(0.5), p(0.95), p(0.99), d.last!))
        Perf.mark("scroll bench: \(MessageCellView.layouts - cellCounts.0) row layouts, \(MessageCellView.configured - cellCounts.1) rows configured; row layouts (count, ms) new/entered window/resized/other: \(MessageCellView.stats.map { "\(Int($0[0])) \(Int($0[1]))" }.joined(separator: " / "))")
    }

    /// CORVUS_OPEN_BENCH=n: opens the largest chats in turn, n times, and logs how long each open takes until
    /// the new state is committed to the screen (the Core Animation transaction holding the change is done).
    private func openBench(_ n: Int) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6)) // history loaded, window up
            guard let model else { return }
            // The first 16 chats of the chat list in turn: more than are kept ready, so cold opens are included.
            let keys = model.chatListItems(archived: false).prefix(16).map(\.key)
            guard !keys.isEmpty else { return }
            var times: [Double] = [], cold: [Double] = [], coldFirst: [Double] = []
            for i in 0..<n {
                let key = keys[i % keys.count]
                let wasWarm = model.warmChats.contains(key)
                let t = CACurrentMediaTime()
                let done: Double = await withCheckedContinuation { cont in
                    CATransaction.begin()
                    CATransaction.setCompletionBlock { cont.resume(returning: (CACurrentMediaTime() - t) * 1000) }
                    model.openConversation(key)
                    CATransaction.commit()
                }
                // the SwiftUI update runs at the end of this run loop pass; wait for it to be on screen
                let shown: Double = await withCheckedContinuation { cont in
                    DispatchQueue.main.async {
                        CATransaction.begin()
                        CATransaction.setCompletionBlock { cont.resume(returning: (CACurrentMediaTime() - t) * 1000) }
                        CATransaction.commit()
                    }
                }
                times.append(shown)
                _ = done
                // The switch (header, composer, selection) is committed before the list build starts.
                let switched = WarmListsContainer.lastBuildStart > t ? (WarmListsContainer.lastBuildStart - t) * 1000 : shown
                if !wasWarm { cold.append(shown); coldFirst.append(switched) }
                try? await Task.sleep(for: .milliseconds(250))
            }
            let c = cold.sorted(), f = coldFirst.sorted()
            if !c.isEmpty {
                Perf.mark(String(format: "open bench: %d cold opens, switch committed p50 %.1f ms, max %.1f ms; messages p50 %.1f ms, max %.1f ms",
                                 c.count, f[f.count / 2], f.last!, c[c.count / 2], c.last!))
            }
            let d = times.sorted()
            Perf.mark(String(format: "open bench: %d opens, p50 %.1f ms, p90 %.1f ms, max %.1f ms; all: %@", d.count,
                             d[d.count / 2], d[min(d.count - 1, d.count * 9 / 10)], d.last!,
                             times.map { String(format: "%.0f", $0) }.joined(separator: " ")))
        }
    }

    /// CORVUS_INFO_BENCH=n: in the largest chat, shows and hides the info panel n times each and logs the
    /// frame times of the 700 ms after each toggle (the panel's animation and the list's new layout).
    private func infoBench(_ n: Int) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            // never a chat with unread messages (opening it would send read receipts)
            guard let model, let c = model.chats.convs.values.filter({ $0.unread == 0 })
                .max(by: { $0.msgs.count < $1.msgs.count }) else { return }
            model.infoPanelShown = false
            model.openConversation(c.key)
            try? await Task.sleep(for: .seconds(3))
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
                  let view = window.contentView else { return }
            var worst: [Double] = [], all: [Double] = []
            let layouts = MessageCellView.layouts
            MessageCellView.stats = [[Double]](repeating: [0, 0], count: 4)
            Perf.mark("info bench: begin")
            for _ in 0..<(n * 2) {
                let recorder = FrameRecorder()
                let l = view.displayLink(target: recorder, selector: #selector(FrameRecorder.tick(_:)))
                l.add(to: .main, forMode: .common)
                model.toggleInfoPanel()
                try? await Task.sleep(for: .milliseconds(700))
                l.invalidate()
                worst.append(recorder.deltas.max() ?? 0)
                all += recorder.deltas
            }
            let d = all.sorted()
            guard !d.isEmpty else { return }
            Perf.mark(String(format: "info bench: %d toggles, frames p50 %.1f ms, p95 %.1f ms, max %.1f ms; worst per toggle: %@; %d row layouts",
                             n * 2, d[d.count / 2], d[min(d.count - 1, d.count * 95 / 100)], d.last!,
                             worst.map { String(format: "%.0f", $0) }.joined(separator: " "), MessageCellView.layouts - layouts)
                + "; (count, ms) new/entered/resized/other: " + MessageCellView.stats.map { "\(Int($0[0])) \(Int($0[1]))" }.joined(separator: " / "))
        }
    }

    private final class FrameRecorder: NSObject {
        var last: CFTimeInterval = 0
        var deltas: [Double] = []
        @objc func tick(_ l: CADisplayLink) {
            if last > 0 { deltas.append((l.timestamp - last) * 1000) }
            last = l.timestamp
        }
    }

    private static func logHitches(_ h: [String]) {
        if !h.isEmpty { Perf.mark("scroll bench hitches: " + h.prefix(60).joined(separator: " ")) }
    }

    private static func scrollViews(_ v: NSView) -> [NSScrollView] {
        var out: [NSScrollView] = []
        if let s = v as? NSScrollView { out.append(s) }
        for c in v.subviews { out += scrollViews(c) }
        return out
    }
}

