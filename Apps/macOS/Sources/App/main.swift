// Shepot — push-to-talk dictation for macOS Apple Silicon.
//
// Entry point only. The executable runs the app — the dictation service
// (App/ShepotApp.swift) with its settings window (ControlPanel/) — or a
// command-line self-test (`--self-test`, Tests/) or diagnostic.
//
// Sources are grouped by area: App (lifecycle, agent service), Audio,
// Input (hotkeys, text insertion), Speech (models, transcription),
// Text (corrections, post-processing, AI cleanup), Core (settings,
// constants, history), UI (HUD, overlays) and ControlPanel. Code free of
// AppKit and launchd moves to the shared ShepotKit package over time.
//
// Architectural invariants the build relies on are documented in
// ../../../../AGENTS.md — read that before refactoring concurrency,
// resource loading, or codesigning. In particular:
//   - `AudioCapture` is *not* @MainActor (AVAudioEngine tap fires on
//     an audio thread; main-actor entry would SIGTRAP under Swift 6
//     strict concurrency).
//   - `AVAudioConverter` inputBlock must return .noDataNow, never
//     .endOfStream — the latter puts the converter in a terminal
//     state and every press after the first captures silence.
//   - Resources are loaded via `Bundle.main`, never `Bundle.module`
//     — SwiftPM's auto-generated resource bundle has no Info.plist
//     and breaks `codesign --deep`.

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

// MARK: - Entry point

#if DEBUG
if let status = ShepotSelfTest.run(arguments: Array(CommandLine.arguments.dropFirst())) {
    exit(status)
}
#endif

private func runAudioCaptureDiagnostic(arguments: [String]) -> Int32? {
    guard arguments.first == "--diagnose-audio-capture" else { return nil }
    guard arguments.count == 3,
          let duration = TimeInterval(arguments[2]),
          duration > 0,
          duration <= 15 else {
        fputs("usage: Shepot --diagnose-audio-capture <device-uid|default> <seconds>\n",
              stderr)
        return EXIT_FAILURE
    }

    let preference = arguments[1] == "default" ? "" : arguments[1]
    let capture = AudioCapture()
    do {
        try capture.startRecording(inputDevicePreference: preference)
        Thread.sleep(forTimeInterval: duration)
        let recording = capture.endRecording()
        capture.stopEngine()

        let capturedSeconds = Double(recording.samples.count) / SAMPLE_RATE
        let peak = recording.samples.reduce(Float(0)) { max($0, abs($1)) }
        print(
            String(
                format: "AUDIO CAPTURE: requested=%.2fs captured=%.3fs samples=%d peak=%.6f",
                duration,
                capturedSeconds,
                recording.samples.count,
                peak
            )
        )
        return capturedSeconds >= duration * 0.75 ? EXIT_SUCCESS : EXIT_FAILURE
    } catch {
        capture.stopEngine()
        fputs("AUDIO CAPTURE FAILED: \(error.localizedDescription)\n", stderr)
        return EXIT_FAILURE
    }
}

let app = NSApplication.shared
let launchArguments = Array(CommandLine.arguments.dropFirst())
if let diagnosticResult = runAudioCaptureDiagnostic(arguments: launchArguments) {
    exit(diagnosticResult)
} else if launchArguments.first == "--diagnose-notch-audio" {
    do {
        try ShepotApp.diagnoseNotchAudio(withCue: launchArguments.contains("--cue"),
                                         warmCapture: launchArguments.contains("--warm"))
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Notch microphone diagnostic failed: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
} else if launchArguments.first == "--diagnose-start-cue-meter" {
    do {
        try ShepotApp.diagnoseStartCueMeter()
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Start cue meter diagnostic failed: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
 } else if launchArguments.first == "--diagnose-unified-completion" {
    Task { @MainActor in
        do {
            try await ShepotApp.diagnoseUnifiedCompletion()
            exit(EXIT_SUCCESS)
        } catch {
            fputs("Unified completion diagnostic failed: \(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }
    NSApplication.shared.run()
} else if launchArguments.first == "--diagnose-completion-sound" {
    do {
        try Sounds.diagnoseCompletionSound()
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Completion cue diagnostic failed: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
} else if launchArguments.first == "--export-notch-preview" {
    guard launchArguments.count == 2 else { exit(EXIT_FAILURE) }
    do {
        try exportNotchGlowPreview(to: URL(fileURLWithPath: launchArguments[1], isDirectory: true))
        exit(EXIT_SUCCESS)
    } catch {
        fputs("Notch preview failed: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
} else if launchArguments.first == RECORDING_HUD_EXPORT_ARGUMENT {
    guard launchArguments.count == 2 else {
        fputs("usage: Shepot --export-hud-animation <frames-directory>\n", stderr)
        exit(EXIT_FAILURE)
    }
    do {
        try exportRecordingHUDAnimationFrames(to: URL(fileURLWithPath: launchArguments[1],
                                                       isDirectory: true))
        exit(EXIT_SUCCESS)
    } catch {
        fputs("HUD export failed: \(error.localizedDescription)\n", stderr)
        exit(EXIT_FAILURE)
    }
} else {
    // Login (launchd passes --agent), Finder, Sparkle's relaunch and Xcode all
    // run the same app: the dictation service with its settings window.
    let managedByLaunchd = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == AGENT_LABEL
    guard ShepotInstance.prepareLaunch(managedByLaunchd: managedByLaunchd) else {
        exit(EXIT_SUCCESS)
    }
    let instanceLock: AgentInstanceLock
    do {
        let url = try shepotApplicationSupportDirectory().appendingPathComponent("Agent.lock")
        if let acquired = try AgentInstanceLock.acquire(at: url) {
            instanceLock = acquired
        } else if !managedByLaunchd, let handedOver = ShepotInstance.handOffToRunningInstance(lockURL: url) {
            instanceLock = handedOver
        } else {
            log("startup skipped: another instance holds the instance lock")
            exit(EXIT_SUCCESS)
        }
    } catch {
        log("startup refused: cannot acquire instance lock: \(error.localizedDescription)")
        exit(EXIT_FAILURE)
    }
    app.setActivationPolicy(.accessory)
    let delegate = ShepotApp()
    app.delegate = delegate
    // Refuse to start under a tampered launch environment that would
    // redirect FluidAudio's model download to an attacker-controlled host.
    // Runs after NSApplication.shared is initialised so NSAlert.runModal
    // has its event loop.
    refuseHostileRegistryEnvironmentAndExit()
    withExtendedLifetime(instanceLock) {
        app.run()
    }
}
