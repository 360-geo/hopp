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

/// What the list says while the connection to the server is down.
private struct ConnectionProblem {
    let title: String
    let reason: String?
    let systemImage: String
    let tint: Color

    init?(_ state: ConnectionState) {
        switch state {
        case .connected, .signedOut:
            return nil
        case .connecting:
            title = "Connecting to Hopp…"
            reason = nil
            systemImage = "arrow.triangle.2.circlepath"
            tint = .secondary
        case .reconnecting(let reason):
            title = "Connection lost. Reconnecting…"
            self.reason = reason
            systemImage = "arrow.triangle.2.circlepath"
            tint = .orange
        case .offline(let reason):
            title = "Offline: can't reach the Hopp server. Retrying…"
            self.reason = reason
            systemImage = "wifi.exclamationmark"
            tint = .red
        }
    }
}

struct Avatar: View {
    let name: String
    var size: CGFloat = 40

    var body: some View {
        Circle()
            .fill(Color.accentColor.opacity(0.15))
            .frame(width: size, height: size)
            .overlay {
                Text(initials)
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
    }

    private var initials: String {
        name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
    }
}
