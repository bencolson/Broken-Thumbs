import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class BrokenThumbsViewModel {
    enum ScreenState {
        case dropZone
        case auditing(String)
        case ready(AuditReport)
        case repairing(AuditReport, RepairProgress)
        case done(AuditReport, RepairReceipt)
        case error(String)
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
                self.state = .error(error.localizedDescription)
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
                self.state = .error(error.localizedDescription)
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
