import AppKit
import ApplicationServices
import AVFoundation
import Combine
import CoreGraphics
import SwiftUI

/// What Hopp needs macOS to allow. hopp_core captures the screen and moves
/// the mouse, but macOS asks about the app that started it: Hopp. In the
/// order Hopp asks: screen recording last, as macOS applies it only once
/// Hopp restarts.
enum Permission: CaseIterable, Identifiable {
    case microphone, camera, accessibility, screenRecording

    var id: Self { self }

    var title: String {
        switch self {
        case .microphone: "Microphone"
        case .screenRecording: "Screen recording"
        case .accessibility: "Remote control"
        case .camera: "Camera"
        }
    }

    var detail: String {
        switch self {
        case .microphone: "So your teammates hear you."
        case .screenRecording: "So you can share your screen. macOS lists it under Screen & System Audio Recording, and applies it once Hopp restarts: allow it last."
        case .accessibility: "So your pair can control your computer while you share. macOS lists it under Accessibility."
        case .camera: "So your teammates see you when you turn the camera on. Without a camera, skip it."
        }
    }

    var systemImage: String {
        switch self {
        case .microphone: "mic.fill"
        case .screenRecording: "rectangle.inset.filled.on.rectangle"
        case .accessibility: "cursorarrow.rays"
        case .camera: "video.fill"
        }
    }

    /// Hopp's calls need it; the camera is optional.
    var required: Bool { self != .camera }

    var granted: Bool {
        switch self {
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .camera: AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        case .screenRecording: CGPreflightScreenCaptureAccess()
        case .accessibility: AXIsProcessTrusted()
        }
    }

    static var missingRequired: Bool {
        allCases.contains { $0.required && !$0.granted }
    }

    /// Asks macOS: its own prompt if it still asks, else the right page of
    /// System Settings.
    @MainActor
    func request() async {
        await forgetEarlierHopp()
        switch self {
        case .microphone, .camera:
            let type: AVMediaType = self == .microphone ? .audio : .video
            if AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: type)
            } else {
                openSettings()
            }
        case .screenRecording:
            // Prompts only the first time; after that, Settings.
            if !CGRequestScreenCaptureAccess() {
                try? await Task.sleep(for: .seconds(2))
                openSettings()
            }
        case .accessibility:
            // Puts Hopp in the list, and offers to open Settings.
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        }
    }

    /// The desktop app was signed differently: what it was allowed shows as on
    /// in System Settings, yet doesn't count for this Hopp, and switching it
    /// on again does nothing. So before asking, once per launch, Hopp clears
    /// its entry, and macOS asks afresh. Only for what isn't allowed, so it
    /// loses nothing.
    @MainActor
    private func forgetEarlierHopp() async {
        guard !granted, !Self.cleared.contains(self), let bundleID = Bundle.main.bundleIdentifier else { return }
        Self.cleared.insert(self)
        let service = switch self {
        case .microphone: "Microphone"
        case .camera: "Camera"
        case .screenRecording: "ScreenCapture"
        case .accessibility: "Accessibility"
        }
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = ["reset", service, bundleID]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }.value
    }

    @MainActor private static var cleared: Set<Permission> = []

    func openSettings() {
        let anchor = switch self {
        case .microphone: "Privacy_Microphone"
        case .camera: "Privacy_Camera"
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// The window that asks for them, at launch while one is missing, or from
/// the menu.
struct PermissionsView: View {
    @State private var granted: Set<Permission> = Self.current()
    @State private var askedScreenRecording = false
    var onDone: () -> Void = {}

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Allow Hopp").font(.title2.weight(.semibold))
                Text("Hopp needs these for calls, screen sharing and remote control.")
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(Permission.allCases) { permission in
                    row(permission)
                    if permission != Permission.allCases.last { Divider() }
                }
            }
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            if askedScreenRecording, !granted.contains(.screenRecording) {
                HStack {
                    Text("Allowed screen recording? macOS applies it once Hopp restarts.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Restart Hopp", action: Self.relaunch)
                }
            }
            HStack {
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onReceive(timer) { _ in granted = Self.current() }
    }

    private func row(_ permission: Permission) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: permission.systemImage)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title).font(.headline)
                Text(permission.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if granted.contains(permission) {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .labelStyle(.titleAndIcon)
            } else {
                Button("Allow…") {
                    if permission == .screenRecording { askedScreenRecording = true }
                    Task { await permission.request() }
                }
            }
        }
        .padding(12)
    }

    private static func current() -> Set<Permission> {
        Set(Permission.allCases.filter(\.granted))
    }

    /// Opens a new Hopp, then quits this one.
    private static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
