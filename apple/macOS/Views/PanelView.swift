import AuthenticationServices
import SwiftUI

/// What the menu bar icon opens: signing in, or the teammates and the call.
struct PanelView: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            if model.isSignedIn {
                SignedInView()
            } else {
                SignInView()
            }
        }
    }
}

// MARK: - Signed in

private struct SignedInView: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Header()
            Divider()
            if hasCards {
                cards
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
            }
            if model.connected || !model.rooms.isEmpty {
                RoomsSection()
            }
            TeammateList()
        }
        .padding(.bottom, 6)
    }

    /// Anything that goes above the rooms: a call, a problem, a notice.
    private var hasCards: Bool {
        if model.notice != nil || model.updater.readyVersion != nil || model.coreProblem != nil { return true }
        if ConnectionProblem(model.connection) != nil || !model.joinRequests.isEmpty { return true }
        switch model.callState {
        case .idle: return !model.missedCalls.isEmpty || model.callElsewhere != nil
        case .incoming: return false
        default: return true
        }
    }

    private var cards: some View {
        VStack(alignment: .leading, spacing: 10) {
            NoticeBanner()
            if let version = model.updater.readyVersion {
                UpdateBanner(version: version)
            }
            if let problem = model.coreProblem {
                Banner(title: problem, systemImage: "exclamationmark.triangle.fill", tint: .red)
            }
            if let problem = ConnectionProblem(model.connection) {
                Banner(title: problem.title, detail: problem.reason, systemImage: problem.systemImage, tint: problem.tint)
            }
            CallCard()
            if !model.missedCalls.isEmpty, case .idle = model.callState {
                MissedCallsCard()
            }
            ForEach(model.joinRequests) { request in
                JoinRequestView(request: request)
                    .padding(10)
                    .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            }
            if let call = model.callElsewhere, case .idle = model.callState {
                ElsewhereCard(call: call)
            }
        }
    }
}

/// A section's title, as macOS lists have them, with something on its right.
private struct SectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }
}

/// A room's name being typed, in a row: Return saves, Escape cancels.
private struct RoomNameField: View {
    let prompt: String
    @Binding var name: String
    let save: () -> Void
    let cancel: () -> Void
    @FocusState private var focused: Bool

    private var empty: Bool { name.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        HStack(spacing: 8) {
            TextField(prompt, text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($focused)
                .onSubmit { if !empty { save() } }
                .onExitCommand(perform: cancel)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(Color.accentColor.opacity(focused ? 0.7 : 0), lineWidth: 1)
                )
            RowButton(systemImage: "checkmark", prominent: true, help: "Save", action: save)
                .disabled(empty)
            RowButton(systemImage: "xmark", tint: .secondary, help: "Cancel", action: cancel)
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

/// A row's action: a round button with a symbol, its words in the tooltip.
private struct RowButton: View {
    let systemImage: String
    var tint: Color = .accentColor
    var prominent = false
    let help: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(prominent ? .white : tint)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(prominent ? tint.opacity(hovering ? 1 : 0.9) : tint.opacity(hovering ? 0.25 : 0.15))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.35)
        .onHover { hovering = $0 && isEnabled }
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct Header: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            if let profile = model.profile {
                Avatar(name: "\(profile.firstName) \(profile.lastName)", url: profile.avatarUrl, size: 28)
                    .overlay(alignment: .bottomTrailing) {
                        Circle()
                            .fill(model.connected ? .green : .gray)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(.background, lineWidth: 1.5))
                    }
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(profile.firstName) \(profile.lastName)")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(model.connected ? "Available" : "Not connected")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Hopp").font(.system(size: 13, weight: .semibold))
            }
            Spacer()
            Menu {
                if let profile = model.profile {
                    Text(profile.name)
                    Text(profile.email)
                    Divider()
                }
                Button("Settings…") { AppDelegate.shared?.openSettings() }
                Button("Permissions…") { AppDelegate.shared?.showPermissions() }
                Button("Show Logs") { AppDelegate.shared?.showLogs() }
                if model.updater.canCheck {
                    Button("Check for Updates…") { model.updater.checkForUpdates() }
                }
                Button("Sign out") { model.signOut() }
                Divider()
                Text("Hopp \(AppDelegate.version)")
                Button("Quit Hopp") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

/// The call we're in, calling or picking up.
private struct CallCard: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        switch model.callState {
        case .idle, .incoming:
            EmptyView()
        case .outgoing(let id, let ringing):
            card(name: name(id), status: ringing ? "Ringing…" : "Calling…") {
                Button(role: .destructive) { model.hangUp() } label: {
                    Label("Cancel", systemImage: "phone.down.fill")
                }
                .buttonStyle(HangUpButtonStyle())
            }
        case .asking(let id):
            card(name: name(id), status: "Asking to join their call…") {
                Button(role: .destructive) { model.hangUp() } label: {
                    Label("Cancel", systemImage: "xmark")
                }
                .buttonStyle(.bordered)
            }
        case .connecting(let id):
            card(name: name(id), status: "Connecting…") {
                hangUpButton
            }
        case .joiningRoom(_, let room):
            card(name: room, isRoom: true, status: "Joining…") {
                hangUpButton
            }
        case .active(let id, _):
            card(name: name(id), status: activeStatus(nobody: "Waiting for them to join…")) {
                controls
            }
        case .inRoom(_, let room, _):
            card(name: room, isRoom: true, status: activeStatus(nobody: "Nobody else here yet")) {
                controls
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.connectionBad {
                BadConnectionLabel(text: "Your connection is bad")
            }
            if listsPeople {
                VStack(spacing: 2) {
                    ForEach(model.others, id: \.identity) { participant in
                        ParticipantRow(participant: participant)
                    }
                }
            }
            HStack(spacing: 8) {
                ControlTile(title: model.micMuted ? "Unmute" : "Mute",
                            image: model.micMuted ? "mic.slash.fill" : "mic.fill",
                            on: !model.micMuted, help: model.micMuted ? "Unmute" : "Mute") {
                    model.toggleMute()
                } menu: {
                    deviceMenu(help: "Choose a microphone") {
                        ForEach(model.microphones, id: \.name) { device in
                            pick(device.name, chosen: device.name == model.settings.lastUsedMicrophone) {
                                model.selectMicrophone(device.name)
                            }
                        }
                    }
                }
                .overlay(alignment: .bottom) {
                    if !model.micMuted { LevelMeter(level: model.micLevel).padding(.bottom, 5) }
                }
                ControlTile(title: model.cameraOn ? "Stop camera" : "Camera",
                            image: model.cameraOn ? "video.fill" : "video.slash.fill",
                            on: model.cameraOn,
                            help: model.cameraOn ? "Turn the camera off" : "Turn the camera on") {
                    model.toggleCamera()
                } menu: {
                    deviceMenu(help: "Choose a camera") {
                        ForEach(model.cameras, id: \.id) { camera in
                            pick(camera.name, chosen: camera.name == (model.settings.lastUsedCamera
                                ?? model.cameras.first(where: \.isDefault)?.name)) {
                                model.selectCamera(camera.name)
                            }
                        }
                    }
                }
                ControlTile(title: model.sharingScreen ? "Stop sharing" : "Share screen",
                            image: "rectangle.inset.filled.on.rectangle",
                            on: model.sharingScreen,
                            help: model.sharingScreen ? "Stop sharing your screen" : "Share your screen") {
                    model.toggleScreenShare()
                } menu: {
                    EmptyView()
                }
            }
            if let sharer = othersSharingName {
                Button { model.openSharedScreen() } label: {
                    Label("Show \(sharer) screen", systemImage: "eye")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.bordered)
            }
            if model.sharingScreen {
                Toggle(isOn: Binding(get: { model.remoteControlOn }, set: { _ in model.toggleRemoteControl() })) {
                    Text("\(pairName) may control this Mac")
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("Lets them use their mouse and keyboard on your shared screen")
            }
            if model.sharingScreen || model.roomID != nil {
                HStack(spacing: 12) {
                    if model.sharingScreen {
                        Button("Share something else") { model.changeSharedContent() }
                    }
                    if model.roomID != nil {
                        Button("Copy room link") { model.copyRoomLink() }
                    }
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            ForEach(model.inviting.sorted(), id: \.self) { id in
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Inviting \(model.teammate(id)?.firstName ?? "a teammate")…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let teammate = model.teammate(id) {
                        Button("Cancel") { model.cancelInvite(teammate) }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
            hangUpButton
        }
    }

    /// "Alice's", or "their" when more than one shares; nil when nobody does.
    private var othersSharingName: String? {
        let sharers = model.others.filter(\.isScreensharing)
        guard let sharer = sharers.first else { return nil }
        guard sharers.count == 1 else { return "their" }
        return "\(firstName(sharer))’s"
    }

    /// Whom we let control this Mac: the one other, or teammates.
    private var pairName: String {
        let others = model.others.filter { !$0.name.isEmpty }
        return others.count == 1 ? firstName(others[0]) : "Teammates"
    }

    private func firstName(_ participant: CoreParticipant) -> String {
        if let id = participant.userID, let teammate = model.teammate(id) { return teammate.firstName }
        return participant.name.split(separator: " ").first.map(String.init) ?? participant.name
    }

    /// A row per person: in a room, with several, or when there's something
    /// to say about one. Otherwise the card's title is the one other.
    private var listsPeople: Bool {
        !model.others.isEmpty
            && (inRoom || model.others.count > 1 || model.others.contains(where: \.badConnection))
    }

    private func activeStatus(nobody: String) -> String {
        let names = model.others.map(\.name).filter { !$0.isEmpty }
        if names.isEmpty { return nobody }
        if listsPeople, let started = model.callStartedAt {
            return "Since \(started.formatted(date: .omitted, time: .shortened))"
        }
        if let started = model.callStartedAt {
            return "With \(names.formatted(.list(type: .and))) · since \(started.formatted(date: .omitted, time: .shortened))"
        }
        return "With \(names.formatted(.list(type: .and)))"
    }

    private var hangUpButton: some View {
        Button(role: .destructive) { model.hangUp() } label: {
            Label(inRoom ? "Leave" : "Hang up", systemImage: "phone.down.fill")
        }
        .buttonStyle(HangUpButtonStyle())
    }

    private var inRoom: Bool {
        switch model.callState {
        case .joiningRoom, .inRoom: true
        default: false
        }
    }

    private func name(_ id: String) -> String {
        model.teammate(id)?.name ?? "Teammate"
    }

    /// The picture of whom the call is with.
    private var avatarURL: String? {
        switch model.callState {
        case .outgoing(let id, _), .asking(let id), .incoming(let id), .connecting(let id), .active(let id, _):
            model.teammate(id)?.avatarUrl
        default:
            nil
        }
    }

    /// The small arrow in a tile's corner: which microphone or camera.
    private func deviceMenu(help: String, @ViewBuilder items: () -> some View) -> some View {
        Menu {
            items()
        } label: {
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.semibold))
                .frame(width: 22, height: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
    }

    private func pick(_ name: String, chosen: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if chosen {
                Label(name, systemImage: "checkmark")
            } else {
                Text(name)
            }
        }
    }

    private func card(name: String, isRoom: Bool = false, status: String,
                      @ViewBuilder actions: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if isRoom {
                    RoomIcon(size: 34)
                } else {
                    Avatar(name: name, url: avatarURL, size: 34)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline)
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
            actions()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Someone in the call with us: how they're connected and, in a room, a
/// button to remove them.
private struct ParticipantRow: View {
    @Environment(MacModel.self) private var model
    let participant: CoreParticipant
    @State private var hovering = false
    @State private var confirmingRemove = false

    var body: some View {
        let teammate = participant.userID.flatMap(model.teammate)
        let name = teammate?.name ?? participant.name
        HStack(spacing: 8) {
            Avatar(name: name, url: teammate?.avatarUrl, size: 22)
            if confirmingRemove {
                Text("Remove \(name)?").font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 8)
                RowButton(systemImage: "xmark", tint: .secondary, help: "Keep them here") { confirmingRemove = false }
                RowButton(systemImage: "person.fill.xmark", tint: .red, prominent: true,
                          help: "Remove \(name) from the room") {
                    confirmingRemove = false
                    Task { await model.removeFromRoom(participant) }
                }
            } else {
                Text(name).font(.system(size: 13)).lineLimit(1)
                if participant.muted {
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .help("Muted")
                }
                Spacer(minLength: 8)
                // On a bad connection of our own, everyone's looks bad.
                if participant.badConnection, !model.connectionBad {
                    BadConnectionLabel(text: "Bad connection")
                }
                if model.roomID != nil {
                    RowButton(systemImage: "person.fill.xmark", tint: .secondary, help: "Remove from the room") {
                        confirmingRemove = true
                    }
                    .opacity(hovering ? 1 : 0.6)
                }
            }
        }
        .frame(height: 32)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

private struct BadConnectionLabel: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "wifi.exclamationmark")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.orange)
            .lineLimit(1)
            .fixedSize()
    }
}

/// A call control: a big button with its icon and what it does, tinted
/// while on, with a menu in its corner (which microphone or camera).
private struct ControlTile<Menu: View>: View {
    let title: String
    let image: String
    let on: Bool
    let help: String
    let action: () -> Void
    @ViewBuilder let menu: () -> Menu

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: image)
                    .font(.system(size: 17))
                    .frame(height: 20)
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(TileButtonStyle(on: on))
        .help(help)
        .overlay(alignment: .topTrailing) {
            menu().padding(2)
        }
    }
}

private struct TileButtonStyle: ButtonStyle {
    let on: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(on ? Color.accentColor : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(on ? AnyShapeStyle(Color.accentColor.opacity(0.16)) : AnyShapeStyle(.quaternary))
            )
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Hanging up: red across the card, whether or not the panel has focus
/// (macOS greys out a prominent button in a window without it).
private struct HangUpButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.red))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Answering, declining or letting someone in: a solid green or red button,
/// whether or not the popup has focus (macOS greys out a prominent button in
/// a window without it, and these popups never take focus).
struct CallActionButtonStyle: ButtonStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(color))
            .contentShape(RoundedRectangle(cornerRadius: 7))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// How loud the microphone is: a thin bar that grows with the voice.
private struct LevelMeter: View {
    let level: Float

    var body: some View {
        Capsule()
            .fill(.green)
            .frame(width: 18 * Self.scale(level), height: 2)
            .frame(width: 18, alignment: .leading)
            .animation(.linear(duration: 0.2), value: level)
    }

    /// −50 dB (silence) to 0 dB (as loud as it gets), as 0 to 1.
    private static func scale(_ rms: Float) -> CGFloat {
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(Double(rms))
        return CGFloat(min(max((decibels + 50) / 50, 0), 1))
    }
}

/// Calls we didn't take: call back, or clear them. Rows like the
/// teammates' below.
private struct MissedCallsCard: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "phone.arrow.down.left.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text(model.missedCalls.count == 1 ? "Missed call" : "Missed calls")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if model.missedCalls.count > 1 {
                    ClearAllButton { model.clearMissedCalls() }
                }
            }
            .foregroundStyle(.red)
            .padding(.horizontal, 6)
            .padding(.bottom, 4)
            ForEach(model.missedCalls) { missed in
                MissedCallRow(missed: missed)
            }
        }
        .padding(8)
        .background(.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct MissedCallRow: View {
    @Environment(MacModel.self) private var model
    let missed: MissedCall
    @State private var hovering = false

    var body: some View {
        let teammate = model.teammate(missed.callerId)
        let name = teammate?.name ?? "A teammate"
        HStack(spacing: 10) {
            Avatar(name: name, url: teammate?.avatarUrl, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(missed.title(name))
                    .font(.system(size: 13))
                    .lineLimit(1)
                Text(missed.date, format: Self.timeFormat(missed.date))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let teammate {
                RowButton(systemImage: "phone.fill", tint: .green, prominent: true, help: "Call \(teammate.firstName) back") {
                    model.call(teammate)
                }
                .disabled(!model.connected || !teammate.isCallable || teammate.isInCall)
            }
            RowButton(systemImage: "xmark", tint: .secondary, help: "Remove") {
                model.clearMissedCall(from: missed.callerId)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 42)
        .background(hovering ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    /// "14:02" today, "Tue 14:02" before.
    private static func timeFormat(_ date: Date) -> Date.FormatStyle {
        Calendar.current.isDateInToday(date)
            ? .dateTime.hour().minute()
            : .dateTime.weekday(.abbreviated).hour().minute()
    }
}

/// "Clear all", as a small capsule that's easy to hit.
private struct ClearAllButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text("Clear all")
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 10)
                .frame(height: 22)
                .background(Capsule().fill(.red.opacity(hovering ? 0.2 : 0.12)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct ElsewhereCard: View {
    @Environment(MacModel.self) private var model
    let call: CallElsewhere

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Label("You're in a call on another device", systemImage: "iphone")
                    .font(.subheadline.weight(.semibold))
                Text(model.describe(call)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Take over") { model.takeOverCall() }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!model.connected)
        }
        .padding(12)
        .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct TeammateList: View {
    @Environment(MacModel.self) private var model
    @State private var query = ""

    /// A search field once the list is long.
    private var searchable: Bool { model.teammates.count > 8 }

    private var shown: [Teammate] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let all = model.teammates.sortedForList()
        guard searchable, !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    /// At their computer.
    private var online: Int { model.teammates.filter(\.isAtDesk).count }

    var body: some View {
        SectionHeader(title: "Teammates") {
            if model.connected, !model.teammates.isEmpty {
                Text("\(online) online")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        if searchable {
            TextField("Search teammates", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
        }
        if model.teammates.isEmpty {
            Text(model.connected ? "No teammates yet." : "")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(shown, id: \.id) { teammate in
                        TeammateRow(teammate: teammate)
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(height: min(CGFloat(max(shown.count, 1)) * TeammateRow.height, 360))
        }
    }
}

private struct TeammateRow: View {
    @Environment(MacModel.self) private var model
    let teammate: Teammate
    @State private var hovering = false

    static let height: CGFloat = 46

    var body: some View {
        HStack(spacing: 10) {
            Avatar(name: teammate.name, url: teammate.avatarUrl, size: 30)
                .opacity(reachable ? 1 : 0.55)
                .overlay(alignment: .bottomTrailing) {
                    PresenceBadge(teammate: teammate, connected: model.connected, size: 9)
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(teammate.name)
                    .font(.system(size: 13))
                    .foregroundStyle(reachable ? .primary : .secondary)
                    .lineLimit(1)
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            action
        }
        .padding(.horizontal, 10)
        .frame(height: Self.height)
        .background(hovering ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    /// Someone you can reach now: online or on their iPhone, and Hopp connected.
    private var reachable: Bool { model.connected && teammate.isCallable }

    /// Nothing for someone offline: the row says so. Invites need them
    /// online: they don't ring the iPhone.
    @ViewBuilder private var action: some View {
        if !reachable || inOurCall || (model.inCall && !teammate.isActive) {
            EmptyView()
        } else if model.inCall {
            if model.inviting.contains(teammate.id) {
                HStack(spacing: 6) {
                    Text("Inviting…").font(.system(size: 11)).foregroundStyle(.secondary)
                    RowButton(systemImage: "xmark", tint: .secondary, help: "Take back the invite") {
                        model.cancelInvite(teammate)
                    }
                }
            } else {
                RowButton(systemImage: "person.badge.plus", help: "Invite \(teammate.firstName) into your call") {
                    model.invite(teammate)
                }
                .disabled(teammate.isInCall)
            }
        } else if let room = model.room(of: teammate) {
            RowButton(systemImage: "arrow.right", help: "Join \(room.name)") {
                model.joinRoom(room)
            }
            .disabled(!canStart)
        } else if teammate.isInCall {
            RowButton(systemImage: "phone.arrow.down.left.fill", tint: .orange, help: "Ask to join \(teammate.firstName)'s call") {
                model.askToJoin(teammate)
            }
            .disabled(!canStart)
        } else {
            RowButton(systemImage: "phone.fill", tint: .green, prominent: true, help: "Call \(teammate.firstName)") {
                model.call(teammate)
            }
            .disabled(!canStart)
        }
    }

    /// In the call we're in.
    private var inOurCall: Bool {
        model.others.contains { $0.userID == teammate.id }
            || (model.profile.map { teammate.callPeerIds.contains($0.id) } ?? false)
    }

    /// While we're free and connected.
    private var canStart: Bool {
        guard model.connected else { return false }
        if case .idle = model.callState { return true }
        return false
    }

    private var status: String { model.status(of: teammate) }
}

// MARK: - Rooms

/// The team's rooms: join one, or make, rename and delete them.
private struct RoomsSection: View {
    @Environment(MacModel.self) private var model
    @State private var adding = false
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "Rooms") {
                Button {
                    newName = ""
                    adding = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("New room")
            }
            ForEach(model.rooms, id: \.id) { room in
                RoomRow(room: room)
            }
            .padding(.horizontal, 6)
            if adding {
                HStack(spacing: 10) {
                    RoomIcon(size: 30).opacity(0.5)
                    RoomNameField(prompt: "New room", name: $newName, save: create) { adding = false }
                }
                .padding(.horizontal, 10)
                .frame(height: TeammateRow.height)
                .padding(.horizontal, 6)
            } else if model.rooms.isEmpty {
                Text("No rooms yet.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            Divider()
                .padding(.horizontal, 16)
                .padding(.top, 6)
        }
    }

    private func create() {
        let name = newName
        adding = false
        Task { await model.createRoom(named: name) }
    }
}

private struct RoomRow: View {
    @Environment(MacModel.self) private var model
    let room: Room
    @State private var hovering = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmingDelete = false

    var body: some View {
        HStack(spacing: 10) {
            RoomIcon(size: 30)
            if renaming {
                RoomNameField(prompt: "Room name", name: $newName, save: rename) { renaming = false }
            } else if confirmingDelete {
                Text("Delete \(room.name)?").font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 8)
                RowButton(systemImage: "xmark", tint: .secondary, help: "Keep it") { confirmingDelete = false }
                RowButton(systemImage: "trash", tint: .red, prominent: true, help: "Delete \(room.name)") {
                    confirmingDelete = false
                    Task { await model.deleteRoom(room) }
                }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(room.name).font(.system(size: 13)).lineLimit(1)
                    Text(people).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if isOurs {
                    Text("You're here").font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    RowButton(systemImage: "arrow.right", help: "Join \(room.name)") {
                        model.joinRoom(room)
                    }
                    .disabled(!canJoin)
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: TeammateRow.height)
        .background(hovering ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Rename…") {
                newName = room.name
                renaming = true
            }
            Button("Delete…", role: .destructive) { confirmingDelete = true }
                .disabled(!room.participantIds.isEmpty)
        }
    }

    /// "Jan & Kees", or "Empty".
    private var people: String {
        let names = room.participantIds.map { id in
            id == model.profile?.id ? "You" : model.teammate(id)?.firstName ?? "Someone"
        }
        return names.isEmpty ? "No one here" : names.formatted(.list(type: .and))
    }

    private var isOurs: Bool {
        if case .inRoom(let id, _, _) = model.callState { return id == room.id }
        if case .joiningRoom(let id, _) = model.callState { return id == room.id }
        return false
    }

    private var canJoin: Bool {
        guard model.connected else { return false }
        if case .idle = model.callState { return true }
        return false
    }

    private func rename() {
        let name = newName
        renaming = false
        Task { await model.renameRoom(room, to: name) }
    }
}

/// A room's mark, where a teammate has an avatar.
struct RoomIcon: View {
    var size: CGFloat = 40

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28)
            .fill(Color.accentColor.opacity(0.15))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "person.3.fill")
                    .font(.system(size: size * 0.32, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
    }
}

// MARK: - Banners

struct Banner: View {
    let title: String
    var detail: String?
    let systemImage: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// An update that's downloaded: restart for it now, or it waits for the
/// call to end (or, without automatic updates, for this button).
private struct UpdateBanner: View {
    @Environment(MacModel.self) private var model
    let version: String

    var body: some View {
        HStack {
            Label("Hopp \(version) is ready", systemImage: "arrow.down.circle.fill")
                .font(.callout)
            Spacer()
            Button("Restart") { model.updater.restartToUpdate() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(10)
        .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// The model's notice, until dismissed.
private struct NoticeBanner: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        if let notice = model.notice {
            HStack(alignment: .top) {
                Text(notice).font(.callout)
                Spacer()
                Button {
                    model.notice = nil
                } label: {
                    Image(systemName: "xmark").font(.caption)
                }
                .buttonStyle(.plain)
            }
            .padding(10)
            .background(.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

// MARK: - Signing in

private struct SignInView: View {
    @Environment(MacModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var signingIn = false
    @State private var token = ""
    @State private var showToken = false

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 12) {
            Text("Sign in to Hopp").font(.title3.weight(.semibold))
            NoticeBanner()
            if model.server.isEmpty || !settings.server.isEmpty {
                TextField("Server, e.g. hopp.example.com", text: $settings.server)
                    .textFieldStyle(.roundedBorder)
            }
            Button {
                Task { await signIn() }
            } label: {
                HStack {
                    Text("Sign in with your browser")
                    if signingIn { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.server.isEmpty || signingIn)

            DisclosureGroup("Use a token instead", isExpanded: $showToken) {
                HStack {
                    SecureField("Token from the web app", text: $token)
                        .textFieldStyle(.roundedBorder)
                    Button("Use") { model.signIn(token: token) }
                        .disabled(token.isEmpty || model.server.isEmpty)
                }
            }
            .font(.callout)
            Divider()
            HStack {
                Spacer()
                Button("Quit Hopp") { NSApp.terminate(nil) }
                    .buttonStyle(.link)
            }
        }
        .padding(16)
    }

    private func signIn() async {
        signingIn = true
        defer { signingIn = false }
        do {
            let callback = try await webAuthenticationSession.authenticate(
                using: model.loginURL(),
                callbackURLScheme: "hopp",
                preferredBrowserSession: .shared
            )
            model.signIn(callbackURL: callback)
        } catch ASWebAuthenticationSessionError.canceledLogin {
            // Closed the sign-in window.
        } catch {
            model.notice = "Signing in failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Asking to join our call

/// Someone asking to join our call: let them in, or not.
struct JoinRequestView: View {
    @Environment(MacModel.self) private var model
    let request: JoinRequest

    var body: some View {
        let requester = model.teammate(request.requesterID)
        let name = requester?.name ?? "A teammate"
        HStack(spacing: 12) {
            Avatar(name: name, url: requester?.avatarUrl, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline)
                Text("wants to join your call").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Not now") { model.answer(request, letIn: false) }
                .buttonStyle(.bordered)
            Button("Let in") { model.answer(request, letIn: true) }
                .buttonStyle(CallActionButtonStyle(color: .green))
                .keyboardShortcut(.defaultAction)
        }
    }
}

/// The corner panel's list of them.
struct JoinRequestsView: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        VStack(spacing: 10) {
            ForEach(model.joinRequests) { request in
                JoinRequestView(request: request)
            }
        }
        .padding(14)
    }
}

// MARK: - Invites into a teammate's call

/// A teammate inviting us into their call: join, or not.
struct InviteView: View {
    @Environment(MacModel.self) private var model
    let invite: Invite

    var body: some View {
        let inviter = model.teammate(invite.inviterID)
        let name = inviter?.name ?? "A teammate"
        HStack(spacing: 12) {
            Avatar(name: name, url: inviter?.avatarUrl, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline)
                Text(inviter.flatMap { model.room(of: $0) }.map { "invites you to \($0.name)" }
                     ?? "invites you to their call")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.answer(invite, join: false)
            } label: {
                Image(systemName: "xmark").frame(width: 20, height: 18)
            }
            .buttonStyle(.bordered)
            .help("Not now")
            Button {
                model.answer(invite, join: true)
            } label: {
                Image(systemName: "phone.fill").frame(width: 20, height: 18)
            }
            .buttonStyle(CallActionButtonStyle(color: .green))
            .help("Join")
            .keyboardShortcut(.defaultAction)
        }
    }
}

/// The corner panel's list of them.
struct InvitesView: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        VStack(spacing: 10) {
            ForEach(model.invites) { invite in
                InviteView(invite: invite)
            }
        }
        .padding(14)
    }
}

// MARK: - Incoming call

struct IncomingCallView: View {
    @Environment(MacModel.self) private var model
    let name: String
    let callerID: String

    var body: some View {
        HStack(spacing: 12) {
            Avatar(name: name, url: model.teammate(callerID)?.avatarUrl, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline)
                Text("is calling you").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.reject()
            } label: {
                Image(systemName: "phone.down.fill").frame(width: 20, height: 18)
            }
            .buttonStyle(CallActionButtonStyle(color: .red))
            .help("Decline")
            Button {
                model.accept()
            } label: {
                Image(systemName: "phone.fill").frame(width: 20, height: 18)
            }
            .buttonStyle(CallActionButtonStyle(color: .green))
            .help("Answer")
            .keyboardShortcut(.defaultAction)
        }
        .padding(14)
    }
}
