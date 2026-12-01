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

// MARK: - Recording lifecycle decisions

enum RecordingReleaseAction: Equatable {
    case discardTooShort(duration: Double)
    case transcribe(duration: Double)
}

func recordingReleaseAction(capturedSampleCount: Int,
                                    sampleRate: Double = SAMPLE_RATE,
                                    minimumClipSeconds: Double = MIN_CLIP_SECONDS) -> RecordingReleaseAction {
    let duration = sampleRate > 0 ? Double(max(0, capturedSampleCount)) / sampleRate : 0
    return duration < minimumClipSeconds
        ? .discardTooShort(duration: duration)
        : .transcribe(duration: duration)
}

struct DictationTextProcessingResult: Equatable {
    let text: String
    let appliedCorrectionCount: Int
    let removedFillerWordCount: Int
}

func removingFinalPeriod(from text: String) -> String {
    guard text.last == "." else { return text }
    let textWithoutFinalPeriod = text.dropLast()
    guard textWithoutFinalPeriod.last != "." else { return text }
    return String(textWithoutFinalPeriod)
}

func finalizedDictationText(_ text: String,
                                    removeFinalPeriod: Bool) -> String {
    removeFinalPeriod ? removingFinalPeriod(from: text) : text
}

func processedDictationText(rawTranscript: String,
                                    corrections: [TranscriptCorrection],
                                    removeFillerWords: Bool,
                                    removeFinalPeriod: Bool = false,
                                    language: DictationLanguage = .auto,
                                    modelProfile: SpeechModelProfile = .productionDefault) -> DictationTextProcessingResult {
    let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    let repaired = SpeechModelTextRepair.apply(to: trimmed, language: modelProfile.isExperimental ? .english : language)
    let corrected = TranscriptCorrector.apply(to: repaired, corrections: corrections)

    let textAfterFillers: String
    let removedFillerWordCount: Int
    if removeFillerWords {
        let stripped = FillerWordRemover.apply(to: corrected.text)
        textAfterFillers = stripped.text
        removedFillerWordCount = stripped.removedCount
    } else {
        textAfterFillers = corrected.text
        removedFillerWordCount = 0
    }

    let finalText = finalizedDictationText(textAfterFillers,
                                           removeFinalPeriod: removeFinalPeriod)
    return DictationTextProcessingResult(text: finalText,
                                         appliedCorrectionCount: corrected.appliedCount,
                                         removedFillerWordCount: removedFillerWordCount)
}
