import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class BrokenThumbsViewModel {
    struct DiagnosticReport {
        let stage: String
        let message: String
        let sessionVersion: String?
        let timestamp: Date

        var formattedText: String {
            let bundle = Bundle.main
            let appVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
            let buildNumber = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
            let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
            #if arch(arm64)
            let arch = "arm64"
            #else
            let arch = "x86_64"
            #endif

            let sanitizedMessage = message.replacingOccurrences(of: NSHomeDirectory(), with: "~")
            let isoDate = ISO8601DateFormatter().string(from: timestamp)

            var lines = [
                "Broken Thumbs Diagnostic Report",
                "-------------------------------",
                "App Version: \(appVersion) (\(buildNumber))",
                "macOS: \(osVersion) (\(arch))",
                "Stage: \(stage)",
                "Timestamp: \(isoDate)",
            ]
            if let sessionVersion {
                lines.append("Capture One DB: \(sessionVersion)")
            }
            lines.append("")
            lines.append("Error:")
            lines.append(sanitizedMessage)
            return lines.joined(separator: "\n")
        }

        var githubIssueURL: URL? {
            var components = URLComponents(string: "https://github.com/bencolson/Broken-Thumbs/issues/new")
            let title = "Error during \(stage): \(message.prefix(72))"
            let body = """
            ### Error Log
            ```
            \(formattedText)
            ```

            ### Additional Context
            *(Optional: describe what happened or attach the `.cosessiondb` if you're comfortable sharing it.)*
            """
            components?.queryItems = [
                URLQueryItem(name: "title", value: title),
                URLQueryItem(name: "body", value: body),
            ]
            return components?.url
        }

        var mailtoURL: URL? {
            var components = URLComponents()
            components.scheme = "mailto"
            components.path = "ben@bencolson.com"
            components.queryItems = [
                URLQueryItem(name: "subject", value: "Broken Thumbs Error Log (\(stage))"),
                URLQueryItem(name: "body", value: formattedText),
            ]
            return components.url
        }
    }

    enum ScreenState {
        case dropZone
        case auditing(String)
        case ready(AuditReport)
        case repairing(AuditReport, RepairProgress)
        case done(AuditReport, RepairReceipt)
        case error(DiagnosticReport)
    }

    var state: ScreenState = .dropZone
    var lockStatus: LockStatus?
    var trashThumbnails: Bool = false
    var allowUntestedSchema: Bool = false
    var showingHowItWorks: Bool = false
    var showingRestoreConfirmation: Bool = false
    var statusNotice: String?

    private var lockPollingTask: Task<Void, Never>?

    func handleDroppedURLs(_ urls: [URL]) {
        guard let first = urls.first else { return }
        audit(url: first)
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose Capture One Session"
        panel.message = "Select a .cosessiondb file or a Capture One Session folder."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        var allowed: [UTType] = [.folder]
        if let cosession = UTType(filenameExtension: "cosessiondb") {
            allowed.append(cosession)
        }
        panel.allowedContentTypes = allowed

        if panel.runModal() == .OK, let url = panel.url {
            audit(url: url)
        }
    }

    func audit(url: URL) {
        stopLockPolling()
        statusNotice = nil
        trashThumbnails = false
        allowUntestedSchema = false
        state = .auditing(url.lastPathComponent)

        Task {
            do {
                let report = try await Task.detached(priority: .userInitiated) {
                    try SessionInspector().audit(url: url)
                }.value
                let lock = await Task.detached(priority: .utility) {
                    ProcessGuard.checkLockStatus(for: report.databaseURL)
                }.value
                self.lockStatus = lock
                self.state = .ready(report)
                self.startLockPolling(for: report.databaseURL)
            } catch {
                self.lockStatus = nil
                self.state = .error(DiagnosticReport(
                    stage: "Audit",
                    message: error.localizedDescription,
                    sessionVersion: nil,
                    timestamp: Date()
                ))
            }
        }
    }

    func quitCaptureOne() {
        ProcessGuard.quitCaptureOne()
        if case .ready(let report) = state {
            Task {
                try? await Task.sleep(for: .milliseconds(600))
                await refreshLockStatus(for: report.databaseURL)
            }
        }
    }

    func startRepair() {
        guard case .ready(let report) = state else { return }
        stopLockPolling()
        statusNotice = nil

        let options = RepairOptions(
            pruneSafeOrphans: true,
            relinkBrokenLinks: true,
            trashOrphanedThumbnails: trashThumbnails,
            migrateManualAlbums: false,
            allowUntestedSchema: allowUntestedSchema
        )

        state = .repairing(report, RepairProgress(fractionCompleted: 0.05, message: "Preparing repair…"))

        let reportProgress: @Sendable (RepairProgress) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, case .repairing(let currentReport, _) = self.state else { return }
                self.state = .repairing(currentReport, progress)
            }
        }

        Task {
            do {
                let receipt = try await Task.detached(priority: .userInitiated) {
                    try SessionRepairer().repair(report: report, options: options, onProgress: reportProgress)
                }.value
                self.state = .done(report, receipt)
            } catch {
                let ver = "\(report.versionInfo.shortDisplayVersion) (schema \(report.versionInfo.compatibleVersion.map(String.init) ?? "unknown"))"
                self.state = .error(DiagnosticReport(
                    stage: "Repair",
                    message: error.localizedDescription,
                    sessionVersion: ver,
                    timestamp: Date()
                ))
            }
        }
    }

    func restoreLatestBackup() {
        guard case .done(let report, let receipt) = state else { return }
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try BackupManager().restore(backup: receipt.backupRecord, to: report.databaseURL)
                }.value
                self.statusNotice = "Restored from backup."
                self.audit(url: report.databaseURL)
            } catch {
                self.statusNotice = error.localizedDescription
            }
        }
    }

    func openInCaptureOne() {
        switch state {
        case .ready(let report), .done(let report, _):
            ProcessGuard.openInCaptureOne(databaseURL: report.databaseURL)
        default:
            break
        }
    }

    func revealBackup() {
        if case .done(_, let receipt) = state {
            ProcessGuard.revealInFinder(receipt.backupRecord.url)
        }
    }

    func openGitHubIssue(for report: DiagnosticReport) {
        if let url = report.githubIssueURL {
            NSWorkspace.shared.open(url)
        }
    }

    func emailDeveloper(for report: DiagnosticReport) {
        if let url = report.mailtoURL {
            NSWorkspace.shared.open(url)
        }
    }

    func copyDiagnosticLog(for report: DiagnosticReport) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report.formattedText, forType: .string)
    }

    func reset() {
        stopLockPolling()
        lockStatus = nil
        statusNotice = nil
        trashThumbnails = false
        allowUntestedSchema = false
        state = .dropZone
    }

    private func startLockPolling(for databaseURL: URL) {
        stopLockPolling()
        lockPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { break }
                await self.refreshLockStatus(for: databaseURL)
            }
        }
    }

    private func stopLockPolling() {
        lockPollingTask?.cancel()
        lockPollingTask = nil
    }

    private func refreshLockStatus(for databaseURL: URL) async {
        let lock = await Task.detached(priority: .utility) {
            ProcessGuard.checkLockStatus(for: databaseURL)
        }.value
        self.lockStatus = lock
    }
}
