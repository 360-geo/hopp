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
            controls
        }
        .padding(32)
        .noticeAlert()
    }

    private var peerId: String? {
        switch model.callState {
        case .idle: return nil
        case .outgoing(let id, _), .incoming(let id), .connecting(let id): return id
        case .active(let id, _): return id
        }
    }

    private var peerName: String {
        guard let peerId else { return "" }
        return model.teammate(peerId)?.name ?? model.participants.first ?? "Teammate"
    }

    @ViewBuilder private var status: some View {
        switch model.callState {
        case .idle: Text("")
        // Ringing once the server confirmed their apps ring.
        case .outgoing(_, let ringing): Text(ringing ? "Ringing…" : "Calling…")
        case .incoming: Text("Incoming call")
        case .connecting: Text("Connecting…")
        case .active:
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
        case .active(_, let muted):
            HStack(spacing: 32) {
                RoundButton(systemImage: muted ? "mic.slash.fill" : "mic.fill",
                            label: muted ? "Unmute" : "Mute",
                            tint: muted ? .white : .gray,
                            foreground: muted ? .black : .white) { model.setMuted(!muted) }
                speaker
                RoundButton(systemImage: "phone.down.fill", label: "End", tint: .red) { model.hangUp() }
            }
        case .outgoing, .connecting:
            // The speaker from the start, for the ringing too.
            HStack(spacing: 60) {
                speaker
                RoundButton(systemImage: "phone.down.fill", label: "Cancel", tint: .red) { model.hangUp() }
            }
        case .idle:
            EmptyView()
        }
    }

    private var speaker: some View {
        RoundButton(systemImage: "speaker.wave.2.fill",
                    label: "Speaker",
                    tint: model.speakerOn ? .white : .gray,
                    foreground: model.speakerOn ? .black : .white) { model.setSpeaker(!model.speakerOn) }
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
