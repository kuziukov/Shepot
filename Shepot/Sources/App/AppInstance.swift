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

final class AgentInstanceLock {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    static func acquire(at url: URL) throws -> AgentInstanceLock? {
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posixError(errno) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            if code == EWOULDBLOCK { return nil }
            throw posixError(code)
        }
        return AgentInstanceLock(descriptor: fd)
    }

    private static func posixError(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    deinit {
        // Never unlink the file: another process may already be waiting on its inode.
        // Closing (or process death) releases the lock; exec children cannot inherit it.
        close(descriptor)
    }
}

/// What the dictation service reports to the settings window in the same process.
struct AgentRuntimeState: Equatable {
    var status: String
    var detail: String
    var isReady: Bool
    var isRecording: Bool
    var isTranscribing: Bool
    var speechModelReady: Bool
    var missingPermissions: [String]
    var hotkeyName: String
    var triggerMode: String
    var downloadProgressFraction: Double?
    var modelDownloadPhase: String?
    var modelDownloadedBytes: Int64?
    var modelDownloadTotalBytes: Int64?
    var modelDownloadBytesPerSecond: Double?
    var modelDownloadEstimatedSecondsRemaining: Double?
    var modelDownloadProgressUpdatedAt: TimeInterval?
}

// MARK: - Launch at login

/// Shepot starts at login as a login item (System Settings → General →
/// Login Items). Only Release builds register: a debug build would put its
/// DerivedData copy there.
enum LoginItem {
    static var status: SMAppService.Status { SMAppService.mainApp.status }

    static var canChange: Bool {
        #if DEBUG
        false
        #else
        true
        #endif
    }

    static func setEnabled(_ enabled: Bool) throws {
        guard canChange else { return }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
        log("launch at login \(enabled ? "enabled" : "disabled"): status=\(status.rawValue)")
    }

    /// Run from a mounted DMG or a translocated copy, registering would put a
    /// temporary path in Login Items.
    static var bundleIsInstalled: Bool {
        let path = Bundle.main.bundlePath
        return !path.hasPrefix("/Volumes/") && !path.contains("/AppTranslocation/")
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Versions before the login item started Shepot from a hand-written
/// LaunchAgent with KeepAlive.
enum LegacyLaunchAgent {
    private static let label = "com.kuziukov.shepot.agent"

    static var launchedThisProcess: Bool {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label
    }

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// Deletes the plist so it never loads again. An old agent from another
    /// process is stopped; a job that launched this process keeps it alive
    /// until it quits (see `stopKeepAlive`).
    static func remove() {
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return }
        try? FileManager.default.removeItem(at: plistURL)
        log("removed the legacy LaunchAgent")
        if !launchedThisProcess { bootout() }
    }

    /// Without this, KeepAlive would relaunch a process that launchd started.
    static func stopKeepAlive() {
        guard launchedThisProcess else { return }
        bootout()
    }

    private static func bootout() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["bootout", "gui/\(getuid())/\(label)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
}

// MARK: - One running instance

/// Every launch (login, Finder, Sparkle's relaunch, Xcode) converges on one
/// process that holds the instance lock.
enum ShepotInstance {
    /// Called when another instance holds the lock. A debug build takes
    /// over; any other launch shows the running instance and exits.
    @MainActor
    static func handOffToRunningInstance(lockURL: URL) -> AgentInstanceLock? {
        #if DEBUG
        for other in otherInstances() { other.terminate() }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let lock = try? AgentInstanceLock.acquire(at: lockURL) {
                log("debug build replaced a running instance")
                return lock
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
        #else
        reopenRunningInstance()
        return nil
        #endif
    }

    private static func otherInstances() -> [NSRunningApplication] {
        guard let identifier = Bundle.main.bundleIdentifier else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { $0.processIdentifier != getpid() }
    }

    /// Opening the bundle of a running instance makes macOS send it a reopen
    /// event, which shows its settings window.
    @MainActor
    private static func reopenRunningInstance() {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let url = otherInstances().first?.bundleURL {
                let done = DispatchSemaphore(value: 0)
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                    if let error { log("reopening the running instance failed: \(error.localizedDescription)") }
                    done.signal()
                }
                _ = done.wait(timeout: .now() + 3)
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        log("no running instance appeared to reopen")
    }
}
