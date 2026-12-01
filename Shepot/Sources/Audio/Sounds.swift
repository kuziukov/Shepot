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

// MARK: - Sounds
//
// Short system sounds: Tink on recording start, Pop after a
// successful paste, Basso when a dictation is dropped. Loaded from
// /System/Library/Sounds so we don't have to bundle audio resources.

enum RecordingGraphCueResult: Sendable {
    case played
    case unavailable
    case cancelled
}

final class RecordingCueAudio: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var duration: TimeInterval { Double(buffer.frameLength) / buffer.format.sampleRate }

    init?(url: URL) {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false),
              file.processingFormat.sampleRate == 48000, file.processingFormat.channelCount == 2,
              file.length > 0, file.length <= Int64(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            return nil
        }
        do { try file.read(into: buffer) } catch { return nil }
        self.buffer = buffer
    }
}

final class RecordingStartCueRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

final class RecordingStartCuePlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Shepot.StartCue", qos: .userInitiated)
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var player: AVAudioPlayer?
    private var cueAudio: RecordingCueAudio?
    private weak var graphCapture: AudioCapture?
    private var graphCueID: UUID?
    private var isTonalSiriCue = false
    private weak var meteredCapture: AudioCapture?
    private var meterSuppressionID: UUID?

    func prepare() {
        queue.async { [self] in prepareOnQueue() }
    }

    private func prepareOnQueue() {
        guard player == nil else { return }
        for path in [
            "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/siri/jbl_begin_short.caf",
            "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/siri/jbl_begin.caf",
            "/System/Library/Sounds/Tink.aiff"
        ] {
            if let sound = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path)) {
                sound.volume = 0.55
                if sound.prepareToPlay() {
                    player = sound
                    cueAudio = RecordingCueAudio(url: URL(fileURLWithPath: path))
                    isTonalSiriCue = path.hasSuffix("/jbl_begin_short.caf")
                    return
                }
            }
        }
    }

    func play(metering capture: AudioCapture? = nil,
              completion: @escaping @MainActor @Sendable (TimeInterval) -> Void) {
        makePlayback(metering: capture, completion: completion)(nil)
    }

    func makePlayback(metering capture: AudioCapture? = nil,
                      completion: @escaping @MainActor @Sendable (TimeInterval) -> Void) -> @Sendable (TimeInterval?) -> Void {
        let captureGeneration = capture?.meterRecordingGeneration
        lock.lock()
        generation &+= 1
        let token = generation
        lock.unlock()
        let request = RecordingStartCueRequest()
        return { [self] presentedAt in
            guard request.claim(), isCurrent(token) else { return }
            queue.async { [self] in
                guard isCurrent(token) else { return }
                clearMeterSuppression()
                prepareOnQueue()
                guard let player else {
                    deliver(0, token: token, completion: completion)
                    return
                }
                guard isCurrent(token) else { return }
                if let cueAudio, let capture, let captureGeneration {
                    let id = UUID()
                    graphCapture = capture
                    graphCueID = id
                    capture.playRecordingCue(cueAudio, id: id, recording: captureGeneration,
                                              presentedAt: presentedAt, isCurrent: { [self] in isCurrent(token) }) { [self] result in
                        queue.async { [self] in
                            guard isCurrent(token) else {
                                capture.cancelRecordingCue(id)
                                return
                            }
                            switch result {
                            case .played:
                                if isTonalSiriCue {
                                    meterSuppressionID = capture.beginStartCueMeterSuppression(duration: cueAudio.duration,
                                                                                               generation: captureGeneration)
                                    meteredCapture = capture
                                }
                                deliver(cueAudio.duration, token: token, completion: completion)
                            case .unavailable:
                                graphCapture = nil
                                graphCueID = nil
                                if let player = self.player {
                                    playFallbackOnQueue(player, capture: capture, captureGeneration: captureGeneration,
                                                        presentedAt: presentedAt, token: token, completion: completion)
                                } else {
                                    deliver(0, token: token, completion: completion)
                                }
                            case .cancelled:
                                break
                            }
                        }
                    }
                    return
                }
                playFallbackOnQueue(player, capture: capture, captureGeneration: captureGeneration,
                                    presentedAt: presentedAt, token: token, completion: completion)
            }
        }
    }

    private func playFallbackOnQueue(_ player: AVAudioPlayer, capture: AudioCapture?, captureGeneration: UInt64?,
                                      presentedAt: TimeInterval?, token: UInt64,
                                      completion: @escaping @MainActor @Sendable (TimeInterval) -> Void) {
        guard isCurrent(token) else { return }
        player.pause()
        player.currentTime = 0
        if isTonalSiriCue, let capture, let captureGeneration {
            meterSuppressionID = capture.beginStartCueMeterSuppression(duration: player.duration,
                                                                       generation: captureGeneration)
            meteredCapture = capture
        }
        let startedAt = ProcessInfo.processInfo.systemUptime
        let played = player.play()
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        if !played { clearMeterSuppression() }
        guard isCurrent(token) else {
            player.pause()
            clearMeterSuppression()
            return
        }
        log(String(format: "recording cue: played=%@ duration=%.1f ms play_call=%.1f ms thread=cue_queue",
                   played ? "true" : "false", player.duration * 1000, elapsed * 1000))
        if let presentedAt {
            log(String(format: "recording cue sync: presented_to_play=%.2f ms",
                       (startedAt - presentedAt) * 1000))
        }
        deliver(played ? player.duration : 0, token: token, completion: completion)
    }

    private func deliver(_ duration: TimeInterval, token: UInt64,
                         completion: @escaping @MainActor @Sendable (TimeInterval) -> Void) {
        DispatchQueue.main.async { [self] in
            guard isCurrent(token) else { return }
            completion(duration)
        }
    }

    func cancel() {
        lock.lock()
        generation &+= 1
        lock.unlock()
        queue.async { [self] in
            player?.pause()
            clearMeterSuppression()
        }
    }

    private func clearMeterSuppression() {
        if let graphCueID { graphCapture?.cancelRecordingCue(graphCueID) }
        graphCapture = nil
        graphCueID = nil
        if let meterSuppressionID { meteredCapture?.cancelStartCueMeterSuppression(meterSuppressionID) }
        meterSuppressionID = nil
        meteredCapture = nil
    }

    private func isCurrent(_ token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == token
    }
}

@MainActor
enum Sounds {
    private static let start = RecordingStartCuePlayer()
    private static let done: AVAudioPlayer? = {
        let resource = Bundle.main.url(forResource: "recording-done", withExtension: "wav")
        let url = resource ?? URL(fileURLWithPath: "/System/Library/Sounds/Pop.aiff")
        guard let sound = try? AVAudioPlayer(contentsOf: url) else { return nil }
        sound.volume = resource == nil ? 0.45 : 1
        guard sound.prepareToPlay() else { return nil }
        return sound
    }()
    private static let error = systemSound("Basso", volume: 0.30)

    private static func systemSound(_ name: String, volume: Float) -> NSSound? {
        let path = "/System/Library/Sounds/\(name).aiff"
        guard let sound = NSSound(contentsOfFile: path, byReference: true) else { return nil }
        sound.volume = volume
        return sound
    }

    static func prepareStart() { start.prepare(); _ = done }
    static func cancelStart() { start.cancel() }
    static func playStart(metering capture: AudioCapture? = nil,
                          completion: @escaping @MainActor @Sendable (TimeInterval) -> Void) {
        start.play(metering: capture, completion: completion)
    }
    static func makeStartPlayback(metering capture: AudioCapture? = nil,
                                  completion: @escaping @MainActor @Sendable (TimeInterval) -> Void) -> @Sendable (TimeInterval?) -> Void {
        start.makePlayback(metering: capture, completion: completion)
    }
    static func cancelDone() { done?.pause() }
    static func playDone() { done?.pause(); done?.currentTime = 0; done?.play() }
    @MainActor
    static func playDone(alongside animation: @escaping @MainActor @Sendable () -> Void) {
        guard let done else { animation(); return }
        done.pause()
        done.currentTime = 0
        let requestedAt = ProcessInfo.processInfo.systemUptime
        let lead: TimeInterval = 0.12
        let scheduledAt = requestedAt + lead
        guard done.play(atTime: done.deviceCurrentTime + lead) else { animation(); return }
        let remaining = max(0, scheduledAt - ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: animation)
    }
    static func playError() { error?.stop(); error?.play() }

    @MainActor
    static func diagnoseCompletionSound() throws {
        guard let url = Bundle.main.url(forResource: "recording-done", withExtension: "wav"),
              let done else {
            throw localSpeechError("Bundled completion cue is missing")
        }
        let duration = done.duration
        guard duration > 0.57, duration < 0.59 else {
            throw localSpeechError("Unexpected completion cue duration: \(duration)")
        }
        let requestedAt = ProcessInfo.processInfo.systemUptime
        var animationStartedAt: TimeInterval?
        var audioPositionAtAnimation: TimeInterval?
        playDone(alongside: {
            animationStartedAt = ProcessInfo.processInfo.systemUptime
            audioPositionAtAnimation = done.currentTime
        })
        let returnedAt = ProcessInfo.processInfo.systemUptime
        guard done.isPlaying else { throw localSpeechError("Completion cue never entered playback") }
        let deadline = Date(timeIntervalSinceNow: 2)
        while done.isPlaying, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        guard !done.isPlaying else {
            done.stop()
            throw localSpeechError("Completion cue did not finish")
        }
        guard let animationStartedAt, let audioPositionAtAnimation,
              animationStartedAt >= requestedAt + 0.10,
              abs(audioPositionAtAnimation) < 0.08 else {
            throw localSpeechError("Completion animation missed the scheduled audio onset")
        }
        print(String(format: "COMPLETION_SYNC animation_start=%.1fms audio_position=%.1fms",
                     (animationStartedAt-requestedAt)*1000, audioPositionAtAnimation*1000))
        let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        print(String(format: "COMPLETION_CUE variant=1 duration=%.3fms play_call=%.1fms playback=%.1fms volume=%.2f sha256=%@",
                     duration * 1000, (returnedAt-requestedAt) * 1000, (ProcessInfo.processInfo.systemUptime-requestedAt) * 1000,
                     done.volume, digest))
    }
}
