import Foundation

/// A message shown before signal-cli confirmed the send. It is kept out of the encrypted
/// history until the send succeeds, so a failed send leaves no stale record.
public struct PendingSend {
    public var conversationKey = ""
    public var temporaryTimestamp: Int64 = 0
    public var message = Message()
    public var echoReceived = false
    public init() {}
}

/// The UI-free chat model: conversations, aliases and the rules for merging messages,
/// reactions and edits (ported from MainWindow.cpp). Mutating methods return the history
/// records that have to be persisted.
public struct ChatState {
    public var convs: [String: Conversation] = [:]
    public var alias: [String: String] = [:]          // uuid -> number
    public var contactNames: [String: String] = [:]   // key -> contact name from signal-cli
    public var pendingSends: [String: PendingSend] = [:]
    public var account = ""
    var unmatchedReceipts: [ReceiptEvent] = []     // receipts for messages not (yet) in the history

    public init() {}

    public func resolveKey(_ id: String) -> String { alias[id] ?? id }

    /// number → account id (ACI) for every chat filed under a number whose account is known.
    public var accountsByNumber: [String: String] {
        var out: [String: String] = [:]
        for (uuid, number) in alias where number.hasPrefix("+") && UUID(uuidString: uuid) != nil {
            out[number] = uuid
        }
        for (key, c) in convs where key.hasPrefix("+") && out[key] == nil && UUID(uuidString: c.aci) != nil {
            out[key] = c.aci
        }
        return out
    }

    /// Chats filed under a number keep the account id the aliases give them (`Conversation.aci`), and
    /// aliases lost since (the backend no longer reports the number) come back from the chats. Returns
    /// the records to persist.
    public mutating func syncChatAccounts() -> [JSON] {
        for (key, c) in convs where key.hasPrefix("+") && UUID(uuidString: c.aci) != nil && alias[c.aci] == nil {
            alias[c.aci] = key
        }
        var out: [JSON] = []
        for (uuid, number) in alias where number.hasPrefix("+") && UUID(uuidString: uuid) != nil {
            guard let c = convs[number], !c.isGroup, c.aci != uuid else { continue }
            // One that still holds (contacts can list an old account of the number too) is kept.
            if !c.aci.isEmpty && alias[c.aci] == number { continue }
            convs[number]!.aci = uuid
            out.append(Records.aci(number, uuid))
        }
        return out
    }

    /// Makes sure the conversation exists.
    public mutating func ensure(_ key: String, title: String = "", group: Bool = false) {
        if convs[key] != nil { return }
        var c = Conversation(key: key, title: title.isEmpty ? key : title, isGroup: group)
        if c.title == key { c.title = contactNames[key] ?? key } // saved contact name, if known
        convs[key] = c
    }

    /// Drops the stored preview images of attachments (not of stickers). Returns how many were removed.
    public mutating func stripAttachmentThumbnails() -> Int {
        var n = 0
        for key in convs.keys {
            for i in convs[key]!.msgs.indices {
                for a in convs[key]!.msgs[i].attachments.indices
                where !convs[key]!.msgs[i].attachments[a].thumb.isEmpty && !convs[key]!.msgs[i].attachments[a].isSticker {
                    convs[key]!.msgs[i].attachments[a].thumb = Data()
                    n += 1
                }
            }
        }
        return n
    }

    public func displayName(_ key: String) -> String {
        let r = resolveKey(key)
        if !account.isEmpty && (key == account || r == account) { return "You" }
        return convs[r]?.title ?? key
    }

    /// Who wrote an incoming message, as shown: the name it came with, else the person's current name. A
    /// message from someone the backend could not name yet came with the UUID as the name.
    public func senderName(_ m: Message) -> String {
        if !m.sender.isEmpty && !People.isServiceId(m.sender) { return m.sender }
        return displayName(m.authorKey)
    }

    public func effectiveAuthor(_ c: Conversation, _ m: Message) -> String {
        if !m.authorKey.isEmpty { return m.authorKey }
        if m.outgoing { return account }
        return c.isGroup ? "" : c.key
    }

    func authorMatches(_ c: Conversation, _ m: Message, _ authors: [String]) -> Bool {
        let mk = effectiveAuthor(c, m)
        return authors.contains { !$0.isEmpty && (mk == $0 || mk == resolveKey($0)) }
    }

    /// Authors empty => match by timestamp only. Matches the original or the latest edit timestamp.
    public func findMessage(_ c: Conversation, ts: Int64, authors: [String]) -> Int? {
        let nonEmpty = authors.filter { !$0.isEmpty }
        // Runs over the whole chat for every new message (the duplicate check): fields are read in
        // place, without copying each message.
        return c.msgs.withUnsafeBufferPointer { buf in
            var i = buf.count
            while i > 0 {
                i -= 1
                if buf[i].ts != ts && !(buf[i].hasExtras && buf[i].editTs > 0 && buf[i].editTs == ts) { continue }
                if nonEmpty.isEmpty || authorMatches(c, buf[i], nonEmpty) { return i }
            }
            return nil
        }
    }

    public func pendingTimestamps(_ key: String) -> Set<Int64> {
        Set(pendingSends.values.lazy.filter { $0.conversationKey == key }.map(\.temporaryTimestamp))
    }

    public func isPendingPreview(_ key: String, ts: Int64) -> Bool {
        pendingSends.values.contains { $0.conversationKey == key && $0.temporaryTimestamp == ts }
    }

    // MARK: - History

    public mutating func loadHistory(_ records: [JSON]) {
        for o in records { applyRecord(o) }
        rebuildPins()
    }

    /// One history record (see `Records`): a message, a change to one, or a setting of a chat.
    mutating func applyRecord(_ o: JSON) {
        do {
            let t = jsonString(o["t"])
            let key = jsonString(o["c"])
            if key.isEmpty { return }
            let group = key.hasPrefix("g:")
            switch t {
            case "m":
                ensure(key, title: group ? "Group" : key, group: group)
                convs[key]!.insertSorted(Records.messageFromRecord(o))
            case "n":
                ensure(key, title: key, group: group)
                convs[key]!.storedName = jsonString(o["n"])
                if !convs[key]!.storedName.isEmpty && convs[key]!.localNickname.isEmpty {
                    convs[key]!.title = convs[key]!.storedName
                }
            case "p":
                ensure(key, title: key, group: group)
                let nick = jsonString(o["n"])
                convs[key]!.localNickname = nick
                let stored = convs[key]!.storedName
                convs[key]!.title = !nick.isEmpty ? nick : (contactNames[key] ?? (stored.isEmpty ? key : stored))
            case "d":
                convs.removeValue(forKey: key)
            case "u", "r":
                guard let c = convs[key] else { return }
                let au = jsonString(o["au"])
                guard let i = findMessage(c, ts: jsonInt64(o["ts"]), authors: au.isEmpty ? [] : [au]) else { return }
                if t == "u" {
                    Records.applyExtras(&convs[key]!.msgs[i], jsonObject(o["d"]))
                } else {
                    let by = jsonString(o["by"]), e = jsonString(o["e"])
                    if e.isEmpty { convs[key]!.msgs[i].reactions.removeValue(forKey: by) }
                    else { convs[key]!.msgs[i].reactions[by] = e }
                }
            case "k":
                ensure(key, title: key, group: group)
                convs[key]!.muted = jsonBool(o["v"])
                convs[key]!.muteUntilMs = convs[key]!.muted ? jsonInt64(o["u"]) : 0
            case "fo":
                ensure(key, title: key, group: group)
                convs[key]!.folders = Set(jsonArray(o["v"]).map(jsonString).filter { !$0.isEmpty })
            case "wp":
                ensure(key, title: key, group: group)
                convs[key]!.wallpaper = jsonString(o["v"])
            case "e":
                ensure(key, title: key, group: group)
                convs[key]!.expirationSeconds = jsonInt(o["v"])
            case "a":
                ensure(key, title: key, group: group)
                convs[key]!.archived = jsonBool(o["v"])
                convs[key]!.sigArchived = jsonBool(o["s"])
            case "pin":
                ensure(key, title: key, group: group)
                convs[key]!.pinned = jsonBool(o["v"])
            case "mu":
                ensure(key, title: key, group: group)
                convs[key]!.markedUnread = jsonBool(o["v"])
            case "ac":
                guard !group else { return }
                ensure(key, title: key)
                convs[key]!.aci = jsonString(o["v"])
            default:
                break
            }
        }
    }

    /// Everything that is needed to recreate the current state (for compaction).
    public func allRecords() -> [JSON] { records(keepMessages: { _ in Int.max }) }

    /// A small copy of the state for showing the chat list at once while the full history is unlocked:
    /// the `recentChats` chats at the top of the list with their newest `messages` messages (a list row
    /// costs more to show than its messages: the others come with the full history).
    public func snapshotRecords(recentChats: Int, messages: Int) -> [JSON] {
        let recent = sortedConversations(archived: false).prefix(recentChats).map(\.key)
        return records(keys: recent.sorted(), keepMessages: { _ in messages })
    }

    /// The records that restore the settings of a chat (everything persisted about it but its messages).
    static func settingRecords(_ c: Conversation) -> [JSON] {
        var out: [JSON] = []
        if !c.storedName.isEmpty { out.append(Records.name(c.key, c.storedName)) }
        if !c.localNickname.isEmpty { out.append(Records.nickname(c.key, c.localNickname)) }
        if c.archived || c.sigArchived { out.append(Records.archive(c.key, archived: c.archived, sigArchived: c.sigArchived)) }
        if c.muted { out.append(Records.mute(c.key, true, until: c.muteUntilMs)) }
        if !c.folders.isEmpty { out.append(Records.folders(c.key, c.folders)) }
        if !c.wallpaper.isEmpty { out.append(Records.wallpaper(c.key, c.wallpaper)) }
        if c.pinned { out.append(Records.pin(c.key, true)) }
        if c.markedUnread { out.append(Records.markedUnread(c.key, true)) }
        if !c.aci.isEmpty { out.append(Records.aci(c.key, c.aci)) }
        out.append(Records.expiration(c.key, c.expirationSeconds))
        return out
    }

    /// Whether two states of a chat persist the same settings (`settingRecords`).
    static func sameSettings(_ a: Conversation, _ b: Conversation) -> Bool {
        a.storedName == b.storedName && a.localNickname == b.localNickname && a.archived == b.archived
            && a.sigArchived == b.sigArchived && a.muted == b.muted && a.muteUntilMs == b.muteUntilMs
            && a.folders == b.folders && a.wallpaper == b.wallpaper && a.pinned == b.pinned
            && a.markedUnread == b.markedUnread && a.expirationSeconds == b.expirationSeconds && a.aci == b.aci
    }

    private func records(keys: [String]? = nil, keepMessages: (String) -> Int) -> [JSON] {
        var out: [JSON] = []
        for k in keys ?? convs.keys.sorted() {
            let c = convs[k]!
            out.append(contentsOf: ChatState.settingRecords(c))
            let keep = keepMessages(k)
            for m in (keep >= c.msgs.count ? c.msgs[...] : c.msgs.suffix(keep)) where !isPendingPreview(c.key, ts: m.ts) {
                out.append(Records.message(c.key, m))
                for (by, e) in m.reactions.sorted(by: { $0.key < $1.key }) {
                    out.append(Records.reaction(c.key, ts: m.ts, author: effectiveAuthor(c, m), by: by, emoji: e))
                }
            }
        }
        return out
    }

    // MARK: - Changes (each returns the records to persist)

    /// Adds a message unless it is a duplicate. Returns nil for a duplicate.
    public mutating func addMessage(_ key: String, _ m: Message, title: String = "", group: Bool = false) -> (index: Int, records: [JSON])? {
        ensure(key, title: title, group: group)
        // In a closure so no second reference to the messages is alive during the insert (that would
        // copy the whole array for every message).
        let (duplicate, previousOrder): (Bool, Int64) = {
            let c = convs[key]!
            return (findMessage(c, ts: m.ts, authors: [effectiveAuthor(c, m)]) != nil, c.msgs.last?.sortTs ?? 0)
        }()
        if duplicate { return nil }
        var message = m
        // Always append new arrivals in local receive order. The original Signal timestamp
        // remains untouched because quotes, edits and reactions use it as the message ID.
        message.orderTs = max(message.orderTs, max(nowMs(), previousOrder + 1))
        let at = convs[key]!.insertSorted(message)
        var recs = [Records.message(key, message)]
        // Like the official client: activity brings an archived chat back, unless it is muted
        // (Signal's "keep muted chats archived").
        if convs[key]!.archived && !convs[key]!.isMuted(at: nowMs()) {
            convs[key]!.archived = false
            recs.append(Records.archive(key, archived: false, sigArchived: convs[key]!.sigArchived))
        }
        return (at, recs)
    }

    public mutating func applyReaction(_ key: String, ts: Int64, authors: [String], reactor: String, emoji: String) -> JSON? {
        guard let c = convs[key], let i = findMessage(c, ts: ts, authors: authors) else { return nil }
        if c.msgs[i].deleted { return nil } // nothing to react to any more
        if emoji.isEmpty { convs[key]!.msgs[i].reactions.removeValue(forKey: reactor) }
        else { convs[key]!.msgs[i].reactions[reactor] = emoji }
        let m = convs[key]!.msgs[i]
        return Records.reaction(key, ts: m.ts, author: effectiveAuthor(c, m), by: reactor, emoji: emoji) // original ts = stable identity
    }

    public mutating func applyEdit(_ key: String, targetTs: Int64, authors: [String], text: String, newTs: Int64,
                                   styles: [TextStyleRange] = [], mentions: [MentionRange] = [],
                                   linkPreview: LinkPreview = LinkPreview()) -> JSON? {
        guard let c = convs[key], let i = findMessage(c, ts: targetTs, authors: authors) else { return nil }
        if c.msgs[i].deleted || newTs <= c.msgs[i].latestTs { return nil } // deleted / already applied / outdated revision
        convs[key]!.msgs[i].text = text
        convs[key]!.msgs[i].textStyles = styles
        convs[key]!.msgs[i].mentions = mentions
        convs[key]!.msgs[i].editTs = newTs
        convs[key]!.msgs[i].editCount += 1
        convs[key]!.msgs[i].linkPreview = linkPreview.isValid ? linkPreview : LinkPreview() // the edit carries its own preview
        return Records.edit(key, convs[key]!.msgs[i])
    }

    /// A vote on a poll (from anyone in the chat, including our other devices). Returns the record to persist.
    public mutating func applyPollVote(_ key: String, targetTs: Int64, authors: [String], voter: String,
                                       options: [Int], voteCount: Int) -> JSON? {
        guard let c = convs[key], let i = findMessage(c, ts: targetTs, authors: authors) ?? findMessage(c, ts: targetTs, authors: []),
              c.msgs[i].isPoll, !c.msgs[i].deleted, !c.msgs[i].poll.ended else { return nil }
        guard convs[key]!.msgs[i].poll.applyVote(voter: voter, options: options, voteCount: voteCount) else { return nil }
        return Records.pollUpdate(key, convs[key]!.msgs[i])
    }

    /// The author closed the poll: no more votes.
    public mutating func applyPollTerminate(_ key: String, targetTs: Int64, authors: [String]) -> JSON? {
        guard let c = convs[key], let i = findMessage(c, ts: targetTs, authors: authors),
              c.msgs[i].isPoll, !c.msgs[i].poll.ended else { return nil }
        convs[key]!.msgs[i].poll.ended = true
        return Records.pollUpdate(key, convs[key]!.msgs[i])
    }

    /// View Once media was opened: the reference is dropped for good. Returns the record to persist.
    public mutating func markViewOnceViewed(_ key: String, ts: Int64, authors: [String]) -> JSON? {
        guard let c = convs[key], let i = findMessage(c, ts: ts, authors: authors), c.msgs[i].viewOnce,
              !c.msgs[i].viewOnceViewed else { return nil }
        convs[key]!.msgs[i].viewOnceViewed = true
        convs[key]!.msgs[i].attachments = []
        return Records.viewOnceUpdate(key, convs[key]!.msgs[i])
    }

    /// Delete for everyone (ours or the author's): the message turns into a placeholder.
    /// Authors empty => match by timestamp only. Returns the record for the history, nil if nothing changed.
    public mutating func applyDelete(_ key: String, targetTs: Int64, authors: [String]) -> JSON? {
        guard let c = convs[key], let i = findMessage(c, ts: targetTs, authors: authors) else { return nil }
        if c.msgs[i].deleted { return nil } // redelivery
        convs[key]!.msgs[i].markDeleted()
        return Records.deletion(key, convs[key]!.msgs[i])
    }

    /// Starts the local timer of incoming disappearing messages (when the chat is looked at).
    public func hasIncomingExpirationToStart(_ key: String) -> Bool {
        convs[key]?.msgs.contains { !$0.outgoing && $0.expiresInSeconds > 0 && $0.expirationStartMs == 0 } ?? false
    }

    public mutating func startIncomingExpirationTimers(_ key: String, now: Int64) -> [JSON] {
        guard convs[key] != nil else { return [] }
        var recs: [JSON] = []
        for i in convs[key]!.msgs.indices {
            let m = convs[key]!.msgs[i]
            if m.outgoing || m.expiresInSeconds <= 0 || m.expirationStartMs > 0 { continue }
            convs[key]!.msgs[i].expirationStartMs = now
            recs.append(Records.expirationUpdate(key, convs[key]!.msgs[i]))
        }
        return recs
    }

    private static func isExpired(_ m: Message, now: Int64) -> Bool {
        m.expiresInSeconds > 0 && m.expirationStartMs > 0 && now - m.expirationStartMs >= Int64(m.expiresInSeconds) * 1000
    }

    /// Whether any message is due (read-only: calling the mutating `expireMessages` on an observed model
    /// counts as a change even when nothing is removed, and every chat view is rebuilt).
    public func hasExpiredMessages(now: Int64) -> Bool {
        convs.values.contains { c in c.msgs.contains { ChatState.isExpired($0, now: now) } }
    }

    /// When the next disappearing message is due (ms since 1970), nil if no timer is running.
    public func nextExpiryMs() -> Int64? {
        var due: Int64?
        // Runs after every history write over the whole history: fields are read in place, without copying
        // each message (a copy retains all its strings and arrays).
        for c in convs.values {
            c.msgs.withUnsafeBufferPointer { buf in
                for i in buf.indices where buf[i].expiresInSeconds > 0 && buf[i].expirationStartMs > 0 {
                    let at = buf[i].expirationStartMs + Int64(buf[i].expiresInSeconds) * 1000
                    if due == nil || at < due! { due = at }
                }
            }
        }
        return due
    }

    /// Removes expired messages; true if anything was removed (the history must be compacted then).
    public mutating func expireMessages(now: Int64) -> Bool {
        var changed = false
        // Only the chats with something due are touched: a chat's messages are shared with the views and
        // the history writer, and changing the list copies it.
        for (key, c) in convs where c.msgs.contains(where: { ChatState.isExpired($0, now: now) }) {
            convs[key]!.msgs.removeAll { ChatState.isExpired($0, now: now) }
            changed = true
        }
        return changed
    }

    // MARK: - Pending sends

    /// Confirms a pending send with the final timestamp (from the RPC reply or our own echo envelope).
    /// Returns the records to persist.
    public mutating func finalizePendingSend(_ id: String, timestamp ts0: Int64, echo: Message? = nil) -> [JSON] {
        guard let pending = pendingSends[id] else { return [] }
        let ts = ts0 > 0 ? ts0 : nowMs()
        var confirmed = pending.message
        confirmed.ts = ts
        if let echo, echo.expiresInSeconds > 0 { confirmed.expiresInSeconds = echo.expiresInSeconds }
        if confirmed.expiresInSeconds > 0 { confirmed.expirationStartMs = ts }
        if let echo {
            // Keep the local file paths and thumbnails, but copy the remote attachment IDs
            // when signal-cli's own-message envelope reaches us before the RPC reply.
            for i in confirmed.attachments.indices where i < echo.attachments.count && !echo.attachments[i].id.isEmpty {
                confirmed.attachments[i].id = echo.attachments[i].id
            }
        }
        let markDone = { (state: inout ChatState) in
            if echo != nil { state.pendingSends[id]?.echoReceived = true } // keep until the RPC callback
            else { state.pendingSends.removeValue(forKey: id) }
        }

        let key = pending.conversationKey
        guard let conversation = convs[key],
              let previewIndex = conversation.msgs.firstIndex(where: {
                  $0.ts == pending.temporaryTimestamp && $0.outgoing && $0.authorKey == account
              })
        else {
            markDone(&self)
            return (addMessage(key, confirmed)?.records ?? []) + replayUnmatchedReceipts(for: ts)
        }

        // If an envelope already inserted the confirmed timestamp by another path, remove
        // only our temporary preview rather than creating a duplicate chat bubble.
        let duplicate = conversation.msgs.indices.contains { i in
            i != previewIndex && conversation.msgs[i].ts == ts && conversation.msgs[i].outgoing
                && conversation.msgs[i].authorKey == account
        }
        var recs: [JSON] = []
        if duplicate {
            convs[key]!.msgs.remove(at: previewIndex)
        } else {
            convs[key]!.msgs[previewIndex] = confirmed
            // stable sort by time
            convs[key]!.msgs = convs[key]!.msgs.enumerated()
                .sorted { $0.element.sortTs != $1.element.sortTs ? $0.element.sortTs < $1.element.sortTs : $0.offset < $1.offset }
                .map(\.element)
            recs.append(Records.message(key, confirmed))
        }
        // Sending a message brings an archived conversation back, just like receiving one.
        if convs[key]!.archived {
            convs[key]!.archived = false
            recs.append(Records.archive(key, archived: false, sigArchived: convs[key]!.sigArchived))
        }
        markDone(&self)
        return recs + replayUnmatchedReceipts(for: ts)
    }

    public mutating func removePendingPreview(_ pending: PendingSend) {
        guard let c = convs[pending.conversationKey],
              let i = c.msgs.firstIndex(where: { $0.ts == pending.temporaryTimestamp && $0.outgoing && $0.authorKey == account })
        else { return }
        convs[pending.conversationKey]!.msgs.remove(at: i)
    }

    /// For an echo of our own message (sync sentMessage): the id of the oldest pending send it confirms,
    /// or nil if the echo belongs to an already confirmed message or no matching preview exists.
    public func pendingSendMatching(echo m: Message, key: String) -> String? {
        // An envelope for an earlier send can arrive while another identical message is
        // pending. Don't let that older echo consume the newer message's preview.
        if let c = convs[key], c.msgs.contains(where: {
            $0.ts == m.ts && $0.outgoing && $0.authorKey == account && !isPendingPreview(key, ts: $0.ts)
        }) {
            return nil
        }
        var best: (id: String, ts: Int64)?
        for (id, p) in pendingSends {
            if p.echoReceived || p.conversationKey != key || p.message.text != m.text { continue }
            if !p.message.attachments.isEmpty && !m.attachments.isEmpty && p.message.attachments.count != m.attachments.count {
                continue
            }
            if best == nil || p.temporaryTimestamp < best!.ts { best = (id, p.temporaryTimestamp) }
        }
        guard let best, let c = convs[key],
              c.msgs.contains(where: { $0.ts == best.ts && $0.outgoing && $0.authorKey == account })
        else { return nil }
        return best.id
    }

    // MARK: - Sorting for the chat list

    /// Conversations of one folder: pinned chats first, then newest activity first.
    public func sortedConversations(archived: Bool) -> [Conversation] {
        convs.values.filter { $0.archived == archived }.sorted { a, b in
            if a.pinned != b.pinned { return a.pinned }
            if a.lastTs != b.lastTs { return a.lastTs > b.lastTs }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }
}
