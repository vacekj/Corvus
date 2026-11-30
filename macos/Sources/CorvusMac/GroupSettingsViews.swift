import AppKit
import CorvusCore
import SwiftUI

// MARK: - Group photo

/// "Change photo …" for members who may edit the group details. signal-cli can set a group picture but has
/// no option to remove one, so there is no "Remove".
struct GroupPhotoButton: View {
    @Environment(AppModel.self) private var model
    let key: String
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button { choose() } label: { Label("Change group photo …", systemImage: "camera") }
                    .buttonStyle(.borderless)
                    .disabled(busy || !model.connected)
                if busy { ProgressView().controlSize(.small) }
            }
            if let error { InlineError(text: error) }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .gif, .webP, .heic]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        error = nil
        Task {
            error = await model.setGroupAvatar(key, file: url).map { "Could not change the group photo: \($0)" }
            busy = false
        }
    }
}

// MARK: - Permissions

/// Who may add members, edit the group info and send messages (admins only), as in Signal's group settings.
struct GroupPermissionsSection: View {
    @Environment(AppModel.self) private var model
    let group: GroupInfo
    @State private var error: String?

    private static let rows: [(GroupPermissionKind, String)] = [
        (.addMembers, "Add members"),
        (.editDetails, "Edit group info"),
        (.sendMessages, "Send messages"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Permissions").font(TypeScale.headline)
            ForEach(Self.rows, id: \.1) { kind, title in
                Picker(title, selection: Binding(get: { kind.value(in: group) }, set: { set(kind, $0) })) {
                    Text("All members").tag(GroupPermission.everyMember)
                    Text("Only admins").tag(GroupPermission.onlyAdmins)
                }
                .pickerStyle(.menu)
                .disabled(!model.connected)
            }
            if let error { InlineError(text: error) }
        }
    }

    private func set(_ kind: GroupPermissionKind, _ value: GroupPermission) {
        guard kind.value(in: group) != value else { return }
        error = nil
        Task {
            if let e = await model.setGroupPermission(group.key, kind, value) { error = "Could not change the permission: \(e)" }
        }
    }
}

// MARK: - Group link

/// The group link: on/off, admin approval, copy and reset (admins), or just copy for everyone else.
struct GroupLinkSection: View {
    @Environment(AppModel.self) private var model
    let group: GroupInfo
    let admin: Bool
    @State private var busy = false
    @State private var error: String?
    /// Shown while a change is on its way (the toggle answers at once).
    @State private var pendingOn: Bool?
    @State private var pendingApproval: Bool?

    var body: some View {
        let g = group
        let on = pendingOn ?? g.inviteLinkEnabled
        let approval = pendingApproval ?? model.linkNeedsApproval(g)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Group link").font(TypeScale.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if admin && g.isMember {
                    Toggle("Group link", isOn: Binding(get: { on }, set: { turn($0, approval: approval) }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(busy || !model.connected)
                }
            }
            if on && !g.inviteLink.isEmpty {
                Text(g.inviteLink).font(TypeScale.caption.monospaced()).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                HStack(spacing: 12) {
                    Button { copy(g.inviteLink) } label: { Label("Copy link", systemImage: "doc.on.doc") }
                    if admin {
                        Button { reset() } label: { Label("Reset link …", systemImage: "arrow.clockwise") }
                            .disabled(busy || !model.connected)
                    }
                }
                .buttonStyle(.borderless)
            } else if !on && !admin {
                Text("The group link is off.").font(TypeScale.callout).foregroundStyle(.secondary)
            }
            if admin && on {
                Toggle("Require admin approval", isOn: Binding(get: { approval }, set: { setApproval($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(busy || !model.connected)
            }
            if let error { InlineError(text: error) }
        }
    }

    private func copy(_ link: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        model.showFlash("Group link copied.", seconds: 3)
    }

    private func turn(_ on: Bool, approval: Bool) {
        change(on ? (approval ? .enabledWithApproval : .enabled) : .disabled, on: on)
    }

    private func setApproval(_ value: Bool) {
        pendingApproval = value
        change(value ? .enabledWithApproval : .enabled, on: true)
    }

    private func change(_ state: GroupLinkState, on: Bool) {
        pendingOn = on
        busy = true
        error = nil
        Task {
            if let e = await model.setGroupLink(group.key, state) { error = "Could not change the group link: \(e)" }
            busy = false
            pendingOn = nil
            pendingApproval = nil
        }
    }

    private func reset() {
        Task {
            guard await Dialogs.confirm("Reset group link?",
                                        "The current link will stop working. People can join with the new link.",
                                        ok: "Reset", destructive: true) else { return }
            busy = true
            error = nil
            let e = await model.updateGroup(String(group.key.dropFirst(2)), GroupParams.resetLink)
            busy = false
            if let e { error = "Could not reset the group link: \(e)" } else { model.showFlash("Group link reset.", seconds: 3) }
        }
    }
}

// MARK: - Banned

/// People who may not rejoin through the link; admins can lift the ban.
struct BannedMembersSection: View {
    @Environment(AppModel.self) private var model
    let group: GroupInfo
    let admin: Bool
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Banned").font(TypeScale.headline)
            ForEach(group.banned, id: \.self) { m in
                HStack(spacing: 4) {
                    PickerRow(person: model.memberPerson(m))
                    if admin {
                        Button("Unban") { unban(m) }.buttonStyle(.borderless).disabled(!model.connected)
                    }
                }
            }
            if let error { InlineError(text: error) }
        }
    }

    private func unban(_ m: GroupMember) {
        error = nil
        Task {
            let key = group.key
            let e = await model.updateGroupOptimistically(key, GroupParams.unban([m.id])) { g in g.banned.removeAll { $0 == m } }
            if let e { error = "Could not unban: \(e)" }
        }
    }
}

// MARK: - Member labels

/// A member label in the member list.
struct MemberLabelBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(TypeScale.caption2)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
            .foregroundStyle(.secondary)
            .help("Member label")
    }
}

/// Our own label in a group: shown on our row, edited in a popover (emoji and text).
struct OwnMemberLabelButton: View {
    @Environment(AppModel.self) private var model
    let key: String
    let member: GroupMember
    @State private var shown = false

    var body: some View {
        Button { shown = true } label: {
            if member.labelText.isEmpty {
                Image(systemName: "tag")
            } else {
                MemberLabelBadge(text: member.labelText)
            }
        }
        .buttonStyle(.borderless)
        .help(member.labelText.isEmpty ? "Add a member label" : "Edit your member label")
        .disabled(!model.connected)
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            MemberLabelEditor(key: key, member: member) { shown = false }
        }
    }
}

private struct MemberLabelEditor: View {
    @Environment(AppModel.self) private var model
    let key: String
    let member: GroupMember
    let done: () -> Void
    @State private var text = ""
    @State private var emoji = ""
    @State private var emojiShown = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Member label").font(TypeScale.headline)
            HStack(spacing: 6) {
                Button { emojiShown = true } label: {
                    Group {
                        if emoji.isEmpty { Image(systemName: "face.smiling") } else { Text(emoji) }
                    }
                    .frame(width: 22, height: 22)
                }
                .help("Choose an emoji")
                .popover(isPresented: $emojiShown) {
                    EmojiPicker { e in
                        emoji = e
                        emojiShown = false
                    }
                    .padding(8)
                    .frame(width: 340)
                }
                TextField("Label", text: $text, prompt: Text("e.g. Organiser"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
            }
            if let error { InlineError(text: error) }
            HStack {
                if !member.labelText.isEmpty {
                    Button("Remove", role: .destructive) {
                        text = ""
                        emoji = ""
                        save()
                    }
                }
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || (text == member.label && emoji == member.labelEmoji))
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            text = member.label
            emoji = member.labelEmoji
        }
    }

    private func save() {
        busy = true
        error = nil
        Task {
            let e = await model.setOwnMemberLabel(key, text: text, emoji: emoji)
            busy = false
            if let e { error = "Could not set the label: \(e)" } else { done() }
        }
    }
}

/// Labels of the open group's members, for the sender names above bubbles.
private struct GroupMemberLabelsKey: EnvironmentKey {
    static let defaultValue: [String: String] = [:]
}

extension EnvironmentValues {
    var groupMemberLabels: [String: String] {
        get { self[GroupMemberLabelsKey.self] }
        set { self[GroupMemberLabelsKey.self] = newValue }
    }
}

/// Sender name above an incoming group message, followed by the sender's member label.
struct SenderNameLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.groupMemberLabels) private var labels
    let message: Message

    var body: some View {
        let name = model.senderName(message)
        let label = labels[message.authorKey] ?? labels[model.chats.resolveKey(message.authorKey)]
        HStack(spacing: 5) {
            PersonCardButton(authorKey: message.authorKey) {
                Text(name)
                    .font(TypeScale.caption.weight(.semibold))
                    .foregroundStyle(Theme.senderColor(message.authorKey))
            }
            if let label {
                Text(label).font(TypeScale.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// A group member's name or picture next to their messages: a click shows who they are, with buttons to
/// message them and to check their safety number.
struct PersonCardButton<Label: View>: View {
    @Environment(AppModel.self) private var model
    let authorKey: String
    @ViewBuilder let label: () -> Label
    @State private var shown = false

    var body: some View {
        Button { shown = true } label: { label().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .popover(isPresented: $shown, arrowEdge: .trailing) {
                PersonCard(key: model.chats.resolveKey(authorKey)) { shown = false }
            }
    }
}

/// Who a group member is, like Signal's contact card: picture, name (a click shows "About"), Message and Voice
/// call, then nickname, block, safety number and adding them to another group.
private struct PersonCard: View {
    @Environment(AppModel.self) private var model
    let key: String
    let close: () -> Void
    @State var about = false

    var body: some View {
        Group {
            if about { aboutView } else { card }
        }
        .frame(width: 280)
    }

    private var name: String { model.displayName(key) }

    private var card: some View {
        let isMe = model.isSelf(key)
        return VStack(spacing: 0) {
            AvatarView(image: avatar, size: 80).padding(.top, 20)
            Button { about = true } label: {
                HStack(spacing: 5) {
                    Text(name).font(.inter(20, weight: .semibold)).lineLimit(2).multilineTextAlignment(.center)
                    Image(systemName: "person.crop.circle").font(.system(size: 15))
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("About \(name)")
            .padding(.top, 10)
            .padding(.horizontal, 16)
            if !isMe {
                HStack(spacing: 10) {
                    action("Message", "message") {
                        close()
                        model.startConversation(key)
                    }
                    let unavailable = model.callUnavailableReason(key)
                    action("Voice", "phone", help: unavailable) {
                        close()
                        model.chats.ensure(key)
                        Task { await model.startCall(key) }
                    }
                    .disabled(unavailable != nil)
                }
                .padding(.top, 14)
                Divider().padding(.horizontal, 16).padding(.top, 14)
                VStack(alignment: .leading, spacing: 0) {
                    row("Nickname", "pencil") {
                        close()
                        model.chats.ensure(key)
                        model.editNickname(key)
                    }
                    let blocked = model.isBlocked(key)
                    row(blocked ? "Unblock" : "Block", blocked ? "checkmark.circle" : "nosign") {
                        close()
                        model.chats.ensure(key)
                        Task { await model.toggleBlocked(key) }
                    }
                    .disabled(!model.connected)
                    row("View safety number", "checkmark.shield") {
                        close()
                        model.safetyNumberKey = key
                    }
                    .disabled(!model.connected)
                    let targets = groupsToAdd
                    if !targets.isEmpty {
                        Menu {
                            ForEach(targets, id: \.id) { g in
                                Button(g.name.isEmpty ? "Group" : g.name) { add(to: g) }
                            }
                        } label: {
                            rowLabel("Add to another group", "plus.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .disabled(!model.connected)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            } else {
                Spacer().frame(height: 20)
            }
        }
    }

    private var aboutView: some View {
        let detail = People.detail(title: name, address: key)
        let groups = sharedGroups
        return VStack(spacing: 14) {
            HStack {
                Button { about = false } label: { Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold)) }
                    .buttonStyle(.borderless)
                    .iconHelp("Back")
                Spacer()
            }
            AvatarView(image: avatar, size: 150)
            VStack(alignment: .leading, spacing: 12) {
                info("person", Text(name))
                if model.chats.contactNames[key] != nil {
                    info("person.crop.circle", Text("\(name.split(separator: " ").first.map(String.init) ?? name) is in your system contacts"))
                }
                if !detail.isEmpty { info("phone", Text(detail)) }
                if !groups.isEmpty { info("person.2", memberOf(groups)) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
        }
        .padding(16)
    }

    private var avatar: NSImage { model.avatars[key] ?? Media.placeholderAvatar(key: key, title: name) }

    private func action(_ title: String, _ symbol: String, help: String? = nil, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 16))
                    .frame(width: 44, height: 36)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.08)))
                Text(title).font(TypeScale.caption.weight(.medium))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help ?? title)
    }

    private func rowLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 14)).frame(width: 20)
            Text(title)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private func row(_ title: String, _ symbol: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { rowLabel(title, symbol) }.buttonStyle(.plain)
    }

    private func info(_ symbol: String, _ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13)).frame(width: 20)
            text.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func isMember(_ g: GroupInfo) -> Bool {
        g.members.contains { $0.matches(key) || model.chats.resolveKey($0.id) == key }
    }

    /// Groups both are in.
    private var sharedGroups: [GroupInfo] {
        model.roster.groups.values.filter { $0.isMember && !$0.isTerminated && isMember($0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var groupsToAdd: [GroupInfo] {
        model.roster.groups.values.filter { $0.isMember && !$0.isTerminated && !isMember($0) && $0.canAddMembers(model.account) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func memberOf(_ groups: [GroupInfo]) -> Text {
        let names = groups.prefix(3).map { $0.name.isEmpty ? "Group" : $0.name }
        var t = Text("Member of ")
        for (i, n) in names.enumerated() {
            if i > 0 { t = t + Text(", ") }
            t = t + Text(n).bold()
        }
        if groups.count > 3 { t = t + Text(" and \(groups.count - 3) more") }
        return t
    }

    private func add(to g: GroupInfo) {
        close()
        let who = name
        Task {
            if let err = await model.updateGroup(g.id, GroupParams.addMembers([key])) {
                model.showFlash("Could not add \(who): \(err)", seconds: 8)
            } else {
                model.showFlash("Added \(who) to \(g.name.isEmpty ? "the group" : g.name)")
            }
        }
    }
}

#if DEBUG
/// The person card outside a popover (UI checks).
func debugPersonCard(key: String, about: Bool) -> some View { PersonCard(key: key, close: {}, about: about) }
#endif

// MARK: - Join by link

/// "Join group via link …" and clicks on signal.group links: the link (pasted or clicked) and a Join button.
/// Nothing about the group can be looked up before joining with signal-cli, so the link itself is shown.
struct JoinGroupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: JoinRequest
    @State private var text = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        let link = GroupInviteLink.find(in: text)
        VStack(alignment: .leading, spacing: 12) {
            Text("Join group").font(TypeScale.title3.weight(.semibold))
            if request.link == nil {
                TextField("Group link", text: $text, prompt: Text("https://signal.group/#…"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if let link { join(link) } }
                if !text.isEmpty && link == nil {
                    Text("This is not a Signal group link.").font(TypeScale.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Join this group? Its members will see your name and photo.")
                    .fixedSize(horizontal: false, vertical: true)
                Text(text).font(TypeScale.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            if let error { InlineError(text: error) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Join") { if let link { join(link) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(link == nil || busy || !model.connected)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            if let l = request.link {
                text = l.url
            } else if let s = NSPasteboard.general.string(forType: .string), let l = GroupInviteLink.find(in: s) {
                text = l.url
            }
        }
    }

    private func join(_ link: GroupInviteLink) {
        busy = true
        error = nil
        Task {
            let e = await model.joinGroup(link)
            busy = false
            if let e { error = "Could not join the group: \(e)" } else { dismiss() }
        }
    }
}

/// Red error text under a control.
struct InlineError: View {
    let text: String

    var body: some View {
        Text(text).font(TypeScale.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
    }
}
