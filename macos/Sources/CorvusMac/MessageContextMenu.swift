import AppKit
import CorvusCore
import SwiftUI

/// The context menu of a message in the list: a bar of reactions on top (any emoji through "+"), then the
/// message's menu. A right click on a message never selects its text: only text the user selected first
/// gets the text menu (Copy, Look Up, …) when it is right-clicked.
@MainActor
enum MessageContextMenu {
    /// Handles a right click (or control-click) in `table`; returns false to leave the event to AppKit.
    static func handle(_ e: NSEvent, table: NSTableView, message m: Message, model: AppModel) -> Bool {
        guard #available(macOS 15, *) else { return false } // the SwiftUI context menu instead
        let menu = NSHostingMenu(rootView: MessageMenu(message: m).environment(model))
        menu.update() // builds the items from the SwiftUI content
        let point = table.convert(e.locationInWindow, from: nil)
        if model.connected && !m.deleted && MessageSelectionRules.canInteract(m) {
            let mine = m.reactions[model.account]
            var emojis = EmojiCatalog.quickReactions
            if let mine, !emojis.contains(mine) { emojis.append(mine) }
            let bar = ReactionBarView(emojis: emojis, mine: mine) { e in
                model.sendReaction(m.id, e)
            } more: { [weak table] in
                // after the menu closed
                DispatchQueue.main.async {
                    guard let table else { return }
                    showPicker(for: m, model: model, in: table, at: point)
                }
            }
            let item = NSMenuItem()
            item.view = bar
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
        NSMenu.popUpContextMenu(menu, with: e, for: table)
        return true
    }

    /// The full emoji picker in a popover at the clicked point.
    private static func showPicker(for m: Message, model: AppModel, in view: NSView, at point: NSPoint) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: EmojiPicker { [weak popover] e in
            model.sendReaction(m.id, e)
            popover?.close()
        }
        .environment(model)
        .font(TypeScale.body))
        popover.show(relativeTo: NSRect(x: point.x, y: point.y, width: 1, height: 1), of: view, preferredEdge: .minY)
    }

    #if DEBUG
    /// The reaction bar as a PNG (UI checks).
    static func barPNG(mine: String?) -> Data? {
        let v = ReactionBarView(emojis: EmojiCatalog.quickReactions, mine: mine, pick: { _ in }, more: {})
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }
    #endif

    /// Whether the click at `e` is on text the user selected (that keeps the text's own menu).
    static func isOnSelectedText(_ e: NSEvent, hit: NSView?) -> Bool {
        var v = hit
        while let x = v {
            // A selectable message text is a text field; while it has a selection, its field editor holds it.
            if let tv = x as? NSTextView ?? (x as? NSTextField)?.currentEditor() as? NSTextView {
                let r = tv.selectedRange()
                guard r.length > 0 else { return false }
                let i = tv.characterIndexForInsertion(at: tv.convert(e.locationInWindow, from: nil))
                return i >= r.location && i <= NSMaxRange(r)
            }
            if x is NSTableView { return false }
            v = x.superview
        }
        return false
    }
}

/// The row of reactions at the top of the message menu: a click reacts (on the own reaction, takes it
/// back), "+" opens the full picker.
private final class ReactionBarView: NSView {
    private let emojis: [String]
    private let mine: String?
    private let pick: (String) -> Void
    private let more: () -> Void
    private var hovered: Int?

    private static let cell: CGFloat = 34
    private static let inset: CGFloat = 10

    init(emojis: [String], mine: String?, pick: @escaping (String) -> Void, more: @escaping () -> Void) {
        self.emojis = emojis
        self.mine = mine
        self.pick = pick
        self.more = more
        let width = Self.inset * 2 + CGFloat(emojis.count + 1) * Self.cell
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.cell + 8))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Reactions")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    private func rect(_ i: Int) -> NSRect {
        NSRect(x: Self.inset + CGFloat(i) * Self.cell, y: 4, width: Self.cell, height: Self.cell)
    }

    private func index(at p: NSPoint) -> Int? {
        let i = Int(floor((p.x - Self.inset) / Self.cell))
        return i >= 0 && i <= emojis.count && p.y >= 0 && p.y <= bounds.height ? i : nil
    }

    override func mouseMoved(with event: NSEvent) { setHovered(index(at: convert(event.locationInWindow, from: nil))) }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { setHovered(nil) }

    private func setHovered(_ i: Int?) {
        guard hovered != i else { return }
        hovered = i
        needsDisplay = true
        if let i { toolTip = i < emojis.count ? (emojis[i] == mine ? "Remove reaction" : EmojiCatalog.names[emojis[i]] ?? emojis[i]) : "More reactions" }
    }

    override func mouseUp(with event: NSEvent) {
        guard let i = index(at: convert(event.locationInWindow, from: nil)) else { return }
        enclosingMenuItem?.menu?.cancelTracking()
        if i < emojis.count { pick(emojis[i]) } else { more() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 22)]
        for (i, e) in emojis.enumerated() {
            let r = rect(i)
            if e == mine || hovered == i {
                (e == mine ? NSColor.controlAccentColor.withAlphaComponent(hovered == i ? 0.35 : 0.25)
                           : NSColor.labelColor.withAlphaComponent(0.1)).setFill()
                NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            }
            let s = NSAttributedString(string: e, attributes: attrs)
            let size = s.size()
            s.draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2))
        }
        let r = rect(emojis.count).insetBy(dx: 3, dy: 3)
        NSColor.labelColor.withAlphaComponent(hovered == emojis.count ? 0.16 : 0.08).setFill()
        NSBezierPath(ovalIn: r).fill()
        if let plus = NSImage(systemSymbolName: "plus", accessibilityDescription: "More reactions")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold).applying(.init(paletteColors: [.labelColor]))) {
            let s = plus.size
            plus.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
        }
    }
}
