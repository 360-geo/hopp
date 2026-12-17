import SwiftUI

/// The call screen: ringing either way, connecting, and talking.
struct CallView: View {
    @Environment(AppModel.self) private var model
    @State private var inviting = false

    var body: some View {
        VStack(spacing: 24) {
            if hasVideo {
                // Compact: the videos get the room.
                VStack(spacing: 4) {
                    Text(peerName).font(.title2.weight(.semibold))
                    status.font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.top, 8)
                ScrollView {
                    VideoGrid()
                }
            } else {
                Spacer()
                Avatar(name: peerName, size: 120)
                Text(peerName).font(.largeTitle.weight(.semibold))
                status.font(.title3).foregroundStyle(.secondary)
                if !model.participants.isEmpty, model.participants != [peerName] {
                    Text(model.participants.joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            ForEach(model.joinRequests) { request in
                JoinRequestRow(request: request)
            }
            controls
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 32)
        .fullScreenCover(item: Binding(get: { model.watching }, set: { if $0 == nil { model.watch(nil) } })) { video in
            ScreenShareView(video: video)
        }
        .overlay(alignment: .topTrailing) {
            if inCall {
                HStack {
                    if !model.roommates.isEmpty {
                        Menu {
                            ForEach(model.roommates, id: \.id) { teammate in
                                Button("Remove \(teammate.name)", systemImage: "person.fill.xmark", role: .destructive) {
                                    Task { await model.removeFromRoom(teammate) }
                                }
                            }
                        } label: {
                            Label("People in this room", systemImage: "person.2.fill").labelStyle(.iconOnly)
                        }
                    }
                    Button {
                        inviting = true
                    } label: {
                        Label("Invite", systemImage: "person.badge.plus")
                    }
                }
                .buttonStyle(.bordered)
                .padding()
            }
        }
        .sheet(isPresented: $inviting) {
            InviteSheet()
        }
        .noticeAlert()
    }

    /// Cameras or screens to show.
    private var hasVideo: Bool {
        inCall && (model.cameraOn || !model.videos.isEmpty)
    }

    /// Talking, past connecting: others may be invited in.
    private var inCall: Bool {
        switch model.callState {
        case .active, .inRoom: return true
        default: return false
        }
    }

    private var peerId: String? {
        switch model.callState {
        case .idle, .joiningRoom, .inRoom: return nil
        case .outgoing(let id, _), .asking(let id), .incoming(let id), .connecting(let id): return id
        case .active(let id, _): return id
        }
    }

    private var peerName: String {
        switch model.callState {
        case .joiningRoom(_, let room), .inRoom(_, let room, _): return room
        default: break
        }
        guard let peerId else { return "" }
        return model.teammate(peerId)?.name ?? model.participants.first ?? "Teammate"
    }

    @ViewBuilder private var status: some View {
        switch model.callState {
        case .idle: Text("")
        // Ringing once the server confirmed their apps ring.
        case .outgoing(_, let ringing): Text(ringing ? "Ringing…" : "Calling…")
        case .asking: Text("Asking to join…")
        case .incoming: Text("Incoming call")
        case .connecting, .joiningRoom: Text("Connecting…")
        case .active, .inRoom:
            if let start = model.callStartedAt {
                TimelineView(.periodic(from: start, by: 1)) { context in
                    Text(Duration.seconds(context.date.timeIntervalSince(start)),
                         format: .time(pattern: .minuteSecond))
                        .monospacedDigit()
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        switch model.callState {
        case .incoming:
            HStack(spacing: 60) {
                RoundButton(systemImage: "phone.down.fill", label: "Decline", tint: .red) { model.reject() }
                RoundButton(systemImage: "phone.fill", label: "Accept", tint: .green) { model.accept() }
            }
        case .active(_, let muted), .inRoom(_, _, let muted):
            HStack(spacing: 12) {
                mute(muted)
                RoundButton(systemImage: model.cameraOn ? "video.fill" : "video.slash.fill",
                            label: "Camera",
                            tint: model.cameraOn ? .white : .gray,
                            foreground: model.cameraOn ? .black : .white) { model.toggleCamera() }
                audioRoute
                RoundButton(systemImage: "phone.down.fill", label: "End", tint: .red) { model.hangUp() }
            }
        case .outgoing, .asking, .connecting, .joiningRoom:
            // Mute and the speaker from the start: the call starts that way.
            HStack(spacing: 32) {
                mute(model.startMuted)
                audioRoute
                RoundButton(systemImage: "phone.down.fill", label: "Cancel", tint: .red) { model.hangUp() }
            }
        case .idle:
            EmptyView()
        }
    }

    private func mute(_ muted: Bool) -> some View {
        RoundButton(systemImage: muted ? "mic.slash.fill" : "mic.fill",
                    label: muted ? "Unmute" : "Mute",
                    tint: muted ? .white : .gray,
                    foreground: muted ? .black : .white) { model.setMuted(!muted) }
    }

    /// The speaker, on or off; with AirPods, a car or a headset connected, a
    /// menu of where the call sounds.
    @ViewBuilder private var audioRoute: some View {
        let route = model.audioRoute
        let away = route.kind != .builtIn
        if model.audioRoutes.contains(where: { $0.kind == .device }) {
            Menu {
                Picker("Audio", selection: Binding(get: { route }, set: { model.chooseAudioRoute($0) })) {
                    ForEach(model.audioRoutes) { option in
                        Label(option.name, systemImage: option.systemImage).tag(option)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                RoundLabel(systemImage: route.systemImage, label: route.caption,
                           tint: away ? .white : .gray, foreground: away ? .black : .white)
            }
            .accessibilityLabel("Audio: \(route.name)")
        } else {
            let speakerOn = route.kind == .speaker
            RoundButton(systemImage: "speaker.wave.2.fill",
                        label: "Speaker",
                        tint: speakerOn ? .white : .gray,
                        foreground: speakerOn ? .black : .white) {
                model.chooseAudioRoute(speakerOn ? model.audioRoutes[0] : .speaker)
            }
        }
    }
}

/// Someone asking to join our call: let them in, or not.
private struct JoinRequestRow: View {
    @Environment(AppModel.self) private var model
    let request: JoinRequest

    var body: some View {
        let name = model.teammate(request.requesterID)?.name ?? "A teammate"
        HStack(spacing: 12) {
            Avatar(name: name, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.weight(.semibold))
                Text("wants to join").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Not now") { model.answer(request, letIn: false) }
                .buttonStyle(.bordered)
            Button("Let in") { model.answer(request, letIn: true) }
                .buttonStyle(.borderedProminent)
                .tint(.green)
        }
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct RoundButton: View {
    let systemImage: String
    let label: String
    let tint: Color
    var foreground: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            RoundLabel(systemImage: systemImage, label: label, tint: tint, foreground: foreground)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// A round button's look: an icon in a circle, its name below.
private struct RoundLabel: View {
    let systemImage: String
    let label: String
    let tint: Color
    var foreground: Color = .white

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.title2)
                .frame(width: 72, height: 72)
                .background(Circle().fill(tint))
                .foregroundStyle(foreground)
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// In a call: ring teammates at their computer to join it.
private struct InviteSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.teammates.filter { !model.isInOurCall($0) }, id: \.id) { teammate in
                    InviteeRow(teammate: teammate)
                }
            }
            .navigationTitle("Invite into the call")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .noticeAlert()
        }
        .presentationDetents([.medium, .large])
    }
}

private struct InviteeRow: View {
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
                Text(teammate.status(connected: model.connected, me: model.profile?.id, others: model.teammates))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if model.inviting.contains(teammate.id) {
                Text("Ringing…").font(.caption).foregroundStyle(.secondary)
                Button {
                    model.cancelInvite(teammate)
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Take back the invite")
            } else {
                // Invites ring the computer, not the iPhone.
                Button("Invite") { model.invite(teammate) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.connected || !teammate.isActive || teammate.isInCall)
            }
        }
    }
}

/// The call's videos, as small square tiles: screen shares to tap and
/// watch, the others' cameras, and ours.
private struct VideoGrid: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100, maximum: 170), spacing: 8)], spacing: 8) {
            ForEach(model.videos.filter { $0.kind == .screenShare }, id: \.trackId) { video in
                Button {
                    model.watch(video)
                } label: {
                    Tile(name: "\(firstName(video.userId))'s screen") {
                        VStack(spacing: 6) {
                            Image(systemName: "rectangle.on.rectangle").font(.title)
                            Text("Tap to watch").font(.caption2)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.accentColor.gradient)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Watch \(firstName(video.userId))'s screen")
            }
            ForEach(model.videos.filter { $0.kind == .camera }, id: \.trackId) { video in
                Tile(name: firstName(video.userId)) {
                    VideoView(trackId: video.trackId, frames: model.frames)
                        .id(video.trackId)
                }
            }
            if model.cameraOn {
                Tile(name: "You") {
                    CameraPreview(session: model.camera.session)
                }
                .overlay(alignment: .topTrailing) {
                    Button {
                        model.flipCamera()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                            .font(.footnote)
                            .padding(7)
                            .background(.black.opacity(0.5), in: Circle())
                            .foregroundStyle(.white)
                    }
                    .padding(5)
                    .accessibilityLabel("Switch camera")
                }
            }
        }
    }

    private func firstName(_ userId: String) -> String {
        model.teammate(userId)?.firstName ?? "Teammate"
    }
}

/// A square tile with a name at the bottom.
private struct Tile<Content: View>: View {
    let name: String
    @ViewBuilder let content: Content

    var body: some View {
        Color.black
            .aspectRatio(1, contentMode: .fit)
            .overlay { content }
            .overlay(alignment: .bottomLeading) {
                Text(name)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.5), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(5)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// A teammate's screen, full screen: pinch to zoom, double tap to zoom in
/// or out. Only to look at; drawing and control stay the computer's.
private struct ScreenShareView: View {
    @Environment(AppModel.self) private var model
    let video: RemoteVideo

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            ZoomableVideoView(trackId: video.trackId, frames: model.frames)
                .ignoresSafeArea()
            HStack {
                Text("\(model.teammate(video.userId)?.firstName ?? "Teammate")'s screen")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                Spacer()
                Button {
                    model.watch(nil)
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Close")
            }
            .padding()
        }
    }
}
