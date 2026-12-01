import AppKit
import AVFoundation
import AudioToolbox
import Foundation
import CoreGraphics
import CryptoKit
import Darwin
import ApplicationServices
import FluidAudio
import IOKit
import QuartzCore
import Security
import ServiceManagement
import Sparkle
import UniformTypeIdentifiers

enum ControlPanelServiceOperation: String, Sendable {
    case starting
    case restarting
    case stopping
}

enum ControlPanelShortcutKind: Int {
    case dictation = 0
    case alternateCompletion = 1
    case history = 2
}

struct ControlPanelSettingsDraft: Equatable {
    var speechModelProfile: SpeechModelProfile
    var triggerMode: TriggerMode
    var dictationHotkey: HotkeyChoice
    var alternateCompletionHotkey: HotkeyChoice
    var historyHotkey: HotkeyChoice
    var primaryCompletionBehavior: DictationCompletionBehavior
    var alternateCompletionEnabled: Bool
    var enterDelayMilliseconds: Int
    var aiCleanupEnabled: Bool
    var aiCleanupBaseURL: String
    var aiCleanupModel: String
    var inputDevicePreference: String
    var audioFileTranscriptionOutputDirectory: String
    var removeFinalPeriod: Bool
    var visualStyle: RecordingHUDVisualStyle
    var notchPalette: NotchGlowPalette
    var recordingColor: RecordingHUDAccentColor
    var transcribingColor: RecordingHUDAccentColor
    var backgroundStyle: RecordingHUDBackgroundStyle
    var hudSize: RecordingHUDSize
    var showInMenuBar: Bool

    init(settings: Settings) {
        speechModelProfile = settings.speechModelProfile
        triggerMode = settings.triggerMode
        dictationHotkey = settings.configuredHotkey
        alternateCompletionHotkey = settings.configuredEnterHotkey
        historyHotkey = settings.configuredHistoryHotkey
        primaryCompletionBehavior = settings.primaryCompletionBehavior
        alternateCompletionEnabled = settings.alternateCompletionEnabled
        enterDelayMilliseconds = settings.enterDelayMilliseconds
        aiCleanupEnabled = settings.aiCleanupEnabled && AIKeyStore.read() != nil
        aiCleanupBaseURL = settings.aiCleanupBaseURL
        aiCleanupModel = settings.aiCleanupModel
        let savedInput = settings.inputDevice
        inputDevicePreference = audioInputDevice(matching: savedInput)?.uid ?? savedInput
        audioFileTranscriptionOutputDirectory = settings.audioFileTranscriptionOutputDirectory
        removeFinalPeriod = settings.removeFinalPeriod
        visualStyle = settings.recordingHUDVisualStyle
        notchPalette = settings.notchGlowPalette
        recordingColor = settings.recordingHUDRecordingColor
        transcribingColor = settings.recordingHUDTranscribingColor
        backgroundStyle = settings.recordingHUDBackgroundStyle
        hudSize = settings.recordingHUDSize
        showInMenuBar = settings.showInMenuBar
    }
}

func hotkeysConflict(_ lhs: HotkeyChoice, _ rhs: HotkeyChoice) -> Bool {
    lhs.keycode == rhs.keycode && lhs.requiredModifiers == rhs.requiredModifiers
}

func hotkeyIsModifierPrefix(_ prefix: HotkeyChoice,
                                    of shortcut: HotkeyChoice) -> Bool {
    guard prefix.isModifier,
          prefix.requiredModifiers.isEmpty,
          let prefixMask = prefix.modifierFlag else { return false }
    if shortcut.isModifier {
        return shortcut.requiredModifiers.contains(prefixMask)
    }
    return shortcut.requiredModifiers.contains(prefixMask)
}

func settingsWindowContentHeight(visibleScreenHeight: CGFloat?) -> CGFloat {
    guard let visibleScreenHeight else { return 760 }
    return max(520, min(760, visibleScreenHeight - 80))
}

@MainActor
final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class ShepotControlPanelApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private var settingsWindow: NSWindow?
    private var refreshTimer: Timer?
    private var serviceOperation: ControlPanelServiceOperation?
    private var lastRenderFingerprint = ""
    private let settings: Settings
    private weak var paletteActionsContainer: NSStackView?
    private var permissionClickCount: [Permission: Int] = [:]
    private var resettingPermissions = false
    private var settingsDraft: ControlPanelSettingsDraft?
    private var hotkeyRecorder: HotkeyRecorderController?
    private weak var aiKeyField: NSSecureTextField?
    private weak var aiBaseURLField: NSTextField?
    private weak var aiModelField: NSTextField?
    private weak var settingsScrollView: NSScrollView?
    private var pendingAIKey = ""
    private let localModelDownloads: LocalModelDownloads
    private weak var localModelStatusLabel: NSTextField?
    private weak var localModelProgress: NSProgressIndicator?
    private weak var localModelStatusContainer: NSStackView?
    private weak var localModelDownloadButton: NSButton?
    private weak var localModelRemoveButton: NSButton?
    private var exportingDownloadDiagnostics = false

    private var language: InterfaceLanguage { settings.interfaceLanguage }

    init(downloads: LocalModelDownloads = LocalModelDownloads(), settings: Settings = .shared) {
        self.settings = settings
        localModelDownloads = downloads
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ShepotControlPanelRegistry.claimCurrentPanel() else {
            _ = ShepotControlPanelRegistry.activateExistingPanelIfPresent()
            NSApp.terminate(nil)
            return
        }
        NSApp.setActivationPolicy(.regular)
        showWindow()
        startRefreshTimer()
        if (try? PackagedSpeechRuntime.manifest()) != nil, PackagedSpeechRuntime.python() == nil {
            preparePackagedRuntime()
        }
        if settings.agentEnabled && !ShepotAgentService.isAgentLoadedOrRunning() {
            beginServiceOperation(.starting)
        } else if settings.agentEnabled, agentRunsPreviousBuild() {
            // Sparkle relaunches this panel after replacing the bundle, but
            // launchd may already have restarted the agent from the old one.
            log("control panel restarting agent built as \(AgentRuntimeStateStore.read()?.bundleVersion ?? "?")")
            beginServiceOperation(.restarting)
        }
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

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !localModelDownloads.isRunning
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        resettingPermissions ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        localModelDownloads.cancel()
        hotkeyRecorder?.cancel()
        hotkeyRecorder = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        ShepotControlPanelRegistry.clearCurrentPanel()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow else { return }
        if closingWindow === settingsWindow {
            hotkeyRecorder?.cancel()
            hotkeyRecorder = nil
            settingsWindow = nil
            settingsDraft = nil
            aiKeyField = nil
            aiBaseURLField = nil
            aiModelField = nil
            settingsScrollView = nil
            pendingAIKey = ""
            return
        }
        if closingWindow === window {
            settingsWindow?.close()
            if !localModelDownloads.isRunning { NSApp.terminate(nil) }
        }
    }

    private func t(_ russian: String, _ english: String) -> String {
        localizedText(russian, english, language: language)
    }

    private func showWindow() {
        if let window {
            refresh(force: true)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 310),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered,
                              defer: false)
        window.title = "Shepot"
        window.contentMinSize = NSSize(width: 520, height: 310)
        window.contentMaxSize = NSSize(width: 520, height: 310)
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        refresh(force: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(timeInterval: 0.75,
                                            target: self,
                                            selector: #selector(refreshTimerFired(_:)),
                                            userInfo: nil,
                                            repeats: true)
        refreshTimer?.tolerance = 0.15
    }

    @objc private func refreshTimerFired(_ timer: Timer) {
        refresh()
    }

    private func refresh(force: Bool = false) {
        guard let window else { return }
        let fingerprint = renderFingerprint()
        guard force || fingerprint != lastRenderFingerprint else { return }
        lastRenderFingerprint = fingerprint
        resizeCompactPanel(window)
        window.title = t("Shepot — панель управления", "Shepot — Control Panel")
        window.contentView = makeContentView()
        if let settingsWindow, settingsWindow.isVisible {
            settingsWindow.title = t("Настройки Shepot", "Shepot Settings")
        }
    }

    private func resizeCompactPanel(_ window: NSWindow) {
        let missingCount = Permission.allCases.filter { !Permissions.isGranted($0) }.count
        let state = AgentRuntimeStateStore.read()
        let showsModelProgress = ShepotAgentService.isAgentRunning()
            && state?.status == "starting"
            && state?.modelDownloadPhase != nil
        let modelProgressHeight = showsModelProgress ? 26 : 0
        let resetNoticeHeight = missingCount > 0 && CommandLine.arguments.contains("--permissions-reset-result") ? 36 : 0
        let runtimeHeight = showsPackagedRuntimeProgress ? 140 : 0
        let permissionRowsHeight: Int = max(0, missingCount - 1) * 28
        let supplementaryHeight: Int = modelProgressHeight + resetNoticeHeight + runtimeHeight
        let height = CGFloat(452 + permissionRowsHeight + supplementaryHeight)
        let oldTop = window.frame.maxY
        let size = NSSize(width: 520, height: height)
        window.contentMinSize = size
        window.contentMaxSize = size
        window.setContentSize(size)
        var frame = window.frame
        frame.origin.y = oldTop - frame.height
        window.setFrame(frame, display: false)
    }

    private func renderFingerprint() -> String {
        let state = AgentRuntimeStateStore.read()
        let permissions = Permission.allCases.map { Permissions.isGranted($0) ? "1" : "0" }.joined()
        let inputDevices = settingsWindow?.isVisible == true
            ? availableAudioInputDevices()
                .map { "\($0.uid)=\($0.name)" }
                .joined(separator: "|")
            : ""
        let stateToken: String
        if serviceOperation != nil {
            stateToken = "operation"
        } else {
            let rawStatus = state?.status ?? "none"
            let isHealthyRuntimeState = ["ready", "recording", "transcribing"].contains(rawStatus)
            let phase = state?.modelDownloadPhase ?? ""
            let startupProgressClock = rawStatus == "starting"
                && (phase == "listing" || phase == "downloading" || phase == "preparing")
                ? String(Int(Date().timeIntervalSince1970 / 3))
                : ""
            let detailToken = isHealthyRuntimeState ? "" : (state?.detail ?? "")
            let progressToken = state?.downloadProgressFraction
                .map { String(format: "%.2f", $0) } ?? ""
            let downloadedToken = state?.modelDownloadedBytes.map { String($0) } ?? ""
            let totalToken = state?.modelDownloadTotalBytes.map { String($0) } ?? ""
            let speedToken = state?.modelDownloadBytesPerSecond
                .map { String(format: "%.0f", $0) } ?? ""
            let etaToken = state?.modelDownloadEstimatedSecondsRemaining
                .map { String(format: "%.0f", $0) } ?? ""
            stateToken = [isHealthyRuntimeState ? "ready" : rawStatus,
                          detailToken,
                          progressToken,
                          phase,
                          downloadedToken,
                          totalToken,
                          speedToken,
                          etaToken,
                          startupProgressClock,
                          String(state?.pid ?? 0),
                          state?.speechModelReady == true ? "1" : "0"].joined(separator: "|")
        }
        return [language.rawValue,
                state?.isRecording == true ? "recording" : "not-recording",
                state?.isTranscribing == true ? "transcribing" : "not-transcribing",
                localModelDownloads.isRunning ? "downloading-model" : "not-downloading-model",
                serviceOperation?.rawValue ?? "idle",
                ShepotAgentService.isAgentRunning() ? "running" : "stopped",
                stateToken,
                permissions,
                settings.configuredHotkey.name,
                settings.configuredEnterHotkey.name,
                settings.configuredHistoryHotkey.name,
                settings.inputDevice,
                inputDevices,
                settings.primaryCompletionBehavior.rawValue,
                settings.alternateCompletionEnabled ? "alternate-on" : "alternate-off",
                settings.removeFinalPeriod ? "remove-period-on" : "remove-period-off",
                settings.triggerMode.rawValue,
                settings.recordingHUDRecordingColor.rawValue,
                settings.recordingHUDTranscribingColor.rawValue,
                settings.recordingHUDBackgroundStyle.rawValue,
                settings.recordingHUDSize.rawValue,
                settings.recordingHUDVisualStyle.rawValue,
                permissionClickCount.description].joined(separator: "::")
    }

    private func makeContentView() -> NSView {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false

        root.addArrangedSubview(compactHeaderView())
        root.addArrangedSubview(compactServiceCard())
        root.addArrangedSubview(compactPermissionsCard())
        root.addArrangedSubview(compactUpdateCard())
        if showsPackagedRuntimeProgress { root.addArrangedSubview(packagedRuntimeProgressView()) }
        root.addArrangedSubview(downloadDiagnosticsRow())
        root.addArrangedSubview(compactPrivacyFooter())

        let background = NSVisualEffectView()
        background.material = .underWindowBackground
        background.blendingMode = .behindWindow
        background.state = .active
        background.addSubview(root)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            root.topAnchor.constraint(equalTo: background.topAnchor),
            root.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])

        let innerWidthInset = -(root.edgeInsets.left + root.edgeInsets.right)
        for view in root.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: root.widthAnchor,
                                        constant: innerWidthInset).isActive = true
        }
        return background
    }

    private var showsPackagedRuntimeProgress: Bool {
        localModelDownloads.preparingRuntimeOnly && localModelDownloads.message?.phase != "ready"
    }

    private func preparePackagedRuntime() {
        localModelDownloads.onChange = { [weak self] in self?.updateLocalModelDownloadStatus() }
        localModelDownloads.start(.whisperTurbo, runtimeOnly: true)
    }

    @objc private func retryPackagedRuntime(_ sender: NSButton) { preparePackagedRuntime() }

    private func packagedRuntimeProgressView() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        let label = panelLabel(localModelDownloadStatus(), size: 12,
            color: localModelDownloads.failure == nil ? .secondaryLabelColor : .systemRed)
        label.maximumNumberOfLines = 4
        label.lineBreakMode = .byWordWrapping
        label.preferredMaxLayoutWidth = 480
        label.widthAnchor.constraint(equalToConstant: 480).isActive = true
        stack.addArrangedSubview(label)
        if localModelDownloads.isRunning {
            let progress = NSProgressIndicator()
            progress.style = .bar
            let update = localModelDownloads.message
            progress.isIndeterminate = (update?.total ?? 0) == 0
            progress.maxValue = Double(max(1, update?.total ?? 1))
            progress.doubleValue = Double(update?.downloaded ?? 0)
            progress.widthAnchor.constraint(equalToConstant: 480).isActive = true
            if progress.isIndeterminate { progress.startAnimation(nil) }
            stack.addArrangedSubview(progress)
            stack.addArrangedSubview(panelButton(t("Отменить", "Cancel"), action: #selector(cancelLocalSpeechDownload(_:)),
                enabled: !localModelDownloads.isCancelling))
        } else {
            stack.addArrangedSubview(panelButton(t("Повторить подготовку", "Retry preparation"), action: #selector(retryPackagedRuntime(_:))))
        }
        return stack
    }

    private func makeSettingsContentView() -> NSView {
        let draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 11
        root.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 22, right: 24)
        root.translatesAutoresizingMaskIntoConstraints = false

        root.addArrangedSubview(settingsHeaderView())
        root.addArrangedSubview(separator())
        root.addArrangedSubview(localSpeechModelSection(draft))
        root.addArrangedSubview(separator())
        root.addArrangedSubview(menuBarVisibilityRow(draft))
        root.addArrangedSubview(separator())
        root.addArrangedSubview(hotkeyRow(
            title: t("Диктовка", "Dictation"),
            shortcut: draft.dictationHotkey,
            kind: .dictation,
            toolTip: draft.triggerMode == .hold
                ? t("Удерживайте для записи. Отпустите, чтобы распознать и вставить текст.",
                    "Hold to record. Release to transcribe and insert text.")
                : t("Начать запись. Повторное нажатие завершает её выбранным способом.",
                    "Start recording. Press again to finish using the selected action.")
        ))
        root.addArrangedSubview(holdToDictateRow(draft))
        root.addArrangedSubview(primaryCompletionBehaviorRow(draft))
        root.addArrangedSubview(alternateCompletionRow(draft))
        root.addArrangedSubview(enterDelayRow(draft))
        root.addArrangedSubview(separator())
        root.addArrangedSubview(aiCleanupSection(draft))
        root.addArrangedSubview(separator())
        root.addArrangedSubview(hotkeyRow(
            title: t("История", "History"),
            shortcut: draft.historyHotkey,
            kind: .history,
            toolTip: t("Открыть или закрыть последние транскрипции.",
                       "Open or close recent transcriptions.")
        ))
        root.addArrangedSubview(separator())
        root.addArrangedSubview(audioFileOutputDirectoryRow(draft))
        root.addArrangedSubview(separator())
        root.addArrangedSubview(microphoneSettingsRow(draft))
        root.addArrangedSubview(separator())
        root.addArrangedSubview(panelLabel(t("Обработка текста", "Text processing"),
                                           size: 12,
                                           weight: .semibold,
                                           color: .secondaryLabelColor))
        root.addArrangedSubview(removeFinalPeriodRow(draft))
        root.addArrangedSubview(separator())
        root.addArrangedSubview(popupRow(
            title: t("Визуал записи", "Recording appearance"),
            detail: t("Волны вокруг чёлки или классическая капсула рядом с полем ввода.",
                      "Waves around the notch or the classic capsule near the text field."),
            selectedValue: draft.visualStyle.rawValue,
            options: [(t("Волны у чёлки", "Notch waves"), RecordingHUDVisualStyle.notch.rawValue),
                      (t("Капсула", "Capsule"), RecordingHUDVisualStyle.capsule.rawValue)],
            action: #selector(selectRecordingHUDVisualStyle(_:)),
            toolTip: t("На экране без чёлки используется капсула.",
                       "Displays without a notch use the capsule.")
        ))
        root.addArrangedSubview(separator())
        if draft.visualStyle == .notch {
            root.addArrangedSubview(notchPaletteSection(draft))
        } else {
            root.addArrangedSubview(separator())
            root.addArrangedSubview(popupRow(
                title: t("Размер капсулы", "Capsule size"),
                detail: t("Размер плавающего индикатора записи.",
                          "Size of the floating recording indicator."),
                selectedValue: draft.hudSize.rawValue,
                options: RecordingHUDSize.allCases.map { (localizedHUDSizeName($0), $0.rawValue) },
                action: #selector(selectRecordingHUDSize(_:)),
                toolTip: t("Выбрать компактную, обычную или крупную капсулу.",
                           "Choose a compact, standard, or large capsule.")
            ))
            root.addArrangedSubview(popupRow(
                title: t("Цвет записи", "Recording color"),
                detail: t("Цвет аудиоволн, пока микрофон слушает.",
                          "Color used while the microphone is listening."),
                selectedValue: draft.recordingColor.rawValue,
                options: RecordingHUDAccentColor.allCases.map { (localizedColorName($0), $0.rawValue) },
                action: #selector(selectRecordingHUDRecordingColor(_:)),
                toolTip: t("Цвет индикатора во время записи.", "Indicator color while recording.")
            ))
            root.addArrangedSubview(popupRow(
                title: t("Цвет транскрибации", "Transcribing color"),
                detail: t("Цвет анимации во время распознавания речи.",
                          "Color used while speech is being converted to text."),
                selectedValue: draft.transcribingColor.rawValue,
                options: RecordingHUDAccentColor.allCases.map { (localizedColorName($0), $0.rawValue) },
                action: #selector(selectRecordingHUDTranscribingColor(_:)),
                toolTip: t("Цвет индикатора во время распознавания речи.",
                           "Indicator color while speech is being transcribed.")
            ))
            root.addArrangedSubview(popupRow(
                title: t("Фон капсулы", "HUD background"),
                detail: t("Системная тема или постоянный светлый/тёмный фон.",
                          "Follow the system appearance or use a fixed background."),
                selectedValue: draft.backgroundStyle.rawValue,
                options: RecordingHUDBackgroundStyle.allCases.map { (localizedBackgroundName($0), $0.rawValue) },
                action: #selector(selectRecordingHUDBackgroundStyle(_:)),
                toolTip: t("Выбрать фон плавающего индикатора диктовки.",
                           "Choose the floating dictation indicator background.")
            ))
        }
        root.addArrangedSubview(separator())
        root.addArrangedSubview(privacyInfoView())

        let background = NSVisualEffectView()
        background.material = .underWindowBackground
        background.blendingMode = .behindWindow
        background.state = .active

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        settingsScrollView = scroll

        let document = SettingsDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(root)
        scroll.documentView = document
        background.addSubview(scroll)

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        let divider = separator()
        divider.translatesAutoresizingMaskIntoConstraints = false
        let actions = NSStackView()
        actions.orientation = .vertical
        actions.alignment = .leading
        let actionRow = settingsActionsRow(draft: draft)
        actions.addArrangedSubview(actionRow)
        actionRow.widthAnchor.constraint(equalTo: actions.widthAnchor).isActive = true
        paletteActionsContainer = actions
        actions.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(divider)
        footer.addSubview(actions)
        background.addSubview(footer)

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: background.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            divider.topAnchor.constraint(equalTo: footer.topAnchor),
            actions.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 14),
            actions.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 24),
            actions.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -24),
            actions.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -14),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            root.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            root.topAnchor.constraint(equalTo: document.topAnchor),
            root.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])

        let innerWidthInset = -(root.edgeInsets.left + root.edgeInsets.right)
        for view in root.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: root.widthAnchor,
                                        constant: innerWidthInset).isActive = true
        }
        return background
    }

    private func compactHeaderView() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.addArrangedSubview(panelLabel("Shepot", size: 20, weight: .semibold))
        text.addArrangedSubview(panelLabel(
            t("Локальная диктовка · работает в фоне", "Local dictation · runs in the background"),
            size: 11.5,
            color: .secondaryLabelColor
        ))

        let version = panelLabel("v\(currentBundleVersion())", size: 11, color: .tertiaryLabelColor)
        version.setContentHuggingPriority(.required, for: .horizontal)
        version.toolTip = t("Установленная версия Shepot", "Installed Shepot version")

        let languageControl = NSSegmentedControl(labels: ["RU", "EN"],
                                                 trackingMode: .selectOne,
                                                 target: self,
                                                 action: #selector(selectInterfaceLanguage(_:)))
        languageControl.selectedSegment = language == .russian ? 0 : 1
        languageControl.controlSize = .small
        languageControl.toolTip = t("Язык панели и настроек", "Panel and settings language")
        languageControl.setContentHuggingPriority(.required, for: .horizontal)

        let settingsButton = compactIconButton(
            symbol: "gearshape.fill",
            accessibilityTitle: t("Открыть настройки", "Open Settings"),
            toolTip: t("Открыть настройки диктовки и внешний вид индикатора",
                       "Open dictation and indicator appearance settings"),
            action: #selector(openSettingsClicked(_:))
        )

        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(version)
        row.addArrangedSubview(languageControl)
        row.addArrangedSubview(settingsButton)
        return row
    }

    private func downloadDiagnosticsRow() -> NSView {
        let row = NSStackView()
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = 5
        row.addArrangedSubview(panelButton(
            exportingDownloadDiagnostics ? t("Создаю файл…", "Creating file…")
                : t("Скачать обезличенные логи", "Export anonymous logs"),
            action: #selector(exportDownloadDiagnosticsClicked(_:)),
            enabled: !exportingDownloadDiagnostics,
            toolTip: t("Создать файл диагностики загрузки моделей и показать в Finder. Ничего не отправляется автоматически.",
                       "Create a model download diagnostics file and reveal it in Finder. Nothing is uploaded automatically.")))
        let note = panelLabel(t(
            "Только версии, модель, этапы, время, объём загрузки и коды ошибок. Без аудио, диктовок, буфера обмена, имён, путей, адресов и ключей. Файл остаётся на Mac — отправляете его только вы.",
            "Only versions, model, stages, duration, download size and error codes. No audio, transcripts, clipboard, names, paths, addresses or keys. The file stays on your Mac; only you choose to share it."),
            size: 11, color: .secondaryLabelColor)
        note.maximumNumberOfLines = 5
        note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = 480
        row.addArrangedSubview(note)
        return row
    }

    @objc private func exportDownloadDiagnosticsClicked(_ sender: NSButton) {
        guard !exportingDownloadDiagnostics else { return }
        exportingDownloadDiagnostics = true
        sender.isEnabled = false
        sender.title = t("Создаю файл…", "Creating file…")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        DownloadDiagnostics.shared.record(.export)
        Task { @MainActor [weak self] in
            do {
                let url = try await Task.detached(priority: .utility) {
                    let directory = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                                 appropriateFor: nil, create: true)
                        .appendingPathComponent("Shepot/Diagnostics", isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                           attributes: [.posixPermissions: 0o700])
                    return try DownloadDiagnostics.shared.export(to: directory, version: version, build: build)
                }.value
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                self?.showError(title: self?.t("Не удалось создать файл", "Could Not Export Logs") ?? "Export failed",
                                detail: error.localizedDescription)
            }
            self?.exportingDownloadDiagnostics = false
            self?.refresh(force: true)
            if let stack = self?.localModelStatusContainer { self?.rebuildLocalModelStatus(stack) }
        }
    }

    private func settingsHeaderView() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.addArrangedSubview(panelLabel(t("Настройки", "Settings"), size: 20, weight: .semibold))
        text.addArrangedSubview(panelLabel(
            t("Изменения применяются после сохранения.",
              "Changes apply after saving."),
            size: 11.5,
            color: .secondaryLabelColor
        ))
        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(panelLabel("v\(currentBundleVersion())", size: 11, color: .tertiaryLabelColor))
        return row
    }

    private func compactServiceCard() -> NSView {
        let running = ShepotAgentService.isAgentRunning()
        let state = AgentRuntimeStateStore.read()
        let presentation = servicePresentation(running: running, state: state)
        let card = compactCard()
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false

        let icon = panelSymbol(running ? "waveform.circle.fill" : "waveform.circle",
                               color: presentation.color,
                               description: t("Состояние службы", "Service status"),
                               pointSize: 25)
        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.addArrangedSubview(panelLabel(presentation.status, size: 14, weight: .semibold))
        let primaryShortcut = "\(t("Диктовка", "Dictation")): \(localizedHotkeyName(settings.configuredHotkey, language: language))"
        let historyShortcut = "\(t("История", "History")): \(localizedHotkeyName(settings.configuredHistoryHotkey, language: language))"
        let primaryBehavior = localizedCompletionBehavior(settings.primaryCompletionBehavior)
        let primaryAction = "\(t("Повторное нажатие", "Press again")): \(primaryBehavior)"
        let alternateAction = localizedCompletionBehavior(settings.primaryCompletionBehavior.opposite)
        let alternateShortcut = settings.alternateCompletionEnabled
            ? "\(t("Альтернативно", "Alternative")): \(localizedHotkeyName(settings.configuredEnterHotkey, language: language)) — \(alternateAction)"
            : t("Альтернативное завершение выключено", "Alternative finish is disabled")
        let showsModelProgress = running
            && state?.status == "starting"
            && state?.modelDownloadPhase != nil
        let detailText = showsModelProgress
            ? presentation.detail
            : "\(presentation.detail)\n\(primaryShortcut) · \(historyShortcut)"
        let detail = panelLabel(
            detailText,
            size: 11.5,
            color: .secondaryLabelColor
        )
        detail.maximumNumberOfLines = showsModelProgress ? 3 : 2
        detail.lineBreakMode = showsModelProgress ? .byWordWrapping : .byTruncatingTail
        detail.toolTip = "\(presentation.detail)\n\(primaryShortcut)\n\(primaryAction)\n\(alternateShortcut)\n\(historyShortcut)"
        text.addArrangedSubview(detail)

        // Progress bar for download
        if running, state?.status == "starting", let fraction = state?.downloadProgressFraction {
            let progressBar = NSProgressIndicator()
            progressBar.style = .bar
            progressBar.controlSize = .small
            progressBar.isIndeterminate = false
            progressBar.minValue = 0
            progressBar.maxValue = 1
            progressBar.doubleValue = fraction
            progressBar.translatesAutoresizingMaskIntoConstraints = false
            progressBar.heightAnchor.constraint(equalToConstant: 6).isActive = true
            text.addArrangedSubview(progressBar)
            progressBar.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        } else if running, state?.status == "starting" {
            let progressBar = NSProgressIndicator()
            progressBar.style = .bar
            progressBar.controlSize = .small
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
            progressBar.translatesAutoresizingMaskIntoConstraints = false
            progressBar.heightAnchor.constraint(equalToConstant: 6).isActive = true
            text.addArrangedSubview(progressBar)
            progressBar.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        }

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 5
        let enabled = serviceOperation == nil
        let restartEnabled = enabled && state?.status != "starting"
        if running {
            actions.addArrangedSubview(compactIconButton(
                symbol: "arrow.clockwise",
                accessibilityTitle: t("Перезапустить службу", "Restart Service"),
                toolTip: restartEnabled
                    ? t("Перезапустить фоновую службу, не закрывая панель",
                        "Restart the background service without closing the panel")
                    : t("Дождитесь завершения подготовки модели.",
                        "Wait for model preparation to finish."),
                action: #selector(restartAgentClicked(_:)),
                enabled: restartEnabled
            ))
            actions.addArrangedSubview(compactIconButton(
                symbol: "stop.fill",
                accessibilityTitle: t("Остановить службу", "Stop Service"),
                toolTip: t("Остановить диктовку до следующего ручного запуска",
                           "Stop dictation until it is started manually"),
                action: #selector(stopAgentClicked(_:)),
                enabled: enabled
            ))
        } else {
            actions.addArrangedSubview(compactIconButton(
                symbol: "play.fill",
                accessibilityTitle: t("Запустить службу", "Start Service"),
                toolTip: t("Запустить фоновую службу диктовки",
                           "Start the background dictation service"),
                action: #selector(startAgentClicked(_:)),
                enabled: enabled
            ))
        }

        row.addArrangedSubview(icon)
        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(actions)
        pin(row, inside: card, horizontal: 14, vertical: 11)
        card.toolTip = presentation.detail
        return card
    }

    private func compactPermissionsCard() -> NSView {
        let missing = Permission.allCases.filter { !Permissions.isGranted($0) }
        let card = compactCard()
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 7
        content.translatesAutoresizingMaskIntoConstraints = false

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        let color: NSColor = missing.isEmpty ? .systemGreen : .systemOrange
        header.addArrangedSubview(panelSymbol(missing.isEmpty ? "checkmark.shield.fill" : "exclamationmark.shield.fill",
                                              color: color,
                                              description: t("Разрешения macOS", "macOS permissions"),
                                              pointSize: 15))
        header.addArrangedSubview(panelLabel(t("Разрешения macOS", "macOS permissions"),
                                             size: 12.5,
                                             weight: .semibold))
        header.addArrangedSubview(NSView())
        header.addArrangedSubview(panelLabel(
            missing.isEmpty ? t("Все выданы", "All granted")
                            : t("Нужно: \(missing.count)", "Missing: \(missing.count)"),
            size: 11.5,
            weight: .medium,
            color: color
        ))
        content.addArrangedSubview(header)

        let runtime = AgentRuntimeStateStore.read()
        let reset = panelButton(
            resettingPermissions ? t("Сбрасываю…", "Resetting…") : t("Сбросить разрешения…", "Reset permissions…"),
            action: #selector(resetPermissionsClicked(_:)),
            enabled: serviceOperation == nil && !resettingPermissions && !localModelDownloads.isRunning
                && runtime?.isRecording != true && runtime?.isTranscribing != true,
            toolTip: t("Если выдали доступ, но приложение его не видит: сбросьте разрешения и выдайте заново. Панель и служба перезапустятся.",
                       "If access is granted but not detected, reset permissions and grant them again. The panel and service will restart.")
        )
        reset.controlSize = .small
        content.addArrangedSubview(reset)
        if !missing.isEmpty, let index = CommandLine.arguments.firstIndex(of: "--permissions-reset-result"),
           CommandLine.arguments.indices.contains(index + 1) {
            let result = CommandLine.arguments[index + 1]
            let notice = panelLabel(
                result == "ok"
                    ? t("Разрешения сброшены. Выдайте доступ заново.", "Permissions reset. Grant access again.")
                    : t("Сброс выполнен не полностью: \(result).", "Reset incomplete: \(result)."),
                size: 11, color: .secondaryLabelColor
            )
            notice.maximumNumberOfLines = 2
            content.addArrangedSubview(notice)
        }

        if missing.isEmpty {
            let ready = panelLabel(
                t("Микрофон, вставка текста и глобальный хоткей доступны.",
                  "Microphone, text insertion, and the global shortcut are available."),
                size: 11,
                color: .secondaryLabelColor
            )
            ready.toolTip = t("Shepot получил все три необходимых разрешения macOS.",
                              "Shepot has all three required macOS permissions.")
            content.addArrangedSubview(ready)
        } else {
            for permission in missing {
                content.addArrangedSubview(compactPermissionRow(permission))
            }
        }
        pin(content, inside: card, horizontal: 13, vertical: 10)
        return card
    }

    private func compactPermissionRow(_ permission: Permission) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        let title = panelLabel(permissionTitle(permission), size: 11.5, weight: .medium)
        title.toolTip = permissionDetail(permission)
        let buttonTitle = (permissionClickCount[permission] ?? 0) >= 1
            ? t("Открыть настройки", "Open Settings") : t("Разрешить", "Grant")
        let button = panelButton(buttonTitle,
                                 action: #selector(grantPermissionClicked(_:)),
                                 enabled: serviceOperation == nil,
                                 toolTip: t("Открыть системное разрешение: \(permissionTitle(permission))",
                                            "Open the system permission: \(permissionTitle(permission))"))
        button.controlSize = .small
        button.tag = Permission.allCases.firstIndex(of: permission) ?? -1
        row.addArrangedSubview(title)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(button)
        return row
    }

    private func compactUpdateCard() -> NSView {
        let card = compactCard()
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 11
        row.translatesAutoresizingMaskIntoConstraints = false

        let presentation = compactUpdatePresentation()
        row.addArrangedSubview(panelSymbol(presentation.symbol,
                                           color: presentation.color,
                                           description: t("Обновления", "Updates"),
                                           pointSize: 17))
        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.addArrangedSubview(panelLabel(presentation.title, size: 12.5, weight: .semibold))
        let detail = panelLabel(presentation.detail, size: 11, color: .secondaryLabelColor)
        detail.maximumNumberOfLines = 1
        detail.lineBreakMode = .byTruncatingTail
        detail.toolTip = presentation.detail
        text.addArrangedSubview(detail)
        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        if let buttonTitle = presentation.buttonTitle,
           let action = presentation.action {
            let button = panelButton(buttonTitle,
                                     action: action,
                                     enabled: presentation.buttonEnabled,
                                     toolTip: presentation.buttonToolTip)
            button.controlSize = .small
            row.addArrangedSubview(button)
        }
        pin(row, inside: card, horizontal: 13, vertical: 9)
        return card
    }

    private func compactUpdatePresentation() -> (symbol: String,
                                                   color: NSColor,
                                                   title: String,
                                                   detail: String,
                                                   buttonTitle: String?,
                                                   action: Selector?,
                                                   buttonEnabled: Bool,
                                                   buttonToolTip: String?) {
        // Sparkle runs in the agent and shows its own update window; the
        // panel only asks it to check.
        let agentRunning = ShepotAgentService.isAgentRunning()
        return ("info.circle", .secondaryLabelColor,
                t("Версия v\(currentBundleVersion())", "Version v\(currentBundleVersion())"),
                agentRunning
                    ? t("Обновления проверяются только по кнопке",
                        "Updates are checked only on request")
                    : t("Проверка обновлений доступна, когда служба запущена",
                        "Update checks need the running service"),
                t("Проверить", "Check"), #selector(updateButtonClicked(_:)), agentRunning,
                t("Проверить наличие новой версии", "Check for a newer version"))
    }

    private func compactPrivacyFooter() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        row.addArrangedSubview(panelSymbol("xmark.circle",
                                           color: .tertiaryLabelColor,
                                           description: nil,
                                           pointSize: 10))
        let label = panelLabel(
            t("Панель можно закрыть — диктовка продолжит работать в фоне.",
              "You can close this panel — dictation keeps running in the background."),
            size: 10.5,
            color: .tertiaryLabelColor
        )
        label.toolTip = t("Это только панель управления. Аудио и распознавание остаются на Mac.",
                          "This is only the control panel. Audio and transcription stay on this Mac.")
        row.addArrangedSubview(label)
        row.addArrangedSubview(NSView())
        return row
    }

    private func operationTitle(_ operation: ControlPanelServiceOperation) -> String {
        switch operation {
        case .starting: return t("Запускаю службу диктовки", "Starting dictation service")
        case .restarting: return t("Перезапускаю фоновую службу", "Restarting background service")
        case .stopping: return t("Останавливаю фоновую службу", "Stopping background service")
        }
    }

    private func operationDetail(_ operation: ControlPanelServiceOperation) -> String {
        switch operation {
        case .starting:
            return t("Подключаю глобальный хоткей и локальную модель.\nОбычно 1–3 секунды; при первой загрузке дольше.",
                     "Enabling the global shortcut and local model.\nUsually 1–3 seconds; the first download takes longer.")
        case .restarting:
            return t("Диктовка временно недоступна. Панель не зависла — новый воркер уже запускается.",
                     "Dictation is temporarily unavailable. The panel is responsive while the new worker starts.")
        case .stopping:
            return t("Хоткей перестанет работать, но настройки и история сохранятся.",
                     "The shortcut will stop; settings and history remain saved.")
        }
    }

    private func servicePresentation(running: Bool,
                                     state: AgentRuntimeState?) -> (status: String, detail: String, color: NSColor) {
        if let operation = serviceOperation {
            if operation != .stopping,
               running,
               let state,
               state.status == "starting",
               state.modelDownloadPhase != nil {
                return (localizedStartupStatus(state),
                        localizedServiceDetail(state),
                        colorForStatus(state.status))
            }
            return (operationTitle(operation), operationDetail(operation), .systemBlue)
        }
        if running, let state {
            if ["ready", "recording", "transcribing"].contains(state.status) {
                return (t("Работает", "Running"),
                        t("Фоновая служба включена.", "The background service is running."),
                        .systemGreen)
            }
            if state.status == "starting" {
                return (localizedStartupStatus(state),
                        localizedServiceDetail(state),
                        colorForStatus(state.status))
            }
            return (displayStatus(state.status), localizedServiceDetail(state), colorForStatus(state.status))
        }
        if running {
            return (t("Запускается", "Starting"),
                    t("Фоновый процесс запущен и готовит модель.", "The background process is preparing the model."),
                    .systemOrange)
        }
        return (settings.agentEnabled ? t("Остановлена", "Stopped") : t("Выключена", "Off"),
                t("Хоткей не работает, пока служба не запущена.",
                  "The shortcut is unavailable until the service starts."),
                settings.agentEnabled ? .systemRed : .secondaryLabelColor)
    }

    private func statusRow(title: String,
                           detail: String,
                           status: String,
                           statusColor: NSColor,
                           buttonTitle: String? = nil,
                           action: Selector? = nil,
                           tag: Int = 0,
                           buttonEnabled: Bool = true,
                           toolTip: String? = nil) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.addArrangedSubview(panelLabel(title, size: 13, weight: .semibold))
        let detailLabel = panelLabel(detail, size: 12, color: .secondaryLabelColor)
        detailLabel.preferredMaxLayoutWidth = 440
        text.addArrangedSubview(detailLabel)

        let statusLabel = panelLabel(status, size: 12, weight: .medium, color: statusColor)
        statusLabel.alignment = .right
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(statusLabel)
        if let buttonTitle, let action {
            let button = panelButton(buttonTitle,
                                     action: action,
                                     enabled: buttonEnabled,
                                     toolTip: toolTip)
            button.tag = tag
            row.addArrangedSubview(button)
        }
        return row
    }

    private func hotkeyRow(title: String,
                           shortcut: HotkeyChoice,
                           kind: ControlPanelShortcutKind,
                           toolTip: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14

        row.addArrangedSubview(panelLabel(title, size: 13, weight: .semibold))
        row.addArrangedSubview(NSView())
        let button = panelButton(localizedHotkeyName(shortcut, language: language),
                                 action: #selector(recordDictationShortcutClicked(_:)),
                                 enabled: serviceOperation == nil,
                                 toolTip: toolTip)
        button.tag = kind.rawValue
        button.controlSize = .regular
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.widthAnchor.constraint(equalToConstant: 200).isActive = true
        row.addArrangedSubview(button)
        return row
    }

    private func holdToDictateRow(_ draft: ControlPanelSettingsDraft) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14
        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.addArrangedSubview(panelLabel(t("Диктовка при удержании", "Hold to dictate"),
                                           size: 13, weight: .semibold))
        let detail = panelLabel(
            t("Удерживайте хоткей, пока говорите. Отпустите — текст вставится.",
              "Hold the shortcut while speaking. Release to insert the text."),
            size: 12, color: .secondaryLabelColor)
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byWordWrapping
        text.addArrangedSubview(detail)
        let toggle = NSSwitch()
        toggle.target = self
        toggle.action = #selector(toggleHoldToDictate(_:))
        toggle.state = draft.triggerMode == .hold ? .on : .off
        toggle.isEnabled = serviceOperation == nil
        toggle.setAccessibilityLabel(t("Диктовка при удержании", "Hold to dictate"))
        toggle.toolTip = t("Выключено: нажмите для начала записи и ещё раз для завершения.",
                           "When off, press to start recording and press again to finish.")
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(toggle)
        return row
    }

    private func primaryCompletionBehaviorRow(_ draft: ControlPanelSettingsDraft) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.addArrangedSubview(panelLabel(draft.triggerMode == .hold
                                            ? t("При отпускании", "On release")
                                            : t("Повторное нажатие", "Press again"),
                                           size: 13,
                                           weight: .semibold))
        text.addArrangedSubview(panelLabel(
            t("Что сделать после вставки распознанного текста.",
              "What to do after inserting the transcribed text."),
            size: 12,
            color: .secondaryLabelColor
        ))

        let control = NSSegmentedControl(
            labels: [t("Вставить", "Insert"), t("Вставить + Enter", "Insert + Enter")],
            trackingMode: .selectOne,
            target: self,
            action: #selector(selectPrimaryCompletionBehavior(_:))
        )
        control.selectedSegment = draft.primaryCompletionBehavior == .insert ? 0 : 1
        control.isEnabled = serviceOperation == nil
        control.toolTip = draft.triggerMode == .hold
            ? t("Выберите действие при отпускании основного хоткея.",
                "Choose what the main shortcut does when released.")
            : t("Выберите действие при повторном нажатии основного хоткея.",
                "Choose what the main shortcut does when pressed again.")
        control.setContentHuggingPriority(.required, for: .horizontal)

        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(control)
        return row
    }

    private func alternateCompletionRow(_ draft: ControlPanelSettingsDraft) -> NSView {
        let behavior = draft.primaryCompletionBehavior.opposite
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.addArrangedSubview(panelLabel(
            behavior == .insert
                ? t("Завершить без Enter", "Finish without Enter")
                : t("Завершить + Enter", "Finish + Enter"),
            size: 13,
            weight: .semibold
        ))
        text.addArrangedSubview(panelLabel(
            t("Дополнительный хоткей работает только во время записи.",
              "The alternative shortcut only works while recording."),
            size: 12,
            color: .secondaryLabelColor
        ))

        let toggle = NSSwitch()
        toggle.target = self
        toggle.action = #selector(toggleAlternateCompletion(_:))
        toggle.state = draft.alternateCompletionEnabled ? .on : .off
        toggle.isEnabled = serviceOperation == nil
        toggle.toolTip = t("Включить дополнительный способ завершения записи.",
                           "Enable the alternative way to finish recording.")
        toggle.setContentHuggingPriority(.required, for: .horizontal)

        let button = panelButton(
            localizedHotkeyName(draft.alternateCompletionHotkey, language: language),
            action: #selector(recordDictationShortcutClicked(_:)),
            enabled: draft.alternateCompletionEnabled && serviceOperation == nil,
            toolTip: t("Изменить дополнительный хоткей завершения.",
                       "Change the alternative finish shortcut.")
        )
        button.tag = ControlPanelShortcutKind.alternateCompletion.rawValue
        button.controlSize = .regular
        button.widthAnchor.constraint(equalToConstant: 200).isActive = true

        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(toggle)
        row.addArrangedSubview(button)
        return row
    }

    private static let enterDelayOptions: [(title: String, value: String)] = [
        ("0 ms", "0"),
        ("50 ms", "50"),
        ("80 ms", "80"),
        ("120 ms", "120"),
        ("200 ms", "200"),
        ("300 ms", "300"),
    ]

    private func enterDelayRow(_ draft: ControlPanelSettingsDraft) -> NSView {
        popupRow(
            title: t("Задержка Enter", "Enter delay"),
            detail: t("Пауза между вставкой текста и нажатием Enter.",
                      "Pause between inserting text and pressing Enter."),
            selectedValue: String(draft.enterDelayMilliseconds),
            options: Self.enterDelayOptions,
            action: #selector(selectEnterDelay(_:)),
            toolTip: t("Некоторым приложениям (Electron, VM) нужна пауза после вставки. Уменьшите для быстрых приложений.",
                       "Some apps (Electron, VMs) need a pause after paste. Lower for fast native apps.")
        )
    }

    private func aiCleanupSection(_ draft: ControlPanelSettingsDraft) -> NSView {
        let section = NSStackView()
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 8

        section.addArrangedSubview(panelLabel(t("AI-чистка текста", "AI Cleanup"),
                                              size: 13,
                                              weight: .semibold))
        let detail = panelLabel(
            t("Необязательно: после распознавания текст отправляется на OpenAI-совместимый сервер для исправления грамматики и пунктуации. По умолчанию выключено.",
              "Optional: after transcription the text is sent to an OpenAI-compatible endpoint to fix grammar and punctuation. Off by default."),
            size: 12,
            color: .secondaryLabelColor
        )
        detail.preferredMaxLayoutWidth = 620
        section.addArrangedSubview(detail)

        let hasKey = AIKeyStore.read() != nil
        let enableRow = NSStackView()
        enableRow.orientation = .horizontal
        enableRow.alignment = .centerY
        enableRow.spacing = 10
        let toggle = NSSwitch()
        toggle.target = self
        toggle.action = #selector(toggleAICleanupDraft(_:))
        toggle.state = draft.aiCleanupEnabled ? .on : .off
        toggle.isEnabled = hasKey
        toggle.toolTip = hasKey
            ? t("Включить AI-чистку после распознавания.",
                "Enable AI cleanup after transcription.")
            : t("Сначала сохраните API-ключ.", "Save an API key first.")
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        enableRow.addArrangedSubview(toggle)
        enableRow.addArrangedSubview(panelLabel(
            t("Включить AI-чистку", "Enable AI cleanup"),
            size: 12
        ))
        section.addArrangedSubview(enableRow)

        let urlField = NSTextField(string: draft.aiCleanupBaseURL)
        urlField.placeholderString = AICleanupSettings.defaultBaseURL
        urlField.font = .systemFont(ofSize: 12)
        urlField.target = self
        urlField.action = #selector(aiCleanupBaseURLChanged(_:))
        urlField.toolTip = t("Базовый URL OpenAI-совместимого API (без /chat/completions).",
                             "Base URL of the OpenAI-compatible API (without /chat/completions).")
        urlField.widthAnchor.constraint(equalToConstant: 420).isActive = true
        aiBaseURLField = urlField
        section.addArrangedSubview(urlField)

        let modelField = NSTextField(string: draft.aiCleanupModel)
        modelField.placeholderString = AICleanupSettings.defaultModel
        modelField.font = .systemFont(ofSize: 12)
        modelField.target = self
        modelField.action = #selector(aiCleanupModelChanged(_:))
        modelField.toolTip = t("Имя модели на выбранном сервере.",
                               "Model name on the configured endpoint.")
        modelField.widthAnchor.constraint(equalToConstant: 420).isActive = true
        aiModelField = modelField
        section.addArrangedSubview(modelField)

        let keyRow = NSStackView()
        keyRow.orientation = .horizontal
        keyRow.alignment = .centerY
        keyRow.spacing = 8
        let keyField = NSSecureTextField()
        keyField.stringValue = pendingAIKey
        keyField.placeholderString = hasKey
            ? t("•••• сохранён", "•••• saved")
            : t("API-ключ", "API key")
        keyField.font = .systemFont(ofSize: 12)
        keyField.toolTip = t("Ключ хранится только в Связке ключей macOS.",
                             "The key is stored only in the macOS Keychain.")
        keyField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        aiKeyField = keyField
        keyRow.addArrangedSubview(keyField)
        keyRow.addArrangedSubview(panelButton(
            t("Сохранить ключ", "Save Key"),
            action: #selector(saveAIKeyClicked(_:)),
            toolTip: t("Записать ключ в Связку ключей macOS.",
                       "Write the key to the macOS Keychain.")
        ))
        keyRow.addArrangedSubview(panelButton(
            t("Удалить ключ", "Remove Key"),
            action: #selector(removeAIKeyClicked(_:)),
            enabled: hasKey,
            toolTip: t("Удалить сохранённый ключ из Связки ключей.",
                       "Delete the saved key from the Keychain.")
        ))
        keyRow.addArrangedSubview(panelButton(
            t("Проверить подключение", "Test Connection"),
            action: #selector(testAICleanupConnectionClicked(_:)),
            enabled: hasKey,
            toolTip: t("Отправить тестовый запрос к {базовый URL}/models.",
                       "Send a test request to {base URL}/models.")
        ))
        section.addArrangedSubview(keyRow)

        let privacyNote = panelLabel(
            t("Внимание: продиктованный текст отправляется выбранному провайдеру. Бесплатные тарифы (например, OpenCode Zen) могут сохранять отправленный текст для улучшения модели — перед диктовкой личных текстов проверьте политику данных провайдера.",
              "Note: dictated text is sent to the configured provider. Free tiers (e.g. OpenCode Zen) may retain submitted text for model improvement — check your provider's data policy before dictating personal content."),
            size: 11.5,
            color: .secondaryLabelColor
        )
        privacyNote.preferredMaxLayoutWidth = 620
        section.addArrangedSubview(privacyNote)

        let docsLink = NSButton(title: "console.groq.com",
                                target: self,
                                action: #selector(openAIProviderDocsClicked(_:)))
        docsLink.isBordered = false
        docsLink.font = .systemFont(ofSize: 11.5)
        docsLink.contentTintColor = .systemBlue
        docsLink.toolTip = "https://console.groq.com/keys"
        docsLink.setContentHuggingPriority(.required, for: .horizontal)
        section.addArrangedSubview(docsLink)

        return section
    }

    private func audioFileOutputDirectoryRow(_ draft: ControlPanelSettingsDraft) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.addArrangedSubview(panelLabel(t("Транскрибация аудиофайлов", "Audio file transcription"),
                                           size: 13,
                                           weight: .semibold))
        let abbreviatedPath = (draft.audioFileTranscriptionOutputDirectory as NSString)
            .abbreviatingWithTildeInPath
        let detail = panelLabel(
            t("Текстовые файлы сохраняются в \(abbreviatedPath).",
              "Text files are saved to \(abbreviatedPath)."),
            size: 12,
            color: .secondaryLabelColor
        )
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byTruncatingMiddle
        detail.toolTip = draft.audioFileTranscriptionOutputDirectory
        text.addArrangedSubview(detail)

        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(panelButton(
            t("Изменить…", "Change…"),
            action: #selector(chooseAudioFileOutputDirectoryClicked(_:)),
            toolTip: t("Выбрать папку для готовых .txt-файлов.",
                       "Choose where completed .txt files are saved.")
        ))
        return row
    }

    private func microphoneSettingsRow(_ draft: ControlPanelSettingsDraft) -> NSView {
        let devices = availableAudioInputDevices()
        let preference = draft.inputDevicePreference
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedDevice = audioInputDevice(matching: preference, in: devices)
        let unavailable = !preference.isEmpty && selectedDevice == nil

        let detailText: String
        if unavailable {
            detailText = t(
                "Устройство сейчас недоступно — временно используется системный микрофон.",
                "The device is unavailable; the system microphone is used temporarily."
            )
        } else if let selectedDevice {
            detailText = t(
                "Выбран: \(selectedDevice.name). Применится без перезапуска модели.",
                "Selected: \(selectedDevice.name). Applies without restarting the model."
            )
        } else {
            detailText = t(
                "Следовать выбору входа в настройках macOS.",
                "Follow the input selected in macOS settings."
            )
        }

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.addArrangedSubview(panelLabel(t("Микрофон", "Microphone"),
                                           size: 13,
                                           weight: .semibold))
        let detail = panelLabel(detailText, size: 12, color: .secondaryLabelColor)
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byWordWrapping
        text.addArrangedSubview(detail)

        let popup = NSPopUpButton()
        popup.target = self
        popup.action = #selector(selectInputDeviceDraft(_:))
        popup.toolTip = t(
            "Выберите микрофон для диктовки. Отключённое устройство автоматически заменяется системным до его возвращения.",
            "Choose the dictation microphone. A disconnected device falls back to the system input until it returns."
        )
        popup.addItem(withTitle: t("Системный по умолчанию", "System default"))
        popup.lastItem?.representedObject = ""

        if unavailable {
            popup.addItem(withTitle: t("Недоступен: \(preference)", "Unavailable: \(preference)"))
            popup.lastItem?.representedObject = preference
            popup.lastItem?.isEnabled = false
        }
        if !devices.isEmpty {
            popup.menu?.addItem(.separator())
        }
        for device in devices {
            popup.addItem(withTitle: device.name)
            popup.lastItem?.representedObject = device.uid
            popup.lastItem?.toolTip = device.uid
        }

        let selectedValue = selectedDevice?.uid ?? (unavailable ? preference : "")
        if let item = popup.itemArray.first(where: {
            ($0.representedObject as? String) == selectedValue
        }) {
            popup.select(item)
        }
        popup.setContentHuggingPriority(.required, for: .horizontal)

        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(popup)
        return row
    }

    private func localSpeechModelSection(_ draft: ControlPanelSettingsDraft) -> NSView {
        localModelDownloadButton = nil
        localModelRemoveButton = nil
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.addArrangedSubview(popupRow(
            title: t("Модель распознавания", "Speech recognition model"),
            detail: t("Локальное распознавание", "Local speech recognition"),
            selectedValue: draft.speechModelProfile.rawValue,
            options: SpeechModelProfile.selectable.map { ($0.shortName, $0.rawValue) },
            action: #selector(localSpeechModelChanged(_:))
        ))
        if draft.speechModelProfile.isExperimental {
            let profile = draft.speechModelProfile
            let detail: String
            switch profile {
            case .whisperLargeV3: detail = t("Около 3 ГБ · MLX / GPU · многоязычная", "About 3 GB · MLX / GPU · multilingual")
            case .whisperTurbo: detail = t("Около 1,6 ГБ · MLX / GPU · многоязычная", "About 1.6 GB · MLX / GPU · multilingual")
            case .qwenSmall: detail = t("Около 1 ГБ · MLX / GPU · русский и другие языки", "About 1 GB · MLX / GPU · Russian and other languages")
            case .qwenLarge: detail = t("Около 2,5 ГБ · MLX / GPU · русский и другие языки", "About 2.5 GB · MLX / GPU · Russian and other languages")
            default: detail = t("Около 1 ГБ · CPU · русский язык", "About 1 GB · CPU · Russian")
            }
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 10
            row.addArrangedSubview(panelLabel(detail, size: 11.5, color: .secondaryLabelColor))
            row.addArrangedSubview(NSView())
            let download = panelButton(
                localModelDownloadTitle(profile),
                action: #selector(downloadLocalSpeechModel(_:)),
                enabled: !localModelDownloads.isRunning && profile != settings.speechModelProfile,
                toolTip: t("Скачать модель и отдельный Python-движок. Текущая диктовка продолжит работать.",
                           "Download the model and a separate Python runtime. Current dictation keeps working."))
            download.identifier = NSUserInterfaceItemIdentifier(profile.rawValue)
            download.widthAnchor.constraint(equalToConstant: 140).isActive = true
            localModelDownloadButton = download
            row.addArrangedSubview(download)
            stack.addArrangedSubview(row)
            if LocalSpeechPaths.isInstalled(profile) {
                let remove = panelButton(t("Удалить модель", "Delete model"),
                    action: #selector(removeLocalSpeechModel(_:)),
                    enabled: !localModelDownloads.isRunning && profile != settings.speechModelProfile,
                    toolTip: t("Удалить скачанные файлы. Активную модель сначала нужно переключить.",
                               "Delete downloaded files. Switch away from an active model first."))
                localModelRemoveButton = remove
                stack.addArrangedSubview(remove)
            }
            let hint = panelLabel(
                LocalSpeechPaths.isInstalled(profile)
                    ? t("Скачана. Нажмите «Сохранить», чтобы переключиться. Первая загрузка в память может занять время.",
                        "Downloaded. Save to switch. Loading into memory for the first time may take a while.")
                    : t("Готовый движок поставляется с приложением. Скачиваются только файлы модели. Аудио остаётся на Mac.",
                        "The ready-to-use runtime ships with the app. Only model files need downloading. Audio stays on your Mac."),
                size: 11.5, color: .secondaryLabelColor)
            hint.maximumNumberOfLines = 3
            hint.lineBreakMode = .byWordWrapping
            stack.addArrangedSubview(hint)
        }
        let status = NSStackView()
        status.orientation = .vertical
        status.alignment = .leading
        status.spacing = 8
        localModelStatusContainer = status
        stack.addArrangedSubview(status)
        rebuildLocalModelStatus(status)
        return stack
    }

    private func rebuildLocalModelStatus(_ stack: NSStackView) {
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        localModelStatusLabel = nil
        localModelProgress = nil
        if localModelDownloads.profile != nil {
            let update = localModelDownloads.message
            let label = panelLabel(localModelDownloadStatus(), size: 11.5,
                                   color: localModelDownloads.failure == nil ? .secondaryLabelColor : .systemRed)
            localModelStatusLabel = label
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.preferredMaxLayoutWidth = 590
            label.widthAnchor.constraint(equalToConstant: 590).isActive = true
            label.toolTip = localModelDownloads.failure
            stack.addArrangedSubview(label)
            if localModelDownloads.failure != nil {
                stack.addArrangedSubview(panelButton(t("Скачать обезличенные логи", "Export anonymous logs"),
                    action: #selector(exportDownloadDiagnosticsClicked(_:)), enabled: !exportingDownloadDiagnostics,
                    toolTip: t("Только технические события. Без аудио и диктовок. Файл откроется в Finder; ничего не отправляется.",
                               "Technical events only. No audio or transcripts. Reveals a local file in Finder; nothing is sent.")))
            }
            if localModelDownloads.isRunning {
                let progress = NSProgressIndicator()
                localModelProgress = progress
                progress.style = .bar
                progress.isIndeterminate = (update?.total ?? 0) == 0
                progress.maxValue = Double(max(1, update?.total ?? 1))
                progress.doubleValue = Double(update?.downloaded ?? 0)
                if progress.isIndeterminate { progress.startAnimation(nil) }
                progress.widthAnchor.constraint(equalToConstant: 590).isActive = true
                stack.addArrangedSubview(progress)
                if !localModelDownloads.removing {
                    stack.addArrangedSubview(panelButton(localModelDownloads.isCancelling ? t("Отменяю…", "Cancelling…") : t("Отменить загрузку", "Cancel download"),
                                                         action: #selector(cancelLocalSpeechDownload(_:)),
                                                         enabled: !localModelDownloads.isCancelling, toolTip: t("Текущая модель останется доступной.", "The current model remains available.")))
                }
            }
        }
    }

    #if DEBUG
    static func testPermissionRecoveryUI() throws {
        _ = NSApplication.shared
        let controller = ShepotControlPanelApp()
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        func resetButtons(_ view: NSView) -> [NSButton] {
            descendants(view).compactMap { $0 as? NSButton }.filter {
                $0.action == #selector(resetPermissionsClicked(_:))
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 450),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.window = window
        controller.refresh(force: true)
        guard let content = window.contentView, let button = resetButtons(content).first,
              resetButtons(content).count == 1, button.target === controller else {
            throw localSpeechError("Permission reset must be on the main panel")
        }
        content.layoutSubtreeIfNeeded()
        let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: content)
        let hit = content.hitTest(center)
        guard hit === button || hit?.isDescendant(of: button) == true else {
            throw localSpeechError("Permission reset button is not reachable")
        }
        guard let export = descendants(content).compactMap({ $0 as? NSButton }).first(where: {
            $0.action == #selector(exportDownloadDiagnosticsClicked(_:))
        }), export.isEnabled, export.target === controller else {
            throw localSpeechError("Anonymous diagnostic export is missing from main panel")
        }
        let exportCenter = export.convert(NSPoint(x: export.bounds.midX, y: export.bounds.midY), to: content)
        let exportHit = content.hitTest(exportCenter)
        guard content.bounds.contains(exportCenter), exportHit === export || exportHit?.isDescendant(of: export) == true else {
            throw localSpeechError("Anonymous export button is clipped or not clickable")
        }
        controller.settingsDraft = ControlPanelSettingsDraft(settings: controller.settings)
        guard resetButtons(controller.makeSettingsContentView()).isEmpty else {
            throw localSpeechError("Duplicate reset button in settings")
        }
        controller.resettingPermissions = true
        controller.serviceOperation = .restarting
        guard resetButtons(controller.compactPermissionsCard()).first?.isEnabled == false,
              controller.applicationShouldTerminate(NSApp) == .terminateCancel else {
            throw localSpeechError("Reset must prevent concurrent recovery and premature exit")
        }
        controller.resettingPermissions = false
        guard controller.applicationShouldTerminate(NSApp) == .terminateNow else {
            throw localSpeechError("Panel must allow exit after reset")
        }
    }

    static func testLocalModelDownloadHitTarget() throws {
        _ = NSApplication.shared
        for profile in SpeechModelProfile.selectable where profile.isExperimental {
            try testLocalModelDownloadHitTarget(profile)
        }
        try testLocalModelDownloadHitTarget(.whisperTurbo, clearDraft: true)
        try testDownloadWindowLifecycle()
        try testDownloadFailureFeedback()
    }

    private static func testDownloadFailureFeedback() throws {
        for category in [DownloadFailure.diskSpace, .filesystem, .network, .timeout, .dependencies, .unknown] {
            let downloads = LocalModelDownloads { _, _, receive in
                receive(LocalSpeechMessage(phase: "storage"))
                try await Task.sleep(for: .milliseconds(20))
                throw localSpeechError("fixture technical details", category: category)
            }
            let controller = ShepotControlPanelApp(downloads: downloads)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 700),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            controller.settingsWindow = window
            var draft = ControlPanelSettingsDraft(settings: controller.settings)
            draft.speechModelProfile = .whisperTurbo
            controller.settingsDraft = draft
            window.contentView = controller.makeSettingsContentView()
            guard let button = controller.localModelDownloadButton else { throw localSpeechError("Missing download button") }
            button.performClick(nil)
            guard button.title == controller.t("Подготовка…", "Preparing…"), !button.isEnabled,
                  controller.localModelStatusLabel?.stringValue.contains(controller.t("Проверяю папку", "Checking storage")) == true else {
                throw localSpeechError("Click must immediately show preparation and storage stage")
            }
            let deadline = Date().addingTimeInterval(3)
            while downloads.isRunning, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            guard !downloads.isRunning, downloads.failureCategory == category,
                  controller.localModelDownloadButton?.title == controller.t("Повторить", "Retry"),
                  controller.localModelDownloadButton?.isEnabled == true,
                  let label = controller.localModelStatusLabel,
                  label.stringValue.contains(controller.localModelDownloadFailure()),
                  !label.stringValue.contains("fixture technical details"),
                  let status = controller.localModelStatusContainer else {
                throw localSpeechError("Failure did not show actionable feedback and restore Retry")
            }
            guard status.arrangedSubviews.compactMap({ $0 as? NSButton }).contains(where: {
                $0.action == #selector(exportDownloadDiagnosticsClicked(_:)) && $0.target === controller
            }) else { throw localSpeechError("Failure must offer anonymous logs in place") }
            window.contentView?.layoutSubtreeIfNeeded()
            guard label.bounds.width > 0, label.bounds.height > 0 else { throw localSpeechError("Failure label is clipped") }
        }
    }

    private static func testDownloadWindowLifecycle() throws {
        let downloads = LocalModelDownloads { _, _, receive in
            receive(LocalSpeechMessage(phase: "runtime-packages"))
            try await Task.sleep(for: .seconds(30))
        }
        let controller = ShepotControlPanelApp(downloads: downloads)
        func makeWindow() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 600),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            controller.settingsWindow = window
            var draft = ControlPanelSettingsDraft(settings: controller.settings)
            draft.speechModelProfile = .whisperTurbo
            controller.settingsDraft = draft
            window.contentView = controller.makeSettingsContentView()
            window.contentView?.layoutSubtreeIfNeeded()
            return window
        }
        let first = makeWindow()
        guard let button = controller.localModelDownloadButton else { throw localSpeechError("No download button") }
        button.performClick(nil)
        defer { downloads.cancel() }
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: first))
        guard downloads.isRunning, controller.settingsWindow == nil else {
            throw localSpeechError("Closing settings cancelled download")
        }
        let main = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
                            styleMask: [.titled], backing: .buffered, defer: false)
        main.isReleasedWhenClosed = false
        controller.window = main
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: main))
        guard downloads.isRunning, !controller.applicationShouldTerminateAfterLastWindowClosed(NSApp) else {
            throw localSpeechError("Closing main panel interrupted download")
        }
        let second = makeWindow()
        let beforeCompletion = second.contentView
        guard controller.localModelProgress?.window === second,
              controller.localModelDownloadButton?.isEnabled == false else {
            throw localSpeechError("Reopened settings lost active download")
        }
        downloads.cancel()
        let deadline = Date().addingTimeInterval(3)
        while downloads.isRunning, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        guard !downloads.isRunning, downloads.message?.phase == "cancelled",
              second.contentView !== beforeCompletion,
              controller.localModelProgress == nil,
              controller.localModelDownloadButton?.isEnabled == true else {
            throw localSpeechError("Cancellation did not restore controls and settings validation")
        }
    }

    private static func testLocalModelDownloadHitTarget(_ profile: SpeechModelProfile, clearDraft: Bool = false) throws {
        let controller = ShepotControlPanelApp()
        var draft = ControlPanelSettingsDraft(settings: controller.settings)
        draft.speechModelProfile = .productionDefault
        controller.settingsDraft = draft
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 700),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.settingsWindow = window
        let content = controller.makeSettingsContentView()
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        guard let popup = descendants(content).compactMap({ $0 as? NSPopUpButton }).first(where: {
            $0.action == #selector(localSpeechModelChanged(_:))
        }), let item = popup.itemArray.first(where: { $0.representedObject as? String == profile.rawValue }) else {
            throw localSpeechError("Model selector missing")
        }
        popup.select(item)
        guard popup.sendAction(popup.action, to: popup.target),
              controller.settingsDraft?.speechModelProfile == profile,
              let currentContent = window.contentView else {
            throw localSpeechError("Model selection did not update the settings draft")
        }
        currentContent.layoutSubtreeIfNeeded()
        guard let button = descendants(currentContent).compactMap({ $0 as? NSButton }).first(where: {
            $0.action == #selector(downloadLocalSpeechModel(_:))
        }) else { throw localSpeechError("Download button missing") }
        let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: currentContent)
        let hit = currentContent.hitTest(center)
        print("\(profile.rawValue): download bounds: \(button.bounds), center: \(center), hit: \(String(describing: hit))")
        guard button.target === controller, button.isEnabled,
              hit === button || hit?.isDescendant(of: button) == true else {
            throw localSpeechError("Download button is not reachable by a click")
        }
        if clearDraft { controller.settingsDraft = nil }
        button.performClick(nil)
        defer { controller.localModelDownloads.cancel() }
        guard controller.localModelDownloads.isRunning,
              window.contentView === currentContent, !button.isEnabled,
              button.title == controller.t("Подготовка…", "Preparing…"),
              controller.localModelDownloads.profile == profile,
              controller.localModelStatusLabel?.window === window,
              controller.localModelProgress?.window === window,
              let cancel = descendants(window.contentView!).compactMap({ $0 as? NSButton }).first(where: {
                  $0.action == #selector(cancelLocalSpeechDownload(_:))
              }), cancel.isEnabled else {
            throw localSpeechError("Download click did not display progress and cancel controls")
        }
        currentContent.layoutSubtreeIfNeeded()
        let cancelCenter = cancel.convert(NSPoint(x: cancel.bounds.midX, y: cancel.bounds.midY), to: currentContent)
        let cancelHit = currentContent.hitTest(cancelCenter)
        guard currentContent.bounds.contains(cancelCenter),
              cancelHit === cancel || cancelHit?.isDescendant(of: cancel) == true else {
            throw localSpeechError("Cancel control is clipped or not clickable")
        }
        cancel.performClick(nil)
        guard controller.localModelDownloads.isCancelling else {
            throw localSpeechError("Cancel click did not reach active download")
        }
    }
    #endif

    @objc private func localSpeechModelChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let profile = SpeechModelProfile(rawValue: raw) else { return }
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.speechModelProfile = profile
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func downloadLocalSpeechModel(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let profile = SpeechModelProfile(rawValue: raw), profile.isExperimental else {
            log("local model download: invalid button selection")
            showError(title: t("Не удалось начать загрузку", "Could Not Start Download"),
                      detail: t("Выберите модель заново и повторите попытку.", "Select the model again and retry."))
            return
        }
        log("local model download clicked: \(profile.rawValue), running=\(localModelDownloads.isRunning)")
        DownloadDiagnostics.shared.record(.click, model: profile)
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.speechModelProfile = profile
        settingsDraft = draft
        localModelDownloads.onChange = { [weak self] in self?.updateLocalModelDownloadStatus() }
        localModelDownloads.start(profile)
        log("local model download UI: running=\(localModelDownloads.isRunning) buttonEnabled=\(sender.isEnabled) progressAttached=\(localModelProgress?.window != nil) statusAttached=\(localModelStatusLabel?.window != nil)")
        DownloadDiagnostics.shared.record(.ui, model: profile,
            visible: localModelProgress?.window != nil && localModelStatusLabel?.window != nil, enabled: sender.isEnabled)
    }

    @objc private func removeLocalSpeechModel(_ sender: NSButton) {
        guard let profile = settingsDraft?.speechModelProfile, profile != settings.speechModelProfile else { return }
        let alert = NSAlert()
        alert.messageText = t("Удалить \(profile.shortName)?", "Delete \(profile.shortName)?")
        alert.informativeText = t("Записи и история сохранятся. Модель можно скачать заново. Готовый общий движок останется для других моделей.",
                                 "Recordings and history are kept. You can download the model again. The ready-to-use shared runtime is kept for other models.")
        alert.addButton(withTitle: t("Удалить", "Delete"))
        alert.addButton(withTitle: t("Отмена", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        localModelDownloads.onChange = { [weak self] in self?.updateLocalModelDownloadStatus() }
        localModelDownloads.remove(profile, active: settings.speechModelProfile)
    }

    private func localModelDownloadTitle(_ profile: SpeechModelProfile) -> String {
        if localModelDownloads.isRunning {
            if localModelDownloads.isCancelling { return t("Отменяю…", "Cancelling…") }
            if localModelDownloads.removing { return t("Удаляю…", "Removing…") }
            switch localModelDownloads.message?.phase {
            case "downloading", "interpreter", "runtime-download": return t("Скачиваю…", "Downloading…")
            case "listing", "verifying", "runtime-imports", "runtime-verifying": return t("Проверяю…", "Checking…")
            default: return t("Подготовка…", "Preparing…")
            }
        }
        if localModelDownloads.profile == profile, localModelDownloads.failure != nil {
            return t("Повторить", "Retry")
        }
        return LocalSpeechPaths.isInstalled(profile) ? t("Скачать заново", "Download again") : t("Скачать", "Download")
    }

    private func localModelDownloadFailure() -> String {
        switch localModelDownloads.failureCategory {
        case .diskSpace:
            return t("Недостаточно места на диске. Освободите место и повторите загрузку.", "Not enough disk space. Free up space and retry.")
        case .filesystem:
            return t("Не удалось прочитать или записать файлы. Проверьте доступность диска и повторите попытку.", "Could not read or write files. Check that the disk is accessible and retry.")
        case .network, .http:
            return t("Не удалось скачать данные с сервера. Проверьте интернет, попробуйте другую сеть или включить/выключить VPN.", "Could not download data from the server. Check your connection, try another network or toggle your VPN.")
        case .tls:
            return t("Не удалось установить защищённое соединение. Проверьте дату на Mac и попробуйте другую сеть или VPN.", "Could not establish a secure connection. Check your Mac's date and try another network or VPN.")
        case .timeout:
            return t("Превышено время ожидания. Повторите попытку; если ошибка повторится, сохраните обезличенные логи.", "The operation timed out. Retry; if it fails again, export anonymous logs.")
        case .checksum:
            return t("Скачанный файл повреждён. Повторите загрузку.", "A downloaded file is damaged. Download it again.")
        case .dependencies, .imports:
            return t("Не удалось подготовить движок. Повторите попытку; если ошибка повторится, сохраните обезличенные логи.", "Could not prepare the runtime. Retry; if it fails again, export anonymous logs.")
        default:
            return t("Операция не завершилась. Повторите попытку или сохраните обезличенные логи для диагностики.", "The operation did not finish. Retry or export anonymous logs for diagnosis.")
        }
    }

    private func localModelDownloadStatus() -> String {
        let update = localModelDownloads.message
        let status: String
        if localModelDownloads.failure != nil {
            status = localModelDownloadFailure()
        } else {
            switch update?.phase {
            case "runtime-download":
                status = t("Скачиваю готовый движок… ", "Downloading ready-to-use runtime… ")
                    + String(format: "%.0f / %.0f MB · %.1f MB/s", Double(update?.downloaded ?? 0) / 1_000_000,
                             Double(update?.total ?? 0) / 1_000_000, (update?.speed ?? 0) / 1_000_000)
            case "runtime-unpacking": status = t("Распаковываю готовый движок…", "Unpacking ready-to-use runtime…")
            case "runtime-waiting": status = t("Другая служба подготавливает движок. Ожидаю…", "Another service is preparing the runtime. Waiting…")
            case "storage": status = t("Проверяю папку и очищаю временные файлы…", "Checking storage and cleaning temporary files…")
            case "interpreter-prepare": status = t("Проверяю Python и свободное место…", "Checking Python and available disk space…")
            case "installer-launch": status = t("Запускаю загрузку модели…", "Starting model download…")
            case "interpreter":
                status = t("Загружаю компоненты… ", "Downloading components… ")
                    + String(format: "%.1f / %.1f MB", Double(update?.downloaded ?? 0) / 1_000_000,
                             Double(update?.total ?? 0) / 1_000_000)
            case "runtime-verifying": status = t("Проверяю компоненты…", "Verifying components…")
            case "runtime": status = t("Устанавливаю локальный движок…", "Installing local runtime…")
            case "runtime-environment": status = t("Создаю окружение движка…", "Creating runtime environment…")
            case "runtime-packages": status = t("Скачиваю и устанавливаю зависимости движка…", "Downloading and installing runtime dependencies…")
            case "runtime-imports": status = t("Проверяю запуск движка…", "Checking runtime imports…")
            case "runtime-repair": status = t("Восстанавливаю повреждённый движок…", "Repairing the local runtime…")
            case "cancelled": status = t("Загрузка отменена", "Download cancelled")
            case "cancelling": status = t("Отменяю загрузку…", "Cancelling download…")
            case "removing": status = t("Удаляю файлы…", "Removing files…")
            case "removed": status = t("Файлы удалены", "Files removed")
            case "listing": status = t("Проверяю список файлов…", "Checking model files…")
            case "verifying": status = t("Проверяю скачанные файлы…", "Verifying downloaded files…")
            case "ready": status = localModelDownloads.preparingRuntimeOnly
                ? t("Движок готов", "Runtime ready") : t("Готова к выбору", "Ready to select")
            default:
                status = String(format: "%.0f / %.0f MB · %.1f MB/s",
                                Double(update?.downloaded ?? 0) / 1_000_000,
                                Double(update?.total ?? 0) / 1_000_000,
                                (update?.speed ?? 0) / 1_000_000)
            }
        }
        let elapsed = localModelDownloads.isRunning ? t(" · \(localModelDownloads.elapsedSeconds) с", " · \(localModelDownloads.elapsedSeconds) s") : ""
        let waiting: String
        if localModelDownloads.waitingForProgress && !localModelDownloads.isCancelling && !localModelDownloads.removing {
            let seconds = localModelDownloads.secondsWithoutProgress
            waiting = t("\nНет нового прогресса \(seconds) с на этом этапе. Это ещё не означает сбой. Можно отменить операцию и повторить попытку.",
                        "\nNo new progress for \(seconds) s at this stage. This does not necessarily mean a failure. You can cancel and retry.")
        } else { waiting = "" }
        let name = localModelDownloads.preparingRuntimeOnly ? t("Компоненты распознавания", "Speech components") : (localModelDownloads.profile?.shortName ?? "")
        return name + ": " + status + elapsed + waiting
    }

    private func updateLocalModelDownloadStatus() {
        if localModelDownloads.preparingRuntimeOnly { refresh(force: true) }
        // Terminal transitions also update model availability and Save validation.
        if !localModelDownloads.isRunning {
            refreshSettingsWindow()
            return
        }
        let selected = settingsDraft?.speechModelProfile
        let enabled = !localModelDownloads.isRunning && selected != settings.speechModelProfile
        localModelDownloadButton?.isEnabled = enabled
        if let selected { localModelDownloadButton?.title = localModelDownloadTitle(selected) }
        localModelRemoveButton?.isEnabled = enabled
        if localModelDownloads.isCancelling, let stack = localModelStatusContainer {
            rebuildLocalModelStatus(stack)
            return
        }
        guard localModelDownloads.isRunning, let label = localModelStatusLabel,
              let progress = localModelProgress, let content = settingsWindow?.contentView,
              label.isDescendant(of: content), progress.isDescendant(of: content) else {
            if let stack = localModelStatusContainer, let content = settingsWindow?.contentView,
               stack.isDescendant(of: content) {
                rebuildLocalModelStatus(stack)
                content.layoutSubtreeIfNeeded()
            } else {
                refreshSettingsWindow()
            }
            return
        }
        // Byte updates must not replace the settings form while the user is typing.
        label.stringValue = localModelDownloadStatus()
        let update = localModelDownloads.message
        progress.isIndeterminate = (update?.total ?? 0) == 0
        progress.maxValue = Double(max(1, update?.total ?? 1))
        progress.doubleValue = Double(update?.downloaded ?? 0)
        if progress.isIndeterminate { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    }

    @objc private func cancelLocalSpeechDownload(_ sender: NSButton) {
        localModelDownloads.cancel()
    }

    private func menuBarVisibilityRow(_ draft: ControlPanelSettingsDraft) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14
        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.addArrangedSubview(panelLabel(t("Иконка в меню-баре", "Menu bar icon"),
                                           size: 13, weight: .semibold))
        text.addArrangedSubview(panelLabel(
            t("Нажатие открывает панель управления.", "Click to open the control panel."),
            size: 12, color: .secondaryLabelColor))
        let toggle = NSSwitch()
        toggle.target = self
        toggle.action = #selector(toggleMenuBarVisibility(_:))
        toggle.state = draft.showInMenuBar ? .on : .off
        toggle.isEnabled = serviceOperation == nil
        toggle.setAccessibilityLabel(t("Иконка в меню-баре", "Menu bar icon"))
        toggle.toolTip = t("Показать иконку Shepot в верхней строке macOS.",
                           "Show the Shepot icon in the macOS menu bar.")
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(toggle)
        return row
    }

    private func removeFinalPeriodRow(_ draft: ControlPanelSettingsDraft) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.addArrangedSubview(panelLabel(t("Убирать точку в конце", "Remove final period"),
                                           size: 13,
                                           weight: .semibold))
        let detail = panelLabel(
            t("Убирает только последнюю точку. !, ?, многоточия и точки внутри текста сохраняются.",
              "Removes only the final period. !, ?, ellipses, and periods inside the text remain."),
            size: 12,
            color: .secondaryLabelColor
        )
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byWordWrapping
        detail.preferredMaxLayoutWidth = 500
        text.addArrangedSubview(detail)

        let toggle = NSSwitch()
        toggle.target = self
        toggle.action = #selector(toggleRemoveFinalPeriod(_:))
        toggle.state = draft.removeFinalPeriod ? .on : .off
        toggle.isEnabled = serviceOperation == nil
        toggle.toolTip = t("Убрать один символ . только в самом конце распознанного текста.",
                           "Remove one . character only at the very end of transcribed text.")
        toggle.setContentHuggingPriority(.required, for: .horizontal)

        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(toggle)
        return row
    }

    static func testRecordingVisualStyle() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let suite = "com.kuziukov.shepot.visual-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        guard settings.recordingHUDVisualStyle == .notch else { throw localSpeechError("Default appearance changed") }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        let controller = ShepotControlPanelApp(settings: settings)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 700),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.settingsWindow = window
        let geometry = NotchHUDGeometry.current ?? NotchHUDGeometry(
            frame: NSRect(x: 0, y: 0, width: 734, height: 113), cameraSize: NSSize(width: 166, height: 29))
        for style in [RecordingHUDVisualStyle.capsule, .notch] {
            controller.settingsDraft = ControlPanelSettingsDraft(settings: settings)
            window.contentView = controller.makeSettingsContentView()
            window.contentView?.layoutSubtreeIfNeeded()
            guard let popup = descendants(window.contentView!).compactMap({ $0 as? NSPopUpButton }).first(where: {
                $0.action == #selector(selectRecordingHUDVisualStyle(_:))
            }), let item = popup.itemArray.first(where: { $0.representedObject as? String == style.rawValue }) else {
                throw localSpeechError("Appearance selector is unreachable")
            }
            popup.select(item)
            guard NSApp.sendAction(popup.action!, to: popup.target, from: popup),
                  controller.settingsDraft?.visualStyle == style,
                  settings.recordingHUDVisualStyle != style else { throw localSpeechError("Appearance draft applied too early") }
            guard let save = descendants(window.contentView!).compactMap({ $0 as? NSButton }).first(where: {
                $0.action == #selector(saveSettingsClicked(_:))
            }), save.isEnabled else { throw localSpeechError("Appearance change must enable Save") }
            save.performClick(nil)
            let reopened = Settings(defaults: UserDefaults(suiteName: suite)!)
            guard reopened.recordingHUDVisualStyle == style else { throw localSpeechError("Appearance did not survive reopening") }
            let view = RecordingHUDView(frame: NSRect(x: 0, y: 0, width: 734, height: 113))
            view.notchGeometry = reopened.recordingHUDVisualStyle.geometry(for: geometry)
            view.mode = .recording
            view.level = 0.5
            guard (view.notchGeometry != nil) == (style == .notch),
                  style.geometry(for: nil) == nil else { throw localSpeechError("Wrong renderer selected") }
            view.displayIfNeeded()
        }
        defaults.set("unknown", forKey: "recording_hud_visual_style")
        guard settings.recordingHUDVisualStyle == .notch else { throw localSpeechError("Invalid style has no fallback") }
        window.orderOut(nil)
        print("VISUAL_STYLE native selector, draft, Save, reopen, capsule/notch renderer and no-notch fallback passed")
    }

    static func testNotchPalette() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let suite = "com.kuziukov.shepot.palette-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        guard settings.notchGlowPalette == .standard else { throw localSpeechError("Default palette changed") }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        let controller = ShepotControlPanelApp(settings: settings)
        controller.settingsDraft = ControlPanelSettingsDraft(settings: settings)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 700),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.settingsWindow = window
        window.contentView = controller.makeSettingsContentView()
        window.contentView?.layoutSubtreeIfNeeded()
        guard let content = window.contentView,
              let well = descendants(content).compactMap({ $0 as? NSColorWell }).first,
              descendants(content).compactMap({ $0 as? NSColorWell }).count == 4 else {
            throw localSpeechError("Four palette controls must be reachable in settings")
        }
        well.color = NSColor(srgbRed: 0.1, green: 0.9, blue: 0.2, alpha: 1)
        guard NSApp.sendAction(well.action!, to: well.target, from: well),
              let selected = controller.settingsDraft?.notchPalette,
              selected != .standard, settings.notchGlowPalette == .standard,
              let save = descendants(content).compactMap({ $0 as? NSButton }).first(where: {
                  $0.action == #selector(saveSettingsClicked(_:))
              }), save.isEnabled else { throw localSpeechError("Color editing must enable Save without persisting the draft") }
        save.performClick(nil)
        let reopened = Settings(defaults: UserDefaults(suiteName: suite)!)
        guard reopened.notchGlowPalette == selected else { throw localSpeechError("Saved palette did not survive reopening") }
        let host = NotchGlowHostView()
        let geometry = NotchHUDGeometry.current ?? NotchHUDGeometry(
            frame: NSRect(x: 0, y: 0, width: 734, height: 113), cameraSize: NSSize(width: 166, height: 29))
        host.frame = NSRect(origin: .zero, size: geometry.frame.size)
        host.preview(geometry: geometry, mode: .recording, level: 0.6)
        guard let standard = host.snapshot()?.representation(using: .png, properties: [:]) else {
            throw localSpeechError("Default palette did not render")
        }
        host.palette = reopened.notchGlowPalette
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
        controller.settingsDraft = ControlPanelSettingsDraft(settings: reopened)
        controller.settingsWindow = window
        window.contentView = controller.makeSettingsContentView()
        guard let reset = descendants(window.contentView!).compactMap({ $0 as? NSButton }).first(where: {
            $0.action == #selector(resetNotchPalette(_:))
        }), reset.isEnabled else { throw localSpeechError("Palette reset is missing") }
        reset.performClick(nil)
        guard controller.settingsDraft?.notchPalette == .standard,
              reopened.notchGlowPalette == selected else { throw localSpeechError("Reset must remain a draft until saved") }
        guard let resetSave = descendants(window.contentView!).compactMap({ $0 as? NSButton }).first(where: {
            $0.action == #selector(saveSettingsClicked(_:))
        }), resetSave.isEnabled else { throw localSpeechError("Reset must enable Save") }
        resetSave.performClick(nil)
        guard Settings(defaults: UserDefaults(suiteName: suite)!).notchGlowPalette == .standard else {
            throw localSpeechError("Reset did not persist")
        }
        defaults.set(Data("{\"colors\":[]}".utf8), forKey: "notch_glow_palette_v1")
        guard settings.notchGlowPalette == .standard else { throw localSpeechError("Malformed palette must use defaults") }
        window.orderOut(nil)
        print("PALETTE default, color action, Save, reopen, all four Metal colors, reset and invalid data passed")
    }

    private func notchPaletteSection(_ draft: ControlPanelSettingsDraft) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.addArrangedSubview(panelLabel(t("Палитра свечения", "Glow palette"), size: 13, weight: .semibold))
        stack.addArrangedSubview(panelLabel(
            t("Четыре цвета плавно смешиваются вокруг чёлки.",
              "Four colors blend smoothly around the camera cutout."),
            size: 12, color: .secondaryLabelColor))
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 10
        row.alignment = .centerY
        for (index, color) in draft.notchPalette.colors.enumerated() {
            let well = NSColorWell()
            well.colorWellStyle = .minimal
            well.color = color.nsColor
            well.tag = index
            well.target = self
            well.action = #selector(changeNotchPaletteColor(_:))
            well.setAccessibilityLabel(t("Цвет \(index + 1) свечения", "Glow color \(index + 1)"))
            well.toolTip = t("Выбрать цвет \(index + 1)", "Choose color \(index + 1)")
            well.widthAnchor.constraint(equalToConstant: 44).isActive = true
            well.heightAnchor.constraint(equalToConstant: 28).isActive = true
            row.addArrangedSubview(well)
        }
        row.addArrangedSubview(panelButton(t("Вернуть исходные", "Restore defaults"),
            action: #selector(resetNotchPalette(_:)), enabled: draft.notchPalette != .standard))
        stack.addArrangedSubview(row)
        return stack
    }

    @objc private func changeNotchPaletteColor(_ sender: NSColorWell) {
        captureAISettingsFields()
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        guard draft.notchPalette.colors.indices.contains(sender.tag) else { return }
        draft.notchPalette.colors[sender.tag] = NotchGlowColor(color: sender.color)
        settingsDraft = draft
        if let row = sender.superview as? NSStackView,
           let reset = row.arrangedSubviews.last as? NSButton {
            reset.isEnabled = draft.notchPalette != .standard
        }
        guard let container = paletteActionsContainer else { return }
        for view in container.arrangedSubviews {
            container.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let row = settingsActionsRow(draft: draft)
        container.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
    }

    @objc private func resetNotchPalette(_ sender: NSButton) {
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.notchPalette = .standard
        settingsDraft = draft
        refreshSettingsWindow()
    }

    private func popupRow(title: String,
                          detail: String,
                          selectedValue: String,
                          options: [(title: String, value: String)],
                          action: Selector,
                          toolTip: String? = nil) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.addArrangedSubview(panelLabel(title, size: 13, weight: .semibold))
        text.addArrangedSubview(panelLabel(detail, size: 12, color: .secondaryLabelColor))

        let popup = NSPopUpButton()
        popup.target = self
        popup.action = action
        popup.toolTip = toolTip
        for option in options {
            popup.addItem(withTitle: option.title)
            popup.lastItem?.representedObject = option.value
        }
        if let item = popup.itemArray.first(where: { $0.representedObject as? String == selectedValue }) {
            popup.select(item)
        }
        popup.setContentHuggingPriority(.required, for: .horizontal)
        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(popup)
        return row
    }

    private func settingsActionsRow(draft: ControlPanelSettingsDraft) -> NSView {
        let persisted = ControlPanelSettingsDraft(settings: settings)
        let hasChanges = draft != persisted
        let validation = settingsValidationMessage(draft)
        let agentState = AgentRuntimeStateStore.read()
        let dictationInProgress = agentState?.isRecording == true
            || agentState?.isTranscribing == true
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10

        let unsavedMessage = dictationInProgress
            ? t("Завершите текущую диктовку, чтобы сохранить",
                "Finish the current dictation before saving")
            : t("Есть несохранённые изменения", "You have unsaved changes")
        let message = panelLabel(
            validation ?? (hasChanges
                ? unsavedMessage
                : t("Все изменения сохранены", "All changes are saved")),
            size: 11.5,
            weight: .medium,
            color: validation == nil ? .secondaryLabelColor : .systemRed
        )
        message.toolTip = validation
        message.maximumNumberOfLines = 2
        message.lineBreakMode = .byWordWrapping
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(message)
        row.addArrangedSubview(NSView())

        row.addArrangedSubview(panelButton(
            t("Отменить", "Discard"),
            action: #selector(discardSettingsClicked(_:)),
            enabled: hasChanges && serviceOperation == nil,
            toolTip: t("Отменить несохранённые изменения.", "Discard unsaved changes.")
        ))
        let save = panelButton(
            t("Сохранить", "Save"),
            action: #selector(saveSettingsClicked(_:)),
            enabled: hasChanges
                && validation == nil
                && serviceOperation == nil
                && !dictationInProgress,
            toolTip: dictationInProgress
                ? t("Сначала завершите текущую диктовку.",
                    "Finish the current dictation first.")
                : t("Сохранить настройки. При смене модели служба ненадолго перезапустится.",
                    "Save settings. Changing the model briefly restarts the service.")
        )
        save.keyEquivalent = "\r"
        row.addArrangedSubview(save)
        return row
    }

    private func settingsValidationMessage(_ draft: ControlPanelSettingsDraft) -> String? {
        if localModelDownloads.removing { return t("Дождитесь удаления модели.", "Wait for model removal to finish.") }
        if draft.speechModelProfile.isExperimental && !LocalSpeechPaths.isInstalled(draft.speechModelProfile) {
            return t("Сначала скачайте выбранную модель.", "Download the selected model first.")
        }
        let shortcuts = draft.alternateCompletionEnabled
            ? [draft.dictationHotkey, draft.alternateCompletionHotkey, draft.historyHotkey]
            : [draft.dictationHotkey, draft.historyHotkey]
        for firstIndex in shortcuts.indices {
            for secondIndex in shortcuts.indices where secondIndex > firstIndex {
                let first = shortcuts[firstIndex]
                let second = shortcuts[secondIndex]
                if hotkeysConflict(first, second) {
                    return t("Сочетания для диктовки, завершения и истории должны отличаться.",
                             "Dictation, finish, and history shortcuts must be different.")
                }
                if hotkeyIsModifierPrefix(first, of: second)
                    || hotkeyIsModifierPrefix(second, of: first) {
                    return t("Одна активная комбинация не должна быть частью другой.",
                             "One active shortcut cannot be a prefix of another.")
                }
            }
        }
        switch aiCleanupConfigurationIssue(enabled: draft.aiCleanupEnabled,
                                           baseURL: draft.aiCleanupBaseURL,
                                           model: draft.aiCleanupModel) {
        case .baseURL:
            return t("Для AI-чистки нужен корректный HTTPS-адрес сервера.",
                     "AI cleanup requires a valid HTTPS endpoint.")
        case .model:
            return t("Укажите корректное имя модели для AI-чистки.",
                     "Enter a valid model name for AI cleanup.")
        case nil:
            break
        }
        return nil
    }

    private func privacyInfoView() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        let icon = NSImageView(image: NSImage(systemSymbolName: "lock.shield.fill",
                                              accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        row.addArrangedSubview(icon)
        let label = panelLabel(
            t("Аудио и распознавание остаются на Mac. Интернет нужен для первой загрузки модели, обновлений и — если включена AI-чистка — для отправки текста на выбранный вами сервер.",
              "Audio and transcription stay on this Mac. Internet is used for the first model download, updates, and — only if AI cleanup is enabled — to send text to the endpoint you configured."),
            size: 11.5,
            color: .secondaryLabelColor
        )
        label.preferredMaxLayoutWidth = 600
        row.addArrangedSubview(label)
        return row
    }

    private func panelLabel(_ text: String,
                            size: CGFloat,
                            weight: NSFont.Weight = .regular,
                            color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        return label
    }

    private func panelButton(_ title: String,
                             action: Selector,
                             enabled: Bool = true,
                             toolTip: String? = nil) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.isEnabled = enabled
        button.toolTip = toolTip
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    private func compactIconButton(symbol: String,
                                   accessibilityTitle: String,
                                   toolTip: String,
                                   action: Selector,
                                   enabled: Bool = true) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol,
                                             accessibilityDescription: accessibilityTitle) ?? NSImage(),
                              target: self,
                              action: action)
        button.bezelStyle = .texturedRounded
        button.controlSize = .small
        button.isEnabled = enabled
        button.toolTip = toolTip
        button.setAccessibilityLabel(accessibilityTitle)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 26),
        ])
        return button
    }

    private func compactCard() -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.cornerRadius = 8
        card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.70).cgColor
        card.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.42).cgColor
        card.layer?.borderWidth = 1
        card.setContentHuggingPriority(.required, for: .vertical)
        card.setContentCompressionResistancePriority(.required, for: .vertical)
        return card
    }

    private func panelSymbol(_ name: String,
                             color: NSColor,
                             description: String?,
                             pointSize: CGFloat) -> NSImageView {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage()
        let view = NSImageView(image: image)
        view.contentTintColor = color
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    private func pin(_ view: NSView,
                     inside container: NSView,
                     horizontal: CGFloat,
                     vertical: CGFloat) {
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: horizontal),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -horizontal),
            view.topAnchor.constraint(equalTo: container.topAnchor, constant: vertical),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -vertical),
        ])
    }

    private func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    private func triggerModeText() -> String {
        switch settings.triggerMode {
        case .hold: return t("Удерживать", "Press and hold")
        case .toggle: return t("Нажать для старта и ещё раз для остановки", "Press to start, press again to stop")
        }
    }

    private func localizedCompletionBehavior(_ behavior: DictationCompletionBehavior) -> String {
        switch behavior {
        case .insert:
            return t("Вставить", "Insert")
        case .insertAndEnter:
            return t("Вставить + Enter", "Insert + Enter")
        }
    }

    private func displayStatus(_ raw: String) -> String {
        switch raw {
        case "ready": return t("Работает", "Running")
        case "recording", "transcribing": return t("Работает", "Running")
        case "starting": return t("Запускается", "Starting")
        case "needs_permissions": return t("Нужен доступ", "Needs Access")
        case "error": return t("Ошибка", "Error")
        case "stopping": return t("Останавливается", "Stopping")
        case "stopped": return t("Остановлена", "Stopped")
        default: return raw.capitalized
        }
    }

    private func localizedStartupStatus(_ state: AgentRuntimeState) -> String {
        switch state.modelDownloadPhase {
        case "checking", "listing":
            return t("Проверяю модель", "Checking model")
        case "downloading":
            if (state.modelDownloadTotalBytes ?? 0) > 0 {
                return t("Скачиваю модель", "Downloading model")
            }
            return t("Загружаю локальную модель", "Loading local model")
        case "preparing":
            return t("Готовлю Neural Engine", "Preparing Neural Engine")
        case "recovering":
            return t("Восстанавливаю диктовку", "Recovering dictation")
        case "audio":
            return t("Подключаю микрофон", "Starting microphone")
        case "finishing":
            return t("Почти готово", "Almost ready")
        default:
            return t("Запускаю службу", "Starting service")
        }
    }

    private func localizedServiceDetail(_ state: AgentRuntimeState) -> String {
        switch state.status {
        case "ready", "recording", "transcribing":
            return t("Фоновая служба готова к диктовке.",
                     "The background service is ready for dictation.")
        case "starting":
            let now = Date().timeIntervalSince1970
            let stalled = speechModelNetworkProgressIsStalled(
                phase: state.modelDownloadPhase,
                progressUpdatedAt: state.modelDownloadProgressUpdatedAt,
                now: now
            )
            if state.modelDownloadPhase == "checking" {
                return t(
                    "Сначала ищу модель на этом Mac. Если локальные файлы целы, ничего скачиваться не будет.",
                    "Looking for the model on this Mac first. Nothing will download when the local files are intact."
                )
            } else if state.modelDownloadPhase == "listing" {
                let title = t(
                    "Проверяю наличие и целостность файлов модели…",
                    "Checking model file availability and integrity…"
                )
                if stalled {
                    return "\(title)\n\(localizedModelDownloadNetworkHint(stalled: true))"
                }
                return title
            } else if state.modelDownloadPhase == "downloading",
                      let downloaded = state.modelDownloadedBytes,
                      let total = state.modelDownloadTotalBytes {
                var parts = [
                    t("Скачано \(localizedModelByteCount(downloaded)) из \(localizedModelByteCount(total))",
                      "Downloaded \(localizedModelByteCount(downloaded)) of \(localizedModelByteCount(total))")
                ]
                if stalled {
                    parts.append(t("0 КБ/с", "0 KB/s"))
                } else if let speed = state.modelDownloadBytesPerSecond, speed > 0 {
                    parts.append(localizedModelDownloadSpeed(speed))
                } else {
                    parts.append(t("измеряю скорость…", "measuring speed…"))
                }
                if !stalled,
                   let remaining = state.modelDownloadEstimatedSecondsRemaining,
                   remaining.isFinite,
                   remaining >= 0 {
                    parts.append(t("осталось ≈ \(localizedModelDuration(remaining))",
                                   "≈ \(localizedModelDuration(remaining)) left"))
                }
                let summary = parts.joined(separator: " · ")
                let slow = (state.modelDownloadBytesPerSecond ?? .infinity) < 1_000_000
                if stalled || slow {
                    return "\(summary)\n\(localizedModelDownloadNetworkHint(stalled: stalled))"
                }
                return summary
            } else if state.modelDownloadPhase == "preparing"
                        || state.detail.hasPrefix("Preparing speech model") {
                let elapsed = state.modelDownloadProgressUpdatedAt
                    .map { max(0, Int((now - $0).rounded(.down))) }
                let elapsedText = elapsed.map {
                    t(" \($0) с", " \($0)s")
                } ?? ""
                return t(
                    "Файлы уже на Mac — это не скачивание. Подготавливаю модель для Neural Engine…\(elapsedText)\nОбычно 20–45 секунд. Не перезапускайте службу: ожидание начнётся заново.",
                    "The files are already on this Mac; this is not a download. Preparing the model for Neural Engine…\(elapsedText)\nUsually 20–45 seconds. Do not restart the service or the wait starts over."
                )
            } else if state.modelDownloadPhase == "recovering" {
                return t("Модель готова. Сохраняю незавершённую диктовку в историю…",
                         "The model is ready. Recovering an interrupted dictation into history…")
            } else if state.modelDownloadPhase == "audio" {
                return t("Модель готова. Подключаю микрофон и глобальные сочетания…",
                         "The model is ready. Starting the microphone and global shortcuts…")
            } else if state.modelDownloadPhase == "finishing" {
                return t("Все компоненты готовы. Завершаю запуск…",
                         "All components are ready. Finishing startup…")
            } else if state.detail.hasPrefix("Loading cached speech model") {
                return t("Модель уже на Mac. Загружаю её с диска — ничего не скачивается.",
                         "The model is already on this Mac. Loading it from disk; nothing is downloading.")
            } else if state.detail.hasPrefix("Loading speech model") {
                return t("Загружаю языковую модель…", "Loading speech model…")
            }
            return t("Запускаю службу диктовки…", "Starting dictation service…")
        case "needs_permissions": return t("Выдайте недостающие разрешения ниже.", "Grant the missing permissions below.")
        case "stopped": return t("Фоновая служба остановлена.", "The background service is stopped.")
        case "error": return t("Служба сообщила об ошибке: \(state.detail)", "Service error: \(state.detail)")
        default: return state.detail
        }
    }

    private func localizedModelByteCount(_ bytes: Int64) -> String {
        let value: Double
        let unit: String
        if bytes >= 1_000_000_000 {
            value = Double(bytes) / 1_000_000_000
            unit = t("ГБ", "GB")
        } else if bytes >= 1_000_000 {
            value = Double(bytes) / 1_000_000
            unit = t("МБ", "MB")
        } else {
            value = Double(bytes) / 1_000
            unit = t("КБ", "KB")
        }
        let digits = value < 10 ? 1 : 0
        return "\(localizedModelDecimal(value, digits: digits)) \(unit)"
    }

    private func localizedModelDownloadSpeed(_ bytesPerSecond: Double) -> String {
        let value: Double
        let unit: String
        if bytesPerSecond >= 1_000_000 {
            value = bytesPerSecond / 1_000_000
            unit = t("МБ/с", "MB/s")
        } else {
            value = bytesPerSecond / 1_000
            unit = t("КБ/с", "KB/s")
        }
        let digits = value < 10 ? 1 : 0
        return "\(localizedModelDecimal(value, digits: digits)) \(unit)"
    }

    private func localizedModelDuration(_ seconds: Double) -> String {
        let rounded = max(1, Int(seconds.rounded()))
        if rounded < 60 {
            return t("\(rounded) с", "\(rounded)s")
        }
        let minutes = rounded / 60
        let remainder = rounded % 60
        if remainder == 0 {
            return t("\(minutes) мин", "\(minutes)m")
        }
        return t("\(minutes) мин \(remainder) с", "\(minutes)m \(remainder)s")
    }

    private func localizedModelDecimal(_ value: Double, digits: Int) -> String {
        let result = String(format: "%.\(digits)f", value)
        return language == .russian ? result.replacingOccurrences(of: ".", with: ",") : result
    }

    private func localizedModelDownloadNetworkHint(stalled: Bool) -> String {
        if stalled {
            return t("Прогресс остановился. Включите или выключите VPN, попробуйте другой VPN либо сеть.",
                     "Progress has stopped. Toggle VPN, try another VPN, or switch networks.")
        }
        return t("Медленно? Включите или выключите VPN, попробуйте другой VPN либо сеть.",
                 "Slow? Toggle VPN, try another VPN, or switch networks.")
    }

    private func colorForStatus(_ raw: String) -> NSColor {
        switch raw {
        case "ready", "recording", "transcribing": return .systemGreen
        case "starting", "needs_permissions", "stopping": return .systemOrange
        case "error", "stopped": return .systemRed
        default: return .secondaryLabelColor
        }
    }

    private func permissionTitle(_ permission: Permission) -> String {
        switch permission {
        case .microphone: return t("Микрофон", "Microphone")
        case .accessibility: return t("Универсальный доступ", "Accessibility")
        case .inputMonitoring: return t("Мониторинг ввода", "Input Monitoring")
        }
    }

    private func permissionDetail(_ permission: Permission) -> String {
        switch permission {
        case .microphone:
            return t("Запись голоса только во время активной диктовки.",
                     "Lets the service hear your voice while dictation is active.")
        case .accessibility:
            return t("Поиск активного поля и вставка готового текста.",
                     "Lets the service find the active field and insert text.")
        case .inputMonitoring:
            return t("Глобальное распознавание выбранного сочетания клавиш.",
                     "Lets the service detect your shortcut globally.")
        }
    }

    private func localizedColorName(_ color: RecordingHUDAccentColor) -> String {
        guard language == .russian else { return color.displayName }
        switch color {
        case .red: return "Красный"
        case .orange: return "Оранжевый"
        case .pink: return "Розовый"
        case .purple: return "Фиолетовый"
        case .blue: return "Синий"
        case .cyan: return "Голубой"
        case .green: return "Зелёный"
        case .white: return "Белый"
        }
    }

    private func localizedBackgroundName(_ style: RecordingHUDBackgroundStyle) -> String {
        guard language == .russian else { return style.displayName }
        switch style {
        case .system: return "Как в системе"
        case .dark: return "Тёмный"
        case .light: return "Светлый"
        }
    }

    private func localizedHUDSizeName(_ size: RecordingHUDSize) -> String {
        guard language == .russian else { return size.displayName }
        switch size {
        case .compact: return "Компактная"
        case .standard: return "Обычная"
        case .large: return "Крупная"
        }
    }

    private func beginServiceOperation(_ operation: ControlPanelServiceOperation) {
        guard serviceOperation == nil else { return }
        serviceOperation = operation
        lastRenderFingerprint = ""
        refresh(force: true)
        let operationStartedAt = Date().timeIntervalSince1970

        Task { [weak self] in
            let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    switch operation {
                    case .starting:
                        try ShepotAgentService.installAndStart()
                    case .restarting:
                        try ShepotAgentService.restart()
                    case .stopping:
                        ShepotAgentService.stop()
                    }
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value

            guard let self else { return }
            if failure == nil {
                await self.waitForServiceResult(operation: operation, startedAt: operationStartedAt)
            }
            self.serviceOperation = nil
            self.lastRenderFingerprint = ""
            self.refresh(force: true)
            if let failure {
                self.showError(
                    title: self.t("Не удалось изменить состояние службы", "Service operation failed"),
                    detail: failure
                )
            }
        }
    }

    private func waitForServiceResult(operation: ControlPanelServiceOperation,
                                      startedAt: TimeInterval) async {
        for _ in 0..<80 {
            let state = AgentRuntimeStateStore.read()
            if operation == .stopping {
                if state?.status == "stopped" { return }
            } else if let state,
                      state.updatedAt >= startedAt,
                      ["ready", "error", "needs_permissions"].contains(state.status) {
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    @objc private func updateButtonClicked(_ sender: NSButton) {
        DistributedNotificationCenter.default().postNotificationName(
            CHECK_FOR_UPDATES_NOTIFICATION,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    @objc private func startAgentClicked(_ sender: NSButton) {
        settings.agentEnabled = true
        _ = settings.refreshFromDisk()
        beginServiceOperation(.starting)
    }

    @objc private func restartAgentClicked(_ sender: NSButton) {
        guard AgentRuntimeStateStore.read()?.status != "starting" else {
            refresh(force: true)
            return
        }
        settings.agentEnabled = true
        _ = settings.refreshFromDisk()
        beginServiceOperation(.restarting)
    }

    @objc private func stopAgentClicked(_ sender: NSButton) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = t("Остановить службу диктовки?", "Stop Dictation Service?")
        alert.informativeText = t("Хоткей перестанет работать, но история, модель и настройки сохранятся.",
                                  "The shortcut will stop, but history, model, and settings remain saved.")
        alert.addButton(withTitle: t("Оставить включённой", "Keep Running"))
        alert.addButton(withTitle: t("Остановить", "Stop Service"))
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        settings.agentEnabled = false
        _ = settings.refreshFromDisk()
        beginServiceOperation(.stopping)
    }

    @objc private func openSettingsClicked(_ sender: NSButton) {
        if let settingsWindow {
            refreshSettingsWindow()
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        settingsDraft = ControlPanelSettingsDraft(settings: settings)
        let visibleFrame = (window?.screen ?? NSScreen.main)?.visibleFrame
        let contentHeight = settingsWindowContentHeight(
            visibleScreenHeight: visibleFrame?.height
        )

        let settingsWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: contentHeight),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.title = t("Настройки Shepot", "Shepot Settings")
        settingsWindow.contentMinSize = NSSize(width: 680, height: contentHeight)
        settingsWindow.contentMaxSize = NSSize(width: 680, height: contentHeight)
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.delegate = self
        settingsWindow.contentView = makeSettingsContentView()
        if let mainWindow = window, let visibleFrame {
            let mainFrame = mainWindow.frame
            let preferredRight = mainFrame.maxX + 14
            let preferredLeft = mainFrame.minX - settingsWindow.frame.width - 14
            let x = preferredRight + settingsWindow.frame.width <= visibleFrame.maxX
                ? preferredRight
                : max(visibleFrame.minX, preferredLeft)
            let y = min(max(visibleFrame.minY,
                            mainFrame.maxY - settingsWindow.frame.height),
                        visibleFrame.maxY - settingsWindow.frame.height)
            settingsWindow.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            settingsWindow.center()
        }
        self.settingsWindow = settingsWindow
        settingsWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func recordDictationShortcutClicked(_ sender: NSButton) {
        guard serviceOperation == nil,
              let kind = ControlPanelShortcutKind(rawValue: sender.tag) else { return }
        if let hotkeyRecorder {
            hotkeyRecorder.present(relativeTo: settingsWindow)
            return
        }
        let state = AgentRuntimeStateStore.read()
        if state?.isRecording == true || state?.isTranscribing == true {
            showError(
                title: t("Сначала завершите диктовку", "Finish Dictation First"),
                detail: t("Сочетание нельзя менять во время записи или распознавания.",
                          "Shortcuts cannot be changed while recording or transcribing.")
            )
            return
        }
        if ShepotAgentService.isAgentRunning(), state?.isReady != true {
            showError(
                title: t("Служба ещё запускается", "Service Is Still Starting"),
                detail: t("Дождитесь статуса «Работает» и попробуйте изменить сочетание ещё раз.",
                          "Wait for the Running status, then try changing the shortcut again.")
            )
            return
        }

        DistributedNotificationCenter.default().postNotificationName(
            HOTKEY_CAPTURE_BEGIN_NOTIFICATION,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        let recorderTitle: String
        switch kind {
        case .dictation:
            recorderTitle = t("Новое сочетание для диктовки", "New Dictation Shortcut")
        case .alternateCompletion:
            recorderTitle = t("Дополнительное сочетание завершения", "Alternative Finish Shortcut")
        case .history:
            recorderTitle = t("Новое сочетание для истории", "New History Shortcut")
        }
        let recorder = HotkeyRecorderController(language: language,
                                                titleOverride: recorderTitle) { [weak self] selected in
            DistributedNotificationCenter.default().postNotificationName(
                HOTKEY_CAPTURE_END_NOTIFICATION,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            guard let self else { return }
            self.hotkeyRecorder = nil
            guard let selected else { return }
            var draft = self.settingsDraft ?? ControlPanelSettingsDraft(settings: self.settings)
            switch kind {
            case .dictation: draft.dictationHotkey = selected
            case .alternateCompletion: draft.alternateCompletionHotkey = selected
            case .history: draft.historyHotkey = selected
            }
            self.settingsDraft = draft
            self.refreshSettingsWindow()
        }
        hotkeyRecorder = recorder
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self, weak recorder] in
            guard self?.hotkeyRecorder === recorder else { return }
            recorder?.present(relativeTo: self?.settingsWindow)
        }
    }

    @objc private func selectInterfaceLanguage(_ sender: NSSegmentedControl) {
        settings.interfaceLanguage = sender.selectedSegment == 1 ? .english : .russian
        _ = settings.refreshFromDisk()
        DistributedNotificationCenter.default().postNotificationName(
            SETTINGS_CHANGED_NOTIFICATION,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        lastRenderFingerprint = ""
        refresh(force: true)
        refreshSettingsWindow()
    }

    @objc private func selectPrimaryCompletionBehavior(_ sender: NSSegmentedControl) {
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.primaryCompletionBehavior = sender.selectedSegment == 1 ? .insertAndEnter : .insert
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func toggleAlternateCompletion(_ sender: NSSwitch) {
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.alternateCompletionEnabled = sender.state == .on
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func toggleRemoveFinalPeriod(_ sender: NSSwitch) {
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.removeFinalPeriod = sender.state == .on
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func selectRecordingHUDRecordingColor(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let color = RecordingHUDAccentColor(rawValue: raw) else { return }
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.recordingColor = color
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func selectRecordingHUDTranscribingColor(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let color = RecordingHUDAccentColor(rawValue: raw) else { return }
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.transcribingColor = color
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func selectRecordingHUDBackgroundStyle(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let style = RecordingHUDBackgroundStyle(rawValue: raw) else { return }
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.backgroundStyle = style
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func selectEnterDelay(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let ms = Int(raw) else { return }
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.enterDelayMilliseconds = ms
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func selectInputDeviceDraft(_ sender: NSPopUpButton) {
        guard let preference = sender.selectedItem?.representedObject as? String else { return }
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.inputDevicePreference = preference
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func chooseAudioFileOutputDirectoryClicked(_ sender: NSButton) {
        guard let settingsWindow else { return }
        let draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        let panel = NSOpenPanel()
        panel.title = t("Папка для транскрипций", "Transcription Output Folder")
        panel.message = t("Готовые .txt-файлы будут сохраняться в эту папку.",
                          "Completed .txt files will be saved in this folder.")
        panel.prompt = t("Выбрать", "Choose")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: draft.audioFileTranscriptionOutputDirectory,
                                 isDirectory: true)
        panel.beginSheetModal(for: settingsWindow) { [weak self] response in
            Task { @MainActor in
                guard response == .OK,
                      let self,
                      let selected = panel.url else { return }
                var next = self.settingsDraft ?? ControlPanelSettingsDraft(settings: self.settings)
                next.audioFileTranscriptionOutputDirectory = selected.standardizedFileURL.path
                self.settingsDraft = next
                self.refreshSettingsWindow()
            }
        }
    }

    @objc private func selectRecordingHUDVisualStyle(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let style = RecordingHUDVisualStyle(rawValue: raw) else { return }
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.visualStyle = style
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func selectRecordingHUDSize(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let size = RecordingHUDSize(rawValue: raw) else { return }
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.hudSize = size
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func toggleHoldToDictate(_ sender: NSSwitch) {
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.triggerMode = sender.state == .on ? .hold : .toggle
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func toggleMenuBarVisibility(_ sender: NSSwitch) {
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.showInMenuBar = sender.state == .on
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func discardSettingsClicked(_ sender: NSButton) {
        settingsDraft = ControlPanelSettingsDraft(settings: settings)
        pendingAIKey = ""
        refreshSettingsWindow(captureFields: false)
    }

    @objc private func toggleAICleanupDraft(_ sender: NSSwitch) {
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.aiCleanupEnabled = sender.state == .on
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func aiCleanupBaseURLChanged(_ sender: NSTextField) {
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.aiCleanupBaseURL = sender.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func aiCleanupModelChanged(_ sender: NSTextField) {
        var draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        draft.aiCleanupModel = sender.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
        settingsDraft = draft
        refreshSettingsWindow()
    }

    @objc private func saveAIKeyClicked(_ sender: NSButton) {
        captureAISettingsFields()
        let key = pendingAIKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        do {
            try AIKeyStore.write(key)
            pendingAIKey = ""
            refreshSettingsWindow(captureFields: false)
        } catch {
            showError(
                title: t("Не удалось сохранить ключ", "Couldn’t Save Key"),
                detail: error.localizedDescription
            )
        }
    }

    @objc private func removeAIKeyClicked(_ sender: NSButton) {
        captureAISettingsFields()
        do {
            try AIKeyStore.delete()
            pendingAIKey = ""
            // Without a key every dictation would fail with noAPIKey — turn the feature off.
            settings.aiCleanupEnabled = false
            if var draft = settingsDraft {
                draft.aiCleanupEnabled = false
                settingsDraft = draft
            }
            DistributedNotificationCenter.default().postNotificationName(
                SETTINGS_CHANGED_NOTIFICATION,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            refreshSettingsWindow(captureFields: false)
        } catch {
            showError(
                title: t("Не удалось удалить ключ", "Couldn’t Remove Key"),
                detail: error.localizedDescription
            )
        }
    }

    @objc private func testAICleanupConnectionClicked(_ sender: NSButton) {
        captureAISettingsFields()
        let draft = settingsDraft ?? ControlPanelSettingsDraft(settings: settings)
        guard let key = AIKeyStore.read() else {
            showError(
                title: t("Нет API-ключа", "No API Key"),
                detail: t("Сначала сохраните API-ключ.", "Save an API key first.")
            )
            return
        }
        sender.isEnabled = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await AICleanupService.probeModels(baseURL: draft.aiCleanupBaseURL,
                                                            apiKey: key,
                                                            model: draft.aiCleanupModel)
            switch result {
            case .success:
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = t("Подключение успешно", "Connection OK")
                alert.informativeText = t("Сервер доступен, и выбранная модель найдена.",
                                          "The endpoint is reachable and the configured model is available.")
                alert.addButton(withTitle: t("ОК", "OK"))
                alert.runModal()
            case .failure(let error):
                self.showError(
                    title: t("Проверка не удалась", "Connection Failed"),
                    detail: self.aiCleanupProbeErrorMessage(error)
                )
            }
            self.refreshSettingsWindow()
        }
    }

    private func aiCleanupProbeErrorMessage(_ error: AICleanupError) -> String {
        switch error {
        case .noAPIKey:
            return t("API-ключ не сохранён.", "No API key is stored.")
        case .network(let underlying):
            return t("Ошибка сети: \(underlying.localizedDescription)",
                     "Network error: \(underlying.localizedDescription)")
        case .httpStatus(let code):
            return t("Сервер ответил с ошибкой HTTP \(code).",
                     "The endpoint returned HTTP \(code).")
        case .unexpectedResponse:
            return t("Сервер вернул неожиданный ответ.",
                     "The endpoint returned an unexpected response.")
        case .emptyResult:
            return t("Сервер вернул пустой ответ.", "The endpoint returned an empty response.")
        case .modelUnavailable(let model):
            return t("Модель \(model) недоступна для этого ключа.",
                     "Model \(model) is unavailable for this API key.")
        }
    }

    @objc private func openAIProviderDocsClicked(_ sender: NSButton) {
        if let url = URL(string: "https://console.groq.com/keys") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func saveSettingsClicked(_ sender: NSButton) {
        captureAISettingsFields()
        guard let draft = settingsDraft,
              settingsValidationMessage(draft) == nil else { return }
        let agentState = AgentRuntimeStateStore.read()
        guard agentState?.isRecording != true,
              agentState?.isTranscribing != true else {
            showError(
                title: t("Диктовка ещё не завершена", "Dictation Is Still Active"),
                detail: t("Завершите запись или распознавание, затем сохраните настройки.",
                          "Finish recording or transcription, then save the settings.")
            )
            return
        }
        settings.setConfiguredHotkey(draft.dictationHotkey)
        settings.speechModelProfile = draft.speechModelProfile
        settings.triggerMode = draft.triggerMode
        settings.setConfiguredEnterHotkey(draft.alternateCompletionHotkey)
        settings.setConfiguredHistoryHotkey(draft.historyHotkey)
        settings.primaryCompletionBehavior = draft.primaryCompletionBehavior
        settings.alternateCompletionEnabled = draft.alternateCompletionEnabled
        settings.enterDelayMilliseconds = draft.enterDelayMilliseconds
        settings.aiCleanupEnabled = draft.aiCleanupEnabled
        settings.aiCleanupBaseURL = draft.aiCleanupBaseURL
        settings.aiCleanupModel = draft.aiCleanupModel
        settings.inputDevice = draft.inputDevicePreference
        settings.audioFileTranscriptionOutputDirectory = draft.audioFileTranscriptionOutputDirectory
        settings.removeFinalPeriod = draft.removeFinalPeriod
        settings.recordingHUDVisualStyle = draft.visualStyle
        settings.notchGlowPalette = draft.notchPalette
        settings.recordingHUDRecordingColor = draft.recordingColor
        settings.recordingHUDTranscribingColor = draft.transcribingColor
        settings.recordingHUDBackgroundStyle = draft.backgroundStyle
        settings.recordingHUDSize = draft.hudSize
        settings.showInMenuBar = draft.showInMenuBar
        settings.agentEnabled = true
        _ = settings.refreshFromDisk()
        settingsDraft = ControlPanelSettingsDraft(settings: settings)
        DistributedNotificationCenter.default().postNotificationName(
            SETTINGS_CHANGED_NOTIFICATION,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        lastRenderFingerprint = ""
        refresh(force: true)
        settingsWindow?.performClose(sender)
    }

    private func captureAISettingsFields() {
        guard var draft = settingsDraft else { return }
        if let aiBaseURLField {
            draft.aiCleanupBaseURL = aiBaseURLField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let aiModelField {
            draft.aiCleanupModel = aiModelField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let aiKeyField {
            pendingAIKey = aiKeyField.stringValue
        }
        settingsDraft = draft
    }

    private func refreshSettingsWindow(captureFields: Bool = true) {
        guard let settingsWindow else { return }
        let previousOffset = settingsScrollView?.contentView.bounds.origin.y ?? 0
        if captureFields {
            captureAISettingsFields()
        }
        settingsWindow.contentView = makeSettingsContentView()
        settingsWindow.contentView?.layoutSubtreeIfNeeded()
        guard previousOffset > 0,
              let scroll = settingsScrollView,
              let document = scroll.documentView else { return }
        let maximumOffset = max(0, document.bounds.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(previousOffset, maximumOffset)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func resetPermissionsClicked(_ sender: NSButton) {
        guard serviceOperation == nil, !resettingPermissions, !localModelDownloads.isRunning else { return }
        let runtime = AgentRuntimeStateStore.read()
        guard runtime?.isRecording != true,
              runtime?.isTranscribing != true else {
            showError(
                title: t("Сначала завершите диктовку", "Finish Dictation First"),
                detail: t("Разрешения нельзя сбрасывать во время записи или транскрибации.",
                          "Permissions cannot be reset while recording or transcribing.")
            )
            return
        }

        let confirmation = NSAlert()
        confirmation.alertStyle = .critical
        confirmation.messageText = t("Сбросить разрешения Shepot?",
                                     "Reset Shepot Permissions?")
        confirmation.informativeText = t(
            "Микрофон, Универсальный доступ и Мониторинг ввода будут отозваны. Панель и служба перезапустятся, затем выдайте доступ заново. Используйте сброс только если разрешения не работают.",
            "Microphone, Accessibility, and Input Monitoring access will be revoked. The panel and service will restart; then grant access again. Use reset only to recover stuck permissions."
        )
        confirmation.addButton(withTitle: t("Отмена", "Cancel"))
        confirmation.addButton(withTitle: t("Сбросить", "Reset"))
        guard confirmation.runModal() == .alertSecondButtonReturn else { return }

        let confirmedRuntime = AgentRuntimeStateStore.read()
        guard confirmedRuntime?.isRecording != true, confirmedRuntime?.isTranscribing != true else {
            showError(title: t("Сначала завершите диктовку", "Finish Dictation First"),
                      detail: t("Запись началась, пока было открыто подтверждение. Сброс отменён.",
                                "Dictation started while confirmation was open. Reset cancelled."))
            return
        }

        resettingPermissions = true
        serviceOperation = .restarting
        refresh(force: true)
        Task { @MainActor [weak self, weak sender] in
            let failures = await Task.detached(priority: .userInitiated) {
                ShepotAgentService.stop()
                return Permissions.resetAll()
            }.value
            guard let self else { return }
            sender?.isEnabled = true
            self.permissionClickCount = [:]
            // TCC checks can retain process-local state after a reset. Wait for
            // this panel to exit before launching the sole installed app again.
            let relaunch = Process()
            relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
            relaunch.arguments = ["-c", """
                count=0
                while kill -0 "$1" 2>/dev/null; do
                    count=$((count + 1))
                    [ "$count" -lt 100 ] || exit 1
                    sleep 0.1
                done
                exec /usr/bin/open -a "$2" --args --permissions-reset-result "$3"
                """, "permission-recovery", String(getpid()), INSTALLED_APP_BUNDLE_PATH,
                failures.isEmpty ? "ok" : failures.joined(separator: ", ")]
            do {
                try relaunch.run()
                self.resettingPermissions = false
                NSApp.terminate(nil)
            } catch {
                self.resettingPermissions = false
                self.serviceOperation = nil
                self.refresh(force: true)
                self.showError(
                    title: self.t("Перезапустите Shepot", "Restart Shepot"),
                    detail: self.t("Сброс завершён, но панель не удалось перезапустить: \(error.localizedDescription). Не сброшены: \(failures.joined(separator: ", ")).",
                                   "Reset finished, but the panel could not restart: \(error.localizedDescription). Failed resets: \(failures.joined(separator: ", ")).")
                )
            }
        }
    }

    @objc private func grantPermissionClicked(_ sender: NSButton) {
        guard Permission.allCases.indices.contains(sender.tag) else { return }
        let permission = Permission.allCases[sender.tag]
        if Permissions.isGranted(permission) {
            permissionClickCount[permission] = nil
            refresh(force: true)
            return
        }

        let clicks = (permissionClickCount[permission] ?? 0) + 1
        permissionClickCount[permission] = clicks
        if clicks >= 2 {
            Permissions.openSettings(for: permission)
        } else {
            Permissions.request(permission)
        }
        refresh(force: true)
    }

    private func showError(title: String, detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: t("ОК", "OK"))
        alert.runModal()
    }
}
