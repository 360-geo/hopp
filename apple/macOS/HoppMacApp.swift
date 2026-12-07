import AppKit
import SwiftUI

@main
struct HoppMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    // SwiftUI's own Settings window opens only from a menu, which a menu bar
    // app hasn't got (and AppKit no longer opens it on request): Hopp shows
    // Settings in a window of its own (AppDelegate.openSettings).
    var body: some Scene {
        Settings { EmptyView() }
    }
}

/// A menu bar app: the status item opens the panel with teammates and the
/// call; an incoming call shows a panel of its own. The Dock icon shows only
/// while a window wants it (Settings, a teammate's shared screen).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The app's delegate. Not `NSApp.delegate`: SwiftUI puts an object of
    /// its own there, which forwards to this one.
    private(set) static weak var shared: AppDelegate?

    let model = MacModel()

    override init() {
        super.init()
        Self.shared = self
    }
    private var statusItem: NSStatusItem?
    private var panel: MenuBarPanel?
    private var incomingPanel: IncomingCallPanel?
    private var joinRequestsPanel: IncomingCallPanel?
    private var invitesPanel: IncomingCallPanel?
    /// Settings and Permissions, while open.
    private var windows: [String: NSWindow] = [:]
    private let trayDotView = NSView()
    private var dockWanted: Set<String> = []
    /// The Mac is shutting down or logging out: quit without asking.
    private var poweringOff = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        #if DEBUG
        if let folder = ProcessInfo.processInfo.environment["HOPP_SNAPSHOTS"] { snapshotSettings(into: folder) }
        #endif

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(named: "tray-dark-default")
            image?.size = NSSize(width: 18, height: 18)
            image?.isTemplate = true
            button.image = image
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item

        panel = MenuBarPanel(rootView: PanelView().environment(model))
        model.onIncomingCall = { [weak self] caller, callerID in
            self?.incomingCall(caller: caller, callerID: callerID)
        }
        model.onJoinRequestsChanged = { [weak self] requests in
            guard let self else { return }
            cornerPanel(&joinRequestsPanel, showing: !requests.isEmpty) { JoinRequestsView() }
        }
        model.onInvitesChanged = { [weak self] invites in
            guard let self else { return }
            cornerPanel(&invitesPanel, showing: !invites.isEmpty) { InvitesView() }
        }
        model.onDockIconWanted = { [weak self] wanted in
            self?.wantDockIcon(wanted, for: "viewer")
        }
        model.onTrayDotChanged = { [weak self] dot in
            self?.showTrayDot(dot)
        }
        model.notifier.onOpen = { [weak self] in
            self?.showPanel()
        }
        LoginItem.setUpOnce()

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.wake() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.poweringOff = true }
        }
        // Cmd-Tab to Hopp (in the switcher by its Dock icon) while viewing a
        // shared screen: that window is hopp_core's, so bring it forward.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // After whatever activated Hopp has shown its window.
                DispatchQueue.main.async { self?.showSharedScreenIfNothingElse() }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard let self, let name = self.windows.first(where: { $0.value === window })?.key else { return }
                self.windows[name] = nil
                self.wantDockIcon(false, for: name)
            }
        }

        if !model.isSignedIn { showPanel() }
        if Permission.missingRequired { showPermissions() }
    }

    /// Clicking the Dock icon (shown while viewing a shared screen) brings
    /// hopp_core's windows back; without any, the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard model.inCall else {
            if !flag { showPanel() }
            return true
        }
        Task {
            if await !model.bringCoreWindowsToFront(), !flag { showPanel() }
        }
        return true
    }

    /// Hopp became the active app with none of its own windows to show, as
    /// by Cmd-Tab: while a teammate's screen is shown, that's the window.
    private func showSharedScreenIfNothingElse() {
        guard NSApp.isActive, dockWanted.contains("viewer") else { return }
        let ownWindowShown = panel?.isVisible == true
            || windows.values.contains(where: \.isVisible)
            || [incomingPanel, joinRequestsPanel, invitesPanel].contains { $0?.isKeyWindow == true }
        guard !ownWindowShown else { return }
        Task { await model.bringCoreWindowsToFront() }
    }

    /// Quitting hangs up: asks first during a call.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if case .idle = model.callState { return .terminateNow }
        if poweringOff { return .terminateNow }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Leave the call and quit Hopp?"
        alert.informativeText = "Your teammates stay in the call without you."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    @objc func checkForUpdates() {
        model.updater.checkForUpdates()
    }

    @objc func showLogs() {
        NSWorkspace.shared.activateFileViewerSelecting([CoreProcess.logFile])
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.hangUp()
        model.core.stop()
    }

    /// `hopp:///authenticate?token=…` from the browser, among others.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "hopp" {
            if url.path.hasPrefix("/authenticate") || url.host == "authenticate" {
                model.signIn(callbackURL: url)
                showPanel()
            }
        }
    }

    /// "1.4.0 (3)".
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    // MARK: Panel

    @objc private func statusItemClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
            menu.addItem(withTitle: "Permissions…", action: #selector(showPermissions), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Show Logs", action: #selector(showLogs), keyEquivalent: "").target = self
            if model.updater.canCheck {
                menu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "Hopp \(Self.version)", action: nil, keyEquivalent: "").isEnabled = false
            menu.addItem(withTitle: "Quit Hopp", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem?.menu = menu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
            return
        }
        if panel?.isVisible == true {
            panel?.orderOut(nil)
        } else {
            showPanel()
        }
    }

    func showPanel() {
        guard let panel, let button = statusItem?.button, let window = button.window else { return }
        model.wake()
        let buttonFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
        panel.show(below: buttonFrame)
    }

    @objc func openSettings() {
        showWindow("settings", title: "Hopp Settings", sidebar: true) {
            SettingsView().environment(model)
        }
    }

    /// The window that asks macOS for what Hopp needs.
    @objc func showPermissions() {
        showWindow("permissions", title: "Hopp Permissions") { [weak self] in
            PermissionsView { self?.windows["permissions"]?.close() }
        }
    }

    /// A window of Hopp's, sized to its content; the one that's open already
    /// comes to the front. The Dock icon shows while it's open. With a
    /// sidebar, the content goes up under a see-through title bar.
    private func showWindow<Content: View>(
        _ name: String, title: String, sidebar: Bool = false, content: () -> Content
    ) {
        wantDockIcon(true, for: name)
        NSApp.activate()
        if let window = windows[name] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingView(rootView: content())
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: sidebar ? [.titled, .closable, .fullSizeContentView] : [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.title = title
        if sidebar {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
        }
        window.isReleasedWhenClosed = false
        windows[name] = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    #if DEBUG
    /// Development builds only: draws each Settings pane into a PNG in
    /// `folder`, to look at a change without a screenshot.
    private func snapshotSettings(into folder: String) {
        Task {
            try? await Task.sleep(for: .seconds(3))
            openSettings()
            for pane in SettingsPane.allCases {
                UserDefaults.standard.set(pane.rawValue, forKey: "settingsPane")
                try? await Task.sleep(for: .milliseconds(800))
                guard let view = windows["settings"]?.contentView?.superview,
                      let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                else { continue }
                view.cacheDisplay(in: view.bounds, to: image)
                let file = URL(fileURLWithPath: folder).appendingPathComponent("\(pane.rawValue).png")
                try? image.representation(using: .png, properties: [:])?.write(to: file)
            }
            windows["settings"]?.close()

            // The menu bar panel, with missed calls to show.
            model.showSampleMissedCalls(true)
            showPanel()
            try? await Task.sleep(for: .seconds(1))
            if let view = panel?.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: image)
                let file = URL(fileURLWithPath: folder).appendingPathComponent("panel.png")
                try? image.representation(using: .png, properties: [:])?.write(to: file)
            }
            model.showSampleMissedCalls(false)
            // In a call: a teammate shares, then we do.
            for (weShare, name) in [(false, "panel-viewing"), (true, "panel-sharing")] {
                model.showSampleCall(weShare: weShare)
                try? await Task.sleep(for: .seconds(1))
                if let view = panel?.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: image)
                    let file = URL(fileURLWithPath: folder).appendingPathComponent("\(name).png")
                    try? image.representation(using: .png, properties: [:])?.write(to: file)
                }
            }
            model.showSampleCall(weShare: nil)
            panel?.orderOut(nil)
        }
    }
    #endif

    // MARK: The menu bar icon's dot

    private func showTrayDot(_ dot: TrayDot?) {
        guard let button = statusItem?.button else { return }
        let size: CGFloat = 7
        if trayDotView.superview == nil {
            trayDotView.wantsLayer = true
            trayDotView.layer?.cornerRadius = size / 2
            button.addSubview(trayDotView)
        }
        let bottom = button.isFlipped ? button.bounds.maxY - size - 2 : 2
        trayDotView.frame = NSRect(x: button.bounds.maxX - size - 2, y: bottom, width: size, height: size)
        trayDotView.layer?.backgroundColor = (dot == .missed ? NSColor.systemRed : NSColor.systemGreen).cgColor
        trayDotView.isHidden = dot == nil
    }

    // MARK: Incoming calls

    private func incomingCall(caller: Teammate?, callerID: String?) {
        guard let callerID else {
            incomingPanel?.orderOut(nil)
            incomingPanel = nil
            return
        }
        let panel = IncomingCallPanel(
            rootView: IncomingCallView(name: caller?.name ?? "A teammate", callerID: callerID).environment(model)
        )
        incomingPanel?.orderOut(nil)
        incomingPanel = panel
        panel.showInCorner()
    }

    /// A list in a corner panel, like a call's: people asking to join our
    /// call, or invites into theirs. Hidden while there's nothing to show.
    private func cornerPanel<Content: View>(
        _ panel: inout IncomingCallPanel?,
        showing: Bool,
        content: () -> Content
    ) {
        guard showing else {
            panel?.orderOut(nil)
            panel = nil
            return
        }
        if let panel {
            // Resized to the list, once SwiftUI has laid it out.
            DispatchQueue.main.async { panel.showInCorner() }
            return
        }
        let new = IncomingCallPanel(rootView: content().environment(model))
        panel = new
        new.showInCorner()
    }

    // MARK: Dock icon

    private func wantDockIcon(_ wanted: Bool, for reason: String) {
        if wanted { dockWanted.insert(reason) } else { dockWanted.remove(reason) }
        NSApp.setActivationPolicy(dockWanted.isEmpty ? .accessory : .regular)
    }
}
