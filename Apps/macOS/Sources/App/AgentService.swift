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

struct ProcessRunResult {
    let status: Int32
    let output: String
}

/// The LaunchAgent that starts Shepot at login. The app itself runs the
/// dictation service and the settings window; launchd only launches it.
enum ShepotAgentService {
    static var launchAgentURL: URL {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return directory.appendingPathComponent("\(AGENT_LABEL).plist")
    }

    static var launchDomain: String { "gui/\(getuid())" }
    static var launchService: String { "\(launchDomain)/\(AGENT_LABEL)" }

    /// Always the installed bundle, never `Bundle.main`: a build started
    /// from Xcode's DerivedData must not repoint the LaunchAgent at itself.
    static func agentExecutablePath() -> String {
        "\(INSTALLED_APP_BUNDLE_PATH)/Contents/MacOS/Shepot"
    }

    static var isJobLoaded: Bool {
        runLaunchctl(["print", launchService]).status == 0
    }

    /// Writes the plist without loading it, so launchd starts Shepot at the
    /// next login; loading it now would start a second instance.
    static func registerForLogin() {
        guard !FileManager.default.fileExists(atPath: launchAgentURL.path) else { return }
        do {
            try writeLaunchAgentPlist()
            log("login item registered for the next login")
        } catch {
            log("login item registration failed: \(error.localizedDescription)")
        }
    }

    /// Starts the loaded job if it is not running; never restarts a running one.
    static func startJob() {
        _ = runLaunchctl(["kickstart", launchService])
    }

    /// Stops the loaded job; it starts again at the next login.
    static func unloadJob() {
        _ = runLaunchctl(["bootout", launchService])
    }

    /// launchd kills this process and starts the job again.
    static func restartJobFromAgent() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["kickstart", "-k", launchService]
        try process.run()
    }

    /// Called by the agent itself. `bootout` signals this very process, so the
    /// plist removal happens first; without the unload, KeepAlive would
    /// relaunch the agent right after it exits.
    static func unloadFromAgent() {
        try? FileManager.default.removeItem(at: launchAgentURL)
        _ = runLaunchctl(["bootout", launchService])
    }

    private static func writeLaunchAgentPlist() throws {
        let directory = launchAgentURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])

        let logPath = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Shepot-agent.launchd.log").path
        let plist: [String: Any] = [
            "Label": AGENT_LABEL,
            "ProgramArguments": [agentExecutablePath(), AGENT_ARGUMENT],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Interactive",
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist,
                                                      format: .xml,
                                                      options: 0)
        try data.write(to: launchAgentURL, options: [.atomic])
    }

    private static func runLaunchctl(_ arguments: [String]) -> ProcessRunResult {
        run("/bin/launchctl", arguments)
    }

    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) -> ProcessRunResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return ProcessRunResult(status: process.terminationStatus,
                                    output: String(data: data, encoding: .utf8) ?? "")
        } catch {
            return ProcessRunResult(status: 127, output: error.localizedDescription)
        }
    }
}

// MARK: - One running instance

/// Every launch path (login, Finder, Sparkle's relaunch, Xcode) converges on
/// one process that holds the instance lock.
enum ShepotInstance {
    /// Hands the launch to an instance that should run instead of this one.
    /// Returns false when this process must exit.
    @MainActor
    static func prepareLaunch(managedByLaunchd: Bool) -> Bool {
        guard !managedByLaunchd, ShepotAgentService.isJobLoaded else { return true }
        #if DEBUG
        // A build run from Xcode replaces the login agent until the next
        // login or until /Applications/Shepot.app is opened again.
        log("debug build replacing the login agent")
        ShepotAgentService.unloadJob()
        return true
        #else
        // Opened from Finder or relaunched by Sparkle while launchd owns
        // Shepot: start the job if needed and show its window.
        ShepotAgentService.startJob()
        reopenRunningInstance()
        return false
        #endif
    }

    /// Called when another instance holds the lock.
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
