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
                    Circle()
                        .fill(statusColor)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(teammate.name)
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.call(teammate)
            } label: {
                Image(systemName: "phone.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .disabled(!teammate.isActive || !model.connected)
            .accessibilityLabel("Call \(teammate.name)")
        }
    }

    /// Without a connection we don't know who's online.
    private var status: String {
        if !model.connected { return "Unknown" }
        if !teammate.isActive { return "Offline" }
        return teammate.isIdle ? "Away" : "Online"
    }

    private var statusColor: Color {
        if !model.connected { return .clear }
        if !teammate.isActive { return .gray }
        return teammate.isIdle ? .yellow : .green
    }
}
