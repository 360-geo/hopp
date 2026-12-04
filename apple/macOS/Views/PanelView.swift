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
            VStack(alignment: .leading, spacing: 10) {
                NoticeBanner()
                if let problem = model.coreProblem {
                    Banner(title: problem, systemImage: "exclamationmark.triangle.fill", tint: .red)
                }
                if let problem = ConnectionProblem(model.connection) {
                    Banner(title: problem.title, detail: problem.reason, systemImage: problem.systemImage, tint: problem.tint)
                }
                CallCard()
                ForEach(model.joinRequests) { request in
                    JoinRequestView(request: request)
                        .padding(10)
                        .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                }
                if let call = model.callElsewhere, case .idle = model.callState {
                    ElsewhereCard(call: call)
                }
            }
            .padding(12)
            TeammateList()
        }
    }
}

private struct Header: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Text("Hopp").font(.headline)
            Spacer()
            Menu {
                if let profile = model.profile {
                    Text(profile.name)
                    Text(profile.email)
                    Divider()
                }
                Button("Settings…") { (NSApp.delegate as? AppDelegate)?.openSettings() }
                Button("Sign out") { model.signOut() }
                Divider()
                Button("Quit Hopp") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "person.crop.circle")
                    .font(.title3)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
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
                .buttonStyle(.borderedProminent)
                .tint(.red)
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
        case .active(let id, _):
            card(name: name(id), status: activeStatus) {
                HStack(spacing: 8) {
                    toggle(model.micMuted ? "mic.slash.fill" : "mic.fill", on: !model.micMuted,
                           help: model.micMuted ? "Unmute" : "Mute") { model.toggleMute() }
                    toggle("rectangle.inset.filled.on.rectangle", on: model.sharingScreen,
                           help: model.sharingScreen ? "Stop sharing" : "Share your screen") { model.toggleScreenShare() }
                    toggle(model.cameraOn ? "video.fill" : "video.slash.fill", on: model.cameraOn,
                           help: model.cameraOn ? "Turn the camera off" : "Turn the camera on") { model.toggleCamera() }
                    Spacer()
                    hangUpButton
                }
            }
        }
    }

    private var activeStatus: String {
        let names = model.others.map(\.name).filter { !$0.isEmpty }
        if names.isEmpty { return "Waiting for them to join…" }
        if let started = model.callStartedAt {
            return "With \(names.formatted(.list(type: .and))) · since \(started.formatted(date: .omitted, time: .shortened))"
        }
        return "With \(names.formatted(.list(type: .and)))"
    }

    private var hangUpButton: some View {
        Button(role: .destructive) { model.hangUp() } label: {
            Label("Hang up", systemImage: "phone.down.fill")
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
    }

    private func name(_ id: String) -> String {
        model.teammate(id)?.name ?? "Teammate"
    }

    private func toggle(_ image: String, on: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).frame(width: 22, height: 18)
        }
        .buttonStyle(.bordered)
        .tint(on ? .accentColor : .secondary)
        .help(help)
    }

    private func card(name: String, status: String, @ViewBuilder actions: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Avatar(name: name, size: 34)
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

    var body: some View {
        if model.teammates.isEmpty {
            Text(model.connected ? "No teammates yet." : "")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.teammates, id: \.id) { teammate in
                        TeammateRow(teammate: teammate)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .frame(height: min(CGFloat(model.teammates.count) * 50 + 8, 360))
        }
    }
}

private struct TeammateRow: View {
    @Environment(MacModel.self) private var model
    let teammate: Teammate
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Avatar(name: teammate.name, size: 32)
                .overlay(alignment: .bottomTrailing) {
                    PresenceBadge(teammate: teammate, connected: model.connected, size: 10)
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(teammate.name)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if teammate.isInCall {
                Button {
                    model.askToJoin(teammate)
                } label: {
                    Label("Ask to join", systemImage: "phone.arrow.down.left.fill")
                }
                .buttonStyle(.bordered)
                .disabled(!canStart)
                .help(canStart ? "Ask to join \(teammate.firstName)'s call" : status)
            } else {
                Button {
                    model.call(teammate)
                } label: {
                    Label("Call", systemImage: "phone.fill")
                }
                .buttonStyle(.bordered)
                .disabled(!canStart || !teammate.isActive)
                .help(canStart && teammate.isActive ? "Call \(teammate.firstName)" : status)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(hovering ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .onHover { hovering = $0 }
    }

    /// While we're free and connected.
    private var canStart: Bool {
        guard model.connected else { return false }
        if case .idle = model.callState { return true }
        return false
    }

    private var status: String { model.status(of: teammate) }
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
        let name = model.teammate(request.requesterID)?.name ?? "A teammate"
        HStack(spacing: 12) {
            Avatar(name: name, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline)
                Text("wants to join your call").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Not now") { model.answer(request, letIn: false) }
                .buttonStyle(.bordered)
            Button("Let in") { model.answer(request, letIn: true) }
                .buttonStyle(.borderedProminent)
                .tint(.green)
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

// MARK: - Incoming call

struct IncomingCallView: View {
    @Environment(MacModel.self) private var model
    let name: String
    let callerID: String

    var body: some View {
        HStack(spacing: 12) {
            Avatar(name: name, size: 40)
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
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .help("Decline")
            Button {
                model.accept()
            } label: {
                Image(systemName: "phone.fill").frame(width: 20, height: 18)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .help("Answer")
            .keyboardShortcut(.defaultAction)
        }
        .padding(14)
    }
}
