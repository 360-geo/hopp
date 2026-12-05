import SwiftUI

/// Hands the engine's events (which arrive on its own threads) to the app.
final class EngineEvents: EngineListener, @unchecked Sendable {
    private let handler: @Sendable (EngineEvent) -> Void

    init(_ handler: @escaping @Sendable (EngineEvent) -> Void) {
        self.handler = handler
    }

    func onEvent(event: EngineEvent) {
        handler(event)
    }
}

extension Teammate {
    var name: String { "\(firstName) \(lastName)".trimmingCharacters(in: .whitespaces) }

    var isInCall: Bool { !callPeerIds.isEmpty || callRoom != nil }

    /// "In a call with Jan", "In Watercooler with you & Kees", "Away · 12 min".
    /// `me` is our own user id; `others` looks teammates up by id.
    func status(connected: Bool, me: String?, others: [Teammate], now: Date = .now) -> String {
        if !connected { return "Unknown" }
        if isInCall {
            let names = callPeerIds.compactMap { id -> String? in
                id == me ? "you" : others.first { $0.id == id }?.firstName
            }
            let with = names.isEmpty ? "" : " with \(names.formatted(.list(type: .and)))"
            return (callRoom.map { "In \($0)" } ?? "In a call") + with
        }
        switch presence {
        case .online: return "Online"
        case .away: return awayFor(now).map { "Away · \($0)" } ?? "Away"
        case .mobile: return "Mobile"
        case .offline: return "Offline"
        }
    }

    /// How long they've been away: "12 min", "3 h", "2 d".
    private func awayFor(_ now: Date) -> String? {
        guard let awaySince else { return nil }
        let minutes = max(0, Int(now.timeIntervalSince1970) - Int(awaySince)) / 60
        if minutes < 60 { return "\(max(minutes, 1)) min" }
        if minutes < 24 * 60 { return "\(minutes / 60) h" }
        return "\(minutes / (24 * 60)) d"
    }

    /// A call reaches them: on their computer, or on their iPhone.
    var isCallable: Bool { presence != .offline }

    /// At their computer, idle or not.
    var isAtDesk: Bool { presence == .online || presence == .away }
}

extension [Teammate] {
    /// In a call first, then online, away, on their iPhone, offline; by
    /// first name within each.
    func sortedForList() -> [Teammate] {
        func rank(_ t: Teammate) -> Int {
            if t.isInCall { return 0 }
            switch t.presence {
            case .online: return 1
            case .away: return 2
            case .mobile: return 3
            case .offline: return 4
            }
        }
        return sorted { a, b in
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            return a.firstName.localizedCaseInsensitiveCompare(b.firstName) == .orderedAscending
        }
    }
}

extension Profile {
    var name: String { "\(firstName) \(lastName)".trimmingCharacters(in: .whitespaces) }
}

extension CallFailure {
    /// Why the call didn't go through, for the user.
    var message: String {
        switch self {
        case .notConnected: "No connection to the Hopp server, so the call can't go through."
        case .offline: "They're offline."
        case .rejected: "They declined the call."
        case .busy: "They're in another call."
        case .alreadyCalling: "Already calling them."
        case .trialEnded: "The trial has ended."
        case .noAnswer: "No answer."
        case .notInCall: "Their call is over."
        case .media(let message): "The call failed: \(message)"
        }
    }

    /// The same, after asking to join a call.
    var messageAfterAsking: String {
        switch self {
        case .rejected: "They can't let you in right now."
        case .noAnswer: "Nobody answered your request to join."
        default: message
        }
    }
}

extension InviteOutcome {
    /// What to tell the user about their invite to `name`, if anything.
    func message(name: String) -> String? {
        switch self {
        case .accepted, .cancelled: nil
        case .rejected: "\(name) declined your invite."
        case .busy: "\(name) is in another call."
        case .offline: "\(name) is offline."
        case .noAnswer: "\(name) didn't answer your invite."
        case .notConnected: "No connection to the Hopp server, so the invite didn't go out."
        }
    }
}

/// A teammate inviting us into their call.
struct Invite: Identifiable, Hashable {
    let inviterID: String
    let inviteID: String
    var id: String { inviteID }
}

/// Someone asking to join the call we're in.
struct JoinRequest: Identifiable, Hashable {
    let requesterID: String
    let requestID: String
    var id: String { requestID }

    /// How long it's shown, as long as the asker waits.
    static let lifetime: Duration = .seconds(60)
}

/// What the app says while the connection to the server is down.
struct ConnectionProblem {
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

/// A teammate's picture, or their initials without one.
struct Avatar: View {
    let name: String
    /// Their picture, if they have one.
    var url: String?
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
            .overlay {
                if let picture {
                    AsyncImage(url: picture) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Color.clear
                    }
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                }
            }
    }

    private var picture: URL? {
        guard let url, url.hasPrefix("https://") || url.hasPrefix("http://") else { return nil }
        return URL(string: url)
    }

    private var initials: String {
        name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
    }
}

/// The mark on a teammate's avatar: a phone while they're in a call, an
/// iPhone while only that reaches them, else a dot: green online, yellow
/// away, gray offline. Nothing while we don't know.
struct PresenceBadge: View {
    let teammate: Teammate
    let connected: Bool
    var size: CGFloat = 11

    var body: some View {
        if !connected {
            EmptyView()
        } else if teammate.isInCall {
            Image(systemName: "phone.fill")
                .font(.system(size: size * 0.6, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size + 4, height: size + 4)
                .background(Circle().fill(.red))
                .overlay(Circle().stroke(.background, lineWidth: 2))
        } else if teammate.presence == .mobile {
            Image(systemName: "iphone")
                .font(.system(size: size * 0.65, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size + 4, height: size + 4)
                .background(Circle().fill(.blue))
                .overlay(Circle().stroke(.background, lineWidth: 2))
        } else {
            Circle()
                .fill(dot)
                .frame(width: size, height: size)
                .overlay(Circle().stroke(.background, lineWidth: 2))
        }
    }

    private var dot: Color {
        switch teammate.presence {
        case .online: .green
        case .away: .yellow
        case .mobile: .blue
        case .offline: .gray
        }
    }
}
