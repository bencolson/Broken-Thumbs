import Foundation

public struct BackupManager: Sendable {
    public let backupRootURL: URL
    public let maxBackupsPerSession: Int

    public init(
        backupRootURL: URL? = nil,
        maxBackupsPerSession: Int = 10
    ) {
        if let backupRootURL {
            self.backupRootURL = backupRootURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.backupRootURL = appSupport
                .appendingPathComponent("Broken Thumbs", isDirectory: true)
                .appendingPathComponent("Backups", isDirectory: true)
        }
        self.maxBackupsPerSession = maxBackupsPerSession
    }

    public func sessionBackupDirectory(for sessionName: String) -> URL {
        let sanitized = sessionName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return backupRootURL.appendingPathComponent(sanitized, isDirectory: true)
    }

    public func createBackup(of databaseURL: URL, sessionName: String) throws -> BackupRecord {
        let fm = FileManager.default
        let destDir = sessionBackupDirectory(for: sessionName)

        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        } catch {
            throw BrokenThumbsError.backupFailed("Could not create backup directory: \(error.localizedDescription)")
        }

        let origAttrs = try fm.attributesOfItem(atPath: databaseURL.path)
        let origSize = (origAttrs[.size] as? NSNumber)?.int64Value ?? 0

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let now = Date()
        let baseName = formatter.string(from: now)

        var backupURL = destDir.appendingPathComponent("\(baseName).cosessiondb")
        var counter = 1
        while fm.fileExists(atPath: backupURL.path) {
            backupURL = destDir.appendingPathComponent("\(baseName)-\(counter).cosessiondb")
            counter += 1
        }

        do {
            try fm.copyItem(at: databaseURL, to: backupURL)
        } catch {
            throw BrokenThumbsError.backupFailed(error.localizedDescription)
        }

        let bakAttrs = try fm.attributesOfItem(atPath: backupURL.path)
        let bakSize = (bakAttrs[.size] as? NSNumber)?.int64Value ?? -1
        guard bakSize == origSize else {
            try? fm.removeItem(at: backupURL)
            throw BrokenThumbsError.backupSizeMismatch(expected: origSize, actual: bakSize)
        }

        pruneOldBackups(in: destDir)

        return BackupRecord(url: backupURL, createdAt: now, fileSize: bakSize)
    }

    public func listBackups(for sessionName: String) -> [BackupRecord] {
        let fm = FileManager.default
        let dir = sessionBackupDirectory(for: sessionName)
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls
            .filter { $0.pathExtension.lowercased() == "cosessiondb" }
            .compactMap { url -> BackupRecord? in
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
                let date = values?.contentModificationDate ?? values?.creationDate ?? Date.distantPast
                let size = Int64(values?.fileSize ?? 0)
                return BackupRecord(url: url, createdAt: date, fileSize: size)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func restore(backup: BackupRecord, to databaseURL: URL) throws {
        let lock = ProcessGuard.checkLockStatus(for: databaseURL)
        if !lock.sidecarFiles.isEmpty {
            throw BrokenThumbsError.activeSidecarFiles(lock.sidecarFiles)
        }
        if lock.isDatabaseOpen {
            throw BrokenThumbsError.databaseLocked(processes: lock.openProcesses)
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: backup.url.path) else {
            throw BrokenThumbsError.restoreFailed("Backup file no longer exists.")
        }

        // Copy backup to a temporary sibling file, then atomically replace the live DB
        let tempURL = databaseURL.deletingLastPathComponent()
            .appendingPathComponent(".\(databaseURL.lastPathComponent).restore-\(UUID().uuidString)")
        do {
            try fm.copyItem(at: backup.url, to: tempURL)
            _ = try fm.replaceItemAt(databaseURL, withItemAt: tempURL, backupItemName: nil, options: [])
        } catch {
            try? fm.removeItem(at: tempURL)
            throw BrokenThumbsError.restoreFailed(error.localizedDescription)
        }
    }

    private func pruneOldBackups(in dir: URL) {
        guard maxBackupsPerSession > 0 else { return }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let sorted = urls
            .filter { $0.pathExtension.lowercased() == "cosessiondb" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }

        if sorted.count > maxBackupsPerSession {
            for oldURL in sorted.dropFirst(maxBackupsPerSession) {
                try? fm.removeItem(at: oldURL)
            }
        }
    }
}
