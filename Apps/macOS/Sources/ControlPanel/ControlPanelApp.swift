import AppKit
import SwiftUI

// MARK: - Control panel app
//
// Launching Shepot.app without `--agent` opens this process: one SwiftUI
// settings window (SettingsView) over ControlPanelModel. The delegate owns
// only the lifecycle, the window, the main menu and the status polling.

@MainActor
final class ShepotControlPanelApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model: ControlPanelModel
    private var window: NSWindow?
    private var refreshTimer: Timer?

    init(downloads: LocalModelDownloads = LocalModelDownloads(), settings: Settings = .shared) {
        model = ControlPanelModel(settings: settings, downloads: downloads)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard claimPanel() else {
            _ = ShepotControlPanelRegistry.activateExistingPanelIfPresent()
            NSApp.terminate(nil)
            return
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = makeMainMenu()
        showWindow()
        startRefreshTimer()
        if model.settings.agentEnabled, ShepotAgentService.isInstalled,
           !ShepotAgentService.isAgentLoadedOrRunning() {
            model.beginServiceOperation(.starting)
        } else if model.settings.agentEnabled, agentRunsPreviousBuild() {
            // Sparkle relaunches this panel after replacing the bundle, but
            // launchd may already have restarted the agent from the old one.
            log("control panel restarting agent built as \(AgentRuntimeStateStore.read()?.bundleVersion ?? "?")")
            model.beginServiceOperation(.restarting)
        }
    }

    /// A build run from Xcode closes an open installed window and takes its
    /// place; otherwise Run would only bring the installed window forward.
    private func claimPanel() -> Bool {
        if ShepotControlPanelRegistry.claimCurrentPanel() { return true }
        guard Bundle.main.bundlePath != INSTALLED_APP_BUNDLE_PATH,
              ShepotControlPanelRegistry.terminateExistingPanelIfPresent() else { return false }
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.1)
            if ShepotControlPanelRegistry.claimCurrentPanel() { return true }
        }
        return false
    }

    private func agentRunsPreviousBuild() -> Bool {
        guard Bundle.main.bundlePath == INSTALLED_APP_BUNDLE_PATH,
              ShepotAgentService.isAgentRunning(),
              let running = AgentRuntimeStateStore.read()?.bundleVersion else { return false }
        return running != currentBundleVersionLabel()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    /// A running model download keeps the process alive after the window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !model.downloads.isRunning
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.resettingPermissions ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.flushAgentNotification()
        model.downloads.cancel()
        model.cancelShortcutRecording()
        refreshTimer?.invalidate()
        refreshTimer = nil
        ShepotControlPanelRegistry.clearCurrentPanel()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        model.cancelShortcutRecording()
        if !model.downloads.isRunning { NSApp.terminate(nil) }
    }

    private func showWindow() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: SettingsView(model: model))
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.title = "Shepot"
        window.contentMinSize = NSSize(width: 720, height: 480)
        window.setContentSize(NSSize(width: 780, height: 600))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("ShepotSettingsWindow")
        model.window = window
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.refresh() }
        }
        refreshTimer?.tolerance = 0.15
    }

    // MARK: Main menu

    private func makeMainMenu() -> NSMenu {
        let t = model.t
        let main = NSMenu()

        let app = NSMenu()
        app.addItem(withTitle: t("О программе Shepot", "About Shepot"),
                    action: #selector(showAbout(_:)), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: t("Настройки…", "Settings…"),
                    action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: t("Скрыть Shepot", "Hide Shepot"),
                    action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = app.addItem(withTitle: t("Скрыть остальные", "Hide Others"),
                                     action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: t("Показать все", "Show All"),
                    action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: t("Закрыть Shepot", "Quit Shepot"),
                    action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // Text fields (AI endpoint, key, corrections) need the standard editing shortcuts.
        let edit = NSMenu(title: t("Правка", "Edit"))
        edit.addItem(withTitle: t("Отменить", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: t("Повторить", "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: t("Вырезать", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: t("Скопировать", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: t("Вставить", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: t("Выбрать все", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenu = NSMenu(title: t("Окно", "Window"))
        windowMenu.addItem(withTitle: t("Свернуть", "Minimize"),
                           action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: t("Закрыть", "Close"),
                           action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        for submenu in [app, edit, windowMenu] {
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            main.addItem(item)
        }
        NSApp.windowsMenu = windowMenu
        return main
    }

    @objc private func showSettings(_ sender: Any?) {
        showWindow()
    }

    @objc private func showAbout(_ sender: Any?) {
        model.selectedPane = .about
        showWindow()
    }
}

// MARK: - Self-tests

#if DEBUG
extension ShepotControlPanelApp {
    private static func isolatedModel(_ name: String,
                                      downloads: LocalModelDownloads = LocalModelDownloads())
        -> (model: ControlPanelModel, suite: String) {
        let suite = "com.kuziukov.shepot.\(name).\(UUID().uuidString)"
        let model = ControlPanelModel(settings: Settings(defaults: UserDefaults(suiteName: suite)!),
                                      downloads: downloads)
        model.notifiesAgent = false
        return (model, suite)
    }

    private static func waitUntil(_ timeout: TimeInterval, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    /// Lays out every pane so a view-construction regression fails here.
    private static func renderAllPanes(_ model: ControlPanelModel) throws {
        let host = NSHostingView(rootView: SettingsView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 780, height: 600)
        for pane in SettingsPane.allCases {
            model.selectedPane = pane
            host.layoutSubtreeIfNeeded()
            guard host.fittingSize.width > 0 else { throw localSpeechError("\(pane) pane did not lay out") }
        }
    }

    static func testRecordingVisualStyle() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let (model, suite) = isolatedModel("visual-test")
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        guard model.settings.recordingHUDVisualStyle == .notch else { throw localSpeechError("Default appearance changed") }
        let geometry = NotchHUDGeometry.current ?? NotchHUDGeometry(
            frame: NSRect(x: 0, y: 0, width: 734, height: 113), cameraSize: NSSize(width: 166, height: 29))
        for style in [RecordingHUDVisualStyle.capsule, .notch] {
            model.visualStyle = style
            let reopened = Settings(defaults: UserDefaults(suiteName: suite)!)
            guard reopened.recordingHUDVisualStyle == style else {
                throw localSpeechError("Appearance must apply immediately and survive reopening")
            }
            try renderAllPanes(model)
            let view = RecordingHUDView(frame: NSRect(x: 0, y: 0, width: 734, height: 113))
            view.notchGeometry = reopened.recordingHUDVisualStyle.geometry(for: geometry)
            view.mode = .recording
            view.level = 0.5
            guard (view.notchGeometry != nil) == (style == .notch),
                  style.geometry(for: nil) == nil else { throw localSpeechError("Wrong renderer selected") }
            view.displayIfNeeded()
        }
        UserDefaults(suiteName: suite)!.set("unknown", forKey: "recording_hud_visual_style")
        guard model.settings.recordingHUDVisualStyle == .notch else { throw localSpeechError("Invalid style has no fallback") }
        print("VISUAL_STYLE immediate apply, reopen, all panes, capsule/notch renderer and no-notch fallback passed")
    }

    static func testNotchPalette() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let (model, suite) = isolatedModel("palette-test")
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        guard model.notchPalette == .standard else { throw localSpeechError("Default palette changed") }
        model.setPaletteColor(0, to: NSColor(srgbRed: 0.1, green: 0.9, blue: 0.2, alpha: 1))
        let selected = Settings(defaults: UserDefaults(suiteName: suite)!).notchGlowPalette
        guard selected != .standard, selected == model.notchPalette else {
            throw localSpeechError("Color change must persist immediately")
        }
        let host = NotchGlowHostView()
        let geometry = NotchHUDGeometry.current ?? NotchHUDGeometry(
            frame: NSRect(x: 0, y: 0, width: 734, height: 113), cameraSize: NSSize(width: 166, height: 29))
        host.frame = NSRect(origin: .zero, size: geometry.frame.size)
        host.preview(geometry: geometry, mode: .recording, level: 0.6)
        guard let standard = host.snapshot()?.representation(using: .png, properties: [:]) else {
            throw localSpeechError("Default palette did not render")
        }
        host.palette = selected
        guard let custom = host.snapshot()?.representation(using: .png, properties: [:]),
              custom != standard else { throw localSpeechError("Saved colors did not reach Metal") }
        for index in selected.colors.indices {
            var changed = selected
            changed.colors[index] = NotchGlowColor(red: 0.07 + Double(index) * 0.12, green: 0.85, blue: 0.13)
            host.palette = changed
            guard let rendered = host.snapshot()?.representation(using: .png, properties: [:]),
                  rendered != custom else {
                throw localSpeechError("Palette color \(index + 1) did not reach Metal")
            }
        }
        model.resetPalette()
        guard Settings(defaults: UserDefaults(suiteName: suite)!).notchGlowPalette == .standard else {
            throw localSpeechError("Reset did not persist")
        }
        UserDefaults(suiteName: suite)!.set(Data("{\"colors\":[]}".utf8), forKey: "notch_glow_palette_v1")
        guard model.settings.notchGlowPalette == .standard else { throw localSpeechError("Malformed palette must use defaults") }
        print("PALETTE default, immediate color change, reopen, all four Metal colors, reset and invalid data passed")
    }

    static func testPermissionRecoveryUI() throws {
        _ = NSApplication.shared
        let app = ShepotControlPanelApp(settings: Settings(defaults: UserDefaults(
            suiteName: "com.kuziukov.shepot.permissions-test.\(UUID().uuidString)")!))
        let model = app.model
        model.notifiesAgent = false
        guard model.canResetPermissions == !model.dictationInProgress,
              !model.exportingDiagnostics else {
            throw localSpeechError("Reset and anonymous export must be available when idle")
        }
        model.resettingPermissions = true
        model.serviceOperation = .restarting
        guard !model.canResetPermissions,
              app.applicationShouldTerminate(NSApp) == .terminateCancel else {
            throw localSpeechError("Reset must prevent concurrent recovery and premature exit")
        }
        model.resettingPermissions = false
        model.serviceOperation = nil
        guard app.applicationShouldTerminate(NSApp) == .terminateNow else {
            throw localSpeechError("Panel must allow exit after reset")
        }
        try renderAllPanes(model)
    }

    static func testLocalModelDownloadHitTarget() throws {
        _ = NSApplication.shared
        for profile in SpeechModelProfile.selectable where profile.isExperimental {
            try testDownloadStartsAndCancels(profile)
        }
        try testModelSelectionRequiresDownload()
        try testDownloadWindowLifecycle()
        try testDownloadFailureFeedback()
    }

    private static func slowDownloads() -> LocalModelDownloads {
        LocalModelDownloads { _, _, receive in
            receive(LocalSpeechMessage(phase: "storage"))
            try await Task.sleep(for: .seconds(30))
        }
    }

    private static func testDownloadStartsAndCancels(_ profile: SpeechModelProfile) throws {
        let (model, suite) = isolatedModel("download-test", downloads: slowDownloads())
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        guard model.canStartDownload(profile) else { throw localSpeechError("\(profile) cannot be downloaded") }
        model.download(profile)
        guard model.downloads.isRunning, model.downloads.profile == profile,
              model.downloadingModel == profile, !model.canStartDownload(profile),
              model.downloadButtonTitle(profile) == model.t("Подготовка…", "Preparing…") else {
            throw localSpeechError("Download click did not show progress for \(profile)")
        }
        waitUntil(1) { model.downloads.message?.phase == "storage" }
        guard model.downloadStatusText.contains(model.t("Проверяю папку", "Checking storage")) else {
            throw localSpeechError("Download must report its first stage")
        }
        model.cancelDownload()
        guard model.downloads.isCancelling else { throw localSpeechError("Cancel did not reach the download") }
        waitUntil(3) { !model.downloads.isRunning }
        guard !model.downloads.isRunning, model.downloads.message?.phase == "cancelled",
              model.canStartDownload(profile) else {
            throw localSpeechError("Cancellation did not restore the download control")
        }
    }

    private static func testModelSelectionRequiresDownload() throws {
        let (model, suite) = isolatedModel("model-selection-test")
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for profile in SpeechModelProfile.selectable where profile.isExperimental && !LocalSpeechPaths.isInstalled(profile) {
            guard !model.useModel(profile), model.activeModel == .productionDefault else {
                throw localSpeechError("A model that is not downloaded must not become active")
            }
        }
    }

    private static func testDownloadWindowLifecycle() throws {
        let app = ShepotControlPanelApp(downloads: slowDownloads(), settings: Settings(defaults: UserDefaults(
            suiteName: "com.kuziukov.shepot.window-test.\(UUID().uuidString)")!))
        app.model.notifiesAgent = false
        app.model.download(.whisperTurbo)
        defer { app.model.downloads.cancel() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        app.window = window
        app.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        guard app.model.downloads.isRunning,
              !app.applicationShouldTerminateAfterLastWindowClosed(NSApp) else {
            throw localSpeechError("Closing the window interrupted the download")
        }
        app.model.cancelDownload()
        waitUntil(3) { !app.model.downloads.isRunning }
        guard !app.model.downloads.isRunning,
              app.applicationShouldTerminateAfterLastWindowClosed(NSApp) else {
            throw localSpeechError("Cancelled download still keeps the panel alive")
        }
    }

    private static func testDownloadFailureFeedback() throws {
        for category in [DownloadFailure.diskSpace, .filesystem, .network, .timeout, .dependencies, .unknown] {
            let downloads = LocalModelDownloads { _, _, receive in
                receive(LocalSpeechMessage(phase: "storage"))
                try await Task.sleep(for: .milliseconds(20))
                throw localSpeechError("fixture technical details", category: category)
            }
            let (model, suite) = isolatedModel("download-failure-test", downloads: downloads)
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            model.download(.whisperTurbo)
            waitUntil(3) { !model.downloads.isRunning }
            guard !model.downloads.isRunning, model.downloads.failureCategory == category,
                  model.downloadingModel == .whisperTurbo,
                  model.downloadButtonTitle(.whisperTurbo) == model.t("Повторить", "Retry"),
                  model.canStartDownload(.whisperTurbo),
                  model.downloadStatusText.contains(model.downloadFailureText()),
                  !model.downloadStatusText.contains("fixture technical details") else {
                throw localSpeechError("Failure did not show actionable feedback and restore Retry")
            }
        }
    }
}
#endif
