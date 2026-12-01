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

// MARK: - App
//
// Single class that owns the lifecycle and the AppKit menu-bar UI.
// All UI state lives here; subsystems (HotkeyListener, AudioCapture,
// TranscriptionWorker, UpdateCheck, …) hold their own state but
// call back into `ShepotApp` for anything that touches the menu.

@MainActor
final class ShepotApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private struct CachedInsertionTarget {
        let target: FocusedInsertionTargetFrame
        let windowFrame: NSRect?
        let cachedAt: TimeInterval
    }

    private struct LastExternalClick {
        let applicationPID: pid_t
        let point: NSPoint
        let capturedAt: TimeInterval
    }

    private var statusItem: NSStatusItem!
    private var templateImage: NSImage?
    private var recordingImage: NSImage?
    private var errorImage: NSImage?
    private let audio = AudioCapture()
    private let hotkey = HotkeyListener()
    private let asr = TranscriptionWorker()
    private let insertionTargetTracker = FocusedInsertionTargetTracker()
    private let settings = Settings.shared

    private var isRecording = false
    private var recordingAudioStartupID: UUID?
    private var isBusy = false
    private var isReady = false
    private var isCoreRuntimeReady = false
    private var isSpeechModelReady = false
    private var isTerminating = false
    private var isSwitchingSpeechModel = false
    private var activeSpeechModelProfile: SpeechModelProfile = .productionDefault
    private var fallbackSpeechModelProfileAfterStartupFailure: SpeechModelProfile?
    private var startupTask: Task<Void, Never>?
    /// Sparkle runs in the agent: it is the long-lived process, so opt-in
    /// scheduled checks keep working while the control panel is closed.
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: self)
    private var settingsReloadRetryWorkItem: DispatchWorkItem?
    private var startupStatusTitle = "Loading speech model…"
    private var speechModelStartupProgressFraction: Double?
    private var speechModelDownloadPhase: String?
    private var speechModelDownloadMetrics: SpeechModelDownloadMetrics?
    private var speechModelDownloadProgressUpdatedAt: TimeInterval?
    private var startupFailure: StartupFailure?
    private var didTouchAudioEngine = false
    private var permissionReadinessTimer: Timer?
    private var lastPermissionReadinessMissingKey: String?
    /// Recording-time system-audio mute state machine. Main-actor
    /// only; transitions are driven by muteIfNeededForRecording /
    /// unmuteIfWeMuted and the SystemAudio.*Async completions. The
    /// pure decision logic lives in systemAudioMuteProbeDecision /
    /// systemAudioMuteCommandDecision / systemAudioUnmuteRequestDecision.
    private var systemAudioMutePhase: SystemAudioMutePhase = .idle
    /// Set when the recording ends while the probe or mute command is
    /// still in flight; the in-flight completion honours it.
    private var systemAudioUnmuteRequested = false
    private var maxDurationWorkItem: DispatchWorkItem?
    private var audioIdleStopWorkItem: DispatchWorkItem?
    private var isRestartingAudioInput = false
    private var audioInputRecoveryTimer: Timer?
    private var audioInputRecoveryAttempt = 0
    private var systemIsSleeping = false
    private var audioInputPreferenceAtLastEngineStart = ""
    private var audioConfigurationRecoveryWorkItem: DispatchWorkItem?
    private var pendingAudioRouteRefresh = false
    private var audioConfigurationChangeSuppressedUntil: TimeInterval?
    private var workspacePowerObservers: [NSObjectProtocol] = []
    private var hotkeyPausedForExternalCapture = false
    private var hotkeyCaptureFailsafeTimer: Timer?
    private var hotkeyRecorder: HotkeyRecorderController?
    private var shouldResumeRuntimeAfterWake = false
    private var didLogDeferredWakeRecovery = false
    private var setupChecklistWindow: NSWindow?
    private var setupChecklistRefreshTimer: Timer?
    private var hotkeyTestSucceeded = false
    private var recordingLevelTimer: Timer?
    private var recordingVisualLevel: Float = 0
    private var recordingHUDPhase: CGFloat = 0
    private var lastRecordingLevelSequence: UInt64 = 0
    private var staleRecordingLevelTicks = 0
    private var recordingHUDPanel: NSPanel?
    private var recordingHUDView: RecordingHUDView?
    private var recordingHUDTranscribingStartedAt: TimeInterval?
    private var recordingHUDAnimationToken = 0
    private var recordingStartSoundWorkItem: DispatchWorkItem?
    private var recordingSoundMuteWorkItem: DispatchWorkItem?
    private var recordingHUDDisplayLink: CADisplayLink?
    private var lastRecordingHUDMotionAt: TimeInterval?
    private var lastNotchAudioAt: TimeInterval?
    #if DEBUG
    private var notchFrameIntervals: [TimeInterval] = []
    #endif
    private var lastRecordingHUDTargetRefreshAt: TimeInterval?
    private var recordingHUDRevealStartedAt: TimeInterval?
    private var recordingHUDRevealFrom: CGFloat = 0
    private var recordingHUDRevealTo: CGFloat = 1
    private var recordingHUDRevealDuration: TimeInterval = RECORDING_HUD_ANIMATE_IN_SECONDS
    private var recordingHUDRevealCompletion: (() -> Void)?
    private var recordingHUDRetargetWorkItem: DispatchWorkItem?
    private var recordingHUDInsertionTargetFrame: NSRect?
    private var recordingHUDInsertionTargetVisualFrame: NSRect?
    private var recordingHUDFallbackWindowFrame: NSRect?
    private var recordingHUDTargetStabilizer = RecordingHUDTargetStabilizer()
    private var recordingHUDTargetQueryInFlight = false
    private var recordingHUDTargetSessionToken = 0
    private var recordingHUDWaitingForInitialTarget = false
    private var insertionTargetCache: [pid_t: CachedInsertionTarget] = [:]
    private var globalMouseDownMonitor: Any?
    private var lastExternalClick: LastExternalClick?
    private var errorFlashWorkItem: DispatchWorkItem?
    private var systemAudioMuteWatchdog: Process?
    private var historyOverlayWindow: HistoryOverlayPanel?
    private var historyOverlayAnimationToken = 0
    private var historyOverlayPresented = false
    private var historyOverlayGlobalDismissMonitor: Any?
    private var historyOverlayLocalDismissMonitor: Any?
    private var historyHotkeyGate = RepeatedTriggerGate()
    private var historyOverlayRows: [HistoryTranscriptItemView] = []
    private var historyOverlayPage = 0
    private let historyOverlayPageSize = 5
    private var audioFileTranscriptionTask: Task<Void, Never>?
    private var audioFileTranscriptionState: AudioFileTranscriptionProgressState?
    private var audioFileTranscriptionGeneration = 0
    private weak var audioFileTranscriptionProgressIndicator: NSProgressIndicator?
    private weak var audioFileTranscriptionTitleLabel: NSTextField?
    private weak var audioFileTranscriptionDetailLabel: NSTextField?
    private var statisticsOverlayWindow: HistoryOverlayPanel?
    private var statisticsOverlayAnimationToken = 0
    private var statisticsOverlayPresented = false
    private var statisticsOverlayGlobalDismissMonitor: Any?
    private var statisticsOverlayLocalDismissMonitor: Any?
    private var controlPanelLaunchInProgress = false
    private var didOpenWindowForMissingPermissions = false
    /// launchd names its jobs' environment after the job label.
    private let isManagedByLaunchd = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == AGENT_LABEL
    private var controlPanelProcess: Process?

    /// Local transcript archive, newest first. UI applies the user's visible limit.
    private var history: [TranscriptHistoryEntry] = []

    private var visibleHistory: [TranscriptHistoryEntry] {
        limitedRecentTranscriptEntries(history, limit: settings.recentTranscriptLimit)
    }

    private var historyOverlayPageCount: Int {
        max(1, (history.count + historyOverlayPageSize - 1) / historyOverlayPageSize)
    }

    private var historyOverlayPageEntries: [(archiveIndex: Int, entry: TranscriptHistoryEntry)] {
        transcriptHistoryPageRange(itemCount: history.count,
                                   requestedPage: historyOverlayPage,
                                   pageSize: historyOverlayPageSize).map {
            (archiveIndex: $0, entry: history[$0])
        }
    }

    private func clampHistoryOverlayPage() {
        historyOverlayPage = min(max(0, historyOverlayPage), historyOverlayPageCount - 1)
    }

    /// In-session click counter per permission. The first click asks
    /// macOS; later clicks open the matching System Settings pane.
    private var permClickCount: [Permission: Int] = [:]

    private struct CorrectionImportSummary {
        let total: Int
        let newCount: Int
        let updatedCount: Int
        let unchangedCount: Int
    }

    private enum CorrectionImportChoice {
        case merge
        case replace
    }

    private var correctionSyncTimer: Timer?
    private var correctionSyncFileFingerprint: CorrectionSyncFileFingerprint?
    private var correctionSyncBaselineCorrections: [TranscriptCorrection] = []
    private var isApplyingCorrectionSyncFile = false
    /// Serial queue for the periodic sync-file scan (validate + hash
    /// + read). The UI recommends putting the sync file in iCloud
    /// Drive, where open(2) on a dataless file can block for seconds
    /// while the content downloads — far too long for the main
    /// thread, which also services the session-wide hotkey event tap.
    /// `correctionSyncScanInFlight` (main-actor) guarantees scans
    /// never overlap; results hop back to the main actor, where the
    /// existing merge/apply logic runs unchanged.
    private static let correctionSyncScanQueue = DispatchQueue(label: "ShepotCorrectionSyncScan",
                                                               qos: .utility)
    private var correctionSyncScanInFlight = false
    /// Scan request that arrived while a scan was in flight; re-issued
    /// (with the strongest flags seen) when the in-flight scan lands.
    private var pendingCorrectionSyncScan: (force: Bool, presentErrors: Bool)?
    private var correctionSharePicker: NSSharingServicePicker?
    private var correctionShareCleanupDelegate: CorrectionShareCleanupDelegate?
    private var pendingSharedCorrectionsURL: URL?

    // MARK: - Lifecycle

    private func completeReadinessIfPossible(reason: String) {
        let missing = (isReady || isCoreRuntimeReady) ? missingPermissions() : []
        switch readinessTransition(isReady: isReady,
                                   isCoreRuntimeReady: isCoreRuntimeReady,
                                   missingPermissions: missing) {
        case .rebuildMenuOnly:
            if isReady {
                permClickCount.removeAll()
                stopPermissionReadinessMonitor()
            }
            rebuildMenu()
            return
        case .blockForPermissions(let missing):
            enterPermissionBlockedState(missing: missing, reason: reason)
            return
        case .startHotkeyListener:
            break
        }

        Sounds.prepareStart()
        hotkey.onPress = { [weak self] detectedAt in self?.handlePress(hotkeyDetectedAt: detectedAt) }
        hotkey.onRelease = { [weak self] detectedAt in
            self?.handleRelease(shortcut: .standard, hotkeyDetectedAt: detectedAt)
        }
        hotkey.onReleaseAlternate = { [weak self] detectedAt in
            self?.handleRelease(shortcut: .alternate, hotkeyDetectedAt: detectedAt)
        }
        hotkey.onCancel = { [weak self] in self?.cancelActiveRecording(reason: "escape") }
        hotkey.onShowHistory = { [weak self] in self?.toggleHistoryOverlay() }
        hotkey.onRejectedBusyPress = { [weak self] in
            guard let self, self.isBusy, self.settings.playFeedbackSounds else { return }
            Sounds.playError()
        }
        hotkey.isRecordingActive = { [weak self] in self?.isRecording == true }
        // Mirrors the first guard in handlePress — if this returns
        // false the press would be silently discarded, so toggle mode
        // must not flip state for it. The missing-permissions case is
        // deliberately NOT part of the gate: that press gives feedback
        // (enterPermissionBlockedState), which also resets the toggle.
        hotkey.canStartRecording = { [weak self] in
            guard let self else { return false }
            return self.isReady && !self.isRecording && self.recordingAudioStartupID == nil && !self.isBusy && !self.isTerminating
        }
        let hotkeyReady = hotkeyPausedForExternalCapture || hotkey.start()
        if hotkeyPausedForExternalCapture {
            log("HotkeyListener: startup completed while shortcut capture remains active")
        }
        guard hotkeyReady else {
            isReady = false
            isRecording = false
            isBusy = false
            hotkey.onPress = nil
            hotkey.onRelease = nil
            hotkey.onReleaseAlternate = nil
            hotkey.onCancel = nil
            hotkey.onShowHistory = nil
        hotkey.onRejectedBusyPress = nil
            hotkey.isRecordingActive = nil
            hotkey.canStartRecording = nil
            hotkey.resetToggleState()
            hotkey.stop()
            setMenuBarState(.error)
            if missingPermissions().isEmpty {
                if startupFailure?.stage != .hotkeyListener {
                    log("readiness failed (\(reason)): hotkey listener unavailable")
                }
                startupFailure = StartupFailure(stage: .hotkeyListener,
                                                detail: "The keyboard event tap could not be started.")
            } else {
                log("readiness failed (\(reason)): hotkey listener unavailable")
            }
            // A just-granted Accessibility switch can take a moment to let the
            // tap through; the monitor retries instead of failing for good.
            startPermissionReadinessMonitor(reason: reason)
            rebuildMenu()
            return
        }

        if recordingHUDPanel == nil, settings.showRecordingWaveform,
           selectedRecordingHUDNotchGeometry() != nil {
            recordingHUDPanel = makeRecordingHUDPanel()
        }
        isReady = true
        stopAudioInputRecovery()
        startupStatusTitle = "Ready"
        startupFailure = nil
        clearSpeechModelStartupProgress()
        stopPermissionReadinessMonitor()
        setMenuBarState(.idle)
        refreshActivationPolicy()

        rebuildMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if settings.normalizeSpeechModelProfileForCurrentBuild() {
            log("ASR: reset unsupported saved speech model selection to \(settings.speechModelProfile.shortName)")
        }

        log("Shepot agent started: version=\(currentBundleVersion()), build=\(currentBundleBuild())")

        _ = previousExitNoticeAction(previousRunWasActive: settings.hasActiveRunMarker)
        recoverStaleSystemAudioMuteIfNeeded()
        settings.hasActiveRunMarker = true
        history = settings.recentTranscriptEntries
        importDictationUsageFromLogIfNeeded()

        refreshActivationPolicy()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        configureStatusItemImage()
        updateMenuBarVisibility()
        setMenuBarState(.loading)
        startCorrectionSyncIfConfigured()
        updaterController.startUpdater()
        rebuildMenu()

        audio.onConfigurationChange = { [weak self] in
            Task { @MainActor in
                self?.handleAudioConfigurationChange()
            }
        }
        installWorkspacePowerObservers()
        installGlobalMouseMonitor()
        installHotkeyCaptureObservers()

        // Configure hotkey listener up front so it picks up the user's
        // saved choice the moment the tap goes live.
        hotkey.setHotkey(settings.configuredHotkey)
        hotkey.setEnterHotkey(settings.configuredEnterHotkey)
        hotkey.setAlternateCompletionEnabled(settings.alternateCompletionEnabled)
        hotkey.setHistoryHotkey(settings.configuredHistoryHotkey)
        hotkey.setTriggerMode(settings.triggerMode)
        startStartup(reason: "launch")
        // launchd starts the agent quietly at login. Started any other way
        // (Xcode, a manual launch) it opens its window, as any app does.
        if !isManagedByLaunchd {
            openWindowAutomatically(reason: "launched outside launchd")
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openControlPanelFromAgent()
        return true
    }

    private func openControlPanelFromAgent() {
        if ShepotControlPanelRegistry.activateExistingPanelIfPresent() {
            log("control panel activated from agent")
            return
        }
        guard !controlPanelLaunchInProgress else {
            log("control panel open coalesced while launch is in progress")
            return
        }
        guard let executablePath = Bundle.main.executablePath else {
            log("control panel open failed: missing executable path")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = []
        process.environment = systemToolProcessEnvironment()
        controlPanelLaunchInProgress = true
        controlPanelProcess = process
        process.terminationHandler = { [weak self] terminatedProcess in
            Task { @MainActor in
                guard let self else { return }
                if self.controlPanelProcess === terminatedProcess {
                    self.controlPanelProcess = nil
                    self.controlPanelLaunchInProgress = false
                }
            }
        }
        do {
            try process.run()
            log("control panel opened from agent")
        } catch {
            controlPanelProcess = nil
            controlPanelLaunchInProgress = false
            log("control panel open failed: \(error.localizedDescription)")
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !isTerminating else { return }
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        stopAudioInputRecovery()
        controlPanelProcess = nil
        controlPanelLaunchInProgress = false
        hotkeyRecorder?.cancel()
        hotkeyRecorder = nil
        publishAgentState(status: "stopping", detail: "Dictation service is stopping.")
        settings.hasActiveRunMarker = false
        startupTask?.cancel()
        startupTask = nil
        audioFileTranscriptionTask?.cancel()
        audioFileTranscriptionTask = nil
        settingsReloadRetryWorkItem?.cancel()
        settingsReloadRetryWorkItem = nil
        stopPermissionReadinessMonitor()
        stopSetupChecklistRefreshTimer()
        removeWorkspacePowerObservers()
        removeGlobalMouseMonitor()
        removeHotkeyCaptureObservers()
        correctionSyncTimer?.invalidate()
        correctionSyncTimer = nil
        cleanupPendingSharedCorrections(reason: "terminate")
        audio.onConfigurationChange = nil
        cancelRecordingForTermination()
        // If the mute lifecycle is mid-flight or still holding the
        // mute, the watchdog must outlive us: the async unmute
        // requested by cancelRecordingForTermination may not run
        // before the process exits, and the watchdog unmutes + clears
        // the marker once our pid disappears.
        if systemAudioMutePhase == .idle {
            stopSystemAudioMuteWatchdog()
        }
    }

    private func installHotkeyCaptureObservers() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(self,
                           selector: #selector(externalHotkeyCaptureDidBegin(_:)),
                           name: HOTKEY_CAPTURE_BEGIN_NOTIFICATION,
                           object: nil)
        center.addObserver(self,
                           selector: #selector(externalHotkeyCaptureDidEnd(_:)),
                           name: HOTKEY_CAPTURE_END_NOTIFICATION,
                           object: nil)
        center.addObserver(self,
                           selector: #selector(externalSettingsDidChange(_:)),
                           name: SETTINGS_CHANGED_NOTIFICATION,
                           object: nil)
        center.addObserver(self,
                           selector: #selector(externalCheckForUpdatesRequested(_:)),
                           name: CHECK_FOR_UPDATES_NOTIFICATION,
                           object: nil)
        center.addObserver(self,
                           selector: #selector(externalAutomaticUpdateChecksChanged(_:)),
                           name: AUTOMATIC_UPDATE_CHECKS_NOTIFICATION,
                           object: nil)
    }

    private func removeHotkeyCaptureObservers() {
        hotkeyCaptureFailsafeTimer?.invalidate()
        hotkeyCaptureFailsafeTimer = nil
        let center = DistributedNotificationCenter.default()
        center.removeObserver(self, name: HOTKEY_CAPTURE_BEGIN_NOTIFICATION, object: nil)
        center.removeObserver(self, name: HOTKEY_CAPTURE_END_NOTIFICATION, object: nil)
        center.removeObserver(self, name: SETTINGS_CHANGED_NOTIFICATION, object: nil)
        center.removeObserver(self, name: CHECK_FOR_UPDATES_NOTIFICATION, object: nil)
        center.removeObserver(self, name: AUTOMATIC_UPDATE_CHECKS_NOTIFICATION, object: nil)
    }

    @objc private func externalSettingsDidChange(_ notification: Notification) {
        guard !isTerminating else { return }
        reloadSettingsWhenIdle(logDeferral: true)
    }

    private func reloadSettingsWhenIdle(logDeferral: Bool = false) {
        settingsReloadRetryWorkItem?.cancel()
        settingsReloadRetryWorkItem = nil
        guard !isRecording, !isBusy else {
            let retry = DispatchWorkItem { [weak self] in
                self?.reloadSettingsWhenIdle()
            }
            settingsReloadRetryWorkItem = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: retry)
            if logDeferral {
                log("settings reload deferred until the current dictation finishes")
            }
            return
        }
        _ = settings.refreshFromDisk()
        applyRecentTranscriptLimit()
        let nextInputPreference = settings.inputDevice
        if settings.speechModelProfile != activeSpeechModelProfile {
            guard startupTask == nil else { return }
            fallbackSpeechModelProfileAfterStartupFailure = activeSpeechModelProfile
            startStartup(reason: "settings speech model change")
            return
        }
        hotkey.setHotkey(settings.configuredHotkey)
        hotkey.setEnterHotkey(settings.configuredEnterHotkey)
        hotkey.setAlternateCompletionEnabled(settings.alternateCompletionEnabled)
        hotkey.setHistoryHotkey(settings.configuredHistoryHotkey)
        hotkey.setTriggerMode(settings.triggerMode)
        rebuildMenu()
        if shouldRestartAudioInputForSettingsChange(
            previousPreference: audioInputPreferenceAtLastEngineStart,
            nextPreference: nextInputPreference,
            isCoreRuntimeReady: isCoreRuntimeReady
        ) {
            log("settings selected a different microphone; restarting audio input only")
            restartAudioInput(reason: "settings input device change")
        }
        log("settings reloaded without restarting the speech model")
    }

    @objc private func externalHotkeyCaptureDidBegin(_ notification: Notification) {
        guard !isRecording, !isBusy, !isTerminating else { return }
        hotkey.stop()
        hotkeyPausedForExternalCapture = true
        hotkeyCaptureFailsafeTimer?.invalidate()
        hotkeyCaptureFailsafeTimer = Timer.scheduledTimer(
            withTimeInterval: HOTKEY_CAPTURE_FAILSAFE_SECONDS,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                self?.resumeHotkeyAfterExternalCapture(reason: "failsafe")
            }
        }
        log("HotkeyListener: paused for control-panel shortcut capture")
    }

    @objc private func externalHotkeyCaptureDidEnd(_ notification: Notification) {
        resumeHotkeyAfterExternalCapture(reason: "control panel finished")
    }

    private func resumeHotkeyAfterExternalCapture(reason: String) {
        hotkeyCaptureFailsafeTimer?.invalidate()
        hotkeyCaptureFailsafeTimer = nil
        guard hotkeyPausedForExternalCapture, !isTerminating else { return }
        hotkeyPausedForExternalCapture = false
        guard isReady else {
            log("HotkeyListener: shortcut capture ended while service was not ready")
            return
        }
        guard hotkey.start() else {
            isReady = false
            recordStartupFailure(
                stage: .hotkeyListener,
                error: NSError(
                    domain: "Shepot",
                    code: -6,
                    userInfo: [NSLocalizedDescriptionKey: "The hotkey listener could not resume after shortcut capture."]
                ),
                reason: "external shortcut capture"
            )
            return
        }
        log("HotkeyListener: resumed after shortcut capture (\(reason))")
    }

    private func installWorkspacePowerObservers() {
        removeWorkspacePowerObservers()
        let center = NSWorkspace.shared.notificationCenter
        workspacePowerObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification,
                               object: nil,
                               queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.handleSystemWillSleep()
                }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification,
                               object: nil,
                               queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.handleSystemDidWake()
                }
            },
        ]
    }

    private func installGlobalMouseMonitor() {
        removeGlobalMouseMonitor()
        globalMouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let point = NSEvent.mouseLocation
            let capturedAt = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self,
                      !self.isTerminating,
                      let app = NSWorkspace.shared.frontmostApplication else {
                    return
                }
                self.lastExternalClick = LastExternalClick(
                    applicationPID: app.processIdentifier,
                    point: point,
                    capturedAt: capturedAt
                )
            }
        }
    }

    private func removeGlobalMouseMonitor() {
        if let globalMouseDownMonitor {
            NSEvent.removeMonitor(globalMouseDownMonitor)
            self.globalMouseDownMonitor = nil
        }
        lastExternalClick = nil
    }

    private func removeWorkspacePowerObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspacePowerObservers {
            center.removeObserver(observer)
        }
        workspacePowerObservers.removeAll()
    }

    private func cleanupPendingSharedCorrections(reason: String) {
        correctionSharePicker = nil
        correctionShareCleanupDelegate = nil

        guard let url = pendingSharedCorrectionsURL else { return }
        pendingSharedCorrectionsURL = nil

        let folder = url.deletingLastPathComponent().standardizedFileURL
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let normalizedTempRoot = tempRoot.hasSuffix("/") ? tempRoot : "\(tempRoot)/"

        guard url.lastPathComponent == CORRECTIONS_FILE_NAME,
              folder.lastPathComponent.hasPrefix("Shepot-"),
              folder.path.hasPrefix(normalizedTempRoot)
        else {
            log("correction share cleanup skipped (\(reason)): unexpected temp file")
            return
        }

        do {
            try FileManager.default.removeItem(at: folder)
            log("correction share cleanup completed (\(reason))")
        } catch {
            log("correction share cleanup failed (\(reason))")
        }
    }

    private func startStartup(reason: String) {
        guard startupTask == nil else {
            log("startup ignored (\(reason)): already in progress")
            rebuildMenu()
            return
        }

        stopAudioInputRecovery()
        prepareForStartupAttempt()
        let speechModelProfile = settings.speechModelProfile
        if speechModelProfile.isExperimental {
            if fallbackSpeechModelProfileAfterStartupFailure == nil {
                fallbackSpeechModelProfileAfterStartupFailure = .productionDefault
            }
            setStartupPhase("preparing", title: "Loading \(speechModelProfile.shortName)…")
        }

        // Load ASR FIRST, then audio + hotkey. Reversing this order
        // makes the first-launch CoreML compile of the ANE Encoder
        // hang. The bench under experiments/swift-bench/ never opens
        // an audio session so it doesn't see this.
        startupTask = Task { @MainActor in
            var stage = StartupFailureStage.speechModel
            defer {
                startupTask = nil
                rebuildMenu()
                recoverRuntimeAfterWakeIfNeeded(reason: "startup finished after wake")
            }

            do {
                let progressTracker = SpeechModelProgressTracker()
                try await asr.load(profile: speechModelProfile) { [weak self] progress in
                    let update = progressTracker.consume(
                        progress,
                        totalBytes: speechModelProfile.expectedTransferBytes
                    )
                    guard update.shouldDispatch else { return }
                    Task { @MainActor in
                        self?.updateSpeechModelStartupProgress(update)
                    }
                }
                guard !Task.isCancelled, !isTerminating else { return }

                do {
                    let warmUpTiming = try await asr.warmUp()
                    log("ASR: CoreML warm-up completed in \(millisecondsLabel(warmUpTiming.totalSeconds))")
                } catch {
                    // Model loading succeeded, so a failed best-effort warm-up
                    // must not make the dictation service unavailable.
                    log("ASR: CoreML warm-up skipped: \(error.localizedDescription)")
                }
                guard !Task.isCancelled, !isTerminating else { return }

                fallbackSpeechModelProfileAfterStartupFailure = nil
                activeSpeechModelProfile = speechModelProfile
                isSpeechModelReady = true

                if !PendingDictationRecovery.pendingURLs().isEmpty {
                    setStartupPhase("recovering", title: "Recovering interrupted dictation…")
                }
                await recoverPendingDictationsAfterStartup()
                guard !Task.isCancelled, !isTerminating else { return }

                stage = .audioInput
                setStartupPhase("audio", title: "Starting audio input…")

                try await startAudioInputWithRetries(reason: reason,
                                                     initialStatusTitle: "Starting audio input…")
                guard !Task.isCancelled, !isTerminating else { return }

                isCoreRuntimeReady = true
                startupFailure = nil
                setStartupPhase("finishing", title: "Finishing setup…")
                completeReadinessIfPossible(reason: reason)
            } catch {
                guard !Task.isCancelled, !isTerminating else { return }
                recordStartupFailure(stage: stage, error: error, reason: reason)
            }
        }
    }

    private func recoverPendingDictationsAfterStartup() async {
        let pendingURLs = PendingDictationRecovery.pendingURLs()
        guard !pendingURLs.isEmpty else { return }

        settings.refreshFromDisk()
        startupStatusTitle = "Recovering interrupted dictation…"
        rebuildMenu()
        log("pending dictation recovery: \(pendingURLs.count) recording(s) found")

        for url in pendingURLs {
            guard !Task.isCancelled, !isTerminating else { return }
            do {
                let samples = try PendingDictationRecovery.loadSamples(from: url)
                guard !samples.isEmpty else {
                    PendingDictationRecovery.remove(url)
                    continue
                }
                let duration = Double(samples.count) / SAMPLE_RATE
                let requestedAt = ProcessInfo.processInfo.systemUptime
                let transcription = try await asr.transcribe(
                    samples: samples,
                    language: settings.dictationLanguage.fluidLanguage,
                    requestedAt: requestedAt
                )
                let completedAt = ProcessInfo.processInfo.systemUptime
                let timing = transcription.timing(totalSeconds: completedAt - requestedAt)
                let processed = processedDictationText(rawTranscript: transcription.text,
                                                       corrections: settings.transcriptCorrections,
                                                       removeFillerWords: settings.removeFillerWords,
                                                       removeFinalPeriod: settings.removeFinalPeriod,
                                                       language: settings.dictationLanguage,
                                                       modelProfile: settings.speechModelProfile)
                if !processed.text.isEmpty {
                    addToHistory(
                        processed.text,
                        transcriptionDurationSeconds: timing.totalSeconds,
                        asrTiming: timing
                    )
                    recordDictationUsage(text: processed.text,
                                         audioSeconds: duration,
                                         asrSeconds: timing.totalSeconds)
                }
                PendingDictationRecovery.remove(url)
                log("pending dictation recovered: \(String(format: "%.2f", duration)) s audio → \(String(format: "%.2f", timing.totalSeconds)) s → \(processed.text.count) chars in history")
            } catch {
                log("pending dictation recovery deferred: \(error.localizedDescription)")
            }
        }
    }

    private func prepareForStartupAttempt() {
        cancelMaxDurationAutoRelease()

        if isRecording || audio.isRunning {
            let captured = audio.endRecording()
            if captured.recoveryURL != nil {
                log("startup restart: active dictation preserved for recovery")
            }
        }
        stopRecordingLevelMeter()
        unmuteIfWeMuted()

        isReady = false
        isCoreRuntimeReady = false
        isSpeechModelReady = false
        isRecording = false
        isBusy = false
        pendingAudioRouteRefresh = false
        shouldResumeRuntimeAfterWake = false
        didLogDeferredWakeRecovery = false
        startupFailure = nil
        clearSpeechModelStartupProgress()
        startupStatusTitle = "Checking local speech model…"
        speechModelDownloadPhase = "checking"
        speechModelDownloadProgressUpdatedAt = Date().timeIntervalSince1970

        hotkey.onPress = nil
        hotkey.onRelease = nil
        hotkey.onReleaseAlternate = nil
        hotkey.onCancel = nil
        hotkey.onShowHistory = nil
        hotkey.onRejectedBusyPress = nil
        hotkey.isRecordingActive = nil
        hotkey.canStartRecording = nil
        hotkey.resetToggleState()
        hotkey.stop()
        if didTouchAudioEngine {
            stopAudioEngineImmediately()
        }

        setMenuBarState(.loading)
        rebuildMenu()
    }

    private func clearSpeechModelStartupProgress() {
        speechModelStartupProgressFraction = nil
        speechModelDownloadPhase = nil
        speechModelDownloadMetrics = nil
        speechModelDownloadProgressUpdatedAt = nil
    }

    private func setStartupPhase(_ phase: String, title: String) {
        startupStatusTitle = title
        speechModelStartupProgressFraction = nil
        speechModelDownloadPhase = phase
        speechModelDownloadMetrics = nil
        speechModelDownloadProgressUpdatedAt = Date().timeIntervalSince1970
        rebuildMenu()
    }

    private func updateSpeechModelStartupProgress(_ update: SpeechModelProgressUpdate) {
        guard startupTask != nil, !isTerminating else { return }
        guard update.title != startupStatusTitle
            || update.fraction != speechModelStartupProgressFraction
            || update.phase != speechModelDownloadPhase
            || update.metrics != speechModelDownloadMetrics
            || update.didAdvance else { return }
        startupStatusTitle = update.title
        speechModelStartupProgressFraction = update.fraction
        speechModelDownloadPhase = update.phase
        speechModelDownloadMetrics = update.metrics
        if update.didAdvance {
            speechModelDownloadProgressUpdatedAt = Date().timeIntervalSince1970
        }
        rebuildMenu()
    }

    private func recordStartupFailure(stage: StartupFailureStage, error: Error, reason: String) {
        if stage == .speechModel,
           let fallback = fallbackSpeechModelProfileAfterStartupFailure,
           fallback != settings.speechModelProfile,
           !isTerminating {
            let failedProfile = settings.speechModelProfile
            fallbackSpeechModelProfileAfterStartupFailure = nil
            settings.speechModelProfile = fallback
            isSwitchingSpeechModel = true
            isCoreRuntimeReady = false
            isSpeechModelReady = false
            isReady = false
            isRecording = false
            isBusy = false
            startupFailure = nil
            startupStatusTitle = "Falling back to \(fallback.shortName)…"
            clearSpeechModelStartupProgress()
            setMenuBarState(.loading)
            log("ASR: \(failedProfile.shortName) failed to load during switch; falling back to \(fallback.shortName): \(startupFailureLogDetail(stage: stage, error: error))")
            rebuildMenu()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTerminating else { return }
                Task { @MainActor in
                    await self.asr.unload()
                    self.isSwitchingSpeechModel = false
                    self.startStartup(reason: "speech model fallback")
                }
            }
            return
        }

        fallbackSpeechModelProfileAfterStartupFailure = nil
        isCoreRuntimeReady = false
        if stage == .speechModel {
            isSpeechModelReady = false
        }
        isReady = false
        isRecording = false
        isBusy = false
        clearSpeechModelStartupProgress()
        stopRecordingLevelMeter()

        hotkey.onPress = nil
        hotkey.onRelease = nil
        hotkey.onReleaseAlternate = nil
        hotkey.onCancel = nil
        hotkey.onShowHistory = nil
        hotkey.onRejectedBusyPress = nil
        hotkey.isRecordingActive = nil
        hotkey.canStartRecording = nil
        hotkey.resetToggleState()
        hotkey.stop()
        if didTouchAudioEngine {
            stopAudioEngineImmediately()
        }

        let detail = startupFailureDetail(stage: stage, error: error)
        startupFailure = StartupFailure(stage: stage, detail: detail)
        log("startup failed (\(reason), \(stage)): \(startupFailureLogDetail(stage: stage, error: error))")
        if stage == .audioInput { scheduleAudioInputRecovery() }
        setMenuBarState(.error)
        if !missingPermissions().isEmpty {
            startPermissionReadinessMonitor(reason: reason)
        }
        rebuildMenu()
    }

    private func startAudioInputWithRetries(reason: String,
                                            initialStatusTitle: String) async throws {
        // Starting the engine without microphone access makes macOS prompt
        // right away, before the user has clicked Grant. Show the window with
        // the Grant buttons and wait for access instead.
        if !Permissions.isGranted(.microphone) {
            enterPermissionBlockedState(reason: reason)
            while !Permissions.isGranted(.microphone) {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                guard !isTerminating, !systemIsSleeping else { throw CancellationError() }
            }
            log("microphone access granted; starting audio input (\(reason))")
        }

        let totalAttempts = AUDIO_START_RETRY_DELAYS_SECONDS.count + 1
        var lastError: Error?

        for attempt in 1...totalAttempts {
            try Task.checkCancellation()
            guard !isTerminating, !systemIsSleeping else { throw CancellationError() }

            startupStatusTitle = attempt == 1
                ? initialStatusTitle
                : "Starting audio input… (\(attempt)/\(totalAttempts))"
            rebuildMenu()

            do {
                didTouchAudioEngine = true
                suppressAudioConfigurationChangesFromAppEngineUpdate()
                try audio.startEngine(inputDevicePreference: settings.inputDevice)
                audioInputPreferenceAtLastEngineStart = settings.inputDevice
                stopAudioEngineImmediately()
                return
            } catch {
                lastError = error
                stopAudioEngineImmediately()
                log("audio startup attempt \(attempt)/\(totalAttempts) failed (\(reason)): \(singleLineLogDetail(audioStartupErrorDescription(error)))")

                guard let delay = audioStartupRetryDelaySeconds(afterFailedAttempt: attempt) else {
                    throw error
                }

                startupStatusTitle = audioStartupRetryStatusTitle(nextAttempt: attempt + 1,
                                                                  totalAttempts: totalAttempts,
                                                                  delaySeconds: delay)
                rebuildMenu()
                try await Task.sleep(nanoseconds: delay * 1_000_000_000)
            }
        }

        if let lastError {
            throw lastError
        }
    }

    // MARK: - Sleep/wake runtime recovery

    private func stopAudioInputRecovery() {
        audioInputRecoveryTimer?.invalidate()
        audioInputRecoveryTimer = nil
        audioInputRecoveryAttempt = 0
    }

    #if DEBUG
    static func testAudioInputRecoveryTimer() throws {
        let app = ShepotApp()
        defer { app.stopAudioInputRecovery() }
        app.isSpeechModelReady = true
        app.startupFailure = StartupFailure(stage: .audioInput, detail: "fixture unavailable microphone")
        app.scheduleAudioInputRecovery()
        guard let first = app.audioInputRecoveryTimer else { throw localSpeechError("Audio failure did not arm recovery") }
        app.scheduleAudioInputRecovery()
        guard app.audioInputRecoveryTimer === first else { throw localSpeechError("Duplicate recovery timer") }
        app.isBusy = true
        app.audioInputRecoveryTimerFired(first)
        guard let deferred = app.audioInputRecoveryTimer, deferred !== first,
              app.audioInputRecoveryAttempt == 0 else { throw localSpeechError("Busy recovery was not deferred") }
        app.stopAudioInputRecovery()
        app.audioInputRecoveryTimerFired(deferred)
        guard app.audioInputRecoveryTimer == nil else { throw localSpeechError("Cancelled timer resumed recovery") }
        app.systemIsSleeping = true
        app.scheduleAudioInputRecovery()
        guard app.audioInputRecoveryTimer == nil else { throw localSpeechError("Recovery armed during sleep") }
        app.systemIsSleeping = false
        app.isBusy = false
        app.scheduleAudioInputRecovery()
        guard app.audioInputRecoveryTimer != nil else { throw localSpeechError("Recovery did not resume") }
        app.stopAudioInputRecovery()
        app.isTerminating = true
        app.scheduleAudioInputRecovery()
        guard app.audioInputRecoveryTimer == nil else { throw localSpeechError("Recovery armed during termination") }
    }
    #endif

    private func scheduleAudioInputRecovery() {
        guard audioInputRecoveryTimer == nil, startupFailure?.stage == .audioInput,
              isSpeechModelReady, !isTerminating, !systemIsSleeping else { return }
        let delay = audioInputRecoveryDelay(attempt: audioInputRecoveryAttempt)
        let timer = Timer(timeInterval: delay, target: self,
                          selector: #selector(audioInputRecoveryTimerFired(_:)), userInfo: nil, repeats: false)
        timer.tolerance = min(2, delay / 5)
        audioInputRecoveryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        log("audio input recovery scheduled in \(Int(delay))s")
    }

    @objc private func audioInputRecoveryTimerFired(_ timer: Timer) {
        guard audioInputRecoveryTimer === timer else { return }
        timer.invalidate()
        audioInputRecoveryTimer = nil
        switch audioInputRecoveryAction(hasAudioFailure: startupFailure?.stage == .audioInput,
                                       modelReady: isSpeechModelReady,
                                       terminating: isTerminating, sleeping: systemIsSleeping,
                                       occupied: isRecording || audio.isRunning || isBusy || startupTask != nil || isRestartingAudioInput,
                                       permissionsGranted: missingPermissions().isEmpty) {
        case .stop:
            stopAudioInputRecovery()
        case .wait:
            scheduleAudioInputRecovery()
        case .retry:
            audioInputRecoveryAttempt = min(audioInputRecoveryAttempt + 1, 3)
            startAudioRuntimeAfterWake(reason: "automatic audio input recovery")
        }
    }

    private func handleSystemWillSleep() {
        guard !isTerminating else { return }
        systemIsSleeping = true
        // An unavailable microphone must not erase the intent to resume after sleep.
        if startupFailure?.stage == .audioInput || isRestartingAudioInput || startupTask != nil {
            shouldResumeRuntimeAfterWake = true
        }
        stopAudioInputRecovery()

        if shouldResumeRuntimeAfterSystemSleep(isTerminating: isTerminating,
                                               isCoreRuntimeReady: isCoreRuntimeReady,
                                               isReady: isReady,
                                               isRecording: isRecording,
                                               audioIsRunning: audio.isRunning) {
            shouldResumeRuntimeAfterWake = true
            didLogDeferredWakeRecovery = false
        }

        if isRecording || audio.isRunning {
            cancelActiveRecording(reason: "system sleep", runDeferredRefresh: false)
        }

        guard isCoreRuntimeReady || isReady else {
            rebuildMenu()
            return
        }

        pauseAudioRuntimeForSystemSleep()
    }

    private func handleSystemDidWake() {
        guard !isTerminating else { return }
        systemIsSleeping = false
        guard shouldResumeRuntimeAfterWake else { return }
        log("system wake detected")
        recoverRuntimeAfterWakeIfNeeded(reason: "system wake")
    }

    private func pauseAudioRuntimeForSystemSleep() {
        cancelMaxDurationAutoRelease()
        stopRecordingLevelMeter()
        unmuteIfWeMuted()

        isReady = false
        isCoreRuntimeReady = false
        isRecording = false
        pendingAudioRouteRefresh = false
        hotkey.onPress = nil
        hotkey.onRelease = nil
        hotkey.onReleaseAlternate = nil
        hotkey.onCancel = nil
        hotkey.onShowHistory = nil
        hotkey.onRejectedBusyPress = nil
        hotkey.isRecordingActive = nil
        hotkey.canStartRecording = nil
        hotkey.resetToggleState()
        hotkey.stop()
        stopAudioEngineImmediately()

        startupFailure = nil
        startupStatusTitle = "Waiting for system wake…"
        setMenuBarState(isBusy ? .busy : .loading)
        log("system sleep: audio runtime paused")
        rebuildMenu()
    }

    private func recoverRuntimeAfterWakeIfNeeded(reason: String) {
        guard !systemIsSleeping else { return }
        switch wakeRuntimeRecoveryAction(shouldResumeAfterWake: shouldResumeRuntimeAfterWake,
                                         isTerminating: isTerminating,
                                         hasStartupTask: startupTask != nil || isRestartingAudioInput,
                                         isBusy: isBusy,
                                         isSpeechModelReady: isSpeechModelReady) {
        case .ignore:
            return
        case .deferUntilIdle:
            if !didLogDeferredWakeRecovery {
                didLogDeferredWakeRecovery = true
                log("system wake recovery deferred until idle")
            }
            rebuildMenu()
        case .startAudioRuntime:
            shouldResumeRuntimeAfterWake = false
            didLogDeferredWakeRecovery = false
            startAudioRuntimeAfterWake(reason: reason)
        case .startFullStartup:
            shouldResumeRuntimeAfterWake = false
            didLogDeferredWakeRecovery = false
            startStartup(reason: reason)
        }
    }

    private func startAudioRuntimeAfterWake(reason: String) {
        guard !systemIsSleeping else { return }
        guard !isRestartingAudioInput else {
            return
        }
        guard startupTask == nil, !isBusy, !isTerminating else {
            shouldResumeRuntimeAfterWake = true
            recoverRuntimeAfterWakeIfNeeded(reason: reason)
            return
        }

        audioInputRecoveryTimer?.invalidate()
        audioInputRecoveryTimer = nil
        isReady = false
        isCoreRuntimeReady = false
        isRecording = false
        pendingAudioRouteRefresh = false
        isRestartingAudioInput = true
        startupFailure = nil
        startupStatusTitle = "Restarting audio input…"
        hotkey.onPress = nil
        hotkey.onRelease = nil
        hotkey.onReleaseAlternate = nil
        hotkey.onCancel = nil
        hotkey.onShowHistory = nil
        hotkey.onRejectedBusyPress = nil
        hotkey.isRecordingActive = nil
        hotkey.canStartRecording = nil
        hotkey.resetToggleState()
        hotkey.stop()
        stopAudioEngineImmediately()
        setMenuBarState(.loading)
        rebuildMenu()

        Task { @MainActor in
            defer {
                isRestartingAudioInput = false
                recoverRuntimeAfterWakeIfNeeded(reason: "audio recovery finished after wake")
            }
            do {
                try await startAudioInputWithRetries(reason: reason,
                                                     initialStatusTitle: "Restarting audio input…")
                guard !isTerminating, !systemIsSleeping else { return }
                isCoreRuntimeReady = true
                startupStatusTitle = "Finishing setup…"
                completeReadinessIfPossible(reason: reason)
            } catch {
                guard !isTerminating, !systemIsSleeping else { return }
                recordStartupFailure(stage: .audioInput, error: error, reason: reason)
            }
        }
    }

    // MARK: - Permission readiness

    private func enterPermissionBlockedState(missing: [Permission]? = nil, reason: String) {
        let missing = missing ?? missingPermissions()
        guard !missing.isEmpty else {
            completeReadinessIfPossible(reason: reason)
            return
        }

        if isRecording || audio.isRunning {
            recoverActiveRecordingToHistory(reason: "permission lost: \(reason)") { [weak self] in
                self?.enterPermissionBlockedState(missing: missing, reason: reason)
            }
            return
        }

        cancelMaxDurationAutoRelease()
        if audio.isEngineStarted {
            stopAudioEngineImmediately()
        }
        stopRecordingLevelMeter()
        unmuteIfWeMuted()

        isReady = false
        isRecording = false
        isBusy = false
        hotkey.onPress = nil
        hotkey.onRelease = nil
        hotkey.onReleaseAlternate = nil
        hotkey.onCancel = nil
        hotkey.onShowHistory = nil
        hotkey.onRejectedBusyPress = nil
        hotkey.isRecordingActive = nil
        hotkey.canStartRecording = nil
        hotkey.resetToggleState()
        hotkey.stop()

        logPermissionReadinessWait(missing)
        startPermissionReadinessMonitor(reason: reason)
        setMenuBarState(.loading)
        rebuildMenu()
        // Without these permissions the shortcut silently does nothing; show
        // the window with the Grant buttons once instead of waiting quietly.
        if !didOpenWindowForMissingPermissions {
            didOpenWindowForMissingPermissions = true
            openWindowAutomatically(reason: "missing \(missing.map(\.rawValue).joined(separator: ", "))")
        }
    }

    /// Never during self-tests: they create agents and must not spawn windows.
    private func openWindowAutomatically(reason: String) {
        guard !CommandLine.arguments.contains("--self-test") else { return }
        log("opening the Shepot window: \(reason)")
        openControlPanelFromAgent()
    }

    private func missingPermissions() -> [Permission] {
        Permission.allCases.filter { !Permissions.isGranted($0) }
    }

    @discardableResult
    private func logPermissionReadinessWait(_ missing: [Permission]) -> Bool {
        let key = missing.map(\.rawValue).joined(separator: "|")
        guard key != lastPermissionReadinessMissingKey else { return false }
        lastPermissionReadinessMissingKey = key
        log("readiness retry waiting for permissions: \(missing.map(\.rawValue).joined(separator: ", "))")
        return true
    }

    private func startPermissionReadinessMonitor(reason: String) {
        guard permissionReadinessTimer == nil else { return }
        log("permission readiness monitor started (\(reason))")
        permissionReadinessTimer = Timer.scheduledTimer(timeInterval: 2,
                                                        target: self,
                                                        selector: #selector(permissionReadinessTimerFired(_:)),
                                                        userInfo: nil,
                                                        repeats: true)
        permissionReadinessTimer?.tolerance = 0.5
    }

    private func stopPermissionReadinessMonitor() {
        guard permissionReadinessTimer != nil else { return }
        permissionReadinessTimer?.invalidate()
        permissionReadinessTimer = nil
        lastPermissionReadinessMissingKey = nil
        log("permission readiness monitor stopped")
    }

    @objc private func permissionReadinessTimerFired(_ timer: Timer) {
        guard isCoreRuntimeReady else {
            let missing = missingPermissions()
            guard !missing.isEmpty else {
                permClickCount.removeAll()
                stopPermissionReadinessMonitor()
                rebuildMenu()
                return
            }
            if logPermissionReadinessWait(missing) {
                rebuildMenu()
            }
            return
        }

        if isReady {
            let missing = missingPermissions()
            guard !missing.isEmpty else {
                permClickCount.removeAll()
                stopPermissionReadinessMonitor()
                rebuildMenu()
                return
            }
            enterPermissionBlockedState(missing: missing, reason: "permission monitor")
            return
        }

        completeReadinessIfPossible(reason: "permission monitor")
    }

    // MARK: - File imports

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        var didImport = false
        for filename in filenames {
            let url = URL(fileURLWithPath: filename)
            if importCorrectionsFromUserSelectedFile(url) {
                didImport = true
            }
        }
        sender.reply(toOpenOrPrint: didImport ? .success : .failure)
    }

    // MARK: - Menu bar appearance
    //
    // Same silhouette across all states; only colour shifts. The
    // template image is used for idle/loading/busy so it auto-adapts to
    // light/dark menu bar. For recording/error we swap to pre-rendered,
    // non-template images: NSStatusItem.button silently drops
    // contentTintColor on template images in some macOS configurations,
    // so baking the colour into the image is the only reliable way to
    // guarantee the recording state actually reads.

    private func configureStatusItemImage() {
        guard let button = statusItem.button else { return }
        let configuration = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
        let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Shepot")?
            .withSymbolConfiguration(configuration)
        image?.isTemplate = true
        templateImage = image
        recordingImage = image.map { tintedCopy(of: $0, with: settings.recordingHUDRecordingColor.nsColor) }
        errorImage = image.map { tintedCopy(of: $0, with: .systemYellow) }
        button.image = image
        button.imagePosition = .imageOnly
        if image == nil {
            button.title = "SD"
            log("statusItem: waveform symbol unavailable — text fallback")
        }
        button.toolTip = "Shepot"
    }

    private func updateMenuBarVisibility() {
        if statusItem.menu == nil {
            // Filled in menuNeedsUpdate so the status line is current on open.
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.delegate = self
            statusItem.menu = menu
        }
        statusItem.button?.setAccessibilityLabel("Shepot")
        statusItem.button?.toolTip = "Shepot"
        statusItem.length = NSStatusItem.squareLength
        // Always shown: the icon is the only sign that the background service runs.
        // People who want it gone hide it in System Settings → Menu Bar.
        statusItem.isVisible = true
    }

    private func tintedCopy(of source: NSImage, with color: NSColor) -> NSImage {
        let size = source.size
        let rect = NSRect(origin: .zero, size: size)
        let tinted = NSImage(size: size)
        tinted.lockFocus()
        drawTintedIcon(source, in: rect, color: color)
        tinted.unlockFocus()
        tinted.isTemplate = false
        return tinted
    }

    private func drawTintedIcon(_ source: NSImage, in rect: NSRect, color: NSColor) {
        source.draw(in: rect,
                    from: NSRect(origin: .zero, size: source.size),
                    operation: .sourceOver,
                    fraction: 1.0)
        color.set()
        rect.fill(using: .sourceAtop)
    }

    private func setMenuBarState(_ state: MenuBarState) {
        guard let button = statusItem.button else { return }
        switch state {
        case .loading:
            // Subtle dim while the model compiles. nil contentTintColor
            // = system default (black/white per theme); .tertiary gives
            // a "this is here but not yet active" feel.
            button.image = templateImage
            button.contentTintColor = .tertiaryLabelColor
        case .idle:
            // Default tint — macOS auto-handles light/dark menu bar.
            button.image = templateImage
            button.contentTintColor = nil
        case .recording:
            button.image = recordingImage ?? templateImage
            button.contentTintColor = nil
        case .busy:
            // Transcribe is typically <200 ms, briefer than a perceptible
            // colour change. Leave at default; the menu's first row says
            // "Transcribing" if the user pops it open.
            button.image = templateImage
            button.contentTintColor = nil
        case .error:
            button.image = errorImage ?? templateImage
            button.contentTintColor = nil
        }
    }

    private func startRecordingLevelMeter(initialContext: InsertionTargetQueryContext?) {
        recordingLevelTimer?.invalidate()
        recordingLevelTimer = nil
        recordingVisualLevel = 0
        lastRecordingLevelSequence = 0
        staleRecordingLevelTicks = 0
        recordingHUDPhase = 0
        recordingHUDInsertionTargetFrame = nil
        recordingHUDInsertionTargetVisualFrame = nil
        recordingHUDFallbackWindowFrame = nil
        recordingHUDTranscribingStartedAt = nil
        lastRecordingHUDTargetRefreshAt = nil
        recordingHUDRetargetWorkItem?.cancel()
        recordingHUDRetargetWorkItem = nil
        recordingHUDTargetSessionToken &+= 1
        recordingHUDTargetQueryInFlight = false
        recordingHUDWaitingForInitialTarget = settings.showRecordingWaveform && selectedRecordingHUDNotchGeometry() == nil
        if settings.showRecordingWaveform, selectedRecordingHUDNotchGeometry() != nil {
            showRecordingHUD(mode: .recording, level: 0)
        }
        recordingHUDTargetStabilizer.reset(initialApplicationPID: initialContext?.applicationPID)
        setMenuBarState(.recording)
        let timer = Timer(timeInterval: 1.0 / 24.0,
                          target: self,
                          selector: #selector(recordingLevelTimerFired(_:)),
                          userInfo: nil,
                          repeats: true)
        timer.tolerance = 1.0 / 48.0
        RunLoop.main.add(timer, forMode: .common)
        recordingLevelTimer = timer

        if let initialContext {
            requestRecordingHUDTarget(context: initialContext, isInitial: true)
        } else {
            recordingHUDWaitingForInitialTarget = false
            log("text insertion target unavailable at recording start: frontmost application unavailable")
            if settings.showRecordingWaveform {
                showRecordingHUD(mode: .recording, level: 0)
            }
        }
    }

    private func stopRecordingLevelMeter(resetImage: Bool = true, hideHUD: Bool = true) {
        Sounds.cancelStart()
        recordingSoundMuteWorkItem?.cancel()
        recordingSoundMuteWorkItem = nil
        recordingStartSoundWorkItem?.cancel()
        recordingStartSoundWorkItem = nil
        recordingHUDView?.cancelNotchStartFeedback()
        recordingLevelTimer?.invalidate()
        recordingLevelTimer = nil
        recordingVisualLevel = 0
        lastRecordingLevelSequence = 0
        staleRecordingLevelTicks = 0
        if !isRecording {
            stopRecordingHUDTargetTracking(clearTarget: false)
        }
        if hideHUD {
            recordingHUDPhase = 0
        }
        if hideHUD {
            hideRecordingHUD()
        }
        if resetImage, isRecording {
            setMenuBarState(.recording)
        }
    }

    @objc private func recordingLevelTimerFired(_ timer: Timer) {
        guard isRecording else {
            stopRecordingLevelMeter()
            return
        }
        if selectedRecordingHUDNotchGeometry() != nil {
            refreshRecordingHUDInsertionTargetIfNeeded(at: ProcessInfo.processInfo.systemUptime)
            if settings.showRecordingWaveform {
                if recordingHUDPanel?.isVisible != true {
                    showRecordingHUD(mode: .recording, level: 0)
                }
            } else {
                hideRecordingHUD()
            }
            return
        }
        let snapshot = audio.latestRecordingLevelSnapshot()
        if snapshot.sequence == lastRecordingLevelSequence {
            staleRecordingLevelTicks += 1
        } else {
            lastRecordingLevelSequence = snapshot.sequence
            staleRecordingLevelTicks = 0
        }
        let unsuppressedLevel = staleRecordingLevelTicks > 8 ? 0 : snapshot.level
        let rawLevel = visibleRecordingLevel(rawLevel: unsuppressedLevel)
        let attack: Float = rawLevel > recordingVisualLevel ? 0.65 : 0.28
        recordingVisualLevel += (rawLevel - recordingVisualLevel) * attack
        let now = ProcessInfo.processInfo.systemUptime
        refreshRecordingHUDInsertionTargetIfNeeded(at: now)
        if settings.showRecordingWaveform {
            guard !recordingHUDWaitingForInitialTarget else { return }
            if recordingHUDPanel?.isVisible == true {
                updateRecordingHUD(mode: .recording, level: recordingVisualLevel)
            } else {
                showRecordingHUD(mode: .recording, level: recordingVisualLevel)
            }
        } else {
            hideRecordingHUD()
        }
    }

    private var recordingHUDExpandedSize: NSSize {
        selectedRecordingHUDNotchGeometry()?.frame.size ?? settings.recordingHUDSize.expandedSize
    }

    private func showRecordingHUD(mode: RecordingHUDMode,
                                  level: Float) {
        Sounds.cancelDone()
        guard settings.showRecordingWaveform else { return }
        let panel = recordingHUDPanel ?? makeRecordingHUDPanel()
        recordingHUDPanel = panel
        let shouldAnimate = !panel.isVisible
        if let view = recordingHUDView {
            configureRecordingHUDView(view)
            view.mode = mode
            view.level = level
            view.phase = recordingHUDPhase
        }
        if shouldAnimate {
            animateRecordingHUDIn(panel)
        } else {
            recordingHUDAnimationToken += 1
            stopRecordingHUDRevealAnimation(finish: selectedRecordingHUDNotchGeometry() == nil)
            panel.alphaValue = 1
            recordingHUDView?.revealProgress = 1
            panel.setFrame(recordingHUDFrame(size: recordingHUDExpandedSize), display: true)
            panel.orderFrontRegardless()
        }
        startRecordingHUDMotion()
    }

    private func updateRecordingHUD(mode: RecordingHUDMode,
                                    level: Float) {
        if let view = recordingHUDView {
            configureRecordingHUDView(view)
            view.mode = mode
            view.level = level
            view.phase = recordingHUDPhase
        }
    }

    private func showTranscribingHUD() {
        guard settings.showRecordingWaveform else { return }
        recordingHUDTranscribingStartedAt = ProcessInfo.processInfo.systemUptime
        if recordingHUDPanel?.isVisible == true {
            updateRecordingHUD(mode: .transcribing, level: 0)
        } else {
            showRecordingHUD(mode: .transcribing, level: 0)
        }
        startRecordingHUDMotion()
    }

    private func hideRecordingHUD(playCompletionSound: Bool = false) {
        if playCompletionSound {
            let token = recordingHUDAnimationToken
            Sounds.playDone { [weak self] in
                guard let self, self.recordingHUDAnimationToken == token,
                      !self.isRecording, !self.isBusy else { return }
                self.hideRecordingHUD()
            }
            return
        }
        recordingHUDRetargetWorkItem?.cancel()
        recordingHUDRetargetWorkItem = nil
        guard let panel = recordingHUDPanel else {
            stopRecordingHUDMotion()
            recordingHUDInsertionTargetFrame = nil
            recordingHUDInsertionTargetVisualFrame = nil
            recordingHUDFallbackWindowFrame = nil
            lastRecordingHUDTargetRefreshAt = nil
            stopRecordingHUDTargetTracking(clearTarget: true)
            return
        }
        recordingHUDAnimationToken += 1
        stopRecordingHUDRevealAnimation(finish: false)
        guard panel.isVisible else {
            stopRecordingHUDMotion()
            panel.alphaValue = 1
            panel.setFrame(recordingHUDFrame(size: recordingHUDExpandedSize), display: false)
            recordingHUDView?.mode = .recording
            recordingHUDView?.level = 0
            recordingHUDView?.phase = 0
            recordingHUDView?.revealProgress = 1
            recordingHUDInsertionTargetFrame = nil
            recordingHUDInsertionTargetVisualFrame = nil
            recordingHUDFallbackWindowFrame = nil
            lastRecordingHUDTargetRefreshAt = nil
            stopRecordingHUDTargetTracking(clearTarget: true)
            return
        }

        let token = recordingHUDAnimationToken
        panel.alphaValue = 1
        panel.setFrame(recordingHUDFrame(size: recordingHUDExpandedSize),
                       display: false)
        startRecordingHUDRevealAnimation(from: recordingHUDView?.revealProgress ?? 1,
                                         to: 0,
                                         duration: selectedRecordingHUDNotchGeometry() == nil ? RECORDING_HUD_ANIMATE_OUT_SECONDS : NotchGlowHostView.departureDuration) { [weak panel, weak self] in
            guard let self, let panel else { return }
            guard self.recordingHUDAnimationToken == token else { return }
            panel.orderOut(nil)
            panel.alphaValue = 1
            panel.setFrame(self.recordingHUDFrame(size: self.recordingHUDExpandedSize),
                           display: false)
            self.recordingHUDView?.mode = .recording
            self.recordingHUDView?.level = 0
            self.recordingHUDView?.phase = 0
            self.recordingHUDView?.revealProgress = 1
            self.recordingHUDInsertionTargetFrame = nil
            self.recordingHUDInsertionTargetVisualFrame = nil
            self.recordingHUDFallbackWindowFrame = nil
            self.lastRecordingHUDTargetRefreshAt = nil
            self.stopRecordingHUDTargetTracking(clearTarget: true)
            self.stopRecordingHUDMotion()
        }
    }

    private func startRecordingHUDMotion() {
        guard recordingHUDDisplayLink == nil,
              let view = recordingHUDView else {
            return
        }
        lastRecordingHUDMotionAt = ProcessInfo.processInfo.systemUptime
        let displayLink = view.displayLink(target: self,
                                           selector: #selector(recordingHUDDisplayLinkFired(_:)))
        let maxFPS = min(RECORDING_HUD_DISPLAY_LINK_MAX_FPS,
                         Float(view.window?.screen?.maximumFramesPerSecond ?? 120))
        displayLink.preferredFrameRateRange = CAFrameRateRange(
            minimum: maxFPS,
            maximum: maxFPS,
            preferred: maxFPS
        )
        displayLink.add(to: .main, forMode: .common)
        recordingHUDDisplayLink = displayLink
    }

    private func stopRecordingHUDMotion() {
        recordingHUDDisplayLink?.invalidate()
        recordingHUDDisplayLink = nil
        lastRecordingHUDMotionAt = nil
    }

    @objc private func recordingHUDDisplayLinkFired(_ displayLink: CADisplayLink) {
        let hudIsVisible = recordingHUDPanel?.isVisible == true
        guard hudIsVisible || recordingHUDRevealStartedAt != nil else {
            stopRecordingHUDMotion()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let previous = lastRecordingHUDMotionAt ?? now
        let dt = max(0.001, min(0.05, now - previous))
        lastRecordingHUDMotionAt = now

        advanceRecordingHUDRevealAnimation(at: now)
        if let geometry = selectedRecordingHUDNotchGeometry() {
            if recordingHUDView?.notchGeometry != geometry {
                recordingHUDView?.notchGeometry = geometry
                recordingHUDPanel?.level = .statusBar
                recordingHUDPanel?.setFrame(geometry.frame, display: true)
            }
            if isRecording {
                let snapshot = audio.latestRecordingLevelSnapshot(forNotch: true)
                if snapshot.sequence != lastRecordingLevelSequence {
                    lastRecordingLevelSequence = snapshot.sequence
                    lastNotchAudioAt = now
                }
                let level = now - (lastNotchAudioAt ?? now) > 0.18 ? 0 : snapshot.level
                recordingVisualLevel = visibleRecordingLevel(rawLevel: level)
                recordingHUDView?.level = recordingVisualLevel
            }
            recordingHUDView?.advanceNotchGlow(deltaTime: dt)
            #if DEBUG
            if notchFrameIntervals.count < 1500 { notchFrameIntervals.append(now - previous) }
            #endif
            return
        }
        if recordingHUDView?.notchGeometry != nil {
            recordingHUDView?.notchGeometry = nil
            recordingHUDPanel?.level = .floating
            recordingHUDPanel?.setFrame(recordingHUDFrame(size: recordingHUDExpandedSize), display: true)
        }
        let mode = recordingHUDView?.mode
            ?? ((isBusy && !isRecording) ? .transcribing : .recording)
        let speed = recordingHUDPhaseSpeed(mode: mode, level: recordingVisualLevel)
        recordingHUDPhase += CGFloat(dt) * speed
        recordingHUDView?.phase = recordingHUDPhase
        _ = moveRecordingHUDTowardInsertionTarget(deltaTime: dt)
        recordingHUDView?.displayIfNeeded()
    }

    private func makeRecordingHUDPanel() -> NSPanel {
        let size = recordingHUDExpandedSize
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        let view = RecordingHUDView(frame: NSRect(origin: .zero, size: size))
        configureRecordingHUDView(view)
        view.autoresizingMask = [.width, .height]
        panel.contentView = view
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        if selectedRecordingHUDNotchGeometry() != nil { panel.animationBehavior = .none }
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = selectedRecordingHUDNotchGeometry() == nil ? .floating : .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        recordingHUDView = view
        return panel
    }

    private func configureRecordingHUDView(_ view: RecordingHUDView) {
        view.notchPalette = settings.notchGlowPalette
        view.notchGeometry = selectedRecordingHUDNotchGeometry()
        recordingHUDPanel?.level = view.notchGeometry == nil ? .floating : .statusBar
        view.visualScale = settings.recordingHUDSize.visualScale
        view.recordingColor = settings.recordingHUDRecordingColor.nsColor
        view.transcribingColor = settings.recordingHUDTranscribingColor.nsColor
        view.backgroundStyle = settings.recordingHUDBackgroundStyle
    }

    static func diagnoseNotchAudio(withCue: Bool = false, warmCapture: Bool = false) throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        guard selectedRecordingHUDNotchGeometry() != nil else {
            throw NSError(domain: "Shepot.NotchAudio", code: 1)
        }
        let owner = ShepotApp()
        owner.recordingHUDPanel = owner.makeRecordingHUDPanel()
        if withCue { Sounds.prepareStart() }
        if warmCapture {
            let preparingAt = ProcessInfo.processInfo.systemUptime
            try owner.audio.startEngine(inputDevicePreference: owner.settings.inputDevice)
            owner.audio.stopEngine()
            guard !owner.audio.isEngineStarted, !owner.audio.isRunning else {
                throw localSpeechError("Microphone remained active after startup preparation")
            }
            print(String(format: "NOTCH_PREFLIGHT duration=%.1fms microphone_stopped=true",
                         (ProcessInfo.processInfo.systemUptime - preparingAt) * 1000))
        }
        let requestedAt = ProcessInfo.processInfo.systemUptime
        owner.audio.startRecordingAsync(inputDevicePreference: owner.settings.inputDevice,
                                        recoveryJournal: nil) { result in
            let completedAt = ProcessInfo.processInfo.systemUptime
            print(String(format: "NOTCH_STARTUP audio=%.1fms result=%@",
                         (completedAt - requestedAt) * 1000, String(describing: result)))
        }
        owner.isRecording = true
        owner.showRecordingHUD(mode: .recording, level: 0)
        if withCue {
            let playback = Sounds.makeStartPlayback(metering: owner.audio) { duration in
                print("NOTCH_STARTUP cue_duration=\(duration)s")
            }
            _ = owner.recordingHUDView?.whenNotchStartFrameIsPresented(immediate: { playback($0) }) {
                playback(nil)
            }
        }
        let hudRequestedAt = ProcessInfo.processInfo.systemUptime
        print(String(format: "NOTCH_STARTUP before_frames=%.1fms audio=parallel",
                     (hudRequestedAt - requestedAt) * 1000))
        defer {
            Sounds.cancelStart()
            owner.isRecording = false
            _ = owner.audio.endRecording()
            owner.audio.stopEngine()
            owner.recordingHUDPanel?.orderOut(nil)
            owner.recordingHUDView?.revealProgress = 0
            owner.stopRecordingHUDMotion()
        }
        let deadline = Date(timeIntervalSinceNow: 8)
        var previous: UInt64 = 0
        var levels: [Float] = []
        var meterTimes: [TimeInterval] = []
        var lastPump = ProcessInfo.processInfo.systemUptime
        var maxPumpGap: TimeInterval = 0
        while Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            let pumpedAt = ProcessInfo.processInfo.systemUptime
            maxPumpGap = max(maxPumpGap, pumpedAt-lastPump)
            lastPump = pumpedAt
            let snapshot = owner.audio.latestRecordingLevelSnapshot(forNotch: true)
            if snapshot.sequence != previous {
                levels.append(snapshot.level)
                meterTimes.append(pumpedAt)
                previous = snapshot.sequence
            }
        }
        let frames = owner.recordingHUDView?.notchRenderedFrames ?? 0
        print("NOTCH_MIC buffers=\(levels.count) min=\(levels.min() ?? 0) max=\(levels.max() ?? 0) frames=\(frames)")
        let meterIntervals = zip(meterTimes, meterTimes.dropFirst()).map { $1 - $0 }.sorted()
        if !meterIntervals.isEmpty {
            print(String(format: "NOTCH_MIC_CADENCE median=%.2fms p95=%.2fms",
                         meterIntervals[meterIntervals.count / 2] * 1000,
                         meterIntervals[Int(Double(meterIntervals.count - 1) * 0.95)] * 1000))
        }
        print(String(format: "NOTCH_MAIN_LOOP max_pump_gap=%.1fms cue=%@", maxPumpGap * 1000, withCue ? "on" : "off"))
        if let timing = owner.recordingHUDView?.notchEntrancePresented,
           let origin = timing.origin, let first = timing.first,
           let opened = timing.opened, let settled = timing.complete {
            print(String(format: "NOTCH_REQUEST_TO_PRESENT first=%.1fms opened=%.1fms settled=%.1fms",
                         (origin+first-requestedAt)*1000, (origin+opened-requestedAt)*1000,
                         (origin+settled-requestedAt)*1000))
        }
        let captured = owner.audio.endRecording()
        print("NOTCH_CAPTURE samples=\(captured.samples.count) sample_rate=\(SAMPLE_RATE) finite=\(captured.samples.allSatisfy(\.isFinite))")
        guard levels.count >= 40, frames > 400 else {
            throw NSError(domain: "Shepot.NotchAudio", code: 2)
        }
    }

    static func diagnoseStartCueMeter() throws {
        let capture = AudioCapture()
        let settings = Settings()
        Sounds.prepareStart()
        try capture.startRecording(inputDevicePreference: settings.inputDevice)
        defer {
            Sounds.cancelStart()
            _ = capture.endRecording()
            capture.stopEngine()
        }
        let origin = ProcessInfo.processInfo.systemUptime
        var previous: UInt64 = 0
        var nextCue = 1.0
        var cueCount = 0
        var maxRaw = 0.0
        var maxMeter = 0.0
        var cueFrames = 0
        while ProcessInfo.processInfo.systemUptime - origin < 8 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            let elapsed = ProcessInfo.processInfo.systemUptime - origin
            if elapsed >= nextCue, cueCount < 3 {
                Sounds.playStart(metering: capture) { duration in print("CUE_METER cue_duration=\(duration)") }
                cueCount += 1
                nextCue += 2.5
            }
            let snapshot = capture.latestRecordingLevelSnapshot(forNotch: true)
            guard snapshot.sequence != previous else { continue }
            previous = snapshot.sequence
            let energy = capture.recordingMeterDiagnostic()
            if energy.cueWeight >= 0.99 {
                maxRaw = max(maxRaw, energy.rawRMS)
                maxMeter = max(maxMeter, energy.meterRMS)
                cueFrames += 1
            }
            print(String(format: "CUE_METER t=%.3f raw_rms=%.6f meter_rms=%.6f notch=%.4f weight=%.3f",
                         elapsed, energy.rawRMS, energy.meterRMS, snapshot.level, energy.cueWeight))
        }
        guard cueFrames >= 15, maxRaw > 0.000001 else {
            throw localSpeechError("Start cue meter diagnostic did not receive a measurable live microphone signal")
        }
        print(String(format: "CUE_METER_RESULT cues=%d frames=%d max_raw_rms=%.6f max_meter_rms=%.6f",
                     cueCount, cueFrames, maxRaw, maxMeter))
    }

    #if DEBUG
    static func testNotchHUDLifecycle() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        guard let geometry = selectedRecordingHUDNotchGeometry() else {
            throw NSError(domain: "Shepot.NotchTest", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "A screen with a camera cutout is required"])
        }
        try NotchGlowHostView.testStartupVoice(geometry: geometry)
        let owner = ShepotApp()
        owner.muteAfterRecordingStartSound(duration: 1.22)
        guard let delayedMute = owner.recordingSoundMuteWorkItem,
              owner.systemAudioMutePhase == .idle else {
            throw NSError(domain: "Shepot.NotchTest", code: 15)
        }
        owner.stopRecordingLevelMeter()
        guard delayedMute.isCancelled, owner.recordingSoundMuteWorkItem == nil,
              owner.systemAudioMutePhase == .idle else {
            throw NSError(domain: "Shepot.NotchTest", code: 16)
        }
        print("NOTCH_SOUND_MUTE delayedUntilCueEnds=true cancelledOnStop=true")
        let backdropTestWindow = makeNotchBackdropTestWindow()
        defer { backdropTestWindow?.close() }
        let keyWindow = NSApp.keyWindow
        func advance(_ seconds: TimeInterval) async throws {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        owner.showRecordingHUD(mode: .recording, level: 0)
        var presentedStartCallbacks = 0
        let armed = owner.recordingHUDView?.whenNotchStartFrameIsPresented {
            presentedStartCallbacks += 1
        } ?? false
        guard armed else {
            throw NSError(domain: "Shepot.NotchTest", code: 12)
        }
        defer {
            owner.recordingHUDPanel?.orderOut(nil)
            owner.recordingHUDView?.revealProgress = 0
            owner.stopRecordingHUDMotion()
        }
        try await advance(1)
        guard presentedStartCallbacks == 1 else {
            throw NSError(domain: "Shepot.NotchTest", code: 13,
                          userInfo: [NSLocalizedDescriptionKey: "Expected one presented start frame, got \(presentedStartCallbacks)"])
        }
        var cancelledStartCallbacks = 0
        _ = owner.recordingHUDView?.whenNotchStartFrameIsPresented { cancelledStartCallbacks += 1 }
        owner.recordingHUDView?.cancelNotchStartFeedback()
        try await advance(0.05)
        guard cancelledStartCallbacks == 0, presentedStartCallbacks == 1 else {
            throw NSError(domain: "Shepot.NotchTest", code: 14)
        }
        print("NOTCH_START presentedCallbacks=1 cancelledCallbacks=0")
        guard let firstPresented = owner.recordingHUDView?.notchEntrancePresented.first,
              let completePresented = owner.recordingHUDView?.notchEntrancePresented.complete,
              firstPresented >= 0, firstPresented < 0.2,
              completePresented >= NotchGlowHostView.arrivalDuration,
              completePresented < NotchGlowHostView.arrivalDuration + 0.2 else {
            throw NSError(domain: "Shepot.NotchTest", code: 17,
                          userInfo: [NSLocalizedDescriptionKey: "Entrance presentation missed its timing budget"])
        }
        guard let firstAge = owner.recordingHUDView?.notchEntrancePresented.firstAge,
              firstAge >= 0, firstAge <= firstPresented,
              firstPresented-firstAge < 0.15,
              completePresented > firstPresented,
              completePresented - firstPresented < NotchGlowHostView.arrivalDuration + 0.1 else {
            throw localSpeechError("Notch entrance did not follow its request-based timeline")
        }
        guard let openedPresented = owner.recordingHUDView?.notchEntrancePresented.opened,
              openedPresented > firstPresented,
              openedPresented - firstPresented < NotchGlowHostView.arrivalRevealDuration + 0.1 else {
            throw localSpeechError("Notch primary reveal missed its timing budget")
        }
        print(String(format: "NOTCH_ENTRANCE first=%.1fms opened=%.1fms complete=%.1fms",
                     firstPresented * 1000, openedPresented * 1000, completePresented * 1000))
        guard let panel = owner.recordingHUDPanel,
              panel.frame == geometry.frame,
              panel.ignoresMouseEvents,
              NSApp.keyWindow === keyWindow,
              owner.recordingHUDView?.notchGlowIsActive == true else {
            throw NSError(domain: "Shepot.NotchTest", code: 2)
        }
        guard (owner.recordingHUDView?.notchBackdropUpdates ?? 0) > 10 else {
            throw NSError(domain: "Shepot.NotchTest", code: 9,
                          userInfo: [NSLocalizedDescriptionKey: "Native backdrop mask is not updating"])
        }
        print("NOTCH_BACKDROP maskUpdates=\(owner.recordingHUDView?.notchBackdropUpdates ?? 0) \(owner.recordingHUDView?.notchBackdropGeometry ?? "missing")")
        guard owner.recordingHUDView?.notchBackdropIsAligned == true else {
            throw NSError(domain: "Shepot.NotchTest", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: owner.recordingHUDView?.notchBackdropGeometry ?? "missing"])
        }
        guard owner.recordingHUDView?.notchBackdropFramesSynchronized == true else {
            throw NSError(domain: "Shepot.NotchTest", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "Color and backdrop frame counts differ"])
        }
        print("NOTCH_PRESENT synchronizedFrames=\(owner.recordingHUDView?.notchRenderedFrames ?? 0)")
        if ProcessInfo.processInfo.environment["SHEPOT_GLASS_LAYOUT_ONLY"] == "1" { return }
        for level in [Float(0.15), 0.9, 0.35, 0.8] {
            owner.updateRecordingHUD(mode: .recording, level: level)
            try await advance(0.7)
        }
        owner.showTranscribingHUD()
        try await advance(2)
        owner.showRecordingHUD(mode: .error, level: 0)
        try await advance(1)
        owner.hideRecordingHUD()
        try await advance(0.75)
        guard !panel.isVisible, owner.recordingHUDDisplayLink == nil,
              owner.recordingHUDView?.notchGlowIsActive == false else {
            throw NSError(domain: "Shepot.NotchTest", code: 3)
        }
        owner.showRecordingHUD(mode: .recording, level: 0.5)
        try await advance(0.5)
        guard panel.isVisible, owner.recordingHUDView?.notchGlowIsActive == true else {
            throw NSError(domain: "Shepot.NotchTest", code: 4)
        }
        owner.hideRecordingHUD()
        try await advance(0.75)
        guard !panel.isVisible, owner.recordingHUDView?.notchGlowIsActive == false else {
            throw NSError(domain: "Shepot.NotchTest", code: 5)
        }
        for duration in [0.05, 0.2, 5.0] {
            owner.showRecordingHUD(mode: .recording, level: 0.8)
            try await advance(0.6)
            owner.showTranscribingHUD()
            let initialFrames = owner.recordingHUDView?.notchRenderedFrames ?? 0
            let processingSampleStarted = ProcessInfo.processInfo.systemUptime
            try await advance(duration)
            let processingFrames = (owner.recordingHUDView?.notchRenderedFrames ?? 0) - initialFrames
            let processingElapsed = ProcessInfo.processInfo.systemUptime - processingSampleStarted
            guard panel.isVisible, processingFrames > Int(duration * 50) else {
                throw NSError(domain: "Shepot.NotchTest", code: 7,
                              userInfo: [NSLocalizedDescriptionKey:
                                "duration=\(duration) elapsed=\(processingElapsed) frames=\(processingFrames) visible=\(panel.isVisible) active=\(owner.recordingHUDView?.notchGlowIsActive == true) displayLink=\(owner.recordingHUDDisplayLink != nil)"])
            }
            owner.finishBusyHUD(playCompletionSound: duration == 0.2)
            try await advance(0.75)
            guard !panel.isVisible, owner.recordingHUDDisplayLink == nil,
                  owner.recordingHUDView?.notchGlowIsActive == false else {
                throw NSError(domain: "Shepot.NotchTest", code: 8,
                              userInfo: [NSLocalizedDescriptionKey:
                                "duration=\(duration) visible=\(panel.isVisible) displayLink=\(owner.recordingHUDDisplayLink != nil) active=\(owner.recordingHUDView?.notchGlowIsActive == true) reveal=\(owner.recordingHUDView?.revealProgress ?? -1) exitAge=\(owner.recordingHUDRevealStartedAt.map { ProcessInfo.processInfo.systemUptime-$0 } ?? -1) processingAge=\(owner.recordingHUDTranscribingStartedAt.map { ProcessInfo.processInfo.systemUptime-$0 } ?? -1) busy=\(owner.isBusy) recording=\(owner.isRecording)"])
            }
            print("NOTCH_PROCESSING duration=\(duration)s visible, animated and finished")
        }
        guard owner.recordingHUDView?.notchRenderedFrames ?? 0 > 600 else {
            throw NSError(domain: "Shepot.NotchTest", code: 6)
        }
        let intervals = owner.notchFrameIntervals.filter { $0 > 0.001 && $0 < 0.1 }.sorted()
        if !intervals.isEmpty {
            let median = intervals[intervals.count / 2]
            let p95 = intervals[Int(Double(intervals.count - 1) * 0.95)]
            print(String(format: "NOTCH_TIMING frames=%d median=%.2fms p95=%.2fms cadence=%.1fHz",
                         intervals.count, median * 1000, p95 * 1000, 1 / median))
        }
    }
    static func testNotchSoundStartup() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        guard selectedRecordingHUDNotchGeometry() != nil else { throw localSpeechError("Notch screen required") }
        let owner = ShepotApp()
        defer {
            Sounds.cancelStart()
            owner.recordingHUDPanel?.orderOut(nil)
            owner.recordingHUDView?.revealProgress = 0
            owner.stopRecordingHUDMotion()
        }
        Sounds.prepareStart()
        owner.showRecordingHUD(mode: .recording, level: 0)
        var cueDuration: TimeInterval?
        var playbackCallbacks = 0
        let playback = Sounds.makeStartPlayback {
            cueDuration = $0
            playbackCallbacks += 1
        }
        _ = owner.recordingHUDView?.whenNotchStartFrameIsPresented(immediate: { playback($0) }) {
            playback(nil)
        }
        try await Task.sleep(nanoseconds: 900_000_000)
        guard playbackCallbacks == 1, let cueDuration, cueDuration > 0.8, cueDuration < 1,
              let first = owner.recordingHUDView?.notchEntrancePresented.first,
              let complete = owner.recordingHUDView?.notchEntrancePresented.complete,
              complete > first, complete - first < NotchGlowHostView.arrivalDuration + 0.1 else {
            throw localSpeechError("Real start cue or immediate first frame failed")
        }
        let maxGap = owner.notchFrameIntervals.max() ?? 1
        guard maxGap < 0.12 else { throw localSpeechError("Start cue stalled the HUD: \(maxGap)s") }
        print(String(format: "NOTCH_SOUND_LIVE first_frame=%.1fms full_frame=%.1fms max_main_frame_gap=%.1fms cue=%.1fms",
                     first * 1000, complete * 1000, maxGap * 1000, cueDuration * 1000))
        var cancelledCallbacks = 0
        Sounds.playStart { _ in cancelledCallbacks += 1 }
        Sounds.cancelStart()
        try await Task.sleep(nanoseconds: 400_000_000)
        guard cancelledCallbacks == 0 else { throw localSpeechError("Cancelled start cue completed") }
        print("NOTCH_SOUND_LIVE cancelled_pending_cue=true")
    }

    static func testParallelNotchStartup() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        guard selectedRecordingHUDNotchGeometry() != nil else { throw localSpeechError("Notch screen required") }
        let owner = ShepotApp()
        owner.recordingHUDPanel = owner.makeRecordingHUDPanel()
        defer {
            _ = owner.audio.endRecording()
            owner.audio.stopEngine()
            owner.recordingHUDPanel?.orderOut(nil)
            owner.recordingHUDView?.revealProgress = 0
            owner.stopRecordingHUDMotion()
        }
        let pendingAudioDeadline = NotchGlowHostView.arrivalDuration + 0.2
        for cancelAfter in [pendingAudioDeadline, 0.025] {
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            owner.audio.recordingEngineStartForTesting = {
                guard gate.wait(timeout: .now() + 3) == .success else {
                    throw localSpeechError("Audio startup fixture timed out")
                }
            }
            let completion = AsyncStream<Result<Void, Error>>.makeStream()
            let requestedAt = ProcessInfo.processInfo.systemUptime
            owner.audio.startRecordingAsync(inputDevicePreference: "", recoveryJournal: nil) {
                completion.continuation.yield($0)
                completion.continuation.finish()
            }
            owner.showRecordingHUD(mode: .recording, level: 0)
            try await Task.sleep(nanoseconds: UInt64(cancelAfter * 1_000_000_000))
            if cancelAfter > NotchGlowHostView.arrivalDuration {
                guard let complete = owner.recordingHUDView?.notchEntrancePresented.complete,
                      complete < pendingAudioDeadline, owner.audio.isRunning else {
                    throw localSpeechError("HUD waited for the blocked microphone startup")
                }
                print(String(format: "NOTCH_PARALLEL entrance=%.1fms audio=still_pending elapsed=%.1fms",
                             complete * 1000, (ProcessInfo.processInfo.systemUptime - requestedAt) * 1000))
            }
            _ = owner.audio.endRecording()
            owner.hideRecordingHUD()
            gate.signal()
            for await result in completion.stream { try result.get() }
            try await Task.sleep(nanoseconds: 700_000_000)
            guard !owner.audio.isRunning, owner.recordingHUDPanel?.isVisible == false,
                  owner.recordingHUDView?.notchGlowIsActive == false else {
                throw localSpeechError("Completed audio startup revived a cancelled recording")
            }
            print("NOTCH_PARALLEL cancelled_at=\(cancelAfter)s recording_and_hud_remain_stopped=true")
        }
        let failed = AsyncStream<Result<Void, Error>>.makeStream()
        owner.audio.recordingEngineStartForTesting = { throw localSpeechError("Fixture audio startup failure") }
        owner.audio.startRecordingAsync(inputDevicePreference: "", recoveryJournal: nil) {
            failed.continuation.yield($0)
            failed.continuation.finish()
        }
        for await result in failed.stream {
            guard case .failure = result else { throw localSpeechError("Audio startup failure was lost") }
        }
        _ = owner.audio.endRecording()
        guard !owner.audio.isRunning else { throw localSpeechError("Failed startup retained an active recording") }
        print("NOTCH_PARALLEL startup_failure_delivered=true")
    }
    #endif

    private func animateRecordingHUDIn(_ panel: NSPanel) {
        recordingHUDAnimationToken += 1
        stopRecordingHUDRevealAnimation(finish: false)
        let finalFrame = recordingHUDFrame(size: recordingHUDExpandedSize)
        recordingHUDView?.revealProgress = 0
        panel.alphaValue = 1
        panel.setFrame(finalFrame, display: true)
        panel.contentView?.displayIfNeeded()
        panel.displayIfNeeded()
        panel.orderFrontRegardless()
        if selectedRecordingHUDNotchGeometry() != nil {
            recordingHUDView?.revealProgress = 1
            recordingHUDView?.advanceNotchGlow(deltaTime: 1.0 / 120)
            startRecordingHUDMotion()
            return
        }
        startRecordingHUDRevealAnimation(from: 0,
                                         to: 1,
                                         duration: RECORDING_HUD_ANIMATE_IN_SECONDS)
    }

    private func recordingHUDFrame(size: NSSize) -> NSRect {
        if let geometry = selectedRecordingHUDNotchGeometry() { return geometry.frame }
        if let targetFrame = recordingHUDInsertionTargetVisualFrame ?? recordingHUDInsertionTargetFrame {
            return recordingHUDFrameAboveTarget(targetFrame, size: size)
        }
        if let fallbackWindow = recordingHUDFallbackWindowFrame {
            return recordingHUDFrameInsideFallbackWindow(fallbackWindow, size: size)
        }
        let visible = NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = visible.midX - (size.width / 2)
        let y = visible.maxY - size.height - 96
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func recordingHUDFrameInsideFallbackWindow(_ windowFrame: NSRect,
                                                       size: NSSize) -> NSRect {
        let screen = screenFor(point: NSPoint(x: windowFrame.midX, y: windowFrame.midY))
        let visible = screen.visibleFrame
        let contentInset = min(180, max(28, windowFrame.width * 0.15))
        let preferredX = windowFrame.minX + contentInset
        let preferredY = windowFrame.minY + min(96, max(44, windowFrame.height * 0.14))
        let x = min(max(preferredX, visible.minX + 12), visible.maxX - size.width - 12)
        let y = min(max(preferredY, visible.minY + 12), visible.maxY - size.height - 12)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func recordingHUDFrameAboveTarget(_ targetFrame: NSRect, size: NSSize) -> NSRect {
        let center = NSPoint(x: targetFrame.midX, y: targetFrame.midY)
        let visible = screenFor(point: center).visibleFrame
        let gap: CGFloat = 12
        let preferredX = targetFrame.minX + 6
        let preferredY = targetFrame.maxY + gap + 8
        let fallbackY = targetFrame.minY - gap - size.height
        let y = preferredY + size.height <= visible.maxY - 8
            ? preferredY
            : fallbackY
        let x = min(max(preferredX, visible.minX + 12), visible.maxX - size.width - 12)
        let clampedY = min(max(y, visible.minY + 12), visible.maxY - size.height - 12)
        return NSRect(x: x, y: clampedY, width: size.width, height: size.height)
    }

    private func startRecordingHUDRevealAnimation(from: CGFloat,
                                                  to: CGFloat,
                                                  duration: TimeInterval,
                                                  completion: (() -> Void)? = nil) {
        recordingHUDRevealFrom = max(0, min(1, from))
        recordingHUDRevealTo = max(0, min(1, to))
        let distance = abs(recordingHUDRevealTo - recordingHUDRevealFrom)
        recordingHUDRevealDuration = max(1.0 / Double(RECORDING_HUD_DISPLAY_LINK_MAX_FPS),
                                         duration * Double(distance))
        recordingHUDRevealCompletion = completion
        recordingHUDView?.revealProgress = recordingHUDRevealFrom
        recordingHUDRevealStartedAt = ProcessInfo.processInfo.systemUptime
        startRecordingHUDMotion()
    }

    private func stopRecordingHUDRevealAnimation(finish: Bool) {
        recordingHUDRevealStartedAt = nil
        let finalProgress = recordingHUDRevealTo
        let completion = recordingHUDRevealCompletion
        recordingHUDRevealCompletion = nil
        if finish {
            recordingHUDView?.revealProgress = finalProgress
            completion?()
        }
    }

    private func advanceRecordingHUDRevealAnimation(at now: TimeInterval) {
        guard let startedAt = recordingHUDRevealStartedAt,
              let view = recordingHUDView else {
            return
        }
        let elapsed = now - startedAt
        let progress = min(1, max(0, elapsed / recordingHUDRevealDuration))
        // The view gives each visual layer its own quintic curve. Keep this
        // master timeline linear so those curves do not get double-eased.
        view.revealProgress = recordingHUDRevealFrom
            + ((recordingHUDRevealTo - recordingHUDRevealFrom) * CGFloat(progress))
        if progress >= 1 {
            stopRecordingHUDRevealAnimation(finish: true)
        }
    }

    private func insertionTargetQueryContext() -> InsertionTargetQueryContext? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let screens = NSScreen.screens.map {
            InsertionTargetScreenGeometry(frame: $0.frame, visibleFrame: $0.visibleFrame)
        }
        let referenceMaxY = screens.first?.frame.maxY
            ?? NSScreen.main?.frame.maxY
            ?? 0
        let now = ProcessInfo.processInfo.systemUptime
        let clickPoint: NSPoint?
        if let lastExternalClick,
           lastExternalClick.applicationPID == app.processIdentifier,
           now - lastExternalClick.capturedAt <= RECORDING_HUD_TARGET_CACHE_MAX_AGE {
            clickPoint = lastExternalClick.point
        } else {
            clickPoint = nil
        }
        return InsertionTargetQueryContext(
            applicationPID: app.processIdentifier,
            applicationName: app.localizedName ?? "unknown",
            bundleIdentifier: app.bundleIdentifier ?? "unknown",
            screens: screens,
            coordinateReferenceMaxY: referenceMaxY,
            lastClickPoint: clickPoint
        )
    }

    private func requestRecordingHUDTarget(context: InsertionTargetQueryContext? = nil,
                                           isInitial: Bool = false) {
        guard isRecording, !recordingHUDTargetQueryInFlight else { return }
        guard let context = context ?? insertionTargetQueryContext() else {
            if isInitial {
                recordingHUDWaitingForInitialTarget = false
                if settings.showRecordingWaveform {
                    showRecordingHUD(mode: .recording, level: recordingVisualLevel)
                }
            }
            return
        }

        recordingHUDTargetQueryInFlight = true
        let sessionToken = recordingHUDTargetSessionToken
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.insertionTargetTracker.query(context: context)
            guard self.recordingHUDTargetSessionToken == sessionToken,
                  self.isRecording else {
                return
            }
            self.recordingHUDTargetQueryInFlight = false
            self.handleRecordingHUDTargetResult(result, isInitial: isInitial)
        }
    }

    private func handleRecordingHUDTargetResult(_ result: FocusedInsertionTargetQueryResult,
                                                isInitial: Bool) {
        lastRecordingHUDTargetRefreshAt = ProcessInfo.processInfo.systemUptime
        if let focusedWindowFrame = result.focusedWindowFrame {
            recordingHUDFallbackWindowFrame = focusedWindowFrame
        }

        let liveTarget = result.target.flatMap {
            shouldUseRecordingHUDInsertionTarget($0) ? $0 : nil
        }
        let observedTarget = liveTarget ?? cachedInsertionTarget(for: result)
        let decision = recordingHUDTargetStabilizer.observe(observedTarget)
        switch decision {
        case .none:
            break
        case .update(let target):
            applyRecordingHUDTarget(target,
                                    queryResult: result,
                                    animateSwitch: false,
                                    updateCache: liveTarget != nil)
        case .switchTarget(let target):
            applyRecordingHUDTarget(target,
                                    queryResult: result,
                                    animateSwitch: recordingHUDPanel?.isVisible == true,
                                    updateCache: liveTarget != nil)
        }

        if isInitial {
            recordingHUDWaitingForInitialTarget = false
            if let liveTarget {
                log("text insertion target captured at recording start: \(liveTarget.resolutionKind), frontmost: \(result.applicationName) (\(result.bundleIdentifier)); \(result.diagnostic)")
            } else if observedTarget != nil {
                log("text insertion target restored from recent cache, frontmost: \(result.applicationName) (\(result.bundleIdentifier)); \(result.diagnostic)")
            } else {
                log("text insertion target unavailable at recording start, frontmost: \(result.applicationName) (\(result.bundleIdentifier)); \(result.diagnostic)")
            }
            if settings.showRecordingWaveform {
                if selectedRecordingHUDNotchGeometry() != nil, recordingHUDPanel?.isVisible == true {
                    updateRecordingHUD(mode: .recording, level: recordingVisualLevel)
                } else {
                    showRecordingHUD(mode: .recording, level: recordingVisualLevel)
                }
            }
        } else if liveTarget != nil,
                  case .switchTarget(let target) = decision {
            log("text insertion target switched during recording: \(target.resolutionKind), frontmost: \(result.applicationName) (\(result.bundleIdentifier))")
        }
    }

    private func applyRecordingHUDTarget(_ target: FocusedInsertionTargetFrame,
                                         queryResult: FocusedInsertionTargetQueryResult,
                                         animateSwitch: Bool,
                                         updateCache: Bool) {
        let previousTargetFrame = recordingHUDInsertionTargetVisualFrame
            ?? recordingHUDInsertionTargetFrame
        recordingHUDInsertionTargetFrame = target.frame
        recordingHUDInsertionTargetVisualFrame = target.visualFrame
        if updateCache {
            insertionTargetCache[target.identity.applicationPID] = CachedInsertionTarget(
                target: target,
                windowFrame: queryResult.focusedWindowFrame,
                cachedAt: ProcessInfo.processInfo.systemUptime
            )
        }
        if animateSwitch {
            animateRecordingHUDRetargetIfNeeded(from: previousTargetFrame,
                                                to: target.visualFrame)
        }
    }

    private func cachedInsertionTarget(for result: FocusedInsertionTargetQueryResult) -> FocusedInsertionTargetFrame? {
        guard let cached = insertionTargetCache[result.applicationPID],
              ProcessInfo.processInfo.systemUptime - cached.cachedAt <= RECORDING_HUD_TARGET_CACHE_MAX_AGE else {
            insertionTargetCache[result.applicationPID] = nil
            return nil
        }
        if result.focusedWindowToken != 0,
           cached.target.identity.windowToken != 0,
           result.focusedWindowToken != cached.target.identity.windowToken {
            return nil
        }

        var frame = cached.target.frame
        var visualFrame = cached.target.visualFrame
        if let oldWindow = cached.windowFrame,
           let newWindow = result.focusedWindowFrame {
            let dx = newWindow.minX - oldWindow.minX
            let dy = newWindow.minY - oldWindow.minY
            frame = frame.offsetBy(dx: dx, dy: dy)
            visualFrame = visualFrame.offsetBy(dx: dx, dy: dy)
            guard newWindow.insetBy(dx: -80, dy: -80).intersects(visualFrame) else {
                return nil
            }
        }
        return FocusedInsertionTargetFrame(
            frame: frame,
            visualFrame: visualFrame,
            resolutionKind: "\(cached.target.resolutionKind) cache",
            identity: cached.target.identity
        )
    }

    private func stopRecordingHUDTargetTracking(clearTarget: Bool) {
        recordingHUDTargetSessionToken &+= 1
        recordingHUDTargetQueryInFlight = false
        recordingHUDWaitingForInitialTarget = false
        lastRecordingHUDTargetRefreshAt = nil
        if clearTarget {
            recordingHUDTargetStabilizer.reset(initialApplicationPID: nil)
            recordingHUDFallbackWindowFrame = nil
        }
    }

    private func refreshRecordingHUDInsertionTargetIfNeeded(at now: TimeInterval) {
        guard isRecording else { return }
        if let last = lastRecordingHUDTargetRefreshAt,
           now - last < RECORDING_HUD_TARGET_REFRESH_INTERVAL {
            return
        }
        lastRecordingHUDTargetRefreshAt = now
        requestRecordingHUDTarget()
    }

    private func shouldUseRecordingHUDInsertionTarget(_ target: FocusedInsertionTargetFrame) -> Bool {
        let frame = target.visualFrame
        guard frame.minX.isFinite,
              frame.minY.isFinite,
              frame.width.isFinite,
              frame.height.isFinite,
              frame.width > 0,
              frame.height > 0 else {
            return false
        }

        let visible = screenFor(point: NSPoint(x: frame.midX, y: frame.midY)).visibleFrame
        if frame.width > visible.width * 0.92,
           frame.height > visible.height * 0.55 {
            return false
        }
        if frame.height > visible.height * 0.82 {
            return false
        }
        return true
    }

    private func moveRecordingHUDTowardInsertionTarget(deltaTime: TimeInterval) -> Bool {
        guard let panel = recordingHUDPanel,
              panel.isVisible,
              recordingHUDView?.revealProgress == 1 else {
            return false
        }

        let target = recordingHUDFrame(size: recordingHUDExpandedSize)
        guard recordingHUDRetargetWorkItem == nil else {
            return true
        }

        let current = panel.frame
        let deltaX = target.midX - current.midX
        let deltaY = target.midY - current.midY
        if abs(deltaX) < 0.35, abs(deltaY) < 0.35 {
            if !NSEqualRects(current, target) {
                panel.setFrame(target, display: false)
            }
            return true
        }

        let response = 1 - CGFloat(exp(-Double(RECORDING_HUD_TARGET_FOLLOW_RESPONSE) * deltaTime))
        let nextCenter = NSPoint(x: current.midX + (deltaX * response),
                                 y: current.midY + (deltaY * response))
        let size = recordingHUDExpandedSize
        let next = NSRect(x: nextCenter.x - (size.width / 2),
                          y: nextCenter.y - (size.height / 2),
                          width: size.width,
                          height: size.height)
        panel.setFrame(clampedRecordingHUDFrame(next), display: false)
        return true
    }

    private func animateRecordingHUDRetargetIfNeeded(from previousTargetFrame: NSRect?,
                                                     to newTargetFrame: NSRect) {
        guard selectedRecordingHUDNotchGeometry() == nil else { return }
        guard isRecording else { return }
        guard let panel = recordingHUDPanel,
              panel.isVisible,
              recordingHUDView?.mode == .recording else {
            return
        }

        let target = recordingHUDFrameAboveTarget(newTargetFrame,
                                                  size: recordingHUDExpandedSize)
        let distance = hypot(target.midX - panel.frame.midX,
                             target.midY - panel.frame.midY)
        guard distance > 8 else {
            if distance > 1 {
                panel.setFrame(target, display: false)
            }
            return
        }
        if let previousTargetFrame,
           hypot(previousTargetFrame.midX - newTargetFrame.midX,
                 previousTargetFrame.midY - newTargetFrame.midY) < 3,
           abs(previousTargetFrame.width - newTargetFrame.width) < 3,
           abs(previousTargetFrame.height - newTargetFrame.height) < 3 {
            return
        }

        recordingHUDRetargetWorkItem?.cancel()
        recordingHUDRetargetWorkItem = nil
        recordingHUDAnimationToken += 1
        let token = recordingHUDAnimationToken
        stopRecordingHUDRevealAnimation(finish: false)

        startRecordingHUDRevealAnimation(from: recordingHUDView?.revealProgress ?? 1,
                                         to: 0,
                                         duration: RECORDING_HUD_ANIMATE_OUT_SECONDS) { [weak self, weak panel] in
            let work = DispatchWorkItem { [weak self, weak panel] in
                guard let self, let panel else { return }
                self.recordingHUDRetargetWorkItem = nil
                guard self.recordingHUDAnimationToken == token else { return }
                panel.setFrame(target, display: false)
                self.recordingHUDView?.revealProgress = 0
                panel.alphaValue = 1
                panel.contentView?.displayIfNeeded()
                panel.displayIfNeeded()
                panel.orderFrontRegardless()
                self.startRecordingHUDRevealAnimation(from: 0,
                                                      to: 1,
                                                      duration: RECORDING_HUD_ANIMATE_IN_SECONDS)
            }
            self?.recordingHUDRetargetWorkItem = work
            DispatchQueue.main.async(execute: work)
        }
    }

    private func screenForRecordingHUD() -> NSScreen {
        screenFor(point: NSEvent.mouseLocation)
    }

    private func screenFor(point: NSPoint) -> NSScreen {
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) {
            return screen
        }
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            return screen
        }
        preconditionFailure("NSScreen.screens unexpectedly empty")
    }

    private func clampedRecordingHUDFrame(_ frame: NSRect) -> NSRect {
        let screen = screenFor(point: NSPoint(x: frame.midX, y: frame.midY))
        let visible = screen.visibleFrame
        let x = min(max(frame.minX, visible.minX + 12), visible.maxX - frame.width - 12)
        let y = min(max(frame.minY, visible.minY + 12), visible.maxY - frame.height - 12)
        return NSRect(x: x, y: y, width: frame.width, height: frame.height)
    }

    private func insertDictationAtCompletion(_ text: String) async -> (inserted: Bool, startedAt: TimeInterval, completedAt: TimeInterval) {
        let token = recordingHUDTargetSessionToken
        let destinationPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let startedAt = recordingHUDTranscribingStartedAt {
            let remaining = RECORDING_HUD_TRANSCRIBING_MIN_VISIBLE_SECONDS - (ProcessInfo.processInfo.systemUptime-startedAt)
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining*1_000_000_000))
            }
        }
        return await withCheckedContinuation { continuation in
            let complete: @MainActor @Sendable () -> Void = { [weak self] in
                let startedAt = ProcessInfo.processInfo.systemUptime
                guard let self, !self.isTerminating, !self.isRecording,
                      self.recordingHUDTargetSessionToken == token,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == destinationPID else {
                    Sounds.cancelDone()
                    continuation.resume(returning: (false, startedAt, startedAt))
                    return
                }
                let inserted = TextInserter.insert(text)
                let completedAt = ProcessInfo.processInfo.systemUptime
                if inserted {
                    self.recordingHUDTranscribingStartedAt = nil
                    self.hideRecordingHUD()
                } else {
                    Sounds.cancelDone()
                }
                log(String(format: "dictation completion: insert_dispatch=%.1f ms sound=%@ closing=%@",
                           (completedAt-startedAt)*1000, self.settings.playFeedbackSounds ? "scheduled" : "off",
                           inserted ? "started" : "failed"))
                continuation.resume(returning: (inserted, startedAt, completedAt))
            }
            if settings.playFeedbackSounds {
                Sounds.playDone(alongside: complete)
            } else {
                complete()
            }
        }
    }

    static func diagnoseUnifiedCompletion() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let previousApplication = NSWorkspace.shared.frontmostApplication
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 400, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Shepot completion diagnostic"
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 160))
        window.contentView = field
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeFirstResponder(field)
        let owner = ShepotApp()
        owner.isBusy = true
        defer {
            owner.recordingHUDPanel?.orderOut(nil)
            owner.stopRecordingHUDMotion()
            window.close()
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
                previousApplication?.activate(options: [.activateAllWindows])
            }
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
              window.firstResponder === field else {
            throw localSpeechError("Diagnostic text field did not receive focus")
        }
        owner.showTranscribingHUD()
        let result = await owner.insertDictationAtCompletion("Shepot sync check")
        guard result.inserted else { throw localSpeechError("Diagnostic insertion was rejected") }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.4
        while field.string != "Shepot sync check", ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard field.string == "Shepot sync check" else {
            throw localSpeechError("Posted text did not reach the native text field")
        }
        let textObservedAt = ProcessInfo.processInfo.systemUptime
        guard owner.recordingHUDRevealStartedAt != nil || !owner.settings.showRecordingWaveform else {
            throw localSpeechError("Text was inserted without starting the HUD closure")
        }
        print(String(format: "UNIFIED_COMPLETION text_observed_after_dispatch=%.1fms dispatch=%.1fms closure_started=true",
                     (textObservedAt-result.completedAt)*1000, (result.completedAt-result.startedAt)*1000))
        try await Task.sleep(nanoseconds: 500_000_000)
        guard owner.recordingHUDPanel?.isVisible != true else {
            throw localSpeechError("Unified completion did not finish closing")
        }
    }

    private func finishBusyHUD(playCompletionSound: Bool = false) {
        if let startedAt = recordingHUDTranscribingStartedAt {
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            let remaining = RECORDING_HUD_TRANSCRIBING_MIN_VISIBLE_SECONDS - elapsed
            if remaining > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                    guard let self,
                          !self.isRecording,
                          !self.isBusy,
                          self.recordingHUDTranscribingStartedAt == startedAt else { return }
                    self.recordingHUDTranscribingStartedAt = nil
                    self.hideRecordingHUD(playCompletionSound: playCompletionSound)
                }
                return
            }
        }
        recordingHUDTranscribingStartedAt = nil
        hideRecordingHUD(playCompletionSound: playCompletionSound)
    }

    // Visible + audible cue that a press produced no pasted text — the
    // transcription threw, or the paste itself failed. Without it the menu
    // bar just slips back to idle and the user can't tell their speech was
    // dropped from "pasted somewhere I wasn't looking."
    //
    // The error sound honours playFeedbackSounds — the HUD flash
    // (added below) already solves the original "invisible error"
    // problem for users who run silent. Gating the sound avoids
    // unexpected noise during meetings or screen recordings.
    private func signalDictationFailure() {
        if settings.playFeedbackSounds {
            Sounds.playError()
        }
        flashErrorFeedback()
    }

    /// Flashes both the menu-bar icon (error tint) and the recording
    /// HUD (static yellow capsule with exclamation mark) for
    /// DICTATION_ERROR_FLASH_SECONDS. A single work item owns both
    /// channels so they always expire together.
    private func flashErrorFeedback() {
        errorFlashWorkItem?.cancel()
        // Invalidate any pending delayed hide from finishBusyHUD() —
        // without this the transcribing cleanup closure fires shortly
        // after and hides the error capsule prematurely.
        recordingHUDTranscribingStartedAt = nil
        setMenuBarState(.error)
        if settings.showRecordingWaveform {
            showRecordingHUD(mode: .error, level: 0)
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.errorFlashWorkItem = nil
            // Only clear if nothing else has claimed the icon meanwhile — a
            // new recording, an in-flight transcription, a real (non-transient)
            // error state, or termination all own it and must not be stomped.
            guard self.isReady, !self.isRecording, !self.isBusy, !self.isTerminating else { return }
            self.setMenuBarState(.idle)
            self.hideRecordingHUD()
            self.rebuildMenu()
        }
        errorFlashWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + DICTATION_ERROR_FLASH_SECONDS, execute: work)
    }

    // MARK: - Recording loop

    private func muteAfterRecordingStartSound(duration: TimeInterval) {
        recordingSoundMuteWorkItem?.cancel()
        recordingSoundMuteWorkItem = nil
        guard duration.isFinite, duration > 0 else {
            muteIfNeededForRecording()
            return
        }
        let token = recordingHUDTargetSessionToken
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.recordingHUDTargetSessionToken == token else { return }
            self.recordingSoundMuteWorkItem = nil
            guard self.isRecording, !self.isTerminating else { return }
            self.muteIfNeededForRecording()
        }
        recordingSoundMuteWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.06, execute: work)
    }

    private func playRecordingStartSound() {
        recordingSoundMuteWorkItem?.cancel()
        recordingSoundMuteWorkItem = nil
        guard settings.playFeedbackSounds else {
            muteIfNeededForRecording()
            return
        }
        Sounds.prepareStart()
        recordingStartSoundWorkItem?.cancel()
        recordingStartSoundWorkItem = nil
        guard settings.showRecordingWaveform,
              recordingHUDPanel?.isVisible == true,
              recordingHUDView?.notchGeometry != nil else {
            playStartCueForRecording()
            return
        }
        let token = recordingHUDTargetSessionToken
        let playback = Sounds.makeStartPlayback(metering: audio) { [weak self] duration in
            guard let self, self.recordingHUDTargetSessionToken == token,
                  self.isRecording, !self.isTerminating else { return }
            self.muteAfterRecordingStartSound(duration: duration)
        }
        let work = DispatchWorkItem { [weak self] in
            self?.finishRecordingStartSound(token: token, playback: playback)
        }
        recordingStartSoundWorkItem = work
        let armed = recordingHUDView?.whenNotchStartFrameIsPresented(immediate: { playback($0) }) { [weak self] in
            self?.finishRecordingStartSound(token: token, playback: playback)
        } ?? false
        if armed {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.20, execute: work)
        } else {
            finishRecordingStartSound(token: token, playback: playback)
        }
    }

    private func finishRecordingStartSound(token: Int, playback: @Sendable (TimeInterval?) -> Void) {
        guard token == recordingHUDTargetSessionToken,
              recordingStartSoundWorkItem != nil else { return }
        recordingStartSoundWorkItem?.cancel()
        recordingStartSoundWorkItem = nil
        recordingHUDView?.cancelNotchStartFeedback()
        guard isRecording, !isTerminating else { return }
        playback(nil)
    }

    private func playStartCueForRecording() {
        guard settings.playFeedbackSounds else {
            muteAfterRecordingStartSound(duration: 0)
            return
        }
        let token = recordingHUDTargetSessionToken
        Sounds.playStart(metering: audio) { [weak self] duration in
            guard let self, self.recordingHUDTargetSessionToken == token,
                  self.isRecording, !self.isTerminating else { return }
            self.muteAfterRecordingStartSound(duration: duration)
        }
    }

    private func handlePress(hotkeyDetectedAt: TimeInterval? = nil) {
        guard isReady, !isRecording, recordingAudioStartupID == nil, !isBusy, !isTerminating else {
            // Audible cue when the previous transcription is still in
            // flight — without it the press vanishes silently and the
            // user thinks the hotkey broke. Only fires for the busy
            // case; model-loading and termination have their own UI.
            if isBusy, settings.playFeedbackSounds {
                Sounds.playError()
            }
            return
        }
        let missing = missingPermissions()
        guard missing.isEmpty else {
            enterPermissionBlockedState(missing: missing, reason: "hotkey press")
            return
        }
        let pressReceivedAt = ProcessInfo.processInfo.systemUptime
        let initialInsertionContext = insertionTargetQueryContext()
        cancelAudioIdleStop()
        let recoveryJournal: PendingDictationJournal
        do {
            recoveryJournal = try PendingDictationRecovery.createJournal()
        } catch {
            hotkey.resetToggleState()
            log("recording journal preparation failed: \(error.localizedDescription)")
            signalDictationFailure()
            return
        }
        beginRecordingWithParallelFeedback(initialContext: initialInsertionContext,
                                           recoveryJournal: recoveryJournal,
                                           requestedAt: pressReceivedAt,
                                           hotkeyDetectedAt: hotkeyDetectedAt)
    }

    private func beginRecordingWithParallelFeedback(initialContext: InsertionTargetQueryContext?,
                                                     recoveryJournal: PendingDictationJournal?,
                                                     requestedAt: TimeInterval,
                                                     hotkeyDetectedAt: TimeInterval? = nil) {
        let startupID = UUID()
        recordingAudioStartupID = startupID
        didTouchAudioEngine = true
        if !audio.isEngineStarted {
            suppressAudioConfigurationChangesFromAppEngineUpdate()
        }
        isRecording = true
        let audioRequestedAt = ProcessInfo.processInfo.systemUptime
        audio.startRecordingAsync(inputDevicePreference: settings.inputDevice,
                                  recoveryJournal: recoveryJournal) { [weak self] result in
            let audioCompletedAt = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async {
                self?.recordingAudioStartupCompleted(result, startupID: startupID,
                                                      recoveryJournal: recoveryJournal,
                                                      audioRequestedAt: audioRequestedAt,
                                                      audioCompletedAt: audioCompletedAt)
            }
        }
        if setupChecklistWindow?.isVisible == true {
            hotkeyTestSucceeded = true
            updateSetupChecklist()
        }
        startRecordingLevelMeter(initialContext: initialContext)
        playRecordingStartSound()
        let hudRequestedAt = ProcessInfo.processInfo.systemUptime
        log(String(format: "recording startup: dispatch=%.1f ms prep=%.1f ms hud=%.1f ms total_before_frames=%.1f ms audio=parallel",
                   (requestedAt - (hotkeyDetectedAt ?? requestedAt)) * 1000,
                   (audioRequestedAt - requestedAt) * 1000,
                   (hudRequestedAt - audioRequestedAt) * 1000,
                   (hudRequestedAt - requestedAt) * 1000))
        log("press: recording")
        scheduleMaxDurationAutoRelease()
        rebuildMenu()
    }

    private func recordingAudioStartupCompleted(_ result: Result<Void, Error>, startupID: UUID,
                                                 recoveryJournal: PendingDictationJournal?,
                                                 audioRequestedAt: TimeInterval,
                                                 audioCompletedAt: TimeInterval) {
        guard recordingAudioStartupID == startupID else { return }
        recordingAudioStartupID = nil
        log(String(format: "recording startup: audio_completed=%.1f ms active=%@",
                   (audioCompletedAt - audioRequestedAt) * 1000, isRecording ? "true" : "false"))
        guard !isTerminating else { return }
        guard isRecording else {
            if !runDeferredAudioRouteRefreshIfNeeded() {
                scheduleAudioIdleStop(reason: "recording stopped during audio startup")
            }
            return
        }
        switch result {
        case .success:
            break
        case .failure(let error):
            isRecording = false
            cancelMaxDurationAutoRelease()
            stopRecordingLevelMeter()
            let captured = audio.endRecording()
            recoveryJournal?.finish()
            PendingDictationRecovery.remove(captured.recoveryURL ?? recoveryJournal?.url)
            stopAudioEngineImmediately()
            unmuteIfWeMuted()
            hotkey.resetToggleState()
            log("recording start failed: \(error.localizedDescription)")
            // A failed hotkey start needs the same recovery as a failed wake.
            // Journal I/O failures must not disable a healthy microphone.
            recordStartupFailure(stage: .audioInput, error: error, reason: "recording start")
            signalDictationFailure()
        }
    }

    private func handleRelease(shortcut: DictationReleaseShortcut = .standard,
                               hotkeyDetectedAt: TimeInterval? = nil) {
        guard isRecording, !isTerminating else { return }
        let releaseReceivedAt = ProcessInfo.processInfo.systemUptime
        let hotkeyDispatchSeconds = hotkeyDetectedAt.map { max(0, releaseReceivedAt - $0) }
        let settingsRefreshStartedAt = ProcessInfo.processInfo.systemUptime
        settings.refreshFromDisk()
        let settingsRefreshedAt = ProcessInfo.processInfo.systemUptime
        let shouldPressEnterAfterInsertion = shouldPressEnterAfterDictation(
            shortcut: shortcut,
            primaryBehavior: settings.primaryCompletionBehavior
        )
        let releasePermissionCheckStartedAt = ProcessInfo.processInfo.systemUptime
        let missing = missingPermissions()
        let releasePermissionCheckCompletedAt = ProcessInfo.processInfo.systemUptime
        guard missing.isEmpty else {
            recoverActiveRecordingToHistory(reason: "permission lost on release") { [weak self] in
                self?.enterPermissionBlockedState(missing: missing, reason: "hotkey release")
            }
            return
        }

        isRecording = false
        stopRecordingLevelMeter(hideHUD: false)
        cancelMaxDurationAutoRelease()
        unmuteIfWeMuted()

        let audioFinalizeStartedAt = ProcessInfo.processInfo.systemUptime
        let captured = audio.endRecording()
        let audioFinalizedAt = ProcessInfo.processInfo.systemUptime
        let samples = captured.samples
        let dur: Double
        switch recordingReleaseAction(capturedSampleCount: samples.count) {
        case .discardTooShort(let duration):
            dur = duration
            log("release: clip too short (\(String(format: "%.2f", dur)) s), discarding")
            PendingDictationRecovery.remove(captured.recoveryURL)
            hideRecordingHUD()
            setMenuBarState(.idle)
            rebuildMenu()
            if !runDeferredAudioRouteRefreshIfNeeded() {
                scheduleAudioIdleStop(reason: "short clip")
            }
            return
        case .transcribe(let duration):
            dur = duration
        }
        isBusy = true

        // Start CoreML before AppKit/menu work. The UI still transitions
        // immediately, but its disk/menu updates now overlap inference.
        let asrRequestedAt = ProcessInfo.processInfo.systemUptime
        let transcriptionWorker = asr
        let language = settings.dictationLanguage.fluidLanguage
        let transcriptionTask = Task.detached(priority: .userInitiated) {
            let transcription = try await transcriptionWorker.transcribe(
                samples: samples,
                language: language,
                requestedAt: asrRequestedAt
            )
            return CompletedTranscriptionWorkerResult(
                transcription: transcription,
                completedAt: ProcessInfo.processInfo.systemUptime
            )
        }

        let transcribingUIStartedAt = ProcessInfo.processInfo.systemUptime
        setMenuBarState(.busy)
        showTranscribingHUD()
        rebuildMenu()
        let transcribingUICompletedAt = ProcessInfo.processInfo.systemUptime
        log("release: \(String(format: "%.2f", dur)) s captured, transcribing")

        let taskEnqueuedAt = ProcessInfo.processInfo.systemUptime
        Task { @MainActor in
            let taskStartedAt = ProcessInfo.processInfo.systemUptime
            var dictationFailed = false
            var completionHUDStarted = false
            do {
                let completed = try await transcriptionTask.value
                let transcription = completed.transcription
                let asrTiming = transcription.timing(
                    totalSeconds: completed.completedAt - asrRequestedAt
                )
                if !isTerminating {
                    let postprocessingStartedAt = ProcessInfo.processInfo.systemUptime
                    let processed = processedDictationText(rawTranscript: transcription.text,
                                                           corrections: settings.transcriptCorrections,
                                                           removeFillerWords: settings.removeFillerWords,
                                                           removeFinalPeriod: settings.removeFinalPeriod,
                                                           language: settings.dictationLanguage,
                                                           modelProfile: settings.speechModelProfile)
                    let postprocessingCompletedAt = ProcessInfo.processInfo.systemUptime
                    if processed.appliedCorrectionCount > 0 {
                        log("transcript corrections applied: \(processed.appliedCorrectionCount)")
                    }
                    if processed.removedFillerWordCount > 0 {
                        log("filler words removed: \(processed.removedFillerWordCount)")
                    }
                    let cleaned = processed.text
                    log("\(String(format: "%.2f", dur)) s audio → \(String(format: "%.2f", asrTiming.totalSeconds)) s → \(cleaned.count) chars")

                    // Optional AI cleanup runs last, after local repair,
                    // corrections, and filler stripping. Any failure keeps
                    // the pre-AI transcript — a transcript is never lost.
                    var finalText = cleaned
                    var aiCleanupSeconds: Double?
                    if settings.aiCleanupEnabled, !cleaned.isEmpty {
                        let aiCleanupStartedAt = ProcessInfo.processInfo.systemUptime
                        do {
                            finalText = try await AICleanupService.clean(
                                text: cleaned,
                                language: settings.dictationLanguage)
                        } catch {
                            log("AI cleanup failed, pasting raw transcript: \(error.localizedDescription)")
                            flashErrorFeedback()
                        }
                        aiCleanupSeconds = ProcessInfo.processInfo.systemUptime - aiCleanupStartedAt
                    }
                    finalText = finalizedDictationText(
                        finalText,
                        removeFinalPeriod: settings.removeFinalPeriod
                    )

                    if !cleaned.isEmpty {
                        let historyStartedAt = ProcessInfo.processInfo.systemUptime
                        addToHistory(
                            finalText,
                            transcriptionDurationSeconds: asrTiming.totalSeconds,
                            asrTiming: asrTiming,
                            rebuildMenuAfterPersisting: false
                        )
                        recordDictationUsage(text: finalText,
                                             audioSeconds: dur,
                                             asrSeconds: asrTiming.totalSeconds)
                        let historyCompletedAt = ProcessInfo.processInfo.systemUptime

                        let journalCleanupStartedAt = ProcessInfo.processInfo.systemUptime
                        PendingDictationRecovery.remove(captured.recoveryURL)
                        let journalCleanupCompletedAt = ProcessInfo.processInfo.systemUptime

                        let permissionRecheckStartedAt = ProcessInfo.processInfo.systemUptime
                        let missing = missingPermissions()
                        let permissionRecheckCompletedAt = ProcessInfo.processInfo.systemUptime
                        guard missing.isEmpty else {
                            isBusy = false
                            finishBusyHUD()
                            enterPermissionBlockedState(missing: missing, reason: "paste")
                            return
                        }

                        let insertionObserver = shouldPressEnterAfterInsertion
                            ? FocusedTextChangeObserver.capture()
                            : nil
                        let insertion = await insertDictationAtCompletion(
                            pastedText(from: finalText, suffix: settings.pasteSuffix)
                        )
                        let inserted = insertion.inserted
                        completionHUDStarted = inserted
                        let insertionStartedAt = insertion.startedAt
                        let insertionCompletedAt = insertion.completedAt
                        var enterDelaySeconds: Double?
                        if inserted {
                            if shouldPressEnterAfterInsertion {
                                let enterDelayStartedAt = ProcessInfo.processInfo.systemUptime
                                let fieldChanged = await insertionObserver?.waitForChange(timeout: 2)
                                if fieldChanged == false {
                                    log("return skipped: target field content did not change")
                                    dictationFailed = true
                                } else {
                                    let delayMilliseconds = insertionObserver == nil
                                        ? max(settings.enterDelayMilliseconds, 300)
                                        : settings.enterDelayMilliseconds
                                    let enterDelayNanoseconds = UInt64(delayMilliseconds) * 1_000_000
                                    if enterDelayNanoseconds > 0 {
                                        try? await Task.sleep(nanoseconds: enterDelayNanoseconds)
                                    }
                                    if KeyboardShortcutPoster.postReturn() {
                                        log("return posted after target field changed")
                                    } else {
                                        log("return event creation failed")
                                    }
                                }
                                enterDelaySeconds = ProcessInfo.processInfo.systemUptime - enterDelayStartedAt
                            }
                        } else {
                            log("text insertion failed")
                            dictationFailed = true
                        }

                        log(DictationLatencyMetrics(
                            audioSeconds: dur,
                            hotkeyDispatchSeconds: hotkeyDispatchSeconds,
                            releasePreparationSeconds: audioFinalizeStartedAt - releaseReceivedAt,
                            settingsRefreshSeconds: settingsRefreshedAt - settingsRefreshStartedAt,
                            releasePermissionCheckSeconds: releasePermissionCheckCompletedAt - releasePermissionCheckStartedAt,
                            audioFinalizeSeconds: audioFinalizedAt - audioFinalizeStartedAt,
                            audioDetachSeconds: captured.detachSeconds,
                            journalFlushSeconds: captured.journalFlushSeconds,
                            audioFlattenSeconds: captured.flattenSeconds,
                            transcribingUISeconds: transcribingUICompletedAt - transcribingUIStartedAt,
                            taskQueueSeconds: taskStartedAt - taskEnqueuedAt,
                            releaseToASRSeconds: asrRequestedAt - releaseReceivedAt,
                            asrTiming: asrTiming,
                            postprocessingSeconds: postprocessingCompletedAt - postprocessingStartedAt,
                            aiCleanupSeconds: aiCleanupSeconds,
                            historyPersistenceSeconds: historyCompletedAt - historyStartedAt,
                            journalCleanupSeconds: journalCleanupCompletedAt - journalCleanupStartedAt,
                            permissionRecheckSeconds: permissionRecheckCompletedAt - permissionRecheckStartedAt,
                            insertionDispatchSeconds: insertionCompletedAt - insertionStartedAt,
                            releaseToPasteDispatchSeconds: insertionCompletedAt - releaseReceivedAt,
                            enterDelaySeconds: enterDelaySeconds,
                            pasteSucceeded: inserted
                        ).logLine)
                    } else {
                        PendingDictationRecovery.remove(captured.recoveryURL)
                    }
                }
            } catch {
                log("transcribe failed: \(error)")
                dictationFailed = true
            }
            isBusy = false
            if !completionHUDStarted { finishBusyHUD() }
            if dictationFailed && !isTerminating {
                signalDictationFailure()
            } else {
                setMenuBarState(.idle)
            }
            rebuildMenu()
            let didRestartAudio = runDeferredAudioRouteRefreshIfNeeded()
            recoverRuntimeAfterWakeIfNeeded(reason: "transcription finished after wake")
            if !didRestartAudio {
                scheduleAudioIdleStop(reason: "recording finished")
            }
        }
    }

    private func recoverActiveRecordingToHistory(reason: String,
                                                 runDeferredRefresh: Bool = true,
                                                 completion: (() -> Void)? = nil) {
        guard isRecording || audio.isRunning else {
            hotkey.resetToggleState()
            completion?()
            return
        }

        cancelMaxDurationAutoRelease()
        let captured = audio.endRecording()
        let duration = Double(captured.samples.count) / SAMPLE_RATE
        isRecording = false
        stopRecordingLevelMeter(hideHUD: false)
        hotkey.resetToggleState()
        unmuteIfWeMuted()

        guard !captured.samples.isEmpty else {
            PendingDictationRecovery.remove(captured.recoveryURL)
            hideRecordingHUD()
            setMenuBarState(.idle)
            rebuildMenu()
            log("recording ended without audio (\(reason))")
            completion?()
            return
        }

        isBusy = true
        setMenuBarState(.busy)
        showTranscribingHUD()
        rebuildMenu()
        log("recording ended nonstandard (\(reason)); recovering \(String(format: "%.2f", duration)) s to history")

        Task { @MainActor in
            var recoveryFailed = false
            do {
                let requestedAt = ProcessInfo.processInfo.systemUptime
                let transcription = try await asr.transcribe(
                    samples: captured.samples,
                    language: settings.dictationLanguage.fluidLanguage,
                    requestedAt: requestedAt
                )
                let completedAt = ProcessInfo.processInfo.systemUptime
                let timing = transcription.timing(totalSeconds: completedAt - requestedAt)
                if !isTerminating {
                    let processed = processedDictationText(rawTranscript: transcription.text,
                                                           corrections: settings.transcriptCorrections,
                                                           removeFillerWords: settings.removeFillerWords,
                                                           removeFinalPeriod: settings.removeFinalPeriod,
                                                           language: settings.dictationLanguage,
                                                           modelProfile: settings.speechModelProfile)
                    if !processed.text.isEmpty {
                        addToHistory(
                            processed.text,
                            transcriptionDurationSeconds: timing.totalSeconds,
                            asrTiming: timing
                        )
                        recordDictationUsage(text: processed.text,
                                             audioSeconds: duration,
                                             asrSeconds: timing.totalSeconds)
                    }
                    PendingDictationRecovery.remove(captured.recoveryURL)
                    log("recovered dictation: \(String(format: "%.2f", duration)) s audio → \(String(format: "%.2f", timing.totalSeconds)) s → \(processed.text.count) chars in history")
                }
            } catch {
                recoveryFailed = true
                log("dictation recovery failed; audio retained for next launch: \(error.localizedDescription)")
            }

            guard !isTerminating else { return }
            isBusy = false
            finishBusyHUD()
            if recoveryFailed {
                signalDictationFailure()
            } else {
                setMenuBarState(.idle)
            }
            rebuildMenu()
            completion?()
            let didRestartAudio = runDeferredRefresh
                ? runDeferredAudioRouteRefreshIfNeeded()
                : false
            recoverRuntimeAfterWakeIfNeeded(reason: "dictation recovery finished after wake")
            if !didRestartAudio {
                scheduleAudioIdleStop(reason: reason)
            }
        }
    }

    private func cancelActiveRecording(reason: String, runDeferredRefresh: Bool = true) {
        guard isRecording || audio.isRunning else {
            hotkey.resetToggleState()
            return
        }

        recoverActiveRecordingToHistory(reason: reason,
                                        runDeferredRefresh: runDeferredRefresh)
    }

    // Termination cannot await transcription, so it only flushes the
    // recovery journal. The next launch transcribes it into history.
    private func cancelRecordingForTermination() {
        cancelMaxDurationAutoRelease()
        hotkey.onPress = nil
        hotkey.onRelease = nil
        hotkey.onReleaseAlternate = nil
        hotkey.onCancel = nil
        hotkey.onShowHistory = nil
        hotkey.onRejectedBusyPress = nil
        hotkey.isRecordingActive = nil
        hotkey.canStartRecording = nil
        hotkey.stop()

        let hadActiveRecording = isRecording || audio.isRunning
        let hadMute = systemAudioMutePhase != .idle
        if hadActiveRecording {
            let captured = audio.endRecording()
            if captured.recoveryURL != nil {
                log("terminate: active dictation preserved for next-launch recovery")
            }
        }
        stopRecordingLevelMeter()
        stopAudioEngineImmediately()
        isRecording = false
        isBusy = false
        hotkey.resetToggleState()
        unmuteIfWeMuted()

        if hadActiveRecording || hadMute {
            log("terminate: active recording finalized")
        }
    }

    // Trade-off: the mute is asynchronous relative to recording
    // start. Audio capture is armed immediately when the engine opens
    // on press, while the probe + mute land a few milliseconds later,
    // so a sliver of system audio can bleed into the start of the clip.
    // That beats the alternative — the old synchronous AppleScript
    // calls ran behind the session-wide event tap on the main run
    // loop, stalling every keystroke system-wide (and risking macOS
    // disabling the tap after a >1 s stall).
    private func muteIfNeededForRecording() {
        guard settings.muteWhileRecording else { return }
        guard systemAudioMutePhase == .idle else {
            // A previous recording's lifecycle is still settling
            // (rapid press cycles). Skipping the mute for this
            // recording is safe in the never-stuck sense, but the
            // cost is not always "a few ms": if the previous probe is
            // still in flight when this press lands, it stands down
            // to .idle and THIS recording runs unmuted for its whole
            // duration. Accepted: it needs a press/release/press
            // faster than one AppleScript round-trip, and the
            // alternative (queueing nested mute lifecycles) is far
            // more complex than the failure it prevents.
            log("output mute skipped: previous mute lifecycle still settling")
            return
        }
        systemAudioMutePhase = .probing
        systemAudioUnmuteRequested = false
        // Only mute if we wouldn't be stomping a user-set mute.
        SystemAudio.mutedStateAsync { [weak self] mutedState in
            self?.continueMuteAfterProbe(mutedState: mutedState)
        }
    }

    private func continueMuteAfterProbe(mutedState: Bool?) {
        guard systemAudioMutePhase == .probing else {
            log("output mute probe completion ignored: unexpected phase")
            return
        }
        switch systemAudioMuteProbeDecision(mutedState: mutedState,
                                            unmuteAlreadyRequested: systemAudioUnmuteRequested) {
        case .standDown:
            systemAudioMutePhase = .idle
            systemAudioUnmuteRequested = false
            return
        case .armRecoveryAndMute:
            break
        }

        // Crash-recovery invariant: the marker + watchdog must exist
        // BEFORE the mute command can execute, so a crash at any
        // point after the mute leaves a recovery path. Both are armed
        // here on the main actor; the mute is only enqueued after
        // they exist, and SystemAudio's serial queue preserves that
        // order.
        do {
            try writeSystemAudioMuteMarker()
            try startSystemAudioMuteWatchdog()
        } catch {
            removeSystemAudioMuteMarker()
            stopSystemAudioMuteWatchdog()
            systemAudioMutePhase = .idle
            systemAudioUnmuteRequested = false
            log("output mute skipped: recovery watchdog unavailable (\(error.localizedDescription))")
            return
        }
        systemAudioMutePhase = .muting
        SystemAudio.muteAsync { [weak self] outcome in
            self?.finishMuteCommand(outcome: outcome)
        }
    }

    private func finishMuteCommand(outcome: SystemAudioMuteCommandOutcome) {
        guard systemAudioMutePhase == .muting else {
            log("output mute completion ignored: unexpected phase")
            return
        }
        switch systemAudioMuteCommandDecision(outcome: outcome,
                                              unmuteAlreadyRequested: systemAudioUnmuteRequested) {
        case .disarmRecovery:
            removeSystemAudioMuteMarker()
            stopSystemAudioMuteWatchdog()
            systemAudioMutePhase = .idle
            systemAudioUnmuteRequested = false
            log("output mute failed")
        case .stayMuted:
            systemAudioMutePhase = .muted
            log(outcome == .assumedMuted
                ? "output muted (verification failed; assuming muted, recovery stays armed)"
                : "output muted")
        case .beginUnmute:
            // The recording ended while the mute command ran.
            systemAudioUnmuteRequested = false
            beginSystemAudioUnmute()
        }
    }

    private func unmuteIfWeMuted() {
        switch systemAudioUnmuteRequestDecision(phase: systemAudioMutePhase) {
        case .nothingToDo:
            return
        case .deferUntilCommandSettles:
            systemAudioUnmuteRequested = true
        case .beginUnmute:
            beginSystemAudioUnmute()
        }
    }

    private func beginSystemAudioUnmute() {
        systemAudioMutePhase = .unmuting
        SystemAudio.unmuteAsync { [weak self] unmuted in
            self?.finishUnmuteCommand(unmuted: unmuted)
        }
    }

    private func finishUnmuteCommand(unmuted: Bool) {
        guard systemAudioMutePhase == .unmuting else {
            log("output unmute completion ignored: unexpected phase")
            return
        }
        if unmuted {
            systemAudioMutePhase = .idle
            systemAudioUnmuteRequested = false
            removeSystemAudioMuteMarker()
            stopSystemAudioMuteWatchdog()
            log("output unmuted")
        } else {
            // Stay "muted": the marker + watchdog remain armed, the
            // next recording's release retries the unmute, and the
            // watchdog recovers if we exit first.
            systemAudioMutePhase = .muted
            log("output unmute failed; crash-recovery marker left in place")
        }
    }

    private func startSystemAudioMuteWatchdog() throws {
        stopSystemAudioMuteWatchdog()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            systemAudioMuteWatchdogScript(),
            "shepot-audio-watchdog",
            "\(getpid())",
            systemAudioMuteMarkerURL().path,
        ]
        proc.environment = systemToolProcessEnvironment()
        try proc.run()
        systemAudioMuteWatchdog = proc
    }

    private func stopSystemAudioMuteWatchdog() {
        guard let proc = systemAudioMuteWatchdog else { return }
        if proc.isRunning {
            proc.terminate()
        }
        systemAudioMuteWatchdog = nil
    }

    // Uses the synchronous SystemAudio calls deliberately: this runs
    // once from applicationDidFinishLaunching, before the event tap
    // exists, so a main-thread AppleScript round-trip cannot stall
    // keystrokes here.
    private func recoverStaleSystemAudioMuteIfNeeded() {
        let marker = systemAudioMuteMarkerURL()
        guard FileManager.default.fileExists(atPath: marker.path) else { return }

        if let text = try? String(contentsOf: marker, encoding: .utf8),
           let pid = systemAudioMuteMarkerProcessID(from: text),
           pid != getpid(),
           Darwin.kill(pid, 0) == 0 {
            log("output mute recovery deferred: marker belongs to active process \(pid)")
            return
        }

        if SystemAudio.isMuted() {
            if SystemAudio.unmute() {
                log("output unmuted after interrupted recording")
            } else {
                log("output unmute after interrupted recording failed")
            }
        } else {
            log("stale output mute marker removed")
        }
        removeSystemAudioMuteMarker(at: marker)
    }

    private func scheduleMaxDurationAutoRelease() {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRecording else { return }
            log("max recording duration reached, releasing")
            self.hotkey.resetToggleState()
            self.handleRelease()
        }
        maxDurationWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + MAX_RECORDING_SECONDS, execute: work)
    }

    private func cancelMaxDurationAutoRelease() {
        maxDurationWorkItem?.cancel()
        maxDurationWorkItem = nil
    }

    // MARK: - History

    private func importDictationUsageFromLogIfNeeded() {
        guard !settings.didImportDictationUsageLog else { return }
        defer { settings.didImportDictationUsageLog = true }
        guard settings.dailyDictationUsage.isEmpty else { return }

        let url = Logger.shared.fileURL
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              !text.isEmpty else {
            return
        }
        let createdAt = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        let imported = importedDailyDictationUsage(from: text,
                                                   fileCreatedAt: createdAt,
                                                   calendar: .current)
        guard !imported.isEmpty else { return }
        settings.dailyDictationUsage = imported
        let total = imported.reduce(0) { $0 + $1.dictationCount }
        log("usage statistics imported from local log (\(total) dictations across \(imported.count) days)")
    }

    private func recordDictationUsage(text: String,
                                      audioSeconds: Double,
                                      asrSeconds: Double,
                                      at date: Date = Date()) {
        settings.dailyDictationUsage = addingDictationUsageSample(
            to: settings.dailyDictationUsage,
            at: date,
            characterCount: text.count,
            audioSeconds: audioSeconds,
            asrSeconds: asrSeconds,
            calendar: .current
        )
    }

    private func addToHistory(_ text: String,
                              transcriptionDurationSeconds: Double?,
                              asrTiming: ASRTimingBreakdown? = nil,
                              rebuildMenuAfterPersisting: Bool = true) {
        guard settings.recentTranscriptLimit != .off else { return }
        let entry = TranscriptHistoryEntry(
            text: text,
            transcriptionDurationSeconds: transcriptionDurationSeconds,
            asrTiming: asrTiming
        )
        let next = limitedTranscriptHistoryArchive([entry] + history)
        guard next != history else { return }
        history = next
        settings.recentTranscriptEntries = history
        if rebuildMenuAfterPersisting {
            rebuildMenu()
        }
    }

    private func applyRecentTranscriptLimit() {
        guard settings.recentTranscriptLimit == .off, !history.isEmpty else { return }
        let removed = history.count
        history.removeAll()
        settings.recentTranscriptEntries = []
        log("recent transcript history disabled and cleared (\(removed) entries)")
    }

    /// 60-char preview with ellipsis. Newlines collapsed so a multi-
    /// line transcript still renders as one menu row.
    private func previewLine(for text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 60 ? String(flat.prefix(60)) + "…" : flat
    }

    private func copyHistoryText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        log("history copied to clipboard (\(text.count) chars)")
    }

    private func toggleHistoryOverlay() {
        let now = ProcessInfo.processInfo.systemUptime
        guard historyHotkeyGate.accept(at: now,
                                       minimumInterval: HISTORY_HOTKEY_DEBOUNCE_SECONDS) else {
            log("history overlay ignored duplicate hotkey trigger")
            return
        }
        if statisticsOverlayPresented {
            closeStatisticsOverlay()
            log("statistics overlay closed from hotkey")
            return
        }
        if historyOverlayPresented {
            closeHistoryOverlay()
            log("history overlay closed from hotkey")
            return
        }
        historyOverlayPage = 0
        showHistoryOverlay()
    }

    private func showHistoryOverlay() {
        guard !historyOverlayPresented else {
            let panel = historyOverlayWindow ?? makeHistoryOverlayWindow()
            historyOverlayWindow = panel
            panel.contentView = makeHistoryOverlayContent()
            panel.setFrame(historyOverlayFrame(), display: true)
            panel.alphaValue = 1
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let panel = historyOverlayWindow ?? makeHistoryOverlayWindow()
        historyOverlayWindow = panel
        panel.contentView = makeHistoryOverlayContent()
        let finalFrame = historyOverlayFrame()
        historyOverlayAnimationToken += 1
        historyOverlayPresented = true
        panel.alphaValue = 1
        panel.setFrame(finalFrame, display: false)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        startHistoryOverlayDismissMonitoring()
        log("history overlay shown (page \(historyOverlayPage + 1)/\(historyOverlayPageCount), \(history.count) archived)")
    }

    private func makeHistoryOverlayWindow() -> HistoryOverlayPanel {
        let panel = HistoryOverlayPanel(contentRect: historyOverlayFrame(),
                                        styleMask: [.borderless, .fullSizeContentView],
                                        backing: .buffered,
                                        defer: false)
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.closeHistoryOverlay() }
        return panel
    }

    private func historyOverlayFrame() -> NSRect {
        let screen = screenForRecordingHUD()
        let visible = screen.visibleFrame
        let width: CGFloat = min(620, visible.width - 48)
        if audioFileTranscriptionState != nil {
            let height: CGFloat = 164
            return NSRect(x: visible.midX - (width / 2),
                          y: visible.midY - (height / 2),
                          width: width,
                          height: height)
        }
        let displayedHistory = historyOverlayPageEntries
        let rowHeight: CGFloat = displayedHistory.isEmpty ? 58 : CGFloat(min(displayedHistory.count, 7)) * 64
        let height: CGFloat = min(500, 42 + rowHeight)
        let y = visible.midY - (height / 2)
        return NSRect(x: visible.midX - (width / 2),
                      y: y,
                      width: width,
                      height: height)
    }

    private func makeHistoryOverlayContent() -> NSView {
        historyOverlayRows.removeAll(keepingCapacity: true)
        let frame = NSRect(origin: .zero, size: historyOverlayFrame().size)
        let root = NSVisualEffectView(frame: frame)
        root.material = .underWindowBackground
        root.blendingMode = .behindWindow
        root.state = .active
        root.wantsLayer = true
        root.layer?.cornerRadius = 22
        root.layer?.cornerCurve = .continuous
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.16).cgColor

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -12),
        ])

        let actions = NSView()
        actions.translatesAutoresizingMaskIntoConstraints = false

        let leadingActions = NSStackView()
        leadingActions.orientation = .horizontal
        leadingActions.spacing = 8
        leadingActions.alignment = .centerY
        leadingActions.translatesAutoresizingMaskIntoConstraints = false
        leadingActions.addArrangedSubview(HistoryToolbarButton(
            symbolName: "chart.xyaxis.line",
            accessibilityDescription: "Статистика",
            toolTip: "Статистика",
            target: self,
            action: #selector(showStatisticsFromHistoryOverlayClicked(_:))
        ))
        leadingActions.addArrangedSubview(HistoryToolbarButton(
            symbolName: "waveform.badge.plus",
            accessibilityDescription: "Транскрибировать аудиофайлы",
            toolTip: "Выбрать аудиофайлы для транскрибации",
            target: self,
            action: #selector(transcribeAudioFilesFromHistoryOverlayClicked(_:))
        ))

        let navigation = NSStackView()
        navigation.orientation = .horizontal
        navigation.spacing = 4
        navigation.alignment = .centerY
        navigation.translatesAutoresizingMaskIntoConstraints = false
        let previousPage = HistoryToolbarButton(
            symbolName: "chevron.left",
            accessibilityDescription: "Предыдущие транскрипции",
            toolTip: "Более новые транскрипции",
            target: self,
            action: #selector(showPreviousHistoryPageClicked(_:))
        )
        previousPage.isEnabled = historyOverlayPage > 0
        previousPage.alphaValue = previousPage.isEnabled ? 1 : 0.28
        navigation.addArrangedSubview(previousPage)
        let pageLabel = HistoryItemLabel("\(historyOverlayPage + 1) / \(historyOverlayPageCount)")
        pageLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        pageLabel.textColor = .secondaryLabelColor
        pageLabel.alignment = .center
        pageLabel.widthAnchor.constraint(equalToConstant: 42).isActive = true
        navigation.addArrangedSubview(pageLabel)
        let nextPage = HistoryToolbarButton(
            symbolName: "chevron.right",
            accessibilityDescription: "Следующие транскрипции",
            toolTip: "Более старые транскрипции",
            target: self,
            action: #selector(showNextHistoryPageClicked(_:))
        )
        nextPage.isEnabled = historyOverlayPage + 1 < historyOverlayPageCount
        nextPage.alphaValue = nextPage.isEnabled ? 1 : 0.28
        navigation.addArrangedSubview(nextPage)

        let settingsButton = HistoryToolbarButton(
            symbolName: "gearshape",
            accessibilityDescription: "Настройки",
            toolTip: "Настройки",
            target: self,
            action: #selector(showSetupFromHistoryOverlayClicked(_:))
        )
        settingsButton.translatesAutoresizingMaskIntoConstraints = false

        actions.addSubview(leadingActions)
        actions.addSubview(navigation)
        actions.addSubview(settingsButton)
        NSLayoutConstraint.activate([
            actions.heightAnchor.constraint(equalToConstant: 32),
            leadingActions.leadingAnchor.constraint(equalTo: actions.leadingAnchor),
            leadingActions.centerYAnchor.constraint(equalTo: actions.centerYAnchor),
            navigation.centerXAnchor.constraint(equalTo: actions.centerXAnchor),
            navigation.centerYAnchor.constraint(equalTo: actions.centerYAnchor),
            settingsButton.trailingAnchor.constraint(equalTo: actions.trailingAnchor),
            settingsButton.centerYAnchor.constraint(equalTo: actions.centerYAnchor),
        ])
        stack.addArrangedSubview(actions)
        actions.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        if let state = audioFileTranscriptionState {
            let progress = makeAudioFileTranscriptionProgressView(state)
            stack.addArrangedSubview(progress)
            progress.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return root
        }

        let displayedHistory = historyOverlayPageEntries
        if displayedHistory.isEmpty {
            let empty = HistoryItemLabel("No dictations yet")
            empty.font = .systemFont(ofSize: 13)
            empty.textColor = .secondaryLabelColor
            empty.alignment = .center
            stack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else {
            for item in displayedHistory {
                let row = historyOverlayRow(index: item.archiveIndex, entry: item.entry)
                historyOverlayRows.append(row)
                stack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }

        return root
    }

    private func makeAudioFileTranscriptionProgressView(_ state: AudioFileTranscriptionProgressState) -> NSView {
        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 7
        container.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 2, right: 8)

        let title = HistoryItemLabel(audioFileTranscriptionTitle(state))
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.textColor = .labelColor
        container.addArrangedSubview(title)
        title.widthAnchor.constraint(equalTo: container.widthAnchor, constant: -16).isActive = true
        audioFileTranscriptionTitleLabel = title

        let detail = HistoryItemLabel(audioFileTranscriptionDetail(state))
        detail.font = .systemFont(ofSize: 12, weight: .medium)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        container.addArrangedSubview(detail)
        detail.widthAnchor.constraint(equalTo: container.widthAnchor, constant: -16).isActive = true
        audioFileTranscriptionDetailLabel = detail

        let progress = NSProgressIndicator()
        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.doubleValue = state.overallProgress
        container.addArrangedSubview(progress)
        progress.widthAnchor.constraint(equalTo: container.widthAnchor, constant: -16).isActive = true
        audioFileTranscriptionProgressIndicator = progress

        if !state.isRunning, !state.savedURLs.isEmpty {
            let reveal = NSButton(title: "Показать в Finder",
                                  target: self,
                                  action: #selector(revealAudioFileTranscriptionsClicked(_:)))
            reveal.bezelStyle = .rounded
            reveal.controlSize = .small
            reveal.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            reveal.imagePosition = .imageLeading
            container.addArrangedSubview(reveal)
        }
        return container
    }

    private func audioFileTranscriptionTitle(_ state: AudioFileTranscriptionProgressState) -> String {
        if state.isRunning {
            return "Транскрибирую \(min(state.completedCount + 1, state.totalCount)) из \(state.totalCount)"
        }
        if state.failedFileNames.isEmpty {
            return state.savedURLs.count == 1 ? "Транскрибация готова" : "Готово: \(state.savedURLs.count) файлов"
        }
        return "Готово: \(state.savedURLs.count) · Ошибок: \(state.failedFileNames.count)"
    }

    private func audioFileTranscriptionDetail(_ state: AudioFileTranscriptionProgressState) -> String {
        if state.isRunning {
            if let progress = state.currentFileProgress {
                return "\(Int((progress * 100).rounded()))% · \(state.currentFileName)"
            }
            return state.currentFileName
        }
        if let directory = state.savedURLs.first?.deletingLastPathComponent() {
            return "Сохранено в \(directory.path)"
        }
        if let failed = state.failedFileNames.first {
            return "Не удалось обработать: \(failed)"
        }
        return "Файлы не выбраны"
    }

    private func refreshAudioFileTranscriptionProgressUI() {
        guard let state = audioFileTranscriptionState else { return }
        audioFileTranscriptionTitleLabel?.stringValue = audioFileTranscriptionTitle(state)
        audioFileTranscriptionDetailLabel?.stringValue = audioFileTranscriptionDetail(state)
        audioFileTranscriptionProgressIndicator?.doubleValue = state.overallProgress
    }

    private func historyOverlayRow(index: Int, entry: TranscriptHistoryEntry) -> HistoryTranscriptItemView {
        HistoryTranscriptItemView(transcript: entry.text,
                                  preview: previewLine(for: entry.text),
                                  transcriptionDurationSeconds: entry.transcriptionDurationSeconds,
                                  asrTiming: entry.asrTiming,
                                  historyIndex: index,
                                  target: self,
                                  action: #selector(historyOverlayItemClicked(_:)),
                                  onDelete: { [weak self] historyIndex in
                                      self?.deleteHistoryOverlayItem(at: historyIndex)
                                  })
    }

    @objc private func historyOverlayItemClicked(_ sender: HistoryTranscriptItemView) {
        copyHistoryText(sender.transcript)
        closeHistoryOverlay()
    }

    @objc private func showPreviousHistoryPageClicked(_ sender: Any) {
        guard historyOverlayPage > 0 else { return }
        historyOverlayPage -= 1
        showHistoryOverlay()
    }

    @objc private func showNextHistoryPageClicked(_ sender: Any) {
        guard historyOverlayPage + 1 < historyOverlayPageCount else { return }
        historyOverlayPage += 1
        showHistoryOverlay()
    }

    private func deleteHistoryOverlayItem(at historyIndex: Int) {
        let next = transcriptHistoryArchive(history, removing: historyIndex)
        guard next != history else { return }
        history = next
        settings.recentTranscriptEntries = history
        clampHistoryOverlayPage()
        log("history entry deleted from overlay (\(visibleHistory.count) visible, \(history.count) archived)")
        rebuildMenu()
        showHistoryOverlay()
    }

    private func closeHistoryOverlay() {
        guard let panel = historyOverlayWindow, historyOverlayPresented || panel.isVisible else { return }
        historyOverlayAnimationToken += 1
        historyOverlayPresented = false
        stopHistoryOverlayDismissMonitoring()
        let token = historyOverlayAnimationToken
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.08
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, let panel,
                      self.historyOverlayAnimationToken == token else { return }
                panel.orderOut(nil)
                panel.alphaValue = 1
                if self.audioFileTranscriptionState?.isRunning == false {
                    self.audioFileTranscriptionState = nil
                    self.audioFileTranscriptionProgressIndicator = nil
                    self.audioFileTranscriptionTitleLabel = nil
                    self.audioFileTranscriptionDetailLabel = nil
                }
            }
        }
    }

    private func startHistoryOverlayDismissMonitoring() {
        stopHistoryOverlayDismissMonitoring()

        historyOverlayGlobalDismissMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                self?.closeHistoryOverlay()
            }
        }

        historyOverlayLocalDismissMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            let shouldConsume = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                guard let panel = self.historyOverlayWindow else { return false }
                let screenPoint = NSEvent.mouseLocation
                guard panel.frame.contains(screenPoint) else {
                    self.closeHistoryOverlay()
                    return false
                }

                let windowPoint = panel.convertPoint(fromScreen: screenPoint)
                let rows = self.historyOverlayRows
                for row in rows {
                    guard let hitAction = row.hitAction(atWindowPoint: windowPoint) else { continue }
                    switch hitAction {
                    case .copy(let transcript):
                        self.copyHistoryText(transcript)
                        DispatchQueue.main.async { [weak self] in
                            self?.closeHistoryOverlay()
                        }
                    case .delete(let historyIndex):
                        DispatchQueue.main.async { [weak self] in
                            self?.deleteHistoryOverlayItem(at: historyIndex)
                        }
                    }
                    return true
                }
                return false
            }
            return shouldConsume ? nil : event
        }
    }

    private func stopHistoryOverlayDismissMonitoring() {
        if let monitor = historyOverlayGlobalDismissMonitor {
            NSEvent.removeMonitor(monitor)
            historyOverlayGlobalDismissMonitor = nil
        }
        if let monitor = historyOverlayLocalDismissMonitor {
            NSEvent.removeMonitor(monitor)
            historyOverlayLocalDismissMonitor = nil
        }
    }

    @objc private func transcribeAudioFilesFromHistoryOverlayClicked(_ sender: Any) {
        guard audioFileTranscriptionTask == nil else {
            if settings.playFeedbackSounds { Sounds.playError() }
            return
        }
        guard isReady, !isRecording, recordingAudioStartupID == nil, !isBusy, !isTerminating else {
            flashErrorFeedback()
            return
        }

        closeHistoryOverlay()
        let panel = NSOpenPanel()
        panel.title = "Транскрибировать аудиофайлы"
        panel.message = "Выберите один или несколько аудиофайлов. Результаты сохранятся как .txt."
        panel.prompt = "Транскрибировать"
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.resolvesAliases = true
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard response == .OK, let self else { return }
                let urls = panel.urls.filter { $0.isFileURL }
                guard !urls.isEmpty else { return }
                self.startAudioFileTranscription(urls)
            }
        }
    }

    private func startAudioFileTranscription(_ urls: [URL]) {
        guard audioFileTranscriptionTask == nil,
              isReady, !isRecording, !isBusy, !isTerminating,
              !urls.isEmpty else { return }

        let outputDirectory = URL(
            fileURLWithPath: settings.audioFileTranscriptionOutputDirectory,
            isDirectory: true
        ).standardizedFileURL
        audioFileTranscriptionGeneration += 1
        let generation = audioFileTranscriptionGeneration
        audioFileTranscriptionState = AudioFileTranscriptionProgressState(totalCount: urls.count)
        isBusy = true
        setMenuBarState(.busy)
        rebuildMenu()
        showHistoryOverlay()
        log("audio file transcription started (\(urls.count) files → \(outputDirectory.path))")

        audioFileTranscriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(at: outputDirectory,
                                                        withIntermediateDirectories: true)
            } catch {
                self.finishAudioFileTranscription(
                    generation: generation,
                    directoryError: error.localizedDescription
                )
                return
            }

            for (index, url) in urls.enumerated() {
                guard !Task.isCancelled,
                      self.audioFileTranscriptionGeneration == generation else { return }
                self.audioFileTranscriptionState?.currentFileName = url.lastPathComponent
                self.audioFileTranscriptionState?.currentFileProgress = nil
                self.refreshAudioFileTranscriptionProgressUI()

                do {
                    let requestedAt = ProcessInfo.processInfo.systemUptime
                    let transcription = try await self.asr.transcribe(
                        fileURL: url,
                        language: self.settings.dictationLanguage.fluidLanguage,
                        requestedAt: requestedAt,
                        progressHandler: { [weak self] progress in
                            Task { @MainActor in
                                guard let self,
                                      self.audioFileTranscriptionGeneration == generation,
                                      self.audioFileTranscriptionState?.completedCount == index else { return }
                                self.audioFileTranscriptionState?.currentFileProgress = progress
                                self.refreshAudioFileTranscriptionProgressUI()
                            }
                        }
                    )
                    let processed = processedDictationText(
                        rawTranscript: transcription.text,
                        corrections: self.settings.transcriptCorrections,
                        removeFillerWords: self.settings.removeFillerWords,
                        removeFinalPeriod: self.settings.removeFinalPeriod,
                        language: self.settings.dictationLanguage,
                        modelProfile: self.settings.speechModelProfile
                    ).text
                    guard !processed.isEmpty else {
                        throw NSError(
                            domain: "Shepot.AudioFileTranscription",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Speech was not recognized."]
                        )
                    }
                    let outputURL = availableTranscriptOutputURL(for: url,
                                                                 in: outputDirectory)
                    try (processed + "\n").write(to: outputURL,
                                                   atomically: true,
                                                   encoding: .utf8)
                    self.audioFileTranscriptionState?.savedURLs.append(outputURL)
                    log("audio file transcribed: \(url.lastPathComponent) → \(outputURL.lastPathComponent)")
                } catch {
                    self.audioFileTranscriptionState?.failedFileNames.append(url.lastPathComponent)
                    log("audio file transcription failed for \(url.lastPathComponent): \(error.localizedDescription)")
                }

                self.audioFileTranscriptionState?.completedCount = index + 1
                self.audioFileTranscriptionState?.currentFileProgress = nil
                self.refreshAudioFileTranscriptionProgressUI()
            }

            self.finishAudioFileTranscription(generation: generation)
        }
    }

    private func finishAudioFileTranscription(generation: Int,
                                              directoryError: String? = nil) {
        guard audioFileTranscriptionGeneration == generation else { return }
        if let directoryError {
            audioFileTranscriptionState?.failedFileNames = [directoryError]
        }
        audioFileTranscriptionState?.isRunning = false
        audioFileTranscriptionState?.currentFileProgress = nil
        audioFileTranscriptionTask = nil
        isBusy = false
        setMenuBarState(.idle)
        rebuildMenu()
        if historyOverlayPresented {
            showHistoryOverlay()
        }
        let savedCount = audioFileTranscriptionState?.savedURLs.count ?? 0
        let failedCount = audioFileTranscriptionState?.failedFileNames.count ?? 0
        if settings.playFeedbackSounds {
            savedCount > 0 ? Sounds.playDone() : Sounds.playError()
        }
        log("audio file transcription finished (\(savedCount) saved, \(failedCount) failed)")
        let didRestartAudio = runDeferredAudioRouteRefreshIfNeeded()
        if !didRestartAudio {
            scheduleAudioIdleStop(reason: "audio file transcription finished")
        }
    }

    @objc private func revealAudioFileTranscriptionsClicked(_ sender: Any) {
        guard let url = audioFileTranscriptionState?.savedURLs.first else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func showStatisticsFromHistoryOverlayClicked(_ sender: Any) {
        closeHistoryOverlay()
        showStatisticsOverlay()
    }

    private func showStatisticsOverlay() {
        let panel = statisticsOverlayWindow ?? makeStatisticsOverlayWindow()
        statisticsOverlayWindow = panel
        panel.contentView = makeStatisticsOverlayContent()
        let finalFrame = statisticsOverlayFrame()
        statisticsOverlayAnimationToken += 1
        statisticsOverlayPresented = true
        panel.alphaValue = 0
        panel.setFrame(finalFrame.offsetBy(dx: 0, dy: -7), display: false)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        startStatisticsOverlayDismissMonitoring()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(finalFrame, display: true)
        }
        log("statistics overlay shown")
    }

    private func makeStatisticsOverlayWindow() -> HistoryOverlayPanel {
        let panel = HistoryOverlayPanel(contentRect: statisticsOverlayFrame(),
                                        styleMask: [.borderless, .fullSizeContentView],
                                        backing: .buffered,
                                        defer: false)
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.closeStatisticsOverlay() }
        return panel
    }

    private func statisticsOverlayFrame() -> NSRect {
        let screen = screenForRecordingHUD()
        let visible = screen.visibleFrame
        let width = min(CGFloat(1_140), visible.width - 40)
        let height = min(CGFloat(750), visible.height - 40)
        return NSRect(x: visible.midX - (width / 2),
                      y: visible.midY - (height / 2),
                      width: width,
                      height: height)
    }

    private func makeStatisticsOverlayContent() -> NSView {
        let calendar = Calendar.current
        let snapshot = lastSevenCompletedDictationUsage(
            settings.dailyDictationUsage,
            referenceDate: Date(),
            calendar: calendar
        )
        let frame = NSRect(origin: .zero, size: statisticsOverlayFrame().size)
        let root = NSVisualEffectView(frame: frame)
        root.material = .underWindowBackground
        root.blendingMode = .behindWindow
        root.state = .active
        root.wantsLayer = true
        root.layer?.cornerRadius = 26
        root.layer?.cornerCurve = .continuous
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.16).cgColor

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(header)

        let backButton = HistoryToolbarButton(
            symbolName: "clock.arrow.circlepath",
            accessibilityDescription: "История",
            toolTip: "Вернуться к истории",
            target: self,
            action: #selector(showHistoryFromStatisticsOverlayClicked(_:))
        )
        backButton.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(backButton)

        let title = HistoryItemLabel("Статистика")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.textColor = .labelColor
        title.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(title)

        let subtitle = HistoryItemLabel("\(russianUsageDateRange(snapshot, calendar: calendar)) · сегодня не учитывается")
        subtitle.font = .systemFont(ofSize: 14, weight: .regular)
        subtitle.textColor = .secondaryLabelColor
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(subtitle)

        let metrics = NSStackView()
        metrics.orientation = .horizontal
        metrics.alignment = .top
        metrics.distribution = .fillEqually
        metrics.spacing = 14
        metrics.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(metrics)

        let metricCards = [
            UsageMetricCard(symbolName: "textformat",
                            tint: .systemPink,
                            title: "СИМВОЛЫ",
                            value: formattedUsageInteger(snapshot.totalCharacters),
                            detail: "в готовом тексте"),
            UsageMetricCard(symbolName: "waveform",
                            tint: .systemBlue,
                            title: "ДИКТОВКИ",
                            value: formattedUsageInteger(snapshot.totalDictations),
                            detail: "завершённые записи"),
            UsageMetricCard(symbolName: "mic.fill",
                            tint: .systemOrange,
                            title: "ВРЕМЯ РЕЧИ",
                            value: formattedUsageDuration(snapshot.totalAudioSeconds),
                            detail: "суммарно"),
            UsageMetricCard(symbolName: "bolt.fill",
                            tint: .systemGreen,
                            title: "ТРАНСКРИПЦИЯ",
                            value: formattedUsageSeconds(snapshot.averageASRSeconds),
                            detail: "в среднем"),
        ]
        metricCards.forEach(metrics.addArrangedSubview)

        let charts = NSStackView()
        charts.orientation = .horizontal
        charts.alignment = .top
        charts.distribution = .fill
        charts.spacing = 14
        charts.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(charts)

        let chartContainer = NSView()
        chartContainer.wantsLayer = true
        chartContainer.layer?.cornerRadius = 16
        chartContainer.layer?.cornerCurve = .continuous
        chartContainer.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.25).cgColor
        chartContainer.layer?.borderWidth = 1
        chartContainer.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.12).cgColor
        chartContainer.translatesAutoresizingMaskIntoConstraints = false
        charts.addArrangedSubview(chartContainer)

        let chartTitle = HistoryItemLabel("Написанный текст")
        chartTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        chartTitle.textColor = .labelColor
        chartTitle.translatesAutoresizingMaskIntoConstraints = false
        chartContainer.addSubview(chartTitle)

        let chartUnit = HistoryItemLabel("символы")
        chartUnit.font = .systemFont(ofSize: 13, weight: .medium)
        chartUnit.textColor = .tertiaryLabelColor
        chartUnit.alignment = .right
        chartUnit.translatesAutoresizingMaskIntoConstraints = false
        chartContainer.addSubview(chartUnit)

        let chart = DictationUsageChartView(snapshot: snapshot, calendar: calendar)
        chart.translatesAutoresizingMaskIntoConstraints = false
        chartContainer.addSubview(chart)

        let speechChartContainer = NSView()
        speechChartContainer.wantsLayer = true
        speechChartContainer.layer?.cornerRadius = 16
        speechChartContainer.layer?.cornerCurve = .continuous
        speechChartContainer.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.25).cgColor
        speechChartContainer.layer?.borderWidth = 1
        speechChartContainer.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.12).cgColor
        speechChartContainer.translatesAutoresizingMaskIntoConstraints = false
        charts.addArrangedSubview(speechChartContainer)

        let speechChartTitle = HistoryItemLabel("Время речи")
        speechChartTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        speechChartTitle.textColor = .labelColor
        speechChartTitle.translatesAutoresizingMaskIntoConstraints = false
        speechChartContainer.addSubview(speechChartTitle)

        let speechChartUnit = HistoryItemLabel("минуты")
        speechChartUnit.font = .systemFont(ofSize: 13, weight: .medium)
        speechChartUnit.textColor = .tertiaryLabelColor
        speechChartUnit.alignment = .right
        speechChartUnit.translatesAutoresizingMaskIntoConstraints = false
        speechChartContainer.addSubview(speechChartUnit)

        let speechChart = DictationSpeechTimeChartView(snapshot: snapshot, calendar: calendar)
        speechChart.translatesAutoresizingMaskIntoConstraints = false
        speechChartContainer.addSubview(speechChart)

        let footerIcon = NSImageView()
        footerIcon.image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent",
                                   accessibilityDescription: "Эффективность")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        footerIcon.image?.isTemplate = true
        footerIcon.contentTintColor = .systemGreen
        footerIcon.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footerIcon)

        let footerText: String
        if snapshot.totalDictations > 0 {
            footerText = "В среднем \(formattedUsageInteger(Int(snapshot.averageCharactersPerDictation.rounded()))) символов за диктовку · обработка в \(String(format: "%.1f", snapshot.realtimeSpeedRatio).replacingOccurrences(of: ".", with: ","))× быстрее длительности речи"
        } else {
            footerText = "Статистика начнёт заполняться после завершённых диктовок"
        }
        let footer = HistoryItemLabel(footerText)
        footer.font = .systemFont(ofSize: 14, weight: .medium)
        footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail
        footer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footer)

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            header.heightAnchor.constraint(equalToConstant: 60),
            backButton.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            backButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 14),
            title.topAnchor.constraint(equalTo: header.topAnchor),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 3),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor),

            metrics.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            metrics.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            metrics.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 18),
            metrics.heightAnchor.constraint(equalToConstant: 136),

            charts.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            charts.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            charts.topAnchor.constraint(equalTo: metrics.bottomAnchor, constant: 18),
            charts.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -17),
            chartContainer.heightAnchor.constraint(equalTo: charts.heightAnchor),
            speechChartContainer.heightAnchor.constraint(equalTo: charts.heightAnchor),
            chartContainer.widthAnchor.constraint(equalTo: speechChartContainer.widthAnchor, multiplier: 1.48),

            chartTitle.leadingAnchor.constraint(equalTo: chartContainer.leadingAnchor, constant: 20),
            chartTitle.topAnchor.constraint(equalTo: chartContainer.topAnchor, constant: 18),
            chartUnit.trailingAnchor.constraint(equalTo: chartContainer.trailingAnchor, constant: -20),
            chartUnit.centerYAnchor.constraint(equalTo: chartTitle.centerYAnchor),
            chart.leadingAnchor.constraint(equalTo: chartContainer.leadingAnchor),
            chart.trailingAnchor.constraint(equalTo: chartContainer.trailingAnchor),
            chart.topAnchor.constraint(equalTo: chartTitle.bottomAnchor, constant: 8),
            chart.bottomAnchor.constraint(equalTo: chartContainer.bottomAnchor, constant: -8),

            speechChartTitle.leadingAnchor.constraint(equalTo: speechChartContainer.leadingAnchor, constant: 20),
            speechChartTitle.topAnchor.constraint(equalTo: speechChartContainer.topAnchor, constant: 18),
            speechChartUnit.trailingAnchor.constraint(equalTo: speechChartContainer.trailingAnchor, constant: -20),
            speechChartUnit.centerYAnchor.constraint(equalTo: speechChartTitle.centerYAnchor),
            speechChart.leadingAnchor.constraint(equalTo: speechChartContainer.leadingAnchor),
            speechChart.trailingAnchor.constraint(equalTo: speechChartContainer.trailingAnchor),
            speechChart.topAnchor.constraint(equalTo: speechChartTitle.bottomAnchor, constant: 8),
            speechChart.bottomAnchor.constraint(equalTo: speechChartContainer.bottomAnchor, constant: -8),

            footerIcon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            footerIcon.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -25),
            footerIcon.widthAnchor.constraint(equalToConstant: 18),
            footerIcon.heightAnchor.constraint(equalToConstant: 18),
            footer.leadingAnchor.constraint(equalTo: footerIcon.trailingAnchor, constant: 10),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -26),
            footer.centerYAnchor.constraint(equalTo: footerIcon.centerYAnchor),
        ])
        return root
    }

    @objc private func showHistoryFromStatisticsOverlayClicked(_ sender: Any) {
        closeStatisticsOverlay()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.showHistoryOverlay()
        }
    }

    private func closeStatisticsOverlay() {
        guard let panel = statisticsOverlayWindow,
              statisticsOverlayPresented || panel.isVisible else { return }
        statisticsOverlayAnimationToken += 1
        statisticsOverlayPresented = false
        stopStatisticsOverlayDismissMonitoring()
        let token = statisticsOverlayAnimationToken
        let finalFrame = statisticsOverlayFrame().offsetBy(dx: 0, dy: -5)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.10
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(finalFrame, display: true)
        } completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, let panel,
                      self.statisticsOverlayAnimationToken == token else { return }
                panel.orderOut(nil)
                panel.alphaValue = 1
            }
        }
    }

    private func startStatisticsOverlayDismissMonitoring() {
        stopStatisticsOverlayDismissMonitoring()
        statisticsOverlayGlobalDismissMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in self?.closeStatisticsOverlay() }
        }
        statisticsOverlayLocalDismissMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            let eventWindowNumber = event.windowNumber
            Task { @MainActor in
                guard let self,
                      self.statisticsOverlayWindow?.windowNumber != eventWindowNumber else { return }
                self.closeStatisticsOverlay()
            }
            return event
        }
    }

    private func stopStatisticsOverlayDismissMonitoring() {
        if let monitor = statisticsOverlayGlobalDismissMonitor {
            NSEvent.removeMonitor(monitor)
            statisticsOverlayGlobalDismissMonitor = nil
        }
        if let monitor = statisticsOverlayLocalDismissMonitor {
            NSEvent.removeMonitor(monitor)
            statisticsOverlayLocalDismissMonitor = nil
        }
    }

    @objc private func showSetupFromHistoryOverlayClicked(_ sender: Any) {
        closeHistoryOverlay()
        openControlPanelFromAgent()
    }

    private func confirmStopDictation() -> Bool {
        let language = settings.interfaceLanguage
        let shortcut = localizedHotkeyName(hotkey.hotkey, language: language)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localizedText("Выйти из Shepot?", "Quit Shepot?", language: language)
        alert.informativeText = localizedText(
            "Диктовка по \(shortcut) перестанет работать, пока вы снова не откроете Shepot.",
            "Dictation with \(shortcut) stops until you open Shepot again.",
            language: language)
        alert.addButton(withTitle: localizedText("Продолжить работу", "Keep Running", language: language))
        alert.addButton(withTitle: localizedText("Выйти", "Quit", language: language))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: - Menu

    private func rebuildMenu() {
        publishAgentState()
        updateMenuBarVisibility()
    }

    private func publishAgentState(status explicitStatus: String? = nil,
                                   detail explicitDetail: String? = nil) {
        let statusDetail = agentStateStatusDetail()
        let missing = missingPermissions().map(\.rawValue)
        AgentRuntimeStateStore.write(
            AgentRuntimeState(status: explicitStatus ?? statusDetail.status,
                              detail: explicitDetail ?? statusDetail.detail,
                              updatedAt: Date().timeIntervalSince1970,
                              pid: getpid(),
                              isReady: isReady,
                              isRecording: isRecording,
                              isTranscribing: isBusy,
                              speechModelReady: isSpeechModelReady,
                              missingPermissions: missing,
                              hotkeyName: hotkey.hotkey.name,
                              triggerMode: settings.triggerMode.rawValue,
                              downloadProgressFraction: speechModelStartupProgressFraction,
                              modelDownloadPhase: speechModelDownloadPhase,
                              modelDownloadedBytes: speechModelDownloadMetrics?.downloadedBytes,
                              modelDownloadTotalBytes: speechModelDownloadMetrics?.totalBytes,
                              modelDownloadBytesPerSecond: speechModelDownloadMetrics?.bytesPerSecond,
                              modelDownloadEstimatedSecondsRemaining: speechModelDownloadMetrics?.estimatedSecondsRemaining,
                              modelDownloadProgressUpdatedAt: speechModelDownloadProgressUpdatedAt,
                              bundleVersion: currentBundleVersionLabel(),
                              managedByLaunchd: isManagedByLaunchd)
        )
    }

    private func agentStateStatusDetail() -> (status: String, detail: String) {
        if isRecording {
            return ("recording", "Recording dictation.")
        }
        if isBusy {
            return ("transcribing", "Transcribing your last recording.")
        }
        if isReady {
            let verb = settings.triggerMode == .hold ? "Hold" : "Press"
            return ("ready", "\(verb) \(hotkey.hotkey.name) to dictate.")
        }
        if let failure = startupFailure {
            return ("error", failure.detail)
        }
        let missing = missingPermissions()
        if !missing.isEmpty {
            return ("needs_permissions", "Grant \(missing.map(\.rawValue).joined(separator: ", ")) to finish setup.")
        }
        if startupTask != nil || isRestartingAudioInput || isSwitchingSpeechModel {
            return ("starting", startupStatusTitle)
        }
        if isCoreRuntimeReady {
            return ("starting", "Starting hotkey listener.")
        }
        return ("starting", "Starting dictation service.")
    }

    private func menuStatusTitle() -> String {
        if isRecording {
            return "Recording..."
        }
        if isBusy {
            return "Transcribing..."
        }
        if isReady {
            let hk = hotkey.hotkey.name
            let verb = settings.triggerMode == .hold ? "Hold" : "Press"
            return "\(verb) \(hk) to dictate"
        }
        if let failure = startupFailure {
            return failure.statusTitle
        }
        if startupTask != nil || isRestartingAudioInput || isSwitchingSpeechModel {
            return startupStatusTitle
        }
        if !missingPermissions().isEmpty {
            return "Grant permissions to finish setup"
        }
        if isCoreRuntimeReady {
            return "Starting hotkey listener…"
        }
        return "Shepot is not ready"
    }

    // MARK: - Setup checklist

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === setupChecklistWindow else { return }
        stopSetupChecklistRefreshTimer()
        refreshActivationPolicy()
    }

    private func stopSetupChecklistRefreshTimer() {
        setupChecklistRefreshTimer?.invalidate()
        setupChecklistRefreshTimer = nil
    }

    private func updateSetupChecklist() {
        guard let window = setupChecklistWindow else { return }
        window.contentView = makeSetupChecklistView()
        rebuildMenu()
    }

    private func makeSetupChecklistView() -> NSView {
        let root = NSStackView()
        root.orientation = .vertical
        // NSStackView on macOS uses NSLayoutConstraint.Attribute for
        // alignment and has no `.fill` case (UIKit-only). With
        // `.leading` every child hugged its own content, so the
        // right-edge Status / Grant column drifted between rows and
        // the NSBox separators — which have no intrinsic width —
        // collapsed to zero. After assembly we explicitly constrain
        // each arranged subview to the inner content width so
        // everything lines up at the same right edge.
        root.alignment = .leading
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 18, right: 22)
        root.translatesAutoresizingMaskIntoConstraints = false

        let title = setupLabel("Set Up Shepot", font: .systemFont(ofSize: 22, weight: .semibold))
        let subtitle = setupLabel("Finish these checks before dictating. Shepot keeps this setup local to your Mac.",
                                  font: .systemFont(ofSize: 13),
                                  color: .secondaryLabelColor)
        subtitle.preferredMaxLayoutWidth = 476
        root.addArrangedSubview(title)
        root.addArrangedSubview(subtitle)
        root.addArrangedSubview(setupSeparator())

        root.addArrangedSubview(makeSpeechModelSetupRow())
        root.addArrangedSubview(makeAudioInputSetupRow())

        for permission in Permission.allCases {
            root.addArrangedSubview(makePermissionSetupRow(permission))
        }

        root.addArrangedSubview(makeHotkeySetupRow())

        if !setupChecklistIsComplete {
            let tip = setupLabel("Tip: If macOS does not show a permission prompt, click 'Open Settings' and enable Shepot in the displayed privacy section.",
                                 font: .systemFont(ofSize: 11),
                                 color: .secondaryLabelColor)
            tip.preferredMaxLayoutWidth = 476
            root.addArrangedSubview(tip)
        }

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 10
        footer.translatesAutoresizingMaskIntoConstraints = false

        let summary = setupLabel(setupChecklistSummary(),
                                 font: .systemFont(ofSize: 12),
                                 color: .secondaryLabelColor)
        let close = NSButton(title: setupChecklistIsComplete ? "Done" : "Close",
                             target: self,
                             action: #selector(closeSetupChecklistClicked(_:)))
        close.bezelStyle = .rounded

        footer.addArrangedSubview(summary)
        footer.addArrangedSubview(NSView())
        footer.addArrangedSubview(close)
        footer.setHuggingPriority(.defaultLow, for: .horizontal)
        root.addArrangedSubview(setupSeparator())
        root.addArrangedSubview(footer)

        // Force every arranged subview to fill the inner content width
        // (root width minus left + right insets). Without this the row
        // NSStackViews hug their content and the right-aligned Status /
        // Grant column drifts between rows; the NSBox separators have
        // no intrinsic width and collapse entirely.
        let innerWidthInset = -(root.edgeInsets.left + root.edgeInsets.right)
        for view in root.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: root.widthAnchor,
                                        constant: innerWidthInset).isActive = true
        }

        let container = NSView()
        container.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            root.topAnchor.constraint(equalTo: container.topAnchor),
            root.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: 520),
        ])
        return container
    }

    private var setupChecklistIsComplete: Bool {
        isSpeechModelReady
            && isReady
            && missingPermissions().isEmpty
    }

    private func setupChecklistSummary() -> String {
        setupChecklistIsComplete
            ? "Setup is complete. Use Shepot from the Dock or shortcuts."
            : "You can close this window; the menu will keep tracking setup."
    }

    private func makeSpeechModelSetupRow() -> NSView {
        let state = speechModelSetupRowState(profile: settings.speechModelProfile,
                                             isSpeechModelReady: isSpeechModelReady,
                                             isStartupInProgress: startupTask != nil || isSwitchingSpeechModel,
                                             startupStatusTitle: startupStatusTitle,
                                             failure: startupFailure)

        return makeSetupChecklistRow(title: "Speech model",
                                     detail: state.detail,
                                     status: state.status,
                                     buttonTitle: state.buttonTitle,
                                     action: state.buttonTitle == nil ? nil : #selector(retryStartupFromSetupClicked(_:)))
    }

    private func makeAudioInputSetupRow() -> NSView {
        let state = audioInputSetupRowState(isSpeechModelReady: isSpeechModelReady,
                                            isCoreRuntimeReady: isCoreRuntimeReady,
                                            isStartupInProgress: startupTask != nil || isRestartingAudioInput,
                                            startupStatusTitle: startupStatusTitle,
                                            failure: startupFailure)
        return makeSetupChecklistRow(title: "Audio input",
                                     detail: state.detail,
                                     status: state.status,
                                     buttonTitle: state.buttonTitle,
                                     action: state.buttonTitle == nil ? nil : #selector(retryStartupFromSetupClicked(_:)))
    }

    private func makePermissionSetupRow(_ permission: Permission) -> NSView {
        let granted = Permissions.isGranted(permission)
        let clicks = permClickCount[permission] ?? 0
        return makeSetupChecklistRow(title: permission.rawValue,
                                     detail: setupDetail(for: permission),
                                     status: granted ? "Granted" : "Missing",
                                     buttonTitle: granted ? nil : (clicks >= 1 ? "Try Again" : "Grant"),
                                     action: granted ? nil : #selector(grantSetupPermissionClicked(_:)),
                                     tag: Permission.allCases.firstIndex(of: permission) ?? -1)
    }

    private func makeHotkeySetupRow() -> NSView {
        let state = hotkeySetupRowState(isReady: isReady,
                                        hotkeyTestSucceeded: hotkeyTestSucceeded,
                                        triggerMode: settings.triggerMode,
                                        hotkeyName: hotkey.hotkey.name,
                                        failure: startupFailure)

        return makeSetupChecklistRow(title: "Hotkey",
                                     detail: state.detail,
                                     status: state.status,
                                     buttonTitle: state.buttonTitle,
                                     action: state.buttonTitle == nil ? nil : #selector(retryStartupFromSetupClicked(_:)))
    }

    private func setupDetail(for permission: Permission) -> String {
        switch permission {
        case .microphone:
            return "Captures your voice while dictating. Click 'Grant', then click 'OK' in the macOS prompt."
        case .accessibility:
            return "Detects the dictation hotkey and pastes the transcript at your cursor. Click 'Grant' to open System Settings → Privacy & Security → Accessibility, then enable the toggle next to 'Shepot'."
        }
    }

    private func makeSetupChecklistRow(title: String,
                                       detail: String,
                                       status: String,
                                       buttonTitle: String? = nil,
                                       action: Selector? = nil,
                                       tag: Int = 0) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14
        row.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        textStack.addArrangedSubview(setupLabel(title, font: .systemFont(ofSize: 13, weight: .semibold)))
        
        let detailLabel = setupLabel(detail, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        detailLabel.preferredMaxLayoutWidth = (buttonTitle != nil) ? 310 : 380
        textStack.addArrangedSubview(detailLabel)

        let statusLabel = setupLabel(status,
                                     font: .systemFont(ofSize: 12, weight: .medium),
                                     color: setupStatusColor(status))
        statusLabel.alignment = .right
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        row.addArrangedSubview(textStack)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(statusLabel)

        if let buttonTitle, let action {
            let button = NSButton(title: buttonTitle, target: self, action: action)
            button.bezelStyle = .rounded
            button.tag = tag
            button.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(button)
        }

        row.setHuggingPriority(.defaultLow, for: .horizontal)
        return row
    }

    private func setupLabel(_ text: String, font: NSFont, color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        return label
    }

    private func setupStatusColor(_ status: String) -> NSColor {
        switch status {
        case "Granted", "Ready", "Detected", "Set":
            return .systemGreen
        case "Missing", "Needs retry", "Required":
            return .systemOrange
        default:
            return .secondaryLabelColor
        }
    }

    private func setupSeparator() -> NSBox {
        let separator = NSBox()
        separator.boxType = .separator
        return separator
    }

    @objc private func closeSetupChecklistClicked(_ sender: NSButton) {
        setupChecklistWindow?.close()
    }

    @objc private func retryStartupFromSetupClicked(_ sender: NSButton) {
        startStartup(reason: "setup checklist retry")
    }

    @objc private func grantSetupPermissionClicked(_ sender: NSButton) {
        guard Permission.allCases.indices.contains(sender.tag) else { return }
        requestPermissionFromMenu(Permission.allCases[sender.tag])
    }

    // MARK: - Permission row

    private func requestPermissionFromMenu(_ p: Permission) {
        if Permissions.isGranted(p) {
            permClickCount[p] = nil
            log("perm click ignored: \(p.rawValue) already granted")
            completeReadinessIfPossible(reason: "permission already granted")
            return
        }

        let clicks = (permClickCount[p] ?? 0) + 1
        permClickCount[p] = clicks
        log("perm click #\(clicks): \(p.rawValue)")

        if clicks >= 2 {
            Permissions.openSettings(for: p)
        } else {
            Permissions.request(p)
        }
        startPermissionReadinessMonitor(reason: "permission grant")
        updateSetupChecklist()
        rebuildMenu()
    }

    // MARK: - Settings submenu

    private func suppressAudioConfigurationChangesFromAppEngineUpdate() {
        let suppressedUntil = Date().timeIntervalSinceReferenceDate
            + AUDIO_CONFIGURATION_CHANGE_SUPPRESSION_SECONDS
        audioConfigurationChangeSuppressedUntil = max(audioConfigurationChangeSuppressedUntil ?? 0,
                                                      suppressedUntil)
    }

    private func shouldIgnoreAppOwnedAudioConfigurationChange() -> Bool {
        let now = Date().timeIntervalSinceReferenceDate
        if audioConfigurationChangeIsSuppressed(now: now,
                                                suppressedUntil: audioConfigurationChangeSuppressedUntil) {
            return true
        }
        if let suppressedUntil = audioConfigurationChangeSuppressedUntil,
           now >= suppressedUntil {
            audioConfigurationChangeSuppressedUntil = nil
        }
        return false
    }

    private func cancelAudioIdleStop() {
        audioIdleStopWorkItem?.cancel()
        audioIdleStopWorkItem = nil
    }

    private func scheduleAudioIdleStop(reason: String) {
        cancelAudioIdleStop()
        guard audio.isEngineStarted, !isRecording, !isBusy, !isTerminating else { return }

        let work = DispatchWorkItem { [weak self] in
            self?.closeIdleAudioInputIfNeeded(reason: reason)
        }
        audioIdleStopWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + AUDIO_IDLE_STOP_DELAY_SECONDS, execute: work)
    }

    private func stopAudioEngineImmediately() {
        cancelAudioIdleStop()
        audioConfigurationRecoveryWorkItem?.cancel()
        audioConfigurationRecoveryWorkItem = nil
        if audio.isEngineStarted {
            suppressAudioConfigurationChangesFromAppEngineUpdate()
        }
        audio.stopEngine()
    }

    private func closeIdleAudioInputIfNeeded(reason: String) {
        guard !isRecording, !isBusy, !isTerminating else { return }
        let wasEngineStarted = audio.isEngineStarted
        stopAudioEngineImmediately()
        if wasEngineStarted {
            log("AudioCapture: idle audio input closed (\(reason))")
        }
    }

    private func handleAudioConfigurationChange() {
        guard recordingAudioStartupID == nil else {
            pendingAudioRouteRefresh = true
            return
        }
        if shouldIgnoreAppOwnedAudioConfigurationChange() {
            scheduleAppOwnedAudioConfigurationRecovery()
            return
        }

        switch audioRouteChangeAction(isTerminating: isTerminating,
                                      isRestartingAudioInput: isRestartingAudioInput,
                                      isCoreRuntimeReady: isCoreRuntimeReady,
                                      isRecording: isRecording,
                                      isBusy: isBusy,
                                      hasStartupTask: startupTask != nil) {
        case .ignore:
            return
        case .rebuildMenuOnly:
            log("AudioCapture: audio configuration changed")
            rebuildMenu()
        case .deferRefresh:
            log("AudioCapture: audio configuration changed")
            pendingAudioRouteRefresh = true
            log("AudioCapture: audio route refresh deferred")
            rebuildMenu()
        case .restartNow:
            log("AudioCapture: audio configuration changed")
            rebuildMenu()
            restartAudioInput(reason: "audio configuration change")
        }
    }

    private func scheduleAppOwnedAudioConfigurationRecovery() {
        audioConfigurationRecoveryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isTerminating else { return }
            self.audioConfigurationRecoveryWorkItem = nil
            guard self.recordingAudioStartupID == nil else {
                self.pendingAudioRouteRefresh = true
                return
            }
            do {
                if try self.audio.recoverAfterConfigurationChange() {
                    log("AudioCapture: app-owned audio configuration change recovered")
                }
            } catch {
                log("AudioCapture: configuration recovery failed: \(error.localizedDescription)")
                self.pendingAudioRouteRefresh = true
                if self.isRecording || self.audio.isRunning {
                    self.cancelActiveRecording(reason: "audio configuration recovery failed")
                } else {
                    self.restartAudioInput(reason: "audio configuration recovery failed")
                }
            }
        }
        audioConfigurationRecoveryWorkItem = work
        // AVAudioEngine posts the notification while it is tearing down its
        // I/O unit. Recover on the next run-loop turn instead of mutating the
        // graph from inside that notification callback.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    @discardableResult
    private func runDeferredAudioRouteRefreshIfNeeded() -> Bool {
        guard pendingAudioRouteRefresh, recordingAudioStartupID == nil,
              !isRecording, !isBusy, startupTask == nil, isCoreRuntimeReady, !isTerminating else { return false }
        pendingAudioRouteRefresh = false
        restartAudioInput(reason: "deferred audio configuration change")
        return true
    }

    private func restartAudioInput(reason: String) {
        guard recordingAudioStartupID == nil else {
            pendingAudioRouteRefresh = true
            return
        }
        guard !isRestartingAudioInput else { return }
        guard isCoreRuntimeReady else {
            rebuildMenu()
            return
        }

        pendingAudioRouteRefresh = false
        isRestartingAudioInput = true
        isReady = false
        isRecording = false
        isBusy = false
        hotkey.stop()
        setMenuBarState(.loading)
        rebuildMenu()
        stopAudioEngineImmediately()

        Task { @MainActor in
            defer {
                isRestartingAudioInput = false
                recoverRuntimeAfterWakeIfNeeded(reason: "audio route recovery finished after wake")
            }
            do {
                try await startAudioInputWithRetries(reason: reason,
                                                     initialStatusTitle: "Restarting audio input…")
                guard !isTerminating, !systemIsSleeping else { return }
                isCoreRuntimeReady = true
                completeReadinessIfPossible(reason: reason)
            } catch {
                guard !isTerminating, !systemIsSleeping else { return }
                isCoreRuntimeReady = false
                isReady = false
                isRecording = false
                isBusy = false
                hotkey.stop()
                recordStartupFailure(stage: .audioInput, error: error, reason: reason)
            }
        }
    }

    private func showAppForModal() {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private var shouldShowDockIcon: Bool {
        false
    }

    private func refreshActivationPolicy() {
        if shouldShowDockIcon {
            NSApp.setActivationPolicy(.regular)
        } else {
            NSApp.setActivationPolicy(.accessory)
            NSApp.hide(nil)
        }
    }

    @discardableResult
    private func importCorrectionsFromUserSelectedFile(_ url: URL) -> Bool {
        showAppForModal()
        do {
            let imported = try TranscriptCorrectionsTransfer.readCounted(from: url)
            guard let choice = chooseCorrectionImportMode(imported: imported.corrections,
                                                          originalCount: imported.originalCount,
                                                          sourceName: url.lastPathComponent,
                                                          allowsEmptyReplace: false) else {
                return false
            }
            let next = corrections(afterApplying: imported.corrections, mode: choice)
            updateTranscriptCorrections(next)
            log("correction import read \(imported.corrections.count) corrections")
            return true
        } catch {
            showCorrectionTransferError(title: "Import Failed", error: error)
            return false
        }
    }

    private func chooseCorrectionImportMode(imported: [TranscriptCorrection],
                                            originalCount: Int,
                                            sourceName: String,
                                            allowsEmptyReplace: Bool) -> CorrectionImportChoice? {
        let imported = normalizedTranscriptCorrections(imported)
        showAppForModal()
        if imported.isEmpty {
            let alert = NSAlert()
            alert.messageText = "No Text Corrections Found"
            alert.informativeText = allowsEmptyReplace
                ? "\(sourceName) does not contain any corrections. You can still use it as an empty sync file."
                : "\(sourceName) does not contain any corrections to import."
            alert.addButton(withTitle: allowsEmptyReplace ? "Use Empty File" : "OK")
            if allowsEmptyReplace { alert.addButton(withTitle: "Cancel") }
            let response = alert.runModal()
            return allowsEmptyReplace && response == .alertFirstButtonReturn ? .replace : nil
        }

        let summary = correctionImportSummary(for: imported)
        let countText = correctionImportCountText(sourceName: sourceName,
                                                  originalCount: originalCount,
                                                  keptCount: summary.total)
        let mergeCapWarning = correctionImportMergeCapWarningText(
            existingCount: settings.transcriptCorrections.count,
            newCount: summary.newCount
        )
        let alert = NSAlert()
        alert.messageText = "Import Text Corrections?"
        alert.informativeText = """
            \(countText)

            \(summary.newCount) new, \(summary.updatedCount) will update existing corrections, \(summary.unchangedCount) already match.

            Merge keeps local corrections that are not in the file. Replace All makes this Mac match the file exactly.\(mergeCapWarning.map { "\n\n" + $0 } ?? "")
            """
        alert.addButton(withTitle: "Merge")
        alert.addButton(withTitle: "Replace All")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .merge
        case .alertSecondButtonReturn:
            return .replace
        default:
            return nil
        }
    }

    private func correctionImportSummary(for imported: [TranscriptCorrection]) -> CorrectionImportSummary {
        let existingBySource = Dictionary(uniqueKeysWithValues: settings.transcriptCorrections.map {
            (normalizedTranscriptCorrectionSource($0.source), $0)
        })

        var newCount = 0
        var updatedCount = 0
        var unchangedCount = 0

        for correction in imported {
            let key = normalizedTranscriptCorrectionSource(correction.source)
            guard let existing = existingBySource[key] else {
                newCount += 1
                continue
            }
            if existing == correction {
                unchangedCount += 1
            } else {
                updatedCount += 1
            }
        }

        return CorrectionImportSummary(
            total: imported.count,
            newCount: newCount,
            updatedCount: updatedCount,
            unchangedCount: unchangedCount
        )
    }

    private func corrections(afterApplying imported: [TranscriptCorrection],
                             mode: CorrectionImportChoice) -> [TranscriptCorrection] {
        let imported = normalizedTranscriptCorrections(imported)
        switch mode {
        case .replace:
            return imported
        case .merge:
            var merged = settings.transcriptCorrections
            var indexBySource = Dictionary(uniqueKeysWithValues: merged.enumerated().map {
                (normalizedTranscriptCorrectionSource($0.element.source), $0.offset)
            })

            for correction in imported {
                let key = normalizedTranscriptCorrectionSource(correction.source)
                if let index = indexBySource[key] {
                    merged[index] = correction
                } else {
                    indexBySource[key] = merged.count
                    merged.append(correction)
                }
            }
            return merged
        }
    }

    private func updateTranscriptCorrections(_ corrections: [TranscriptCorrection],
                                             writeToSync: Bool = true) {
        if let error = settings.storeTranscriptCorrections(normalizedTranscriptCorrections(corrections)) {
            // The previous value is still in place. Surface the failed
            // save like export/sync-write failures do — silently
            // dropping the user's edit looked like data loss.
            showCorrectionTransferError(title: "Saving Corrections Failed", error: error)
            rebuildMenu()
            return
        }
        if writeToSync, !isApplyingCorrectionSyncFile {
            writeCorrectionsToSyncFile(presentErrors: false)
        }
        rebuildMenu()
    }

    private func correctionSyncFileURL() -> URL? {
        let path = settings.transcriptCorrectionsSyncFile
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }

    private func startCorrectionSyncIfConfigured() {
        correctionSyncTimer?.invalidate()
        correctionSyncTimer = nil
        guard correctionSyncFileURL() != nil else {
            correctionSyncFileFingerprint = nil
            correctionSyncBaselineCorrections = []
            return
        }

        scheduleCorrectionSyncScan(force: true, presentErrors: false)
        // The timer always starts; if the initial async scan rejects
        // the path it stops the sync (and this timer) from its
        // main-actor completion.
        correctionSyncTimer = Timer.scheduledTimer(timeInterval: 4,
                                                   target: self,
                                                   selector: #selector(correctionSyncTimerFired(_:)),
                                                   userInfo: nil,
                                                   repeats: true)
        correctionSyncTimer?.tolerance = 1
    }

    @objc private func correctionSyncTimerFired(_ timer: Timer) {
        scheduleCorrectionSyncScan(force: false, presentErrors: false)
    }

    /// What a background sync-file scan found. Built off the main
    /// thread, applied on the main actor — so it must be Sendable and
    /// carry everything the apply step needs.
    private enum CorrectionSyncScanOutcome: Sendable {
        case rejectedPath(TranscriptCorrectionsSyncPathError)
        case fingerprintUnavailable
        case unchanged
        case loaded(corrections: [TranscriptCorrection], fingerprint: CorrectionSyncFileFingerprint)
        case readFailed(logDescription: String, alertMessage: String)
    }

    /// Runs on `correctionSyncScanQueue` (hence `nonisolated`). Pure
    /// with respect to app state: everything it needs arrives as
    /// parameters and the result goes back as a value.
    private nonisolated static func performCorrectionSyncScan(url: URL,
                                                  lastFingerprint: CorrectionSyncFileFingerprint?,
                                                  force: Bool) -> CorrectionSyncScanOutcome {
        do {
            try validateCorrectionSyncPath(url)
        } catch let error as TranscriptCorrectionsSyncPathError {
            return .rejectedPath(error)
        } catch {
            // validateCorrectionSyncPath only throws
            // TranscriptCorrectionsSyncPathError today; keep the
            // catch-all defensive rather than crashing the scan.
            return .readFailed(logDescription: "\(error)",
                               alertMessage: error.localizedDescription)
        }
        guard let fingerprint = correctionSyncFingerprint(for: url) else {
            return .fingerprintUnavailable
        }
        guard force || fingerprint != lastFingerprint else { return .unchanged }
        do {
            let corrections = try TranscriptCorrectionsTransfer.read(from: url)
            return .loaded(corrections: corrections, fingerprint: fingerprint)
        } catch {
            return .readFailed(logDescription: "\(error)",
                               alertMessage: error.localizedDescription)
        }
    }

    private func scheduleCorrectionSyncScan(force: Bool, presentErrors: Bool) {
        guard let url = correctionSyncFileURL() else { return }
        // Never let scans overlap — a dataless iCloud file can block
        // one scan for many timer periods. Requests that arrive while
        // a scan is in flight are coalesced (strongest flags win) and
        // re-issued when it completes, so a user's explicit
        // "Sync Corrections Now" is never silently dropped behind a
        // stalled timer scan.
        guard !correctionSyncScanInFlight else {
            let pending = pendingCorrectionSyncScan
            pendingCorrectionSyncScan = (force: (pending?.force ?? false) || force,
                                         presentErrors: (pending?.presentErrors ?? false) || presentErrors)
            return
        }
        correctionSyncScanInFlight = true
        let lastFingerprint = correctionSyncFileFingerprint
        Self.correctionSyncScanQueue.async { [weak self] in
            let outcome = Self.performCorrectionSyncScan(url: url,
                                                         lastFingerprint: lastFingerprint,
                                                         force: force)
            Task { @MainActor in
                guard let self else { return }
                self.correctionSyncScanInFlight = false
                self.applyCorrectionSyncScanOutcome(outcome,
                                                    scannedURL: url,
                                                    scanStartFingerprint: lastFingerprint,
                                                    force: force,
                                                    presentErrors: presentErrors)
                if let pending = self.pendingCorrectionSyncScan {
                    self.pendingCorrectionSyncScan = nil
                    self.scheduleCorrectionSyncScan(force: pending.force,
                                                    presentErrors: pending.presentErrors)
                }
            }
        }
    }

    private func applyCorrectionSyncScanOutcome(_ outcome: CorrectionSyncScanOutcome,
                                                scannedURL: URL,
                                                scanStartFingerprint: CorrectionSyncFileFingerprint?,
                                                force: Bool,
                                                presentErrors: Bool) {
        // The sync file may have been disconnected or repointed while
        // the scan ran; results for a stale path must not touch
        // current state.
        guard let url = correctionSyncFileURL(), url == scannedURL else { return }

        switch outcome {
        case .rejectedPath(let error):
            handleCorrectionSyncRejectedPath(error, presentErrors: presentErrors)
        case .fingerprintUnavailable:
            if presentErrors {
                showCorrectionTransferError(title: "Sync Failed",
                                            message: "Shepot could not find the selected sync file.")
            }
        case .unchanged:
            break
        case .loaded(let corrections, let fingerprint):
            // If a local edit wrote the sync file (moving the
            // fingerprint) while the scan ran, this outcome holds
            // pre-edit content; applying it would roll the edit back
            // and rewind the baseline. Drop it — a forced scan is
            // re-issued so a "Sync Now" still completes against the
            // post-edit file.
            guard correctionSyncFileFingerprint == scanStartFingerprint else {
                if force {
                    scheduleCorrectionSyncScan(force: true, presentErrors: presentErrors)
                }
                return
            }
            // Non-forced scans only apply genuinely new content
            // (forced scans deliberately re-apply even an unchanged
            // file — that is what "Sync Now" promises).
            guard force || fingerprint != correctionSyncFileFingerprint else { return }
            isApplyingCorrectionSyncFile = true
            updateTranscriptCorrections(corrections, writeToSync: false)
            isApplyingCorrectionSyncFile = false
            correctionSyncFileFingerprint = fingerprint
            correctionSyncBaselineCorrections = normalizedTranscriptCorrections(corrections)
            log("correction sync read \(corrections.count) corrections")
        case .readFailed(let logDescription, let alertMessage):
            log("correction sync read failed: \(logDescription)")
            if presentErrors {
                showCorrectionTransferError(title: "Sync Failed", message: alertMessage)
            }
        }
    }

    @discardableResult
    private func writeCorrectionsToSyncFile(presentErrors: Bool) -> Bool {
        guard let url = correctionSyncFileURL() else { return true }
        do {
            try validateCorrectionSyncPath(url)
        } catch {
            handleCorrectionSyncRejectedPath(error, presentErrors: presentErrors)
            return false
        }
        do {
            var correctionsToWrite = normalizedTranscriptCorrections(settings.transcriptCorrections)
            if let knownFingerprint = correctionSyncFileFingerprint,
               let currentFingerprint = correctionSyncFingerprint(for: url),
               currentFingerprint != knownFingerprint {
                let remoteCorrections = try TranscriptCorrectionsTransfer.read(from: url)
                let merge = mergedTranscriptCorrectionsForSync(
                    base: correctionSyncBaselineCorrections,
                    local: correctionsToWrite,
                    remote: remoteCorrections
                )
                if !merge.conflictingSources.isEmpty {
                    stopCorrectionSyncAfterConflict(conflictingSources: merge.conflictingSources)
                    log("correction sync stopped after \(merge.conflictingSources.count) conflicting corrections")
                    return false
                }
                // Normalize (cap) the merge result BEFORE it fans out:
                // file, settings, and baseline must all hold the same
                // list. A raw over-cap merge result stored as baseline
                // made capped-out entries look like local deletions on
                // the next merge, silently removing them from the file.
                correctionsToWrite = normalizedTranscriptCorrections(merge.corrections)
                if let storeError = settings.storeTranscriptCorrections(correctionsToWrite) {
                    throw storeError
                }
            }

            let writtenData = try TranscriptCorrectionsTransfer.write(correctionsToWrite, to: url)
            // Fingerprint the exact bytes written, not a re-read of the
            // file: a sync provider replacing the file in the re-read
            // window would have its change fingerprinted as ours and
            // swallowed until the next local edit.
            correctionSyncFileFingerprint = correctionSyncFingerprint(forWrittenData: writtenData, at: url)
            correctionSyncBaselineCorrections = correctionsToWrite
            log("correction sync wrote \(correctionsToWrite.count) corrections")
            return true
        } catch {
            log("correction sync write failed: \(error)")
            if presentErrors {
                showCorrectionTransferError(title: "Sync Failed", error: error)
            }
            return false
        }
    }

    private func handleCorrectionSyncRejectedPath(_ error: Error, presentErrors: Bool) {
        log("correction sync rejected path: \(error)")
        guard shouldStopCorrectionSync(afterPathValidationError: error) else {
            if presentErrors {
                showCorrectionTransferError(title: "Sync Failed", error: error)
            }
            return
        }

        stopCorrectionSyncAfterRejectedPath(error: error, presentErrors: presentErrors)
    }

    private func stopCorrectionSyncAfterConflict(conflictingSources: [String]) {
        settings.transcriptCorrectionsSyncFile = ""
        correctionSyncTimer?.invalidate()
        correctionSyncTimer = nil
        correctionSyncFileFingerprint = nil
        correctionSyncBaselineCorrections = []
        rebuildMenu()

        let exampleCount = min(conflictingSources.count, 3)
        let examples = conflictingSources.prefix(exampleCount).joined(separator: "\n")
        let remaining = conflictingSources.count - exampleCount
        let remainingText = remaining > 0 ? "\n…and \(remaining) more." : ""
        showAppForModal()
        showCorrectionTransferError(
            title: "Text Correction Sync Conflict",
            message: """
            The sync file changed before this Mac wrote its latest text correction edits. Shepot kept the corrections on this Mac and stopped syncing so it would not overwrite the file.

            Reconnect the sync file after importing or resolving the conflicting correction\(conflictingSources.count == 1 ? "" : "s"):
            \(examples)\(remainingText)
            """
        )
    }

    private func stopCorrectionSyncAfterRejectedPath(error: Error, presentErrors: Bool) {
        settings.transcriptCorrectionsSyncFile = ""
        correctionSyncTimer?.invalidate()
        correctionSyncTimer = nil
        correctionSyncFileFingerprint = nil
        correctionSyncBaselineCorrections = []
        log("correction sync stopped after rejected path")
        rebuildMenu()

        if presentErrors {
            showCorrectionTransferError(
                title: "Text Correction Sync Stopped",
                message: """
                Shepot stopped syncing because the selected corrections file is no longer safe to use.

                \(error.localizedDescription)
                """
            )
        }
    }

    private func showCorrectionTransferError(title: String, error: Error) {
        showCorrectionTransferError(title: title, message: error.localizedDescription)
    }

    private func showCorrectionTransferError(title: String, message: String) {
        showAppForModal()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - Updates (Sparkle)

    @objc private func checkForUpdatesClicked(_ sender: Any?) {
        guard !isTerminating else { return }
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(sender)
    }

    @objc private func externalCheckForUpdatesRequested(_ notification: Notification) {
        log("update check requested by the control panel")
        checkForUpdatesClicked(nil)
    }

    /// Setting the property (not just the default) makes Sparkle reschedule.
    @objc private func externalAutomaticUpdateChecksChanged(_ notification: Notification) {
        guard let enabled = notification.userInfo?["enabled"] as? Bool else { return }
        updaterController.updater.automaticallyChecksForUpdates = enabled
        log("automatic update checks \(enabled ? "enabled" : "disabled") from the control panel")
    }

    // MARK: - About dialog

}

// MARK: - Status menu
//
// The menu bar item's menu: what the service is doing, the two everyday
// actions, settings, updates and quitting. Everything else lives in the
// settings window.

extension ShepotApp: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let t = { (russian: String, english: String) in
            localizedText(russian, english, language: self.settings.interfaceLanguage)
        }

        let state = agentStateStatusDetail().status
        let title: String
        let detail: String?
        switch state {
        case "recording":
            title = t("Идёт запись…", "Recording…")
            detail = nil
        case "transcribing":
            title = t("Распознаю…", "Transcribing…")
            detail = nil
        case "ready":
            title = t("Shepot работает", "Shepot is running")
            let shortcut = localizedHotkeyName(hotkey.hotkey, language: settings.interfaceLanguage)
            detail = settings.triggerMode == .hold
                ? t("Удерживайте \(shortcut), чтобы диктовать", "Hold \(shortcut) to dictate")
                : t("Нажмите \(shortcut), чтобы диктовать", "Press \(shortcut) to dictate")
        case "needs_permissions":
            title = t("Нужны разрешения macOS", "macOS permissions needed")
            detail = nil
        case "error":
            title = t("Служба не запустилась", "The service did not start")
            detail = nil
        default:
            title = t("Запускается…", "Starting…")
            detail = nil
        }
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        if let detail {
            menu.addItem(withTitle: detail, action: nil, keyEquivalent: "").isEnabled = false
        }
        if state == "needs_permissions" || state == "error" {
            let fix = menu.addItem(withTitle: t("Открыть Shepot…", "Open Shepot…"),
                                   action: #selector(openSettingsFromStatusMenu(_:)), keyEquivalent: "")
            fix.target = self
        }

        menu.addItem(.separator())
        let historyItem = menu.addItem(withTitle: t("Показать историю", "Show History"),
                                       action: #selector(showHistoryFromStatusMenu(_:)), keyEquivalent: "")
        historyItem.target = self
        let copyLast = menu.addItem(withTitle: t("Скопировать последнюю транскрипцию", "Copy Last Transcription"),
                                    action: #selector(copyLastTranscriptFromStatusMenu(_:)), keyEquivalent: "")
        copyLast.target = self
        copyLast.isEnabled = !history.isEmpty

        menu.addItem(.separator())
        let settingsItem = menu.addItem(withTitle: t("Настройки…", "Settings…"),
                                        action: #selector(openSettingsFromStatusMenu(_:)), keyEquivalent: ",")
        settingsItem.target = self
        let updates = menu.addItem(withTitle: t("Проверить обновления…", "Check for Updates…"),
                                   action: #selector(checkForUpdatesClicked(_:)), keyEquivalent: "")
        updates.target = self
        updates.isEnabled = updaterController.updater.canCheckForUpdates

        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: t("Выйти из Shepot", "Quit Shepot"),
                                action: #selector(quitFromStatusMenu(_:)), keyEquivalent: "q")
        quit.target = self
    }

    @objc private func openSettingsFromStatusMenu(_ sender: NSMenuItem) {
        openControlPanelFromAgent()
    }

    @objc private func showHistoryFromStatusMenu(_ sender: NSMenuItem) {
        showHistoryOverlay()
    }

    @objc private func copyLastTranscriptFromStatusMenu(_ sender: NSMenuItem) {
        guard let last = history.first else { return }
        copyHistoryText(last.text)
    }

    /// A plain exit would be relaunched by launchd (KeepAlive), so quitting
    /// turns the service off until the user opens Shepot again.
    @objc private func quitFromStatusMenu(_ sender: NSMenuItem) {
        guard confirmStopDictation() else { return }
        settings.agentEnabled = false
        _ = settings.refreshFromDisk()
        log("service stopped from the menu bar")
        ShepotAgentService.unloadFromAgent()
        NSApp.terminate(nil)
    }
}

#if DEBUG
extension ShepotApp {
    static func testStatusMenu() throws {
        _ = NSApplication.shared
        let app = ShepotApp()
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        let actions = menu.items.compactMap(\.action)
        let required: [Selector] = [#selector(showHistoryFromStatusMenu(_:)),
                                    #selector(copyLastTranscriptFromStatusMenu(_:)),
                                    #selector(openSettingsFromStatusMenu(_:)),
                                    #selector(checkForUpdatesClicked(_:)),
                                    #selector(quitFromStatusMenu(_:))]
        guard required.allSatisfy(actions.contains),
              menu.items.filter({ $0.action != nil }).allSatisfy({ $0.target === app }),
              menu.items.first?.isEnabled == false,
              menu.items.last?.action == #selector(quitFromStatusMenu(_:)) else {
            throw localSpeechError("Status menu must show the state and reach every action")
        }
        app.menuNeedsUpdate(menu)
        guard menu.items.count == actions.count + menu.items.filter({ $0.action == nil }).count,
              menu.items.compactMap(\.action).count == actions.count else {
            throw localSpeechError("Reopening the status menu must not duplicate items")
        }
    }
}
#endif

extension ShepotApp: SPUStandardUserDriverDelegate {
    /// The agent has no Dock icon, so scheduled update alerts are shown
    /// without stealing focus from whatever the user is typing into.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
}
