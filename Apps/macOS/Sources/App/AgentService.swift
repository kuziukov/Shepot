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

struct AgentRuntimeState: Codable, Equatable {
    var status: String
    var detail: String
    var updatedAt: TimeInterval
    var pid: Int32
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
    /// "version (build)" of the running agent; lets a freshly updated
    /// control panel notice an agent still running the previous build.
    var bundleVersion: String? = nil
    /// false for an agent started by Xcode or by hand; the panel stops it
    /// by pid, and a restart replaces it with the installed launchd agent.
    var managedByLaunchd: Bool? = nil
}

enum AgentRuntimeStateStore {
    static var url: URL {
        (try? shepotApplicationSupportDirectory()
            .appendingPathComponent(AGENT_STATUS_FILE_NAME)) ??
        FileManager.default.temporaryDirectory.appendingPathComponent(AGENT_STATUS_FILE_NAME)
    }

    static func write(_ state: AgentRuntimeState) {
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: [.atomic])
        } catch {
            log("agent state write failed: \(error.localizedDescription)")
        }
    }

    static func read() -> AgentRuntimeState? {
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(AgentRuntimeState.self, from: data)
        } catch {
            return nil
        }
    }
}

enum ShepotControlPanelRegistry {
    static var url: URL {
        (try? shepotApplicationSupportDirectory()
            .appendingPathComponent(CONTROL_PANEL_PID_FILE_NAME)) ??
        FileManager.default.temporaryDirectory.appendingPathComponent(CONTROL_PANEL_PID_FILE_NAME)
    }

    @MainActor
    static func activateExistingPanelIfPresent() -> Bool {
        guard let pid = currentPanelPID() else {
            return false
        }
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateAllWindows])
            return true
        }
        return false
    }

    static func terminateExistingPanelIfPresent() -> Bool {
        guard let pid = currentPanelPID() else { return false }
        if let app = NSRunningApplication(processIdentifier: pid),
           app.terminate() {
            return true
        }
        kill(pid, SIGTERM)
        return true
    }

    static func claimCurrentPanel() -> Bool {
        for _ in 0..<2 {
            let fd = Darwin.open(
                url.path,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                mode_t(S_IRUSR | S_IWUSR)
            )
            if fd >= 0 {
                do {
                    try writeAllData(Data("\(getpid())\n".utf8), to: fd)
                    guard Darwin.close(fd) == 0 else {
                        _ = Darwin.unlink(url.path)
                        log("control panel pid close failed")
                        return false
                    }
                    return true
                } catch {
                    _ = Darwin.close(fd)
                    _ = Darwin.unlink(url.path)
                    log("control panel pid write failed: \(error.localizedDescription)")
                    return false
                }
            }

            guard errno == EEXIST else {
                log("control panel pid claim failed: \(currentPOSIXError().localizedDescription)")
                return false
            }
            if currentPanelPID() != nil {
                return false
            }
            _ = Darwin.unlink(url.path)
        }
        return false
    }

    static func clearCurrentPanel() {
        guard let raw = try? String(contentsOf: url, encoding: .utf8),
              let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid == getpid() else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func currentPanelPID() -> Int32? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8),
              let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0,
              pid != getpid(),
              processIsAlive(pid: pid) else {
            return nil
        }
        return pid
    }

    private static func processIsAlive(pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

struct ProcessRunResult {
    let status: Int32
    let output: String
}

enum ShepotAgentService {
    static var launchAgentURL: URL {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return directory.appendingPathComponent("\(AGENT_LABEL).plist")
    }

    static var launchDomain: String { "gui/\(getuid())" }
    static var launchService: String { "\(launchDomain)/\(AGENT_LABEL)" }

    /// Always the installed bundle, never `Bundle.main`: a control panel
    /// started from Xcode's DerivedData must not repoint the LaunchAgent
    /// at a debug build.
    static func agentExecutablePath() -> String {
        "\(INSTALLED_APP_BUNDLE_PATH)/Contents/MacOS/Shepot"
    }

    static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: agentExecutablePath())
    }

    static func installAndStart() throws {
        guard isInstalled else {
            throw NSError(domain: "ShepotAgentService",
                          code: Int(ENOENT),
                          userInfo: [NSLocalizedDescriptionKey:
                            "\(INSTALLED_APP_BUNDLE_PATH) is not installed. Run scripts/install-local.sh."])
        }
        try writeLaunchAgentPlist()
        _ = runLaunchctl(["bootstrap", launchDomain, launchAgentURL.path])
        _ = runLaunchctl(["enable", launchService])
        if isAgentRunning() {
            return
        }
        // Never use `kickstart -k` here: opening the control panel while
        // CoreML is still loading must not kill the healthy agent and make
        // Neural Engine preparation start over.
        let kick = runLaunchctl(["kickstart", launchService])
        if kick.status != 0 && !isAgentRunning() {
            throw NSError(domain: "ShepotAgentService",
                          code: Int(kick.status),
                          userInfo: [NSLocalizedDescriptionKey: kick.output])
        }
    }

    static func restart() throws {
        stop()
        Thread.sleep(forTimeInterval: 0.35)
        try installAndStart()
    }

    static func stop() {
        _ = runLaunchctl(["bootout", launchDomain, launchAgentURL.path])
        terminateAgentProcesses()
        try? FileManager.default.removeItem(at: launchAgentURL)
        writeStoppedState()
    }

    /// Called by the agent itself. `bootout` signals this very process, so the
    /// stopped state and plist removal happen first; without the unload,
    /// KeepAlive would relaunch the agent right after it exits.
    static func unloadFromAgent() {
        try? FileManager.default.removeItem(at: launchAgentURL)
        writeStoppedState()
        _ = runLaunchctl(["bootout", launchService])
    }

    static func isAgentRunning() -> Bool {
        if let state = AgentRuntimeStateStore.read(),
           state.pid > 0,
           state.pid != getpid(),
           processIsAlive(pid: state.pid) {
            return true
        }
        return !agentProcessIDs().isEmpty
    }

    static func isAgentLoadedOrRunning() -> Bool {
        isAgentRunning() || runLaunchctl(["print", launchService]).status == 0
    }

    static func agentProcessIDs() -> [Int32] {
        let result = run("/usr/bin/pgrep",
                         ["-f", "\(agentExecutablePath()) \(AGENT_ARGUMENT)"])
        guard result.status == 0 else { return [] }
        return result.output
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0 != getpid() }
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

    private static func terminateAgentProcesses() {
        var pids = Set(agentProcessIDs())
        // An agent run from Xcode lives outside /Applications, so pgrep misses
        // it; its pid is only in the state file.
        if let pid = AgentRuntimeStateStore.read()?.pid, pid > 0, pid != getpid(),
           processIsShepotAgent(pid: pid) {
            pids.insert(pid)
        }
        for pid in pids {
            kill(pid, SIGTERM)
        }
    }

    /// Guards against a stale state file whose pid now belongs to another process.
    private static func processIsShepotAgent(pid: Int32) -> Bool {
        let result = run("/bin/ps", ["-o", "command=", "-p", "\(pid)"])
        let command = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.status == 0
            && command.hasSuffix("/Contents/MacOS/Shepot \(AGENT_ARGUMENT)")
    }

    private static func processIsAlive(pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    private static func writeStoppedState() {
        AgentRuntimeStateStore.write(
            AgentRuntimeState(status: "stopped",
                              detail: "Dictation service is stopped.",
                              updatedAt: Date().timeIntervalSince1970,
                              pid: 0,
                              isReady: false,
                              isRecording: false,
                              isTranscribing: false,
                              speechModelReady: false,
                              missingPermissions: [],
                              hotkeyName: Settings.shared.configuredHotkey.name,
                              triggerMode: Settings.shared.triggerMode.rawValue)
        )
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
