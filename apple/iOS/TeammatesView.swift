import SwiftUI

struct TeammatesView: View {
    @Environment(AppModel.self) private var model
    @State private var creatingRoom = false
    @State private var newRoomName = ""

    var body: some View {
        NavigationStack {
            List {
                if let problem = ConnectionProblem(model.connection) {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(problem.title, systemImage: problem.systemImage)
                                .foregroundStyle(problem.tint)
                                .font(.subheadline.weight(.semibold))
                            if let reason = problem.reason {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if model.connected, let problem = PushProblem(model.pushState) {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(problem.title, systemImage: "iphone.slash")
                                .foregroundStyle(.orange)
                                .font(.subheadline.weight(.semibold))
                            Text(problem.reason).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let call = model.callElsewhere, case .idle = model.callState {
                    Section {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("In a call on another device", systemImage: "laptopcomputer.and.iphone")
                                    .font(.subheadline.weight(.semibold))
                                Text(model.describe(call)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Take over") { model.takeOverCall() }
                                .buttonStyle(.borderedProminent)
                                .tint(.green)
                                .disabled(!model.connected)
                        }
                    }
                }
                ForEach(model.invites) { invite in
                    Section {
                        InviteRow(invite: invite)
                    }
                }
                if !model.missedCalls.isEmpty {
                    Section {
                        ForEach(model.missedCalls) { missed in
                            MissedCallRow(missed: missed)
                        }
                        .onDelete { offsets in
                            let calls = model.missedCalls
                            for index in offsets { model.clearMissedCall(from: calls[index].callerId) }
                        }
                    } header: {
                        HStack {
                            Label("Missed calls", systemImage: "phone.arrow.down.left.fill")
                                .foregroundStyle(.red)
                            Spacer()
                            Button("Clear all") { model.clearMissedCalls() }
                                .font(.subheadline.weight(.semibold))
                                .textCase(nil)
                        }
                    }
                }
                Section {
                    ForEach(model.rooms, id: \.id) { room in
                        RoomRow(room: room)
                    }
                    if model.rooms.isEmpty {
                        Text("Rooms are calls your team can drop into.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    HStack {
                        Text("Rooms")
                        Spacer()
                        Button {
                            newRoomName = ""
                            creatingRoom = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .disabled(!model.connected)
                        .accessibilityLabel("New room")
                    }
                }
                Section {
                    ForEach(model.teammates, id: \.id) { teammate in
                        TeammateRow(teammate: teammate)
                    }
                } header: {
                    Text("Teammates")
                } footer: {
                    if model.connected {
                        ReachabilityNote(state: model.pushState)
                    }
                }
            }
            .refreshable { await model.refresh() }
            .alert("New room", isPresented: $creatingRoom) {
                TextField("Name", text: $newRoomName)
                Button("Create") {
                    let name = newRoomName
                    Task { await model.createRoom(named: name) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .navigationTitle("Hopp")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let profile = model.profile {
                            Text("\(profile.firstName) \(profile.lastName)")
                            Text(profile.email)
                        }
                        Button("Sign out", role: .destructive) { model.signOut() }
                    } label: {
                        Image(systemName: "person.crop.circle")
                    }
                }
            }
            .noticeAlert()
        }
    }
}

/// Why a call can't reach this iPhone while Hopp is closed, if it can't.
private struct PushProblem {
    let title: String
    let reason: String

    init?(_ state: PushState) {
        switch state {
        case .unsupported:
            title = "Calls ring only while Hopp is open"
            reason = "This Hopp server can't wake your iPhone: it has no APNs key."
        case .failed(let reason):
            title = "Calls can't reach this iPhone while Hopp is closed"
            self.reason = "The server didn't take this iPhone's push token (\(reason)). Retrying…"
        case .notRegistered, .registering, .registered:
            return nil
        }
    }
}

/// Under the teammates: whether a call reaches this iPhone, Hopp closed or not.
private struct ReachabilityNote: View {
    let state: PushState

    var body: some View {
        switch state {
        case .registered:
            Label("Calls ring this iPhone, also with Hopp closed.", systemImage: "checkmark.circle.fill")
        case .notRegistered, .registering:
            Label("Setting up calls to this iPhone…", systemImage: "iphone.radiowaves.left.and.right")
        case .unsupported, .failed:
            EmptyView() // a warning at the top says it
        }
    }
}

private struct TeammateRow: View {
    @Environment(AppModel.self) private var model
    let teammate: Teammate

    var body: some View {
        HStack(spacing: 12) {
            Avatar(name: teammate.name)
                .overlay(alignment: .bottomTrailing) {
                    PresenceBadge(teammate: teammate, connected: model.connected)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(teammate.name)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let room = model.room(of: teammate) {
                // In one of the team's rooms: anyone may walk in.
                Button {
                    model.joinRoom(room)
                } label: {
                    Image(systemName: "arrow.right")
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled(!canStart)
                .accessibilityLabel("Join \(room.name)")
            } else if teammate.isInCall {
                // Their call: ask the people in it to let us in.
                Button {
                    model.askToJoin(teammate)
                } label: {
                    Image(systemName: "phone.arrow.down.left.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled(!canStart)
                .accessibilityLabel("Ask to join \(teammate.firstName)'s call")
            } else {
                Button {
                    model.call(teammate)
                } label: {
                    Image(systemName: "phone.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!teammate.isCallable || !canStart)
                .accessibilityLabel("Call \(teammate.name)")
            }
        }
    }

    /// While connected and not in a call ourselves.
    private var canStart: Bool {
        guard model.connected else { return false }
        if case .idle = model.callState { return true }
        return false
    }

    /// Without a connection we don't know who's online.
    private var status: String {
        teammate.status(connected: model.connected, me: model.profile?.id, others: model.teammates)
    }
}

/// Calls nobody answered, on any of our devices: call back, or swipe them
/// away (on all devices).
private struct MissedCallRow: View {
    @Environment(AppModel.self) private var model
    let missed: MissedCall

    var body: some View {
        let teammate = model.teammate(missed.callerId)
        HStack(spacing: 12) {
            Avatar(name: model.callerName(missed.callerId))
            VStack(alignment: .leading, spacing: 2) {
                Text(missed.title(model.callerName(missed.callerId)))
                Text(missed.date, format: Self.timeFormat(missed.date))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let teammate {
                Button {
                    model.call(teammate)
                } label: {
                    Image(systemName: "phone.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!teammate.isCallable || !model.connected || !isIdle)
                .accessibilityLabel("Call \(teammate.name) back")
            }
        }
    }

    private var isIdle: Bool {
        if case .idle = model.callState { return true }
        return false
    }

    /// "14:02" today, "Tue 14:02" before.
    private static func timeFormat(_ date: Date) -> Date.FormatStyle {
        Calendar.current.isDateInToday(date)
            ? .dateTime.hour().minute()
            : .dateTime.weekday(.abbreviated).hour().minute()
    }
}

/// One of the team's rooms: who's in it; tap to join. Swipe to rename or
/// delete it.
private struct RoomRow: View {
    @Environment(AppModel.self) private var model
    let room: Room
    @State private var renaming = false
    @State private var newName = ""
    @State private var deleting = false

    var body: some View {
        Button {
            model.joinRoom(room)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: room.participantIds.isEmpty ? "door.left.hand.closed" : "person.2.wave.2.fill")
                    .font(.title3)
                    .foregroundStyle(room.participantIds.isEmpty ? Color.secondary : Color.green)
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(room.name).foregroundStyle(.primary)
                    Text(who).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if !room.participantIds.isEmpty {
                    HStack(spacing: -8) {
                        ForEach(room.participantIds.prefix(3), id: \.self) { id in
                            Avatar(name: model.callerName(id), size: 26)
                                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
                        }
                    }
                }
            }
        }
        .disabled(!canJoin)
        .swipeActions(edge: .trailing) {
            Button("Delete", role: .destructive) { deleting = true }
            Button("Rename") {
                newName = room.name
                renaming = true
            }
            .tint(.orange)
        }
        .alert("Rename room", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") {
                let name = newName
                Task { await model.renameRoom(room, to: name) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete \(room.name)?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task { await model.deleteRoom(room) }
            }
        } message: {
            Text("It's deleted for the whole team.")
        }
        .accessibilityLabel("Join \(room.name)")
    }

    /// "Jan, Kees" or "Nobody in it".
    private var who: String {
        let names = room.participantIds.map { model.teammate($0)?.firstName ?? model.callerName($0) }
        return names.isEmpty ? "Nobody in it" : names.formatted(.list(type: .and))
    }

    private var canJoin: Bool {
        guard model.connected else { return false }
        if case .idle = model.callState { return true }
        return false
    }
}

/// A teammate invites us into their call: join, or not. It lapses after a
/// minute.
private struct InviteRow: View {
    @Environment(AppModel.self) private var model
    let invite: Invite

    var body: some View {
        let name = model.callerName(invite.inviterID)
        let place = model.teammate(invite.inviterID).flatMap { model.room(of: $0) }
            .map { "invites you to \($0.name)" } ?? "invites you to their call"
        HStack(spacing: 12) {
            Avatar(name: name)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.weight(.semibold))
                Text(place).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Not now") { model.answer(invite, join: false) }
                .buttonStyle(.bordered)
            Button("Join") { model.answer(invite, join: true) }
                .buttonStyle(.borderedProminent)
                .tint(.green)
        }
    }
}
