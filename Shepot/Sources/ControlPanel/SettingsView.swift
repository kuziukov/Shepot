import AppKit
import SwiftUI

// MARK: - Settings window
//
// One window in the style of System Settings: a sidebar of panes and a
// grouped form per pane. All state and actions live in ControlPanelModel.

struct SettingsView: View {
    @Bindable var model: ControlPanelModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.selectedPane },
                                    set: { if let pane = $0 { model.selectedPane = pane } })) {
                ForEach(SettingsPane.allCases) { pane in
                    Label(title(pane), systemImage: pane.symbol).tag(pane)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            Group {
                switch model.selectedPane {
                case .general: GeneralPane(model: model)
                case .dictation: DictationPane(model: model)
                case .models: ModelsPane(model: model)
                case .text: TextPane(model: model)
                case .appearance: AppearancePane(model: model)
                case .about: AboutPane(model: model)
                }
            }
            .navigationTitle(title(model.selectedPane))
        }
        .alert(item: $model.alert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message),
                  dismissButton: .default(Text(model.t("ОК", "OK"))))
        }
    }

    private func title(_ pane: SettingsPane) -> String {
        switch pane {
        case .general: return model.t("Основные", "General")
        case .dictation: return model.t("Диктовка", "Dictation")
        case .models: return model.t("Модели", "Models")
        case .text: return model.t("Текст", "Text")
        case .appearance: return model.t("Внешний вид", "Appearance")
        case .about: return model.t("О программе", "About")
        }
    }
}

/// Title with a secondary explanation, as System Settings shows it.
private struct SettingLabel: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - General

private struct GeneralPane: View {
    @Bindable var model: ControlPanelModel

    var body: some View {
        Form {
            Section(model.t("Служба диктовки", "Dictation Service")) {
                ServiceStatusRow(model: model)
                Toggle(isOn: $model.launchAtLogin) {
                    SettingLabel(title: model.t("Открывать при входе", "Open at Login"),
                                 detail: model.launchAtLoginDetail)
                }
                .disabled(!LoginItem.canChange)
                if model.loginItemStatus == .requiresApproval {
                    LabeledContent {
                        Button(model.t("Открыть «Объекты входа»", "Open Login Items")) {
                            model.openLoginItemsSettings()
                        }
                    } label: {
                        EmptyView()
                    }
                }
            }

            Section {
                ForEach(Permission.allCases, id: \.self) { permission in
                    LabeledContent {
                        if model.granted[permission] == true {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .accessibilityLabel(model.t("Разрешено", "Granted"))
                        } else {
                            Button(model.permissionButtonTitle(permission)) {
                                model.grantPermission(permission)
                            }
                            .disabled(model.resettingPermissions)
                        }
                    } label: {
                        SettingLabel(title: model.permissionTitle(permission),
                                     detail: model.permissionDetail(permission))
                    }
                }
                if let notice = model.permissionResetNotice {
                    Text(notice).foregroundStyle(.secondary)
                }
                Button(model.resettingPermissions ? model.t("Сбрасываю…", "Resetting…")
                                                  : model.t("Сбросить разрешения…", "Reset Permissions…"),
                       role: .destructive) {
                    model.confirmingPermissionReset = true
                }
                .disabled(!model.canResetPermissions)
                .help(model.t("Если доступ выдан, но приложение его не видит: сбросьте разрешения и выдайте заново.",
                              "If access is granted but not detected, reset permissions and grant them again."))
            } header: {
                Text(model.t("Разрешения macOS", "macOS Permissions"))
            }

            Section {
                Picker(model.t("Язык интерфейса", "Interface language"), selection: $model.language) {
                    Text("Русский").tag(InterfaceLanguage.russian)
                    Text("English").tag(InterfaceLanguage.english)
                }
            }

            Section(model.t("Обновления", "Updates")) {
                LabeledContent(model.t("Версия", "Version"), value: currentBundleVersionLabel())
                Toggle(isOn: $model.automaticUpdateChecks) {
                    SettingLabel(title: model.t("Проверять обновления автоматически", "Check for updates automatically"),
                                 detail: model.t("Выключено — Shepot не обращается в сеть за обновлениями без вашего запроса.",
                                                 "When off, Shepot never contacts the network for updates unless you ask."))
                }
                LabeledContent {
                    Button(model.t("Проверить сейчас", "Check Now")) { model.checkForUpdates() }
                        .disabled(!model.agentRunning)
                } label: {
                    if !model.agentRunning {
                        Text(model.t("Доступно, когда служба запущена", "Available while the service is running"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(model.t("Выйти из Shepot?", "Quit Shepot?"),
                            isPresented: $model.confirmingStop) {
            Button(model.t("Выйти", "Quit"), role: .destructive) { model.stopService() }
        } message: {
            Text(model.t("Диктовка перестанет работать и не запустится при входе, пока вы снова не откроете Shepot. История, модель и настройки сохранятся.",
                         "Dictation stops and will not start at login until you open Shepot again. History, model, and settings remain saved."))
        }
        .confirmationDialog(model.t("Сбросить разрешения Shepot?", "Reset Shepot Permissions?"),
                            isPresented: $model.confirmingPermissionReset) {
            Button(model.t("Сбросить", "Reset"), role: .destructive) { model.resetPermissions() }
        } message: {
            Text(model.t("Доступ к микрофону и Универсальный доступ будут отозваны. Shepot перезапустится, затем выдайте доступ заново.",
                         "Microphone and Accessibility access will be revoked. Shepot restarts; then grant access again."))
        }
    }
}

private struct ServiceStatusRow: View {
    let model: ControlPanelModel

    var body: some View {
        let presentation = model.servicePresentation
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: model.agentRunning ? "waveform.circle.fill" : "waveform.circle")
                .font(.system(size: 30))
                .foregroundStyle(presentation.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(presentation.status).font(.headline)
                Text(presentation.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let progress = model.serviceProgress {
                    if let value = progress {
                        ProgressView(value: value)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
            }
            Spacer(minLength: 8)
            if model.agentRunning {
                Button(model.t("Перезапустить", "Restart")) { model.restartService() }
                    .disabled(!model.canRestartService)
                Button(model.t("Выйти", "Quit")) { model.confirmingStop = true }
                    .disabled(model.resettingPermissions)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Dictation

private struct ShortcutRow: View {
    let model: ControlPanelModel
    let title: String
    var detail: String?
    let kind: ControlPanelShortcutKind

    var body: some View {
        LabeledContent {
            Button(model.recordingShortcut == kind ? model.t("Нажмите сочетание…", "Press a shortcut…")
                                                   : model.shortcutName(kind)) {
                model.recordShortcut(kind)
            }
            .frame(minWidth: 160)
            .disabled(model.resettingPermissions)
        } label: {
            SettingLabel(title: title, detail: detail)
        }
    }
}

private struct DictationPane: View {
    @Bindable var model: ControlPanelModel

    var body: some View {
        Form {
            Section(model.t("Сочетания клавиш", "Shortcuts")) {
                ShortcutRow(model: model,
                            title: model.t("Диктовка", "Dictation"),
                            detail: model.holdToDictate
                                ? model.t("Удерживайте, пока говорите; отпустите — текст вставится.",
                                          "Hold while speaking; release to insert the text.")
                                : model.t("Нажмите, чтобы начать, и ещё раз, чтобы вставить текст.",
                                          "Press to start and again to insert the text."),
                            kind: .dictation)
                Toggle(model.t("Диктовка при удержании", "Hold to dictate"), isOn: $model.holdToDictate)
                Picker(model.holdToDictate ? model.t("При отпускании", "On release")
                                           : model.t("При повторном нажатии", "When pressed again"),
                       selection: $model.primaryCompletionBehavior) {
                    ForEach(DictationCompletionBehavior.allCases, id: \.self) {
                        Text(model.completionBehaviorName($0)).tag($0)
                    }
                }
                Toggle(isOn: $model.alternateCompletionEnabled) {
                    SettingLabel(title: model.t("Альтернативное завершение", "Alternative finish"),
                                 detail: model.t("Отдельное сочетание завершает запись действием «\(model.completionBehaviorName(model.primaryCompletionBehavior.opposite))».",
                                                 "A separate shortcut finishes recording with “\(model.completionBehaviorName(model.primaryCompletionBehavior.opposite))”."))
                }
                if model.alternateCompletionEnabled {
                    ShortcutRow(model: model, title: model.t("Сочетание завершения", "Finish shortcut"),
                                kind: .alternateCompletion)
                }
                Picker(selection: $model.enterDelayMilliseconds) {
                    ForEach(ControlPanelModel.enterDelayOptions, id: \.self) { Text(model.t("\($0) мс", "\($0) ms")).tag($0) }
                } label: {
                    SettingLabel(title: model.t("Задержка перед Enter", "Delay before Enter"),
                                 detail: model.t("Некоторым приложениям (Electron, виртуальные машины) нужна пауза после вставки.",
                                                 "Some apps (Electron, virtual machines) need a pause after pasting."))
                }
            }

            Section(model.t("Распознавание", "Recognition")) {
                Picker(selection: $model.dictationLanguage) {
                    ForEach(DictationLanguage.allCases, id: \.self) {
                        Text(model.dictationLanguageName($0)).tag($0)
                    }
                } label: {
                    SettingLabel(title: model.t("Язык речи", "Spoken language"),
                                 detail: model.t("Автоопределение подходит почти всем. Явный язык убирает случайные символы чужого алфавита.",
                                                 "Auto-detect suits almost everyone. A fixed language prevents stray characters from another script."))
                }
                Picker(model.t("Микрофон", "Microphone"), selection: $model.inputDevicePreference) {
                    Text(model.t("Системный по умолчанию", "System default")).tag("")
                    if model.inputDeviceUnavailable {
                        Text(model.t("Недоступен: \(model.inputDevicePreference)",
                                     "Unavailable: \(model.inputDevicePreference)"))
                            .tag(model.inputDevicePreference)
                    }
                    if !model.inputDevices.isEmpty { Divider() }
                    ForEach(model.inputDevices, id: \.uid) { Text($0.name).tag($0.uid) }
                }
            }

            Section(model.t("Во время записи", "While Recording")) {
                Toggle(model.t("Приглушать звук системы", "Mute system audio"), isOn: $model.muteWhileRecording)
                Toggle(model.t("Звуки начала и конца записи", "Start and finish sounds"), isOn: $model.playFeedbackSounds)
            }

            Section(model.t("История", "History")) {
                ShortcutRow(model: model, title: model.t("Открыть историю", "Open history"),
                            detail: model.t("Последние транскрипции; щелчок копирует запись.",
                                            "Recent transcriptions; click one to copy it."),
                            kind: .history)
                Picker(selection: $model.recentTranscriptLimit) {
                    ForEach(RecentTranscriptLimit.allCases, id: \.self) {
                        Text(model.recentTranscriptLimitName($0)).tag($0)
                    }
                } label: {
                    SettingLabel(title: model.t("Сохранять транскрипции", "Keep transcriptions"),
                                 detail: model.t("«Не хранить» сразу удаляет сохранённую историю.",
                                                 "“Off” deletes the saved history right away."))
                }
            }

            Section(model.t("Аудиофайлы", "Audio Files")) {
                LabeledContent {
                    Button(model.t("Изменить…", "Change…")) { model.chooseAudioFileOutputDirectory() }
                } label: {
                    SettingLabel(title: model.t("Папка для транскрипций", "Transcription folder"),
                                 detail: (model.audioFileOutputDirectory as NSString).abbreviatingWithTildeInPath)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Models

private struct ModelsPane: View {
    @Bindable var model: ControlPanelModel

    var body: some View {
        Form {
            Section {
                ForEach(SpeechModelProfile.selectable, id: \.self) { profile in
                    ModelRow(model: model, profile: profile)
                }
            } header: {
                Text(model.t("Модель распознавания", "Speech Recognition Model"))
            } footer: {
                Text(model.t("Parakeet встроена и работает на Neural Engine. Для остальных моделей один раз скачивается проверенный движок (около 280 МБ) и веса модели. Аудио остаётся на Mac.",
                             "Parakeet is built in and runs on the Neural Engine. Other models download a verified runtime (about 280 MB) once, plus the model weights. Audio stays on your Mac."))
                    .foregroundStyle(.secondary)
            }

            AICleanupSection(model: model)
        }
        .formStyle(.grouped)
        .confirmationDialog(model.t("Удалить модель?", "Delete the model?"),
                            isPresented: Binding(get: { model.pendingModelRemoval != nil },
                                                 set: { if !$0 { model.pendingModelRemoval = nil } }),
                            presenting: model.pendingModelRemoval) { profile in
            Button(model.t("Удалить \(profile.shortName)", "Delete \(profile.shortName)"), role: .destructive) {
                model.removeModel(profile)
            }
        } message: { _ in
            Text(model.t("Записи и история сохранятся. Модель можно скачать заново.",
                         "Recordings and history are kept. You can download the model again."))
        }
    }
}

private struct ModelRow: View {
    let model: ControlPanelModel
    let profile: SpeechModelProfile

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent {
                HStack {
                    if profile == model.activeModel {
                        Label(model.t("Используется", "In use"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else if model.isInstalled(profile) {
                        if profile.isExperimental {
                            Button(model.t("Удалить", "Delete"), role: .destructive) {
                                model.pendingModelRemoval = profile
                            }
                            .disabled(model.downloads.isRunning)
                        }
                        Button(model.t("Использовать", "Use")) { model.useModel(profile) }
                    } else {
                        Button(model.downloadButtonTitle(profile)) { model.download(profile) }
                            .disabled(!model.canStartDownload(profile))
                    }
                }
            } label: {
                SettingLabel(title: profile.shortName, detail: model.modelDetail(profile))
            }
            if model.downloadingModel == profile {
                DownloadStatus(model: model)
            }
        }
    }
}

private struct DownloadStatus: View {
    let model: ControlPanelModel

    var body: some View {
        let failed = model.downloads.failure != nil
        VStack(alignment: .leading, spacing: 6) {
            if model.downloads.isRunning {
                if let progress = model.downloadProgress {
                    ProgressView(value: progress)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            Text(model.downloadStatusText)
                .font(.callout)
                .foregroundStyle(failed ? .red : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if model.downloads.isRunning && !model.downloads.removing {
                    Button(model.t("Отменить загрузку", "Cancel Download")) { model.cancelDownload() }
                        .disabled(model.downloads.isCancelling)
                }
                if failed {
                    Button(model.t("Скачать обезличенные логи", "Export Anonymous Logs")) { model.exportDiagnostics() }
                        .disabled(model.exportingDiagnostics)
                }
            }
        }
    }
}

// MARK: - Text

private struct TextPane: View {
    @Bindable var model: ControlPanelModel
    @State private var newSource = ""
    @State private var newReplacement = ""

    var body: some View {
        Form {
            Section(model.t("Обработка", "Processing")) {
                Toggle(isOn: $model.removeFillerWords) {
                    SettingLabel(title: model.t("Удалять слова-паразиты", "Remove filler words"),
                                 detail: model.t("«эм», «ээ», «um», «uh» и подобные междометия.",
                                                 "“um”, “uh”, “er” and similar interjections."))
                }
                Toggle(isOn: $model.removeFinalPeriod) {
                    SettingLabel(title: model.t("Убирать точку в конце", "Remove final period"),
                                 detail: model.t("Только последнюю точку; !, ? и многоточия остаются.",
                                                 "Only the final period; !, ? and ellipses remain."))
                }
                Picker(model.t("После вставки добавлять", "After pasting, add"), selection: $model.pasteSuffix) {
                    ForEach([PasteSuffix.appendSpace, .none, .appendNewline], id: \.self) {
                        Text(model.pasteSuffixName($0)).tag($0)
                    }
                }
            }

            Section {
                ForEach(model.corrections, id: \.source) { correction in
                    HStack {
                        Text(correction.source)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(correction.replacement)
                        Spacer()
                        Button {
                            model.removeCorrection(correction)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(model.t("Удалить исправление", "Remove correction"))
                    }
                }
                HStack {
                    TextField(model.t("Распознаётся как", "Heard as"), text: $newSource)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(model.t("Писать как", "Write as"), text: $newReplacement)
                    Button(model.t("Добавить", "Add")) {
                        model.addCorrection(source: newSource, replacement: newReplacement)
                        newSource = ""
                        newReplacement = ""
                    }
                    .disabled(newSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text(model.t("Словарь исправлений", "Corrections"))
            } footer: {
                Text(model.t("Слова, которые модель стабильно слышит неправильно, заменяются после распознавания.",
                             "Words the model consistently mishears are replaced after transcription."))
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AICleanupSection: View {
    @Bindable var model: ControlPanelModel
    @State private var baseURL = ""
    @State private var modelName = ""
    @State private var replacingKey = false

    var body: some View {
        Section {
            Toggle(isOn: $model.aiCleanupEnabled) {
                SettingLabel(title: model.t("Исправлять текст с помощью AI", "Clean up text with AI"),
                             detail: model.hasAIKey ? nil : model.t("Вставьте API-ключ ниже и нажмите «Сохранить».",
                                                                    "Paste an API key below and click Save."))
            }
            .disabled(!model.hasAIKey)
            TextField(model.t("Адрес сервера", "Endpoint"), text: $baseURL, prompt: Text(AICleanupSettings.defaultBaseURL))
                .onSubmit(commit)
            TextField(model.t("Модель", "Model"), text: $modelName, prompt: Text(AICleanupSettings.defaultModel))
                .onSubmit(commit)
            // The value gets the whole row; its actions sit on their own row
            // below so the masked key or the field is never squeezed.
            let showsStoredKey = model.aiKeyHint != nil && !replacingKey
            LabeledContent(model.t("API-ключ", "API key")) {
                if showsStoredKey, let hint = model.aiKeyHint {
                    Label(hint, systemImage: "checkmark.circle.fill")
                        .monospaced()
                        .foregroundStyle(.secondary)
                        .help(model.t("Ключ сохранён в Связке ключей.", "The key is saved in the Keychain."))
                } else {
                    SecureField(model.t("Вставьте ключ", "Paste your key"), text: $model.pendingAIKey)
                        .labelsHidden()
                        .frame(minWidth: 220)
                        .onSubmit(saveKey)
                }
            }
            HStack {
                Spacer()
                if showsStoredKey {
                    Button(model.t("Заменить", "Replace")) { replacingKey = true }
                    Button(model.t("Удалить", "Remove"), role: .destructive) { model.removeAIKey() }
                } else {
                    if replacingKey {
                        Button(model.t("Отмена", "Cancel")) {
                            model.pendingAIKey = ""
                            replacingKey = false
                        }
                    }
                    Button(model.t("Сохранить", "Save"), action: saveKey)
                        .disabled(model.pendingAIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            HStack {
                Button(model.aiProbeRunning ? model.t("Проверяю…", "Testing…")
                                            : model.t("Проверить подключение", "Test Connection")) {
                    commit()
                    model.testAIConnection()
                }
                .disabled(!model.hasAIKey || model.aiProbeRunning)
                Spacer()
                Link("console.groq.com", destination: URL(string: "https://console.groq.com/keys")!)
            }
        } header: {
            Text(model.t("AI-исправление текста (необязательно)", "AI Text Cleanup (Optional)"))
        } footer: {
            Text(model.t("Готовый текст — не аудио — отправляется на указанный OpenAI-совместимый сервер. Бесплатные тарифы могут сохранять текст для обучения: проверьте политику провайдера. Ключ хранится только в Связке ключей.",
                         "The finished text, never audio, is sent to the OpenAI-compatible endpoint you set. Free tiers may retain text for training; check the provider’s policy. The key is stored only in the Keychain."))
                .foregroundStyle(.secondary)
        }
        .onAppear {
            baseURL = model.aiCleanupBaseURL
            modelName = model.aiCleanupModel
        }
        .onDisappear {
            commit()
            // A pasted but unsaved key would otherwise be lost silently.
            saveKey()
        }
    }

    private func saveKey() {
        if model.saveAIKey() { replacingKey = false }
    }

    private func commit() {
        model.commitAICleanupEndpoint(baseURL: baseURL, model: modelName)
        baseURL = model.aiCleanupBaseURL
        modelName = model.aiCleanupModel
    }
}

// MARK: - Appearance

private struct AppearancePane: View {
    @Bindable var model: ControlPanelModel

    var body: some View {
        Form {
            Section(model.t("Индикатор записи", "Recording Indicator")) {
                Toggle(isOn: $model.showRecordingWaveform) {
                    SettingLabel(title: model.t("Показывать индикатор", "Show the indicator"),
                                 detail: model.t("Анимация во время записи и распознавания.",
                                                 "Animation while recording and transcribing."))
                }
                Picker(selection: $model.visualStyle) {
                    Text(model.t("Волны у чёлки", "Notch waves")).tag(RecordingHUDVisualStyle.notch)
                    Text(model.t("Капсула", "Capsule")).tag(RecordingHUDVisualStyle.capsule)
                } label: {
                    SettingLabel(title: model.t("Стиль", "Style"),
                                 detail: model.t("На экране без чёлки используется капсула.",
                                                 "Displays without a notch use the capsule."))
                }
                .disabled(!model.showRecordingWaveform)
            }

            if model.visualStyle == .notch {
                Section(model.t("Палитра свечения", "Glow Palette")) {
                    HStack(spacing: 12) {
                        ForEach(model.notchPalette.colors.indices, id: \.self) { index in
                            ColorPicker(model.t("Цвет \(index + 1)", "Color \(index + 1)"),
                                        selection: Binding(
                                            get: { Color(nsColor: model.notchPalette.colors[index].nsColor) },
                                            set: { model.setPaletteColor(index, to: NSColor($0)) }),
                                        supportsOpacity: false)
                                .labelsHidden()
                        }
                        Spacer()
                        Button(model.t("Вернуть исходные", "Restore Defaults")) { model.resetPalette() }
                            .disabled(model.notchPalette == .standard)
                    }
                }
            } else {
                Section(model.t("Капсула", "Capsule")) {
                    Picker(model.t("Размер", "Size"), selection: $model.hudSize) {
                        ForEach(RecordingHUDSize.allCases, id: \.self) { Text(model.hudSizeName($0)).tag($0) }
                    }
                    Picker(model.t("Цвет записи", "Recording color"), selection: $model.recordingColor) {
                        ForEach(RecordingHUDAccentColor.allCases, id: \.self) { Text(model.colorName($0)).tag($0) }
                    }
                    Picker(model.t("Цвет распознавания", "Transcribing color"), selection: $model.transcribingColor) {
                        ForEach(RecordingHUDAccentColor.allCases, id: \.self) { Text(model.colorName($0)).tag($0) }
                    }
                    Picker(model.t("Фон", "Background"), selection: $model.backgroundStyle) {
                        ForEach(RecordingHUDBackgroundStyle.allCases, id: \.self) { Text(model.backgroundName($0)).tag($0) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - About

private struct AboutPane: View {
    let model: ControlPanelModel

    var body: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Shepot").font(.title2.weight(.semibold))
                        Text(model.t("Версия \(currentBundleVersionLabel())", "Version \(currentBundleVersionLabel())"))
                            .foregroundStyle(.secondary)
                        Text(model.t("Локальная диктовка для macOS", "Local dictation for macOS"))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section(model.t("Приватность", "Privacy")) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(model.t("Аудио и распознавание остаются на Mac. Сеть нужна для первой загрузки модели, проверки обновлений по вашему запросу и — только если включена AI-чистка — для отправки текста на выбранный вами сервер.",
                                 "Audio and transcription stay on this Mac. The network is used for the first model download, update checks you allow, and — only if AI cleanup is on — sending text to the endpoint you chose."))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }

            Section {
                LabeledContent {
                    Button(model.exportingDiagnostics ? model.t("Создаю файл…", "Creating file…")
                                                      : model.t("Экспортировать…", "Export…")) {
                        model.exportDiagnostics()
                    }
                    .disabled(model.exportingDiagnostics)
                } label: {
                    SettingLabel(title: model.t("Обезличенные логи", "Anonymous logs"),
                                 detail: model.t("Только версии, этапы, время и коды ошибок загрузки моделей. Без аудио, текста, путей и ключей. Файл остаётся на Mac.",
                                                 "Only versions, stages, timing and model download error codes. No audio, text, paths or keys. The file stays on your Mac."))
                }
            } header: {
                Text(model.t("Диагностика", "Diagnostics"))
            }

            Section(model.t("Благодарности", "Acknowledgements")) {
                Text(model.t("Модель NVIDIA Parakeet TDT 0.6B v3 (CC BY 4.0) через FluidAudio. Обновления — Sparkle.",
                             "NVIDIA Parakeet TDT 0.6B v3 (CC BY 4.0) via FluidAudio. Updates by Sparkle."))
                    .foregroundStyle(.secondary)
                Link("github.com/kuziukov/shepot", destination: URL(string: "https://github.com/kuziukov/shepot")!)
            }
        }
        .formStyle(.grouped)
    }
}
