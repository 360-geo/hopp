import SwiftUI

/// The call screen: ringing either way, connecting, and talking.
struct CallView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 24) {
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
            ForEach(model.joinRequests) { request in
                JoinRequestRow(request: request)
            }
            controls
        }
        .padding(32)
        .noticeAlert()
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
            HStack(spacing: 32) {
                mute(muted)
                speaker
                RoundButton(systemImage: "phone.down.fill", label: "End", tint: .red) { model.hangUp() }
            }
        case .outgoing, .asking, .connecting, .joiningRoom:
            // Mute and the speaker from the start: the call starts that way.
            HStack(spacing: 32) {
                mute(model.startMuted)
                speaker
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

    private var speaker: some View {
        RoundButton(systemImage: "speaker.wave.2.fill",
                    label: "Speaker",
                    tint: model.speakerOn ? .white : .gray,
                    foreground: model.speakerOn ? .black : .white) { model.setSpeaker(!model.speakerOn) }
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
            VStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.title2)
                    .frame(width: 72, height: 72)
                    .background(Circle().fill(tint))
                    .foregroundStyle(foreground)
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
