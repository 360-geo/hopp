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
                Section("Teammates") {
                    ForEach(model.teammates, id: \.id) { teammate in
                        TeammateRow(teammate: teammate)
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
