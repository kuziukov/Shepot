import AppKit
import Observation
import SwiftUI

// MARK: - Control panel model
//
// State and actions behind the settings window. Every setting is written to
// `Settings` the moment it changes and the agent is told to reload — there is
// no draft and no Save button. Combinations the agent cannot run (conflicting
// shortcuts, a model that is not downloaded, an incomplete AI endpoint) are
// rejected at the control instead.

enum ControlPanelServiceOperation: String, Sendable {
    case starting
    case restarting
    case stopping
}

enum ControlPanelShortcutKind: Int, CaseIterable, Identifiable {
    case dictation = 0
    case alternateCompletion = 1
    case history = 2

    var id: Int { rawValue }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, dictation, models, text, appearance, about

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .dictation: return "mic"
        case .models: return "cpu"
        case .text: return "text.badge.checkmark"
        case .appearance: return "paintpalette"
        case .about: return "info.circle"
        }
    }
}

struct PanelAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

func hotkeysConflict(_ lhs: HotkeyChoice, _ rhs: HotkeyChoice) -> Bool {
    lhs.keycode == rhs.keycode && lhs.requiredModifiers == rhs.requiredModifiers
}

func hotkeyIsModifierPrefix(_ prefix: HotkeyChoice,
                            of shortcut: HotkeyChoice) -> Bool {
    guard prefix.isModifier,
          prefix.requiredModifiers.isEmpty,
          let prefixMask = prefix.modifierFlag else { return false }
    return shortcut.requiredModifiers.contains(prefixMask)
}

/// Sparkle's own preference key; the agent's updater reads and writes it.
private let SPARKLE_AUTOMATIC_CHECKS_KEY = "SUEnableAutomaticChecks"

@MainActor
@Observable
final class ControlPanelModel {
    @ObservationIgnored let settings: Settings
    @ObservationIgnored let downloads: LocalModelDownloads
    @ObservationIgnored weak var window: NSWindow?
    /// Self-tests turn this off so they never reconfigure a running agent.
    @ObservationIgnored var notifiesAgent = true
    @ObservationIgnored private var hotkeyRecorder: HotkeyRecorderController?
    @ObservationIgnored private var agentNotification: Task<Void, Never>?

    var selectedPane: SettingsPane = .general
    var alert: PanelAlert?
    var confirmingStop = false
    var confirmingPermissionReset = false
    var pendingModelRemoval: SpeechModelProfile?
    var pendingAIKey = ""

    /// Bumped on every write so computed settings re-read `Settings`.
    private(set) var settingsRevision = 0
    private(set) var downloadsRevision = 0
    private(set) var agentState: AgentRuntimeState?
    private(set) var agentRunning = false
    private(set) var appInstalled = true
    private(set) var granted: [Permission: Bool] = [:]
    private(set) var inputDevices: [AudioInputDevice] = []
    private(set) var hasAIKey = false
    private(set) var aiProbeRunning = false
    private(set) var exportingDiagnostics = false
    private(set) var recordingShortcut: ControlPanelShortcutKind?
    private(set) var permissionClickCount: [Permission: Int] = [:]
    var serviceOperation: ControlPanelServiceOperation?
    var resettingPermissions = false

    init(settings: Settings = .shared, downloads: LocalModelDownloads = LocalModelDownloads()) {
        self.settings = settings
        self.downloads = downloads
        downloads.onChange = { [weak self] in self?.downloadsRevision += 1 }
        refresh()
    }

    // MARK: Localization

    var language: InterfaceLanguage {
        get { _ = settingsRevision; return settings.interfaceLanguage }
        set { settings.interfaceLanguage = newValue; settingsDidChange() }
    }

    func t(_ russian: String, _ english: String) -> String {
        localizedText(russian, english, language: language)
    }

    // MARK: Refresh

    /// Polled by the app delegate; assigns only on change so SwiftUI does not
    /// re-render the whole window every tick.
    func refresh() {
        let state = AgentRuntimeStateStore.read()
        if state != agentState { agentState = state }
        let running = ShepotAgentService.isAgentRunning()
        if running != agentRunning { agentRunning = running }
        let installed = ShepotAgentService.isInstalled
        if installed != appInstalled { appInstalled = installed }
        let permissions = Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, Permissions.isGranted($0)) })
        if permissions != granted {
            granted = permissions
            permissionClickCount = permissionClickCount.filter { permissions[$0.key] != true }
        }
        let devices = availableAudioInputDevices()
        if devices != inputDevices { inputDevices = devices }
        let key = AIKeyStore.read() != nil
        if key != hasAIKey { hasAIKey = key }
    }

    private func settingsDidChange() {
        settingsRevision += 1
        _ = settings.refreshFromDisk()
        // Color pickers fire continuously while dragging; the agent reloads once.
        agentNotification?.cancel()
        agentNotification = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            self?.flushAgentNotification()
        }
    }

    /// Also called on quit so a change made just before closing still reaches the agent.
    func flushAgentNotification() {
        guard agentNotification != nil else { return }
        agentNotification?.cancel()
        agentNotification = nil
        postToAgent(SETTINGS_CHANGED_NOTIFICATION)
    }

    private func postToAgent(_ name: Notification.Name, userInfo: [AnyHashable: Any]? = nil) {
        guard notifiesAgent else { return }
        DistributedNotificationCenter.default().postNotificationName(
            name, object: nil, userInfo: userInfo, deliverImmediately: true)
    }

    var dictationInProgress: Bool {
        agentState?.isRecording == true || agentState?.isTranscribing == true
    }

    // MARK: Service

    var servicePresentation: (status: String, detail: String, color: Color) {
        let running = agentRunning
        let state = agentState
        if let operation = serviceOperation {
            if operation != .stopping, running, let state,
               state.status == "starting", state.modelDownloadPhase != nil {
                return (localizedStartupStatus(state), localizedServiceDetail(state), statusColor(state.status))
            }
            return (operationTitle(operation), operationDetail(operation), .blue)
        }
        if running, let state {
            if agentRunsOutsideLaunchd, ["ready", "recording", "transcribing"].contains(state.status) {
                return (t("Работает (запущено из Xcode)", "Running (started from Xcode)"),
                        t("Отладочная сборка. «Перезапустить» вернёт установленную версию из Applications.",
                          "Debug build. Restart switches back to the installed version in Applications."),
                        .green)
            }
            if ["ready", "recording", "transcribing"].contains(state.status) {
                return (t("Работает", "Running"),
                        t("Фоновая служба готова к диктовке.", "The background service is ready for dictation."),
                        .green)
            }
            if state.status == "starting" {
                return (localizedStartupStatus(state), localizedServiceDetail(state), statusColor(state.status))
            }
            return (displayStatus(state.status), localizedServiceDetail(state), statusColor(state.status))
        }
        if running {
            return (t("Запускается", "Starting"),
                    t("Фоновый процесс запущен и готовит модель.", "The background process is preparing the model."),
                    .orange)
        }
        if !appInstalled {
            return (t("Не установлено", "Not Installed"),
                    t("Служба запускается только из /Applications/Shepot.app. Из исходников установите её командой scripts/install-local.sh.",
                      "The service runs only from /Applications/Shepot.app. From source, install it with scripts/install-local.sh."),
                    .secondary)
        }
        return (settings.agentEnabled ? t("Остановлена", "Stopped") : t("Выключена", "Off"),
                t("Хоткей не работает, пока служба не запущена.",
                  "The shortcut is unavailable until the service starts."),
                settings.agentEnabled ? .red : .secondary)
    }

    /// nil = indeterminate; only meaningful while the agent is starting.
    var serviceProgress: Double?? {
        guard agentRunning, agentState?.status == "starting" else { return nil }
        return .some(agentState?.downloadProgressFraction)
    }

    var canRestartService: Bool { serviceOperation == nil && agentState?.status != "starting" }

    /// An agent run from Xcode is not a launchd job: Stop terminates it by
    /// pid, and Restart starts /Applications/Shepot.app in its place.
    var agentRunsOutsideLaunchd: Bool {
        agentRunning && agentState?.managedByLaunchd == false
    }

    func startService() {
        settings.agentEnabled = true
        _ = settings.refreshFromDisk()
        beginServiceOperation(.starting)
    }

    func restartService() {
        guard canRestartService else { return }
        settings.agentEnabled = true
        _ = settings.refreshFromDisk()
        beginServiceOperation(.restarting)
    }

    func stopService() {
        settings.agentEnabled = false
        _ = settings.refreshFromDisk()
        beginServiceOperation(.stopping)
    }

    func beginServiceOperation(_ operation: ControlPanelServiceOperation) {
        guard serviceOperation == nil else { return }
        serviceOperation = operation
        let startedAt = Date().timeIntervalSince1970
        Task { [weak self] in
            let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    switch operation {
                    case .starting: try ShepotAgentService.installAndStart()
                    case .restarting: try ShepotAgentService.restart()
                    case .stopping: ShepotAgentService.stop()
                    }
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            guard let self else { return }
            if failure == nil {
                await self.waitForServiceResult(operation: operation, startedAt: startedAt)
            }
            self.serviceOperation = nil
            self.refresh()
            if let failure {
                self.alert = PanelAlert(title: self.t("Не удалось изменить состояние службы",
                                                      "Service operation failed"),
                                        message: failure)
            }
        }
    }

    private func waitForServiceResult(operation: ControlPanelServiceOperation,
                                      startedAt: TimeInterval) async {
        for _ in 0..<80 {
            let state = AgentRuntimeStateStore.read()
            if operation == .stopping {
                if state?.status == "stopped" { return }
            } else if let state, state.updatedAt >= startedAt,
                      ["ready", "error", "needs_permissions"].contains(state.status) {
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    // MARK: Permissions

    var missingPermissions: [Permission] { Permission.allCases.filter { granted[$0] != true } }

    func grantPermission(_ permission: Permission) {
        guard granted[permission] != true else { return }
        let clicks = (permissionClickCount[permission] ?? 0) + 1
        permissionClickCount[permission] = clicks
        // The first click asks macOS; afterwards only the one matching pane opens.
        if clicks >= 2 {
            Permissions.openSettings(for: permission)
        } else {
            Permissions.request(permission)
        }
    }

    func permissionButtonTitle(_ permission: Permission) -> String {
        (permissionClickCount[permission] ?? 0) >= 1
            ? t("Открыть настройки", "Open Settings") : t("Разрешить", "Grant")
    }

    var canResetPermissions: Bool {
        serviceOperation == nil && !resettingPermissions && !downloads.isRunning && !dictationInProgress
    }

    /// Explicit, confirmed user action only: revokes TCC grants, then relaunches
    /// the installed app because TCC state is cached per process.
    func resetPermissions() {
        guard canResetPermissions, !dictationInProgress else {
            alert = PanelAlert(title: t("Сначала завершите диктовку", "Finish Dictation First"),
                               message: t("Разрешения нельзя сбрасывать во время записи или транскрибации.",
                                          "Permissions cannot be reset while recording or transcribing."))
            return
        }
        resettingPermissions = true
        serviceOperation = .restarting
        Task { [weak self] in
            let failures = await Task.detached(priority: .userInitiated) {
                ShepotAgentService.stop()
                return Permissions.resetAll()
            }.value
            guard let self else { return }
            self.permissionClickCount = [:]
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
                self.alert = PanelAlert(
                    title: self.t("Перезапустите Shepot", "Restart Shepot"),
                    message: self.t("Сброс завершён, но панель не удалось перезапустить: \(error.localizedDescription). Не сброшены: \(failures.joined(separator: ", ")).",
                                    "Reset finished, but the panel could not restart: \(error.localizedDescription). Failed resets: \(failures.joined(separator: ", ")).")
                )
            }
        }
    }

    var permissionResetNotice: String? {
        guard !missingPermissions.isEmpty,
              let index = CommandLine.arguments.firstIndex(of: "--permissions-reset-result"),
              CommandLine.arguments.indices.contains(index + 1) else { return nil }
        let result = CommandLine.arguments[index + 1]
        return result == "ok"
            ? t("Разрешения сброшены. Выдайте доступ заново.", "Permissions reset. Grant access again.")
            : t("Сброс выполнен не полностью: \(result).", "Reset incomplete: \(result).")
    }

    func permissionTitle(_ permission: Permission) -> String {
        switch permission {
        case .microphone: return t("Микрофон", "Microphone")
        case .accessibility: return t("Универсальный доступ", "Accessibility")
        case .inputMonitoring: return t("Мониторинг ввода", "Input Monitoring")
        }
    }

    func permissionDetail(_ permission: Permission) -> String {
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

    // MARK: General settings

    var automaticUpdateChecks: Bool {
        get {
            _ = settingsRevision
            return UserDefaults.standard.object(forKey: SPARKLE_AUTOMATIC_CHECKS_KEY) as? Bool
                ?? (Bundle.main.object(forInfoDictionaryKey: SPARKLE_AUTOMATIC_CHECKS_KEY) as? Bool ?? false)
        }
        set {
            // Written here so a stopped agent picks it up at launch; the
            // notification lets a running agent reschedule Sparkle now.
            UserDefaults.standard.set(newValue, forKey: SPARKLE_AUTOMATIC_CHECKS_KEY)
            settingsRevision += 1
            postToAgent(AUTOMATIC_UPDATE_CHECKS_NOTIFICATION, userInfo: ["enabled": newValue])
        }
    }

    func checkForUpdates() {
        postToAgent(CHECK_FOR_UPDATES_NOTIFICATION)
    }

    // MARK: Dictation settings

    func shortcut(_ kind: ControlPanelShortcutKind) -> HotkeyChoice {
        _ = settingsRevision
        switch kind {
        case .dictation: return settings.configuredHotkey
        case .alternateCompletion: return settings.configuredEnterHotkey
        case .history: return settings.configuredHistoryHotkey
        }
    }

    func shortcutName(_ kind: ControlPanelShortcutKind) -> String {
        localizedHotkeyName(shortcut(kind), language: language)
    }

    var holdToDictate: Bool {
        get { _ = settingsRevision; return settings.triggerMode == .hold }
        set { settings.triggerMode = newValue ? .hold : .toggle; settingsDidChange() }
    }

    var primaryCompletionBehavior: DictationCompletionBehavior {
        get { _ = settingsRevision; return settings.primaryCompletionBehavior }
        set { settings.primaryCompletionBehavior = newValue; settingsDidChange() }
    }

    var alternateCompletionEnabled: Bool {
        get { _ = settingsRevision; return settings.alternateCompletionEnabled }
        set {
            if newValue, let problem = shortcutConflict(alternateEnabled: true) {
                alert = PanelAlert(title: t("Сочетание уже занято", "Shortcut Already in Use"), message: problem)
                settingsRevision += 1
                return
            }
            settings.alternateCompletionEnabled = newValue
            settingsDidChange()
        }
    }

    static let enterDelayOptions = [0, 50, 80, 120, 200, 300]

    var enterDelayMilliseconds: Int {
        get { _ = settingsRevision; return settings.enterDelayMilliseconds }
        set { settings.enterDelayMilliseconds = newValue; settingsDidChange() }
    }

    var dictationLanguage: DictationLanguage {
        get { _ = settingsRevision; return settings.dictationLanguage }
        set { settings.dictationLanguage = newValue; settingsDidChange() }
    }

    /// "" follows the macOS input; otherwise a device UID.
    var inputDevicePreference: String {
        get {
            _ = settingsRevision
            let saved = settings.inputDevice
            return audioInputDevice(matching: saved, in: inputDevices)?.uid ?? saved
        }
        set { settings.inputDevice = newValue; settingsDidChange() }
    }

    var inputDeviceUnavailable: Bool {
        let preference = inputDevicePreference.trimmingCharacters(in: .whitespacesAndNewlines)
        return !preference.isEmpty && audioInputDevice(matching: preference, in: inputDevices) == nil
    }

    var muteWhileRecording: Bool {
        get { _ = settingsRevision; return settings.muteWhileRecording }
        set { settings.muteWhileRecording = newValue; settingsDidChange() }
    }

    var playFeedbackSounds: Bool {
        get { _ = settingsRevision; return settings.playFeedbackSounds }
        set { settings.playFeedbackSounds = newValue; settingsDidChange() }
    }

    var recentTranscriptLimit: RecentTranscriptLimit {
        get { _ = settingsRevision; return settings.recentTranscriptLimit }
        set { settings.recentTranscriptLimit = newValue; settingsDidChange() }
    }

    var audioFileOutputDirectory: String {
        _ = settingsRevision
        return settings.audioFileTranscriptionOutputDirectory
    }

    func chooseAudioFileOutputDirectory() {
        let panel = NSOpenPanel()
        panel.title = t("Папка для транскрипций", "Transcription Output Folder")
        panel.message = t("Готовые .txt-файлы будут сохраняться в эту папку.",
                          "Completed .txt files will be saved in this folder.")
        panel.prompt = t("Выбрать", "Choose")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: audioFileOutputDirectory, isDirectory: true)
        let apply: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let self, let selected = panel.url else { return }
            self.settings.audioFileTranscriptionOutputDirectory = selected.standardizedFileURL.path
            self.settingsDidChange()
        }
        if let window {
            panel.beginSheetModal(for: window) { response in MainActor.assumeIsolated { apply(response) } }
        } else {
            apply(panel.runModal())
        }
    }

    // MARK: Shortcut recording

    func recordShortcut(_ kind: ControlPanelShortcutKind) {
        guard serviceOperation == nil else { return }
        if let hotkeyRecorder {
            hotkeyRecorder.present(relativeTo: window)
            return
        }
        if dictationInProgress {
            alert = PanelAlert(title: t("Сначала завершите диктовку", "Finish Dictation First"),
                               message: t("Сочетание нельзя менять во время записи или распознавания.",
                                          "Shortcuts cannot be changed while recording or transcribing."))
            return
        }
        if agentRunning, agentState?.isReady != true {
            alert = PanelAlert(title: t("Служба ещё запускается", "Service Is Still Starting"),
                               message: t("Дождитесь статуса «Работает» и попробуйте изменить сочетание ещё раз.",
                                          "Wait for the Running status, then try changing the shortcut again."))
            return
        }
        // The agent pauses its own hotkey tap while the recorder listens.
        postToAgent(HOTKEY_CAPTURE_BEGIN_NOTIFICATION)
        let title: String
        switch kind {
        case .dictation: title = t("Новое сочетание для диктовки", "New Dictation Shortcut")
        case .alternateCompletion: title = t("Дополнительное сочетание завершения", "Alternative Finish Shortcut")
        case .history: title = t("Новое сочетание для истории", "New History Shortcut")
        }
        recordingShortcut = kind
        let recorder = HotkeyRecorderController(language: language, titleOverride: title) { [weak self] selected in
            guard let self else { return }
            self.postToAgent(HOTKEY_CAPTURE_END_NOTIFICATION)
            self.hotkeyRecorder = nil
            self.recordingShortcut = nil
            guard let selected else { return }
            self.applyShortcut(selected, to: kind)
        }
        hotkeyRecorder = recorder
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self, weak recorder] in
            guard let self, self.hotkeyRecorder === recorder else { return }
            recorder?.present(relativeTo: self.window)
        }
    }

    func cancelShortcutRecording() {
        hotkeyRecorder?.cancel()
        hotkeyRecorder = nil
        recordingShortcut = nil
    }

    @discardableResult
    func applyShortcut(_ choice: HotkeyChoice, to kind: ControlPanelShortcutKind) -> Bool {
        var dictation = shortcut(.dictation)
        var alternate = shortcut(.alternateCompletion)
        var history = shortcut(.history)
        switch kind {
        case .dictation: dictation = choice
        case .alternateCompletion: alternate = choice
        case .history: history = choice
        }
        if let problem = shortcutConflict(dictation: dictation, alternate: alternate, history: history,
                                          alternateEnabled: alternateCompletionEnabled) {
            alert = PanelAlert(title: t("Сочетание уже занято", "Shortcut Already in Use"), message: problem)
            return false
        }
        switch kind {
        case .dictation: settings.setConfiguredHotkey(choice)
        case .alternateCompletion: settings.setConfiguredEnterHotkey(choice)
        case .history: settings.setConfiguredHistoryHotkey(choice)
        }
        settingsDidChange()
        return true
    }

    func shortcutConflict(dictation: HotkeyChoice? = nil,
                          alternate: HotkeyChoice? = nil,
                          history: HotkeyChoice? = nil,
                          alternateEnabled: Bool) -> String? {
        let dictation = dictation ?? shortcut(.dictation)
        let alternate = alternate ?? shortcut(.alternateCompletion)
        let history = history ?? shortcut(.history)
        let shortcuts = alternateEnabled ? [dictation, alternate, history] : [dictation, history]
        for first in shortcuts.indices {
            for second in shortcuts.indices where second > first {
                if hotkeysConflict(shortcuts[first], shortcuts[second]) {
                    return t("Сочетания для диктовки, завершения и истории должны отличаться.",
                             "Dictation, finish, and history shortcuts must be different.")
                }
                if hotkeyIsModifierPrefix(shortcuts[first], of: shortcuts[second])
                    || hotkeyIsModifierPrefix(shortcuts[second], of: shortcuts[first]) {
                    return t("Одна активная комбинация не должна быть частью другой.",
                             "One active shortcut cannot be a prefix of another.")
                }
            }
        }
        return nil
    }

    func completionBehaviorName(_ behavior: DictationCompletionBehavior) -> String {
        switch behavior {
        case .insert: return t("Вставить", "Insert")
        case .insertAndEnter: return t("Вставить + Enter", "Insert + Enter")
        }
    }

    func dictationLanguageName(_ value: DictationLanguage) -> String {
        guard language == .russian else { return DICTATION_LANGUAGE_DISPLAY[value] ?? value.rawValue }
        switch value {
        case .auto: return "Автоопределение"
        case .english: return "Английский"
        case .spanish: return "Испанский"
        case .french: return "Французский"
        case .german: return "Немецкий"
        case .italian: return "Итальянский"
        case .portuguese: return "Португальский"
        case .romanian: return "Румынский"
        case .polish: return "Польский"
        case .czech: return "Чешский"
        case .slovak: return "Словацкий"
        case .slovenian: return "Словенский"
        case .croatian: return "Хорватский"
        case .bosnian: return "Боснийский"
        case .russian: return "Русский"
        case .ukrainian: return "Украинский"
        case .belarusian: return "Белорусский"
        case .bulgarian: return "Болгарский"
        case .serbian: return "Сербский"
        }
    }

    func recentTranscriptLimitName(_ value: RecentTranscriptLimit) -> String {
        guard language == .russian else { return RECENT_TRANSCRIPT_LIMIT_DISPLAY[value] ?? value.rawValue }
        switch value {
        case .off: return "Не хранить"
        case .last1: return "Последнюю"
        case .last5: return "Последние 5"
        case .last10: return "Последние 10"
        }
    }

    // MARK: Text settings

    var removeFillerWords: Bool {
        get { _ = settingsRevision; return settings.removeFillerWords }
        set { settings.removeFillerWords = newValue; settingsDidChange() }
    }

    var removeFinalPeriod: Bool {
        get { _ = settingsRevision; return settings.removeFinalPeriod }
        set { settings.removeFinalPeriod = newValue; settingsDidChange() }
    }

    var pasteSuffix: PasteSuffix {
        get { _ = settingsRevision; return settings.pasteSuffix }
        set { settings.pasteSuffix = newValue; settingsDidChange() }
    }

    func pasteSuffixName(_ value: PasteSuffix) -> String {
        switch value {
        case .appendSpace: return t("Пробел", "Space")
        case .none: return t("Ничего", "Nothing")
        case .appendNewline: return t("Новая строка", "New line")
        }
    }

    var corrections: [TranscriptCorrection] {
        _ = settingsRevision
        return settings.transcriptCorrections
    }

    func addCorrection(source: String, replacement: String) {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return }
        var next = settings.transcriptCorrections.filter {
            $0.source.localizedCaseInsensitiveCompare(source) != .orderedSame
        }
        next.append(TranscriptCorrection(source: source, replacement: replacement))
        settings.transcriptCorrections = normalizedTranscriptCorrections(next)
        settingsDidChange()
    }

    func removeCorrection(_ correction: TranscriptCorrection) {
        settings.transcriptCorrections = settings.transcriptCorrections.filter { $0 != correction }
        settingsDidChange()
    }

    // MARK: AI cleanup

    var aiCleanupEnabled: Bool {
        get { _ = settingsRevision; return settings.aiCleanupEnabled && hasAIKey }
        set {
            if newValue, let problem = aiConfigurationProblem(baseURL: aiCleanupBaseURL, model: aiCleanupModel) {
                alert = PanelAlert(title: t("AI-чистка не настроена", "AI Cleanup Is Not Set Up"), message: problem)
                settingsRevision += 1
                return
            }
            settings.aiCleanupEnabled = newValue && hasAIKey
            settingsDidChange()
        }
    }

    var aiCleanupBaseURL: String {
        _ = settingsRevision
        return settings.aiCleanupBaseURL
    }

    var aiCleanupModel: String {
        _ = settingsRevision
        return settings.aiCleanupModel
    }

    /// Text fields commit here; an invalid value is kept out of `Settings`
    /// while cleanup is enabled so dictation never hits a broken endpoint.
    func commitAICleanupEndpoint(baseURL: String, model: String) {
        let baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard baseURL != settings.aiCleanupBaseURL || model != settings.aiCleanupModel else { return }
        if settings.aiCleanupEnabled, let problem = aiConfigurationProblem(baseURL: baseURL, model: model) {
            alert = PanelAlert(title: t("Адрес не сохранён", "Endpoint Not Saved"), message: problem)
            settingsRevision += 1
            return
        }
        settings.aiCleanupBaseURL = baseURL
        settings.aiCleanupModel = model
        settingsDidChange()
    }

    private func aiConfigurationProblem(baseURL: String, model: String) -> String? {
        switch aiCleanupConfigurationIssue(enabled: true, baseURL: baseURL, model: model) {
        case .baseURL:
            return t("Для AI-чистки нужен корректный HTTPS-адрес сервера.",
                     "AI cleanup requires a valid HTTPS endpoint.")
        case .model:
            return t("Укажите корректное имя модели для AI-чистки.",
                     "Enter a valid model name for AI cleanup.")
        case nil:
            return nil
        }
    }

    func saveAIKey() {
        let key = pendingAIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        do {
            try AIKeyStore.write(key)
            pendingAIKey = ""
            refresh()
        } catch {
            alert = PanelAlert(title: t("Не удалось сохранить ключ", "Couldn’t Save Key"),
                               message: error.localizedDescription)
        }
    }

    func removeAIKey() {
        do {
            try AIKeyStore.delete()
            pendingAIKey = ""
            // Without a key every dictation would fail with noAPIKey.
            settings.aiCleanupEnabled = false
            refresh()
            settingsDidChange()
        } catch {
            alert = PanelAlert(title: t("Не удалось удалить ключ", "Couldn’t Remove Key"),
                               message: error.localizedDescription)
        }
    }

    func testAIConnection() {
        guard let key = AIKeyStore.read() else {
            alert = PanelAlert(title: t("Нет API-ключа", "No API Key"),
                               message: t("Сначала сохраните API-ключ.", "Save an API key first."))
            return
        }
        aiProbeRunning = true
        let baseURL = aiCleanupBaseURL
        let model = aiCleanupModel
        Task { [weak self] in
            let result = await AICleanupService.probeModels(baseURL: baseURL, apiKey: key, model: model)
            guard let self else { return }
            self.aiProbeRunning = false
            switch result {
            case .success:
                self.alert = PanelAlert(title: self.t("Подключение успешно", "Connection OK"),
                                        message: self.t("Сервер доступен, и выбранная модель найдена.",
                                                        "The endpoint is reachable and the configured model is available."))
            case .failure(let error):
                self.alert = PanelAlert(title: self.t("Проверка не удалась", "Connection Failed"),
                                        message: self.aiCleanupProbeErrorMessage(error))
            }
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
            return t("Сервер ответил с ошибкой HTTP \(code).", "The endpoint returned HTTP \(code).")
        case .unexpectedResponse:
            return t("Сервер вернул неожиданный ответ.", "The endpoint returned an unexpected response.")
        case .emptyResult:
            return t("Сервер вернул пустой ответ.", "The endpoint returned an empty response.")
        case .modelUnavailable(let model):
            return t("Модель \(model) недоступна для этого ключа.",
                     "Model \(model) is unavailable for this API key.")
        }
    }

    // MARK: Appearance

    var visualStyle: RecordingHUDVisualStyle {
        get { _ = settingsRevision; return settings.recordingHUDVisualStyle }
        set { settings.recordingHUDVisualStyle = newValue; settingsDidChange() }
    }

    var showRecordingWaveform: Bool {
        get { _ = settingsRevision; return settings.showRecordingWaveform }
        set { settings.showRecordingWaveform = newValue; settingsDidChange() }
    }

    var hudSize: RecordingHUDSize {
        get { _ = settingsRevision; return settings.recordingHUDSize }
        set { settings.recordingHUDSize = newValue; settingsDidChange() }
    }

    var recordingColor: RecordingHUDAccentColor {
        get { _ = settingsRevision; return settings.recordingHUDRecordingColor }
        set { settings.recordingHUDRecordingColor = newValue; settingsDidChange() }
    }

    var transcribingColor: RecordingHUDAccentColor {
        get { _ = settingsRevision; return settings.recordingHUDTranscribingColor }
        set { settings.recordingHUDTranscribingColor = newValue; settingsDidChange() }
    }

    var backgroundStyle: RecordingHUDBackgroundStyle {
        get { _ = settingsRevision; return settings.recordingHUDBackgroundStyle }
        set { settings.recordingHUDBackgroundStyle = newValue; settingsDidChange() }
    }

    var notchPalette: NotchGlowPalette {
        _ = settingsRevision
        return settings.notchGlowPalette
    }

    func setPaletteColor(_ index: Int, to color: NSColor) {
        var palette = settings.notchGlowPalette
        guard palette.colors.indices.contains(index) else { return }
        palette.colors[index] = NotchGlowColor(color: color)
        settings.notchGlowPalette = palette
        settingsDidChange()
    }

    func resetPalette() {
        settings.notchGlowPalette = .standard
        settingsDidChange()
    }

    func colorName(_ color: RecordingHUDAccentColor) -> String {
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

    func backgroundName(_ style: RecordingHUDBackgroundStyle) -> String {
        guard language == .russian else { return style.displayName }
        switch style {
        case .system: return "Как в системе"
        case .dark: return "Тёмный"
        case .light: return "Светлый"
        }
    }

    func hudSizeName(_ size: RecordingHUDSize) -> String {
        guard language == .russian else { return size.displayName }
        switch size {
        case .compact: return "Компактная"
        case .standard: return "Обычная"
        case .large: return "Крупная"
        }
    }

    // MARK: Speech models

    var activeModel: SpeechModelProfile {
        _ = settingsRevision
        return settings.speechModelProfile
    }

    func isInstalled(_ profile: SpeechModelProfile) -> Bool {
        _ = downloadsRevision
        return !profile.isExperimental || LocalSpeechPaths.isInstalled(profile)
    }

    /// Switches only to a model that is on disk; the agent reloads it.
    @discardableResult
    func useModel(_ profile: SpeechModelProfile) -> Bool {
        guard profile != activeModel, isInstalled(profile), !downloads.removing else { return false }
        settings.speechModelProfile = profile
        settingsDidChange()
        return true
    }

    func canStartDownload(_ profile: SpeechModelProfile) -> Bool {
        _ = downloadsRevision
        return profile.isExperimental && !downloads.isRunning && profile != activeModel
    }

    func download(_ profile: SpeechModelProfile) {
        guard canStartDownload(profile) else { return }
        log("local model download clicked: \(profile.rawValue), running=\(downloads.isRunning)")
        DownloadDiagnostics.shared.record(.click, model: profile)
        downloads.start(profile)
        downloadsRevision += 1
        DownloadDiagnostics.shared.record(.ui, model: profile, visible: true, enabled: false)
    }

    func cancelDownload() {
        downloads.cancel()
        downloadsRevision += 1
    }

    func removeModel(_ profile: SpeechModelProfile) {
        guard profile != activeModel, !downloads.isRunning else { return }
        downloads.remove(profile, active: activeModel)
        downloadsRevision += 1
    }

    func modelDetail(_ profile: SpeechModelProfile) -> String {
        switch profile {
        case .whisperLargeV3: return t("Около 3 ГБ · MLX / GPU · многоязычная", "About 3 GB · MLX / GPU · multilingual")
        case .whisperTurbo: return t("Около 1,6 ГБ · MLX / GPU · многоязычная", "About 1.6 GB · MLX / GPU · multilingual")
        case .qwenSmall: return t("Около 1 ГБ · MLX / GPU · русский и другие языки", "About 1 GB · MLX / GPU · Russian and other languages")
        case .qwenLarge: return t("Около 2,5 ГБ · MLX / GPU · русский и другие языки", "About 2.5 GB · MLX / GPU · Russian and other languages")
        case .gigaAM: return t("Около 1 ГБ · CPU · русский язык", "About 1 GB · CPU · Russian")
        default: return t("Около 460 МБ · Neural Engine · 25 языков", "About 460 MB · Neural Engine · 25 languages")
        }
    }

    var downloadingModel: SpeechModelProfile? {
        _ = downloadsRevision
        return downloads.isRunning || downloads.failure != nil ? downloads.profile : nil
    }

    var downloadProgress: Double? {
        _ = downloadsRevision
        guard downloads.isRunning, let total = downloads.message?.total, total > 0 else { return nil }
        return Double(downloads.message?.downloaded ?? 0) / Double(total)
    }

    func downloadButtonTitle(_ profile: SpeechModelProfile) -> String {
        _ = downloadsRevision
        if downloads.isRunning, downloads.profile == profile {
            if downloads.isCancelling { return t("Отменяю…", "Cancelling…") }
            if downloads.removing { return t("Удаляю…", "Removing…") }
            switch downloads.message?.phase {
            case "downloading", "interpreter", "runtime-download": return t("Скачиваю…", "Downloading…")
            case "listing", "verifying", "runtime-imports", "runtime-verifying": return t("Проверяю…", "Checking…")
            default: return t("Подготовка…", "Preparing…")
            }
        }
        if downloads.profile == profile, downloads.failure != nil { return t("Повторить", "Retry") }
        return t("Скачать", "Download")
    }

    func downloadFailureText() -> String {
        switch downloads.failureCategory {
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

    var downloadStatusText: String {
        _ = downloadsRevision
        let update = downloads.message
        let status: String
        if downloads.failure != nil {
            status = downloadFailureText()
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
            case "ready": status = t("Готова к выбору", "Ready to select")
            default:
                status = String(format: "%.0f / %.0f MB · %.1f MB/s",
                                Double(update?.downloaded ?? 0) / 1_000_000,
                                Double(update?.total ?? 0) / 1_000_000,
                                (update?.speed ?? 0) / 1_000_000)
            }
        }
        let elapsed = downloads.isRunning ? t(" · \(downloads.elapsedSeconds) с", " · \(downloads.elapsedSeconds) s") : ""
        var waiting = ""
        if downloads.waitingForProgress && !downloads.isCancelling && !downloads.removing {
            let seconds = downloads.secondsWithoutProgress
            waiting = t("\nНет нового прогресса \(seconds) с на этом этапе. Это ещё не означает сбой. Можно отменить операцию и повторить попытку.",
                        "\nNo new progress for \(seconds) s at this stage. This does not necessarily mean a failure. You can cancel and retry.")
        }
        return status + elapsed + waiting
    }

    // MARK: Diagnostics

    func exportDiagnostics() {
        guard !exportingDiagnostics else { return }
        exportingDiagnostics = true
        let version = currentBundleVersion()
        let build = currentBundleBuild()
        DownloadDiagnostics.shared.record(.export)
        Task { [weak self] in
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
                self?.alert = PanelAlert(title: self?.t("Не удалось создать файл", "Could Not Export Logs") ?? "",
                                         message: error.localizedDescription)
            }
            self?.exportingDiagnostics = false
        }
    }

    // MARK: Status text

    private func statusColor(_ raw: String) -> Color {
        switch raw {
        case "ready", "recording", "transcribing": return .green
        case "starting", "needs_permissions", "stopping": return .orange
        case "error", "stopped": return .red
        default: return .secondary
        }
    }

    private func displayStatus(_ raw: String) -> String {
        switch raw {
        case "ready", "recording", "transcribing": return t("Работает", "Running")
        case "starting": return t("Запускается", "Starting")
        case "needs_permissions": return t("Нужен доступ", "Needs Access")
        case "error": return t("Ошибка", "Error")
        case "stopping": return t("Останавливается", "Stopping")
        case "stopped": return t("Остановлена", "Stopped")
        default: return raw.capitalized
        }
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
            return t("Подключаю глобальный хоткей и локальную модель. Обычно 1–3 секунды; при первой загрузке дольше.",
                     "Enabling the global shortcut and local model. Usually 1–3 seconds; the first download takes longer.")
        case .restarting:
            return t("Диктовка временно недоступна, пока запускается новый процесс службы.",
                     "Dictation is temporarily unavailable while the new service process starts.")
        case .stopping:
            return t("Хоткей перестанет работать, но настройки и история сохранятся.",
                     "The shortcut will stop; settings and history remain saved.")
        }
    }

    private func localizedStartupStatus(_ state: AgentRuntimeState) -> String {
        switch state.modelDownloadPhase {
        case "checking", "listing": return t("Проверяю модель", "Checking model")
        case "downloading":
            return (state.modelDownloadTotalBytes ?? 0) > 0
                ? t("Скачиваю модель", "Downloading model")
                : t("Загружаю локальную модель", "Loading local model")
        case "preparing": return t("Готовлю Neural Engine", "Preparing Neural Engine")
        case "recovering": return t("Восстанавливаю диктовку", "Recovering dictation")
        case "audio": return t("Подключаю микрофон", "Starting microphone")
        case "finishing": return t("Почти готово", "Almost ready")
        default: return t("Запускаю службу", "Starting service")
        }
    }

    private func localizedServiceDetail(_ state: AgentRuntimeState) -> String {
        switch state.status {
        case "ready", "recording", "transcribing":
            return t("Фоновая служба готова к диктовке.", "The background service is ready for dictation.")
        case "starting":
            let now = Date().timeIntervalSince1970
            let stalled = speechModelNetworkProgressIsStalled(
                phase: state.modelDownloadPhase,
                progressUpdatedAt: state.modelDownloadProgressUpdatedAt,
                now: now
            )
            switch state.modelDownloadPhase {
            case "checking":
                return t("Сначала ищу модель на этом Mac. Если локальные файлы целы, ничего скачиваться не будет.",
                         "Looking for the model on this Mac first. Nothing will download when the local files are intact.")
            case "listing":
                let title = t("Проверяю наличие и целостность файлов модели…",
                              "Checking model file availability and integrity…")
                return stalled ? "\(title)\n\(networkHint(stalled: true))" : title
            case "downloading":
                guard let downloaded = state.modelDownloadedBytes, let total = state.modelDownloadTotalBytes else {
                    return t("Загружаю языковую модель…", "Loading speech model…")
                }
                var parts = [t("Скачано \(byteCount(downloaded)) из \(byteCount(total))",
                               "Downloaded \(byteCount(downloaded)) of \(byteCount(total))")]
                if stalled {
                    parts.append(t("0 КБ/с", "0 KB/s"))
                } else if let speed = state.modelDownloadBytesPerSecond, speed > 0 {
                    parts.append(downloadSpeed(speed))
                } else {
                    parts.append(t("измеряю скорость…", "measuring speed…"))
                }
                if !stalled, let remaining = state.modelDownloadEstimatedSecondsRemaining,
                   remaining.isFinite, remaining >= 0 {
                    parts.append(t("осталось ≈ \(duration(remaining))", "≈ \(duration(remaining)) left"))
                }
                let summary = parts.joined(separator: " · ")
                let slow = (state.modelDownloadBytesPerSecond ?? .infinity) < 1_000_000
                return stalled || slow ? "\(summary)\n\(networkHint(stalled: stalled))" : summary
            case "preparing":
                let elapsed = state.modelDownloadProgressUpdatedAt.map { max(0, Int((now - $0).rounded(.down))) }
                let elapsedText = elapsed.map { t(" \($0) с", " \($0)s") } ?? ""
                return t("Файлы уже на Mac — это не скачивание. Подготавливаю модель для Neural Engine…\(elapsedText)\nОбычно 20–45 секунд. Не перезапускайте службу: ожидание начнётся заново.",
                         "The files are already on this Mac; this is not a download. Preparing the model for Neural Engine…\(elapsedText)\nUsually 20–45 seconds. Do not restart the service or the wait starts over.")
            case "recovering":
                return t("Модель готова. Сохраняю незавершённую диктовку в историю…",
                         "The model is ready. Recovering an interrupted dictation into history…")
            case "audio":
                return t("Модель готова. Подключаю микрофон и глобальные сочетания…",
                         "The model is ready. Starting the microphone and global shortcuts…")
            case "finishing":
                return t("Все компоненты готовы. Завершаю запуск…", "All components are ready. Finishing startup…")
            default:
                if state.detail.hasPrefix("Loading cached speech model") {
                    return t("Модель уже на Mac. Загружаю её с диска — ничего не скачивается.",
                             "The model is already on this Mac. Loading it from disk; nothing is downloading.")
                }
                if state.detail.hasPrefix("Loading speech model") {
                    return t("Загружаю языковую модель…", "Loading speech model…")
                }
                return t("Запускаю службу диктовки…", "Starting dictation service…")
            }
        case "needs_permissions": return t("Выдайте недостающие разрешения ниже.", "Grant the missing permissions below.")
        case "stopped": return t("Фоновая служба остановлена.", "The background service is stopped.")
        case "error": return t("Служба сообщила об ошибке: \(state.detail)", "Service error: \(state.detail)")
        default: return state.detail
        }
    }

    private func byteCount(_ bytes: Int64) -> String {
        let (value, unit): (Double, String)
        if bytes >= 1_000_000_000 {
            (value, unit) = (Double(bytes) / 1_000_000_000, t("ГБ", "GB"))
        } else if bytes >= 1_000_000 {
            (value, unit) = (Double(bytes) / 1_000_000, t("МБ", "MB"))
        } else {
            (value, unit) = (Double(bytes) / 1_000, t("КБ", "KB"))
        }
        return "\(decimal(value, digits: value < 10 ? 1 : 0)) \(unit)"
    }

    private func downloadSpeed(_ bytesPerSecond: Double) -> String {
        let (value, unit) = bytesPerSecond >= 1_000_000
            ? (bytesPerSecond / 1_000_000, t("МБ/с", "MB/s"))
            : (bytesPerSecond / 1_000, t("КБ/с", "KB/s"))
        return "\(decimal(value, digits: value < 10 ? 1 : 0)) \(unit)"
    }

    private func duration(_ seconds: Double) -> String {
        let rounded = max(1, Int(seconds.rounded()))
        if rounded < 60 { return t("\(rounded) с", "\(rounded)s") }
        let minutes = rounded / 60
        let remainder = rounded % 60
        if remainder == 0 { return t("\(minutes) мин", "\(minutes)m") }
        return t("\(minutes) мин \(remainder) с", "\(minutes)m \(remainder)s")
    }

    private func decimal(_ value: Double, digits: Int) -> String {
        let result = String(format: "%.\(digits)f", value)
        return language == .russian ? result.replacingOccurrences(of: ".", with: ",") : result
    }

    private func networkHint(stalled: Bool) -> String {
        stalled
            ? t("Прогресс остановился. Включите или выключите VPN, попробуйте другой VPN либо сеть.",
                "Progress has stopped. Toggle VPN, try another VPN, or switch networks.")
            : t("Медленно? Включите или выключите VPN, попробуйте другой VPN либо сеть.",
                "Slow? Toggle VPN, try another VPN, or switch networks.")
    }
}
