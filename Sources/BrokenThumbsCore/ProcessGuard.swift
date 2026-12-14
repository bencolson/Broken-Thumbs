import AppKit
import Foundation

public struct ProcessGuard: Sendable {
    public init() {}

    public static let syncKeywords: [(token: String, label: String)] = [
        ("_SYNC", "Sync folder"),
        ("Dropbox", "Dropbox"),
        ("OneDrive", "OneDrive"),
        ("Google Drive", "Google Drive"),
        ("Mobile Documents", "iCloud Drive"),
        ("Resilio", "Resilio Sync"),
    ]

    public static func detectSyncFolderHint(for url: URL) -> String? {
        let components = url.pathComponents
        for (token, label) in syncKeywords {
            if components.contains(where: { $0.localizedCaseInsensitiveContains(token) }) {
                return label
            }
        }
        return nil
    }

    public static func activeSidecarFiles(for databaseURL: URL) -> [String] {
        let fm = FileManager.default
        let base = databaseURL.path
        let suffixes = ["-wal", "-shm", "-journal"]
        var found: [String] = []
        for suffix in suffixes {
            if fm.fileExists(atPath: base + suffix) {
                found.append(databaseURL.lastPathComponent + suffix)
            }
        }
        return found
    }

    public static func openFileProcesses(for databaseURL: URL) -> [String] {
        let lsofPath = "/usr/sbin/lsof"
        guard FileManager.default.isExecutableFile(atPath: lsofPath) else {
            return []
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: lsofPath)
        process.arguments = ["-F", "pc", "--", databaseURL.path]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return []
        }

        // lsof returns 1 when no process has the file open
        guard process.terminationStatus == 0 else { return [] }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return [] }

        let myPID = String(ProcessInfo.processInfo.processIdentifier)
        var currentPID: String?
        var names: [String] = []
        var seen: Set<String> = []

        for line in output.split(whereSeparator: \.isNewline) {
            guard let first = line.first else { continue }
            let rest = String(line.dropFirst())
            if first == "p" {
                currentPID = rest
            } else if first == "c", currentPID != myPID {
                let decoded = rest.replacingOccurrences(of: "\\x20", with: " ")
                if seen.insert(decoded).inserted {
                    names.append(decoded)
                }
            }
        }
        return names
    }

    public static func runningCaptureOneApplications() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { app in
            if let bid = app.bundleIdentifier?.lowercased(), bid.hasPrefix("com.captureone.") {
                return true
            }
            if let name = app.localizedName?.lowercased(), name.contains("capture one") {
                return true
            }
            return false
        }
    }

    public static func checkLockStatus(for databaseURL: URL) -> LockStatus {
        let sidecars = activeSidecarFiles(for: databaseURL)
        let processes = openFileProcesses(for: databaseURL)
        let c1Running = !runningCaptureOneApplications().isEmpty
        return LockStatus(
            isDatabaseOpen: !processes.isEmpty,
            openProcesses: processes,
            isCaptureOneRunning: c1Running,
            sidecarFiles: sidecars
        )
    }

    @discardableResult
    public static func quitCaptureOne() -> Bool {
        let apps = runningCaptureOneApplications()
        guard !apps.isEmpty else { return true }
        var allSent = true
        for app in apps {
            if !app.terminate() {
                allSent = false
            }
        }
        return allSent
    }

    public static func openInCaptureOne(databaseURL: URL) {
        NSWorkspace.shared.open(databaseURL)
    }

    public static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
