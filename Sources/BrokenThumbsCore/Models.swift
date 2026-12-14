import Foundation

public enum BrokenThumbsError: LocalizedError, Sendable, Equatable {
    case notASessionDatabase(String)
    case noSessionDatabaseFound(URL)
    case databaseClosed
    case sqliteError(code: Int32, message: String)
    case schemaIncompatible(String)
    case databaseLocked(processes: [String])
    case activeSidecarFiles([String])
    case backupFailed(String)
    case backupSizeMismatch(expected: Int64, actual: Int64)
    case foreignKeyViolation(count: Int, details: String)
    case integrityCheckFailed(String)
    case rowCountMismatch(table: String, expected: Int, actual: Int)
    case restoreFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notASessionDatabase(let detail):
            return "Not a valid Capture One session database: \(detail)"
        case .noSessionDatabaseFound(let url):
            return "No .cosessiondb file found in “\(url.lastPathComponent)”."
        case .databaseClosed:
            return "Database connection is closed."
        case .sqliteError(let code, let message):
            return "SQLite error (\(code)): \(message)"
        case .schemaIncompatible(let detail):
            return "Unsupported session database schema: \(detail)"
        case .databaseLocked(let processes):
            let names = processes.isEmpty ? "another application" : processes.joined(separator: ", ")
            return "Database is currently open in \(names). Quit Capture One before repairing."
        case .activeSidecarFiles(let files):
            return "Active SQLite journal files detected (\(files.joined(separator: ", "))). Quit Capture One cleanly so it closes the database first."
        case .backupFailed(let detail):
            return "Could not create backup: \(detail)"
        case .backupSizeMismatch(let expected, let actual):
            return "Backup verification failed: expected \(expected) bytes, got \(actual) bytes."
        case .foreignKeyViolation(let count, let details):
            return "Foreign key check failed with \(count) violation(s): \(details)"
        case .integrityCheckFailed(let detail):
            return "Database integrity check failed: \(detail)"
        case .rowCountMismatch(let table, let expected, let actual):
            return "Unexpected deletion count on \(table) (expected \(expected), deleted \(actual)). Transaction rolled back."
        case .restoreFailed(let detail):
            return "Could not restore backup: \(detail)"
        }
    }
}

public struct SessionVersionInfo: Sendable, Equatable {
    public let version: Int64?
    public let compatibleVersion: Int64?
    public let format: String?

    public static let testedCompatibleVersionRange: ClosedRange<Int64> = 150000...169999

    public init(version: Int64?, compatibleVersion: Int64?, format: String?) {
        self.version = version
        self.compatibleVersion = compatibleVersion
        self.format = format
    }

    public var isTestedVersion: Bool {
        guard let compatibleVersion else { return false }
        return Self.testedCompatibleVersionRange.contains(compatibleVersion)
    }

    public var shortDisplayVersion: String {
        if let format, !format.isEmpty {
            let parts = format.split(separator: " ")
            if let ver = parts.first {
                let segments = ver.split(separator: ".")
                if segments.count >= 2 {
                    return "C1 \(segments[0]).\(segments[1])"
                }
                return "C1 \(ver)"
            }
        }
        if let compatibleVersion {
            let major = compatibleVersion / 10000
            let minor = (compatibleVersion % 10000) / 100
            return "C1 \(major).\(minor)"
        }
        return "Capture One"
    }
}

public struct OrphanDuplicatePair: Sendable, Equatable, Identifiable {
    public var id: Int64 { oldImagePK }
    public let oldImagePK: Int64
    public let newImagePK: Int64
    public let filename: String
    public let oldRelativeFolder: String
    public let newRelativeFolder: String
    public let oldLocationPK: Int64
    public let newLocationPK: Int64
    /// Maps each old ZVARIANT.Z_PK -> corresponding live ZVARIANT.Z_PK
    public let variantMapping: [Int64: Int64]
    public let oldVariantUUIDs: [String]
    public let hasManualAlbumLinks: Bool

    public init(
        oldImagePK: Int64,
        newImagePK: Int64,
        filename: String,
        oldRelativeFolder: String,
        newRelativeFolder: String,
        oldLocationPK: Int64,
        newLocationPK: Int64,
        variantMapping: [Int64: Int64],
        oldVariantUUIDs: [String],
        hasManualAlbumLinks: Bool
    ) {
        self.oldImagePK = oldImagePK
        self.newImagePK = newImagePK
        self.filename = filename
        self.oldRelativeFolder = oldRelativeFolder
        self.newRelativeFolder = newRelativeFolder
        self.oldLocationPK = oldLocationPK
        self.newLocationPK = newLocationPK
        self.variantMapping = variantMapping
        self.oldVariantUUIDs = oldVariantUUIDs
        self.hasManualAlbumLinks = hasManualAlbumLinks
    }
}

public struct ConflictDuplicatePair: Sendable, Equatable, Identifiable {
    public var id: Int64 { oldImagePK }
    public let oldImagePK: Int64
    public let newImagePK: Int64
    public let filename: String
    public let oldRelativeFolder: String
    public let newRelativeFolder: String
    public let reasons: [String]

    public init(
        oldImagePK: Int64,
        newImagePK: Int64,
        filename: String,
        oldRelativeFolder: String,
        newRelativeFolder: String,
        reasons: [String]
    ) {
        self.oldImagePK = oldImagePK
        self.newImagePK = newImagePK
        self.filename = filename
        self.oldRelativeFolder = oldRelativeFolder
        self.newRelativeFolder = newRelativeFolder
        self.reasons = reasons
    }
}

public struct RelinkableImage: Sendable, Equatable, Identifiable {
    public var id: Int64 { imagePK }
    public let imagePK: Int64
    public let filename: String
    public let oldRelativeFolder: String
    public let newRelativeFolder: String
    public let oldLocationPK: Int64

    public init(
        imagePK: Int64,
        filename: String,
        oldRelativeFolder: String,
        newRelativeFolder: String,
        oldLocationPK: Int64
    ) {
        self.imagePK = imagePK
        self.filename = filename
        self.oldRelativeFolder = oldRelativeFolder
        self.newRelativeFolder = newRelativeFolder
        self.oldLocationPK = oldLocationPK
    }
}

public struct MissingImage: Sendable, Equatable, Identifiable {
    public var id: Int64 { imagePK }
    public let imagePK: Int64
    public let filename: String
    public let expectedRelativeFolder: String
    public let isAmbiguous: Bool
    public let candidateFolders: [String]

    public init(
        imagePK: Int64,
        filename: String,
        expectedRelativeFolder: String,
        isAmbiguous: Bool,
        candidateFolders: [String]
    ) {
        self.imagePK = imagePK
        self.filename = filename
        self.expectedRelativeFolder = expectedRelativeFolder
        self.isAmbiguous = isAmbiguous
        self.candidateFolders = candidateFolders
    }
}

public struct ExternalImage: Sendable, Equatable, Identifiable {
    public var id: Int64 { imagePK }
    public let imagePK: Int64
    public let filename: String
    public let fullPath: String
    public let existsOnDisk: Bool

    public init(imagePK: Int64, filename: String, fullPath: String, existsOnDisk: Bool) {
        self.imagePK = imagePK
        self.filename = filename
        self.fullPath = fullPath
        self.existsOnDisk = existsOnDisk
    }
}

public struct FolderChangeSummary: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable {
        case duplicateOrphans
        case relinkable
    }

    public var id: String { "\(kind.rawValue):\(oldRelativeFolder)->\(newRelativeFolder)" }
    public let kind: Kind
    public let oldRelativeFolder: String
    public let newRelativeFolder: String
    public let imageCount: Int

    public init(kind: Kind, oldRelativeFolder: String, newRelativeFolder: String, imageCount: Int) {
        self.kind = kind
        self.oldRelativeFolder = oldRelativeFolder
        self.newRelativeFolder = newRelativeFolder
        self.imageCount = imageCount
    }
}

public struct AuditReport: Sendable, Equatable {
    public let sessionName: String
    public let databaseURL: URL
    public let sessionRootURL: URL
    public let databaseFileSize: Int64
    public let versionInfo: SessionVersionInfo
    public let totalImages: Int
    public let validImages: Int
    public let safeOrphans: [OrphanDuplicatePair]
    public let conflicts: [ConflictDuplicatePair]
    public let relinkable: [RelinkableImage]
    public let missingOrAmbiguous: [MissingImage]
    public let externalReferences: [ExternalImage]
    public let staleCollectionPKs: [Int64]
    public let stalePathLocationPKs: [Int64]
    public let orphanedThumbnails: [URL]
    public let folderSummaries: [FolderChangeSummary]
    public let isInSyncFolder: Bool
    public let syncFolderHint: String?
    public let schemaWarning: String?

    public var fixableCount: Int {
        safeOrphans.count + relinkable.count
    }

    public var hasWorkToDo: Bool {
        fixableCount > 0 || !staleCollectionPKs.isEmpty || !stalePathLocationPKs.isEmpty
    }

    public var movedFolderCount: Int {
        Set(folderSummaries.map(\.oldRelativeFolder)).count
    }

    public init(
        sessionName: String,
        databaseURL: URL,
        sessionRootURL: URL,
        databaseFileSize: Int64,
        versionInfo: SessionVersionInfo,
        totalImages: Int,
        validImages: Int,
        safeOrphans: [OrphanDuplicatePair],
        conflicts: [ConflictDuplicatePair],
        relinkable: [RelinkableImage],
        missingOrAmbiguous: [MissingImage],
        externalReferences: [ExternalImage],
        staleCollectionPKs: [Int64],
        stalePathLocationPKs: [Int64],
        orphanedThumbnails: [URL],
        folderSummaries: [FolderChangeSummary],
        isInSyncFolder: Bool,
        syncFolderHint: String?,
        schemaWarning: String?
    ) {
        self.sessionName = sessionName
        self.databaseURL = databaseURL
        self.sessionRootURL = sessionRootURL
        self.databaseFileSize = databaseFileSize
        self.versionInfo = versionInfo
        self.totalImages = totalImages
        self.validImages = validImages
        self.safeOrphans = safeOrphans
        self.conflicts = conflicts
        self.relinkable = relinkable
        self.missingOrAmbiguous = missingOrAmbiguous
        self.externalReferences = externalReferences
        self.staleCollectionPKs = staleCollectionPKs
        self.stalePathLocationPKs = stalePathLocationPKs
        self.orphanedThumbnails = orphanedThumbnails
        self.folderSummaries = folderSummaries
        self.isInSyncFolder = isInSyncFolder
        self.syncFolderHint = syncFolderHint
        self.schemaWarning = schemaWarning
    }
}

public struct LockStatus: Sendable, Equatable {
    public let isDatabaseOpen: Bool
    public let openProcesses: [String]
    public let isCaptureOneRunning: Bool
    public let sidecarFiles: [String]

    public var canRepair: Bool {
        !isDatabaseOpen && sidecarFiles.isEmpty
    }

    public init(
        isDatabaseOpen: Bool,
        openProcesses: [String],
        isCaptureOneRunning: Bool,
        sidecarFiles: [String]
    ) {
        self.isDatabaseOpen = isDatabaseOpen
        self.openProcesses = openProcesses
        self.isCaptureOneRunning = isCaptureOneRunning
        self.sidecarFiles = sidecarFiles
    }
}

public struct RepairOptions: Sendable, Equatable {
    public var pruneSafeOrphans: Bool
    public var relinkBrokenLinks: Bool
    public var trashOrphanedThumbnails: Bool
    public var migrateManualAlbums: Bool
    public var allowUntestedSchema: Bool

    public init(
        pruneSafeOrphans: Bool = true,
        relinkBrokenLinks: Bool = true,
        trashOrphanedThumbnails: Bool = false,
        migrateManualAlbums: Bool = false,
        allowUntestedSchema: Bool = false
    ) {
        self.pruneSafeOrphans = pruneSafeOrphans
        self.relinkBrokenLinks = relinkBrokenLinks
        self.trashOrphanedThumbnails = trashOrphanedThumbnails
        self.migrateManualAlbums = migrateManualAlbums
        self.allowUntestedSchema = allowUntestedSchema
    }
}

public struct RepairProgress: Sendable, Equatable {
    public let fractionCompleted: Double
    public let message: String

    public init(fractionCompleted: Double, message: String) {
        self.fractionCompleted = fractionCompleted
        self.message = message
    }
}

public struct BackupRecord: Sendable, Equatable {
    public let url: URL
    public let createdAt: Date
    public let fileSize: Int64

    public init(url: URL, createdAt: Date, fileSize: Int64) {
        self.url = url
        self.createdAt = createdAt
        self.fileSize = fileSize
    }
}

public struct RepairReceipt: Sendable, Equatable {
    public let orphansRemoved: Int
    public let linksRelinked: Int
    public let collectionsRemoved: Int
    public let locationsRemoved: Int
    public let thumbnailsTrashed: Int
    public let originalSize: Int64
    public let newSize: Int64
    public let integrityOK: Bool
    public let backupRecord: BackupRecord

    public init(
        orphansRemoved: Int,
        linksRelinked: Int,
        collectionsRemoved: Int,
        locationsRemoved: Int,
        thumbnailsTrashed: Int,
        originalSize: Int64,
        newSize: Int64,
        integrityOK: Bool,
        backupRecord: BackupRecord
    ) {
        self.orphansRemoved = orphansRemoved
        self.linksRelinked = linksRelinked
        self.collectionsRemoved = collectionsRemoved
        self.locationsRemoved = locationsRemoved
        self.thumbnailsTrashed = thumbnailsTrashed
        self.originalSize = originalSize
        self.newSize = newSize
        self.integrityOK = integrityOK
        self.backupRecord = backupRecord
    }
}
