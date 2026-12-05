import SwiftUI

struct TeammatesView: View {
    @Environment(AppModel.self) private var model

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
                if !model.missedCalls.isEmpty {
                    Section {
                        ForEach(model.missedCalls.reversed()) { missed in
                            MissedCallRow(missed: missed)
                        }
                        .onDelete { offsets in
                            let newestFirst = Array(model.missedCalls.reversed())
                            for index in offsets { model.clearMissedCall(from: newestFirst[index].callerID) }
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
            if teammate.isInCall {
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

/// A call that rang here and nowhere was answered: call back, or swipe it away.
private struct MissedCallRow: View {
    @Environment(AppModel.self) private var model
    let missed: MissedCall

    var body: some View {
        let teammate = model.teammate(missed.callerID)
        HStack(spacing: 12) {
            Avatar(name: model.callerName(missed.callerID))
            VStack(alignment: .leading, spacing: 2) {
                Text(model.callerName(missed.callerID))
                Text(missed.at, format: Self.timeFormat(missed.at))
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
