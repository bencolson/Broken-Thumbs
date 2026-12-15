import Foundation

public struct SessionRepairer: Sendable {
    public let backupManager: BackupManager

    public init(backupManager: BackupManager = BackupManager()) {
        self.backupManager = backupManager
    }

    public func repair(
        report: AuditReport,
        options: RepairOptions = RepairOptions(),
        onProgress: (@Sendable (RepairProgress) -> Void)? = nil
    ) throws -> RepairReceipt {
        // 1. Pre-flight guards
        onProgress?(RepairProgress(fractionCompleted: 0.05, message: "Running pre-flight safety checks…"))

        if let warning = report.schemaWarning, !options.allowUntestedSchema {
            throw BrokenThumbsError.schemaIncompatible(warning)
        }

        let lock = ProcessGuard.checkLockStatus(for: report.databaseURL)
        if !lock.sidecarFiles.isEmpty {
            throw BrokenThumbsError.activeSidecarFiles(lock.sidecarFiles)
        }
        if lock.isDatabaseOpen {
            throw BrokenThumbsError.databaseLocked(processes: lock.openProcesses)
        }

        // 2. Off-sync backup
        onProgress?(RepairProgress(fractionCompleted: 0.15, message: "Backing up session database…"))
        let backup = try backupManager.createBackup(of: report.databaseURL, sessionName: report.sessionName)

        // 3. Open read-write and execute atomic transaction
        let orphansToPrune = options.pruneSafeOrphans ? report.safeOrphans : []
        let linksToRelink = options.relinkBrokenLinks ? report.relinkable : []

        onProgress?(RepairProgress(
            fractionCompleted: 0.35,
            message: repairActionMessage(orphans: orphansToPrune.count, relinks: linksToRelink.count)
        ))

        let conn = try SQLiteConnection(path: report.databaseURL.path, mode: .readWrite)
        defer { conn.close() }

        let existingTables = Set(
            try conn.query("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.string("name") }
        )

        var orphansRemoved = 0
        var linksRelinked = 0
        var collectionsRemoved = 0
        var locationsRemoved = 0

        try conn.execute("PRAGMA foreign_keys = ON;")
        try conn.execute("BEGIN IMMEDIATE;")

        // Baseline any pre-existing FK violations left by Capture One itself (e.g. dangling ZRETOUCHINGLAYER rows in C1 16.9.x)
        // so we strictly verify Broken Thumbs introduces 0 new violations without failing on pre-existing C1 quirks.
        let baselineFKViolations = Set(try readForeignKeyViolations(conn: conn))

        do {
            // A. Prune Safe Orphans
            if !orphansToPrune.isEmpty {
                let oldImagePKs = orphansToPrune.map(\.oldImagePK)
                var variantMap: [Int64: Int64] = [:]
                for pair in orphansToPrune {
                    for (oldV, newV) in pair.variantMapping {
                        variantMap[oldV] = newV
                    }
                }

                // Fetch all old variant PKs, layer PKs, and metadata PKs directly from DB inside the transaction
                let oldVariantPKs = try fetchIDs(conn: conn, table: "ZVARIANT", idCol: "Z_PK", filterCol: "ZIMAGE", values: oldImagePKs)
                let oldLayerPKs = try fetchIDs(conn: conn, table: "ZVARIANTLAYER", idCol: "Z_PK", filterCol: "ZVARIANT", values: oldVariantPKs)
                let oldMetaPKs = try fetchIDs(conn: conn, table: "ZVARIANTMETADATA", idCol: "Z_PK", filterCol: "ZLAYER", values: oldLayerPKs)

                // Safety check: confirm stale collections contain zero non-pruned images
                let prunedSet = Set(oldImagePKs)
                let safeStaleCollectionPKs = try filterSafeStaleCollections(
                    conn: conn,
                    candidateCollectionPKs: report.staleCollectionPKs,
                    prunedImagePKs: prunedSet
                )

                // 1. Repoint active selections (ZCOLLECTION.ZPRIMARYVARIANT & ZSELECTEDVARIANTS)
                try repointSelections(
                    conn: conn,
                    existingTables: existingTables,
                    oldVariantPKs: oldVariantPKs,
                    variantMap: variantMap,
                    staleCollectionPKs: Set(safeStaleCollectionPKs)
                )

                // 2. Optional: migrate manual album memberships (ZVARIANTINCOLLECTION)
                if options.migrateManualAlbums && !variantMap.isEmpty {
                    try migrateAlbumMemberships(conn: conn, variantMap: variantMap)
                }

                // 3. Delete in strict child -> parent order
                if existingTables.contains("ZRETOUCHINGLAYER") {
                    _ = try deleteByInClause(conn: conn, table: "ZRETOUCHINGLAYER", column: "ZVARIANT", ids: oldVariantPKs)
                }

                if existingTables.contains("ZPROCESSHISTORY") {
                    _ = try deleteByInClause(conn: conn, table: "ZPROCESSHISTORY", column: "ZVARIANT", ids: oldVariantPKs)
                }

                if existingTables.contains("ZSELECTEDVARIANTS") {
                    _ = try deleteByInClause(conn: conn, table: "ZSELECTEDVARIANTS", column: "ZSELECTEDVARIANTS", ids: oldVariantPKs)
                    _ = try deleteByInClause(conn: conn, table: "ZSELECTEDVARIANTS", column: "ZSELECTEDINCOLLECTIONS", ids: safeStaleCollectionPKs)
                }

                if existingTables.contains("ZVARIANTINCOLLECTION") {
                    _ = try deleteByInClause(conn: conn, table: "ZVARIANTINCOLLECTION", column: "ZVARIANT", ids: oldVariantPKs)
                    _ = try deleteByInClause(conn: conn, table: "ZVARIANTINCOLLECTION", column: "ZCOLLECTION", ids: safeStaleCollectionPKs)
                }

                if existingTables.contains("ZIMAGEINCOLLECTIONPROPERTIES") {
                    _ = try deleteByInClause(conn: conn, table: "ZIMAGEINCOLLECTIONPROPERTIES", column: "ZIMAGE", ids: oldImagePKs)
                    _ = try deleteByInClause(conn: conn, table: "ZIMAGEINCOLLECTIONPROPERTIES", column: "ZCOLLECTION", ids: safeStaleCollectionPKs)
                }

                if existingTables.contains("ZIMAGEINCOLLECTION") {
                    _ = try deleteByInClause(conn: conn, table: "ZIMAGEINCOLLECTION", column: "ZIMAGE", ids: oldImagePKs)
                    _ = try deleteByInClause(conn: conn, table: "ZIMAGEINCOLLECTION", column: "ZCOLLECTION", ids: safeStaleCollectionPKs)
                }

                let deletedMeta = try deleteByInClause(conn: conn, table: "ZVARIANTMETADATA", column: "Z_PK", ids: oldMetaPKs)
                if deletedMeta != oldMetaPKs.count {
                    throw BrokenThumbsError.rowCountMismatch(table: "ZVARIANTMETADATA", expected: oldMetaPKs.count, actual: deletedMeta)
                }

                let deletedLayers = try deleteByInClause(conn: conn, table: "ZVARIANTLAYER", column: "Z_PK", ids: oldLayerPKs)
                if deletedLayers != oldLayerPKs.count {
                    throw BrokenThumbsError.rowCountMismatch(table: "ZVARIANTLAYER", expected: oldLayerPKs.count, actual: deletedLayers)
                }

                let deletedVars = try deleteByInClause(conn: conn, table: "ZVARIANT", column: "Z_PK", ids: oldVariantPKs)
                if deletedVars != oldVariantPKs.count {
                    throw BrokenThumbsError.rowCountMismatch(table: "ZVARIANT", expected: oldVariantPKs.count, actual: deletedVars)
                }

                // Clear ZCOLLECTION.ZLASTCAPTUREDIMAGE if column exists and points to pruned image
                let colCols = Set(try conn.query("PRAGMA table_info(ZCOLLECTION)").compactMap { $0.string("name") })
                if colCols.contains("ZLASTCAPTUREDIMAGE") {
                    for chunk in chunked(oldImagePKs, size: 500) {
                        let inClause = chunk.map(String.init).joined(separator: ",")
                        try conn.execute("UPDATE ZCOLLECTION SET ZLASTCAPTUREDIMAGE = NULL WHERE ZLASTCAPTUREDIMAGE IN (\(inClause))")
                    }
                }

                let deletedImgs = try deleteByInClause(conn: conn, table: "ZIMAGE", column: "Z_PK", ids: oldImagePKs)
                if deletedImgs != oldImagePKs.count {
                    throw BrokenThumbsError.rowCountMismatch(table: "ZIMAGE", expected: oldImagePKs.count, actual: deletedImgs)
                }
                orphansRemoved = deletedImgs

                if !safeStaleCollectionPKs.isEmpty {
                    collectionsRemoved = try deleteByInClause(conn: conn, table: "ZCOLLECTION", column: "Z_PK", ids: safeStaleCollectionPKs)
                }
            }

            // B. Relink Mode (True Broken Links)
            if !linksToRelink.isEmpty {
                linksRelinked = try relinkBrokenImages(
                    conn: conn,
                    relinkable: linksToRelink,
                    existingTables: existingTables
                )
            }

            // C. Remove unused stale ZPATHLOCATION rows (only if 0 remaining refs)
            let candidateStaleLocations = Array(Set(report.stalePathLocationPKs + linksToRelink.map(\.oldLocationPK)))
            if !candidateStaleLocations.isEmpty {
                locationsRemoved = try deleteUnusedLocations(conn: conn, candidateLocationPKs: candidateStaleLocations)
            }

            // D. Verify zero NEW foreign key violations were introduced before committing
            onProgress?(RepairProgress(fractionCompleted: 0.70, message: "Checking foreign key constraints…"))
            let afterFKViolations = Set(try readForeignKeyViolations(conn: conn))
            let newFKViolations = afterFKViolations.subtracting(baselineFKViolations)
            if !newFKViolations.isEmpty {
                let sample = newFKViolations
                    .sorted { ($0.table, $0.rowid) < ($1.table, $1.rowid) }
                    .prefix(3)
                    .map { "\($0.table)(rowid \($0.rowid)) -> \($0.parent)" }
                    .joined(separator: "; ")
                throw BrokenThumbsError.foreignKeyViolation(count: newFKViolations.count, details: sample)
            }

            try conn.execute("COMMIT;")
        } catch {
            try? conn.execute("ROLLBACK;")
            throw error
        }

        // 4. VACUUM & PRAGMA integrity_check
        onProgress?(RepairProgress(fractionCompleted: 0.82, message: "Verifying & compacting database…"))
        try conn.execute("VACUUM;")

        let icRows = try conn.query("PRAGMA integrity_check;")
        let icResults = icRows.compactMap { $0.values.first?.stringValue }
        let integrityOK = icResults.count == 1 && icResults[0].lowercased() == "ok"
        if !integrityOK {
            throw BrokenThumbsError.integrityCheckFailed(icResults.joined(separator: "; "))
        }

        conn.close()

        // 5. Optional: Trash orphaned .cot thumbnails
        var thumbnailsTrashed = 0
        if options.trashOrphanedThumbnails && !report.orphanedThumbnails.isEmpty {
            onProgress?(RepairProgress(fractionCompleted: 0.92, message: "Moving stale thumbnails to Trash…"))
            let fm = FileManager.default
            for thumbURL in report.orphanedThumbnails {
                if fm.fileExists(atPath: thumbURL.path) {
                    if (try? fm.trashItem(at: thumbURL, resultingItemURL: nil)) != nil {
                        thumbnailsTrashed += 1
                    }
                }
            }
        }

        let newAttrs = try FileManager.default.attributesOfItem(atPath: report.databaseURL.path)
        let newSize = (newAttrs[.size] as? NSNumber)?.int64Value ?? report.databaseFileSize

        onProgress?(RepairProgress(fractionCompleted: 1.0, message: "Repair complete"))

        return RepairReceipt(
            orphansRemoved: orphansRemoved,
            linksRelinked: linksRelinked,
            collectionsRemoved: collectionsRemoved,
            locationsRemoved: locationsRemoved,
            thumbnailsTrashed: thumbnailsTrashed,
            originalSize: report.databaseFileSize,
            newSize: newSize,
            integrityOK: integrityOK,
            backupRecord: backup
        )
    }

    // MARK: - Internal Helpers

    private struct ForeignKeyViolation: Hashable {
        let table: String
        let rowid: Int64
        let parent: String
        let fkid: Int64
    }

    private func readForeignKeyViolations(conn: SQLiteConnection) throws -> [ForeignKeyViolation] {
        try conn.query("PRAGMA foreign_key_check;").map { row in
            ForeignKeyViolation(
                table: row.string("table") ?? "?",
                rowid: row.int64("rowid") ?? 0,
                parent: row.string("parent") ?? "?",
                fkid: row.int64("fkid") ?? 0
            )
        }
    }

    private func repairActionMessage(orphans: Int, relinks: Int) -> String {
        if orphans > 0 && relinks > 0 {
            return "Removing \(orphans.formatted()) orphans & relinking \(relinks.formatted()) files…"
        } else if orphans > 0 {
            return "Removing \(orphans.formatted()) unavailable duplicates…"
        } else if relinks > 0 {
            return "Relinking \(relinks.formatted()) moved files…"
        } else {
            return "Cleaning stale session records…"
        }
    }

    private func fetchIDs(
        conn: SQLiteConnection,
        table: String,
        idCol: String,
        filterCol: String,
        values: [Int64]
    ) throws -> [Int64] {
        guard !values.isEmpty else { return [] }
        var ids: [Int64] = []
        for chunk in chunked(values, size: 500) {
            let inClause = chunk.map(String.init).joined(separator: ",")
            let rows = try conn.query("SELECT \(idCol) FROM \(table) WHERE \(filterCol) IN (\(inClause))")
            for r in rows {
                if let id = r.int64(idCol) { ids.append(id) }
            }
        }
        return ids
    }

    private func deleteByInClause(
        conn: SQLiteConnection,
        table: String,
        column: String,
        ids: [Int64]
    ) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        var total = 0
        for chunk in chunked(ids, size: 500) {
            let inClause = chunk.map(String.init).joined(separator: ",")
            try conn.execute("DELETE FROM \(table) WHERE \(column) IN (\(inClause))")
            total += conn.changes()
        }
        return total
    }

    private func filterSafeStaleCollections(
        conn: SQLiteConnection,
        candidateCollectionPKs: [Int64],
        prunedImagePKs: Set<Int64>
    ) throws -> [Int64] {
        var safe: [Int64] = []
        for cpk in candidateCollectionPKs {
            let rows = try conn.query("SELECT ZIMAGE FROM ZIMAGEINCOLLECTION WHERE ZCOLLECTION = ?", bindings: [.integer(cpk)])
            let hasLiveImage = rows.contains { row in
                guard let ipk = row.int64("ZIMAGE") else { return false }
                return !prunedImagePKs.contains(ipk)
            }
            if !hasLiveImage {
                safe.append(cpk)
            }
        }
        return safe
    }

    private func repointSelections(
        conn: SQLiteConnection,
        existingTables: Set<String>,
        oldVariantPKs: [Int64],
        variantMap: [Int64: Int64],
        staleCollectionPKs: Set<Int64>
    ) throws {
        guard !oldVariantPKs.isEmpty else { return }

        // 1. ZCOLLECTION.ZPRIMARYVARIANT
        let colCols = Set(try conn.query("PRAGMA table_info(ZCOLLECTION)").compactMap { $0.string("name") })
        if colCols.contains("ZPRIMARYVARIANT") {
            for chunk in chunked(oldVariantPKs, size: 500) {
                let inClause = chunk.map(String.init).joined(separator: ",")
                let rows = try conn.query(
                    "SELECT Z_PK, ZPRIMARYVARIANT FROM ZCOLLECTION WHERE ZPRIMARYVARIANT IN (\(inClause))"
                )
                for row in rows {
                    guard let cpk = row.int64("Z_PK"), let oldV = row.int64("ZPRIMARYVARIANT") else { continue }
                    if !staleCollectionPKs.contains(cpk), let newV = variantMap[oldV] {
                        try conn.execute(
                            "UPDATE ZCOLLECTION SET ZPRIMARYVARIANT = ? WHERE Z_PK = ?",
                            bindings: [.integer(newV), .integer(cpk)]
                        )
                    } else {
                        try conn.execute(
                            "UPDATE ZCOLLECTION SET ZPRIMARYVARIANT = NULL WHERE Z_PK = ?",
                            bindings: [.integer(cpk)]
                        )
                    }
                }
            }
        }

        // 2. ZSELECTEDVARIANTS in kept collections
        if existingTables.contains("ZSELECTEDVARIANTS") {
            for chunk in chunked(oldVariantPKs, size: 500) {
                let inClause = chunk.map(String.init).joined(separator: ",")
                let rows = try conn.query(
                    "SELECT ZSELECTEDINCOLLECTIONS, ZSELECTEDVARIANTS FROM ZSELECTEDVARIANTS WHERE ZSELECTEDVARIANTS IN (\(inClause))"
                )
                for row in rows {
                    guard let cpk = row.int64("ZSELECTEDINCOLLECTIONS"),
                          let oldV = row.int64("ZSELECTEDVARIANTS") else { continue }
                    if staleCollectionPKs.contains(cpk) { continue }

                    if let newV = variantMap[oldV] {
                        let alreadySelected = (try conn.scalarInt64(
                            "SELECT COUNT(*) FROM ZSELECTEDVARIANTS WHERE ZSELECTEDINCOLLECTIONS = ? AND ZSELECTEDVARIANTS = ?",
                            bindings: [.integer(cpk), .integer(newV)]
                        ) ?? 0) > 0
                        if alreadySelected {
                            try conn.execute(
                                "DELETE FROM ZSELECTEDVARIANTS WHERE ZSELECTEDINCOLLECTIONS = ? AND ZSELECTEDVARIANTS = ?",
                                bindings: [.integer(cpk), .integer(oldV)]
                            )
                        } else {
                            try conn.execute(
                                "UPDATE ZSELECTEDVARIANTS SET ZSELECTEDVARIANTS = ? WHERE ZSELECTEDINCOLLECTIONS = ? AND ZSELECTEDVARIANTS = ?",
                                bindings: [.integer(newV), .integer(cpk), .integer(oldV)]
                            )
                        }
                    }
                }
            }
        }
    }

    private func migrateAlbumMemberships(
        conn: SQLiteConnection,
        variantMap: [Int64: Int64]
    ) throws {
        let oldPKs = Array(variantMap.keys)
        for chunk in chunked(oldPKs, size: 500) {
            let inClause = chunk.map(String.init).joined(separator: ",")
            let rows = try conn.query(
                "SELECT ZCOLLECTION, ZVARIANT FROM ZVARIANTINCOLLECTION WHERE ZVARIANT IN (\(inClause))"
            )
            for row in rows {
                guard let cpk = row.int64("ZCOLLECTION"),
                      let oldV = row.int64("ZVARIANT"),
                      let newV = variantMap[oldV] else { continue }

                let exists = (try conn.scalarInt64(
                    "SELECT COUNT(*) FROM ZVARIANTINCOLLECTION WHERE ZCOLLECTION = ? AND ZVARIANT = ?",
                    bindings: [.integer(cpk), .integer(newV)]
                ) ?? 0) > 0

                if exists {
                    try conn.execute(
                        "DELETE FROM ZVARIANTINCOLLECTION WHERE ZCOLLECTION = ? AND ZVARIANT = ?",
                        bindings: [.integer(cpk), .integer(oldV)]
                    )
                } else {
                    try conn.execute(
                        "UPDATE ZVARIANTINCOLLECTION SET ZVARIANT = ? WHERE ZCOLLECTION = ? AND ZVARIANT = ?",
                        bindings: [.integer(newV), .integer(cpk), .integer(oldV)]
                    )
                }
            }
        }
    }

    private func relinkBrokenImages(
        conn: SQLiteConnection,
        relinkable: [RelinkableImage],
        existingTables: Set<String>
    ) throws -> Int {
        // Load existing relative path locations
        let existingLocs = try conn.query("SELECT Z_PK, ZRELATIVEPATH FROM ZPATHLOCATION WHERE ZISRELATIVE = 1")
        var locPKByRelPath: [String: Int64] = [:]
        for row in existingLocs {
            if let pk = row.int64("Z_PK") {
                locPKByRelPath[row.string("ZRELATIVEPATH") ?? ""] = pk
            }
        }

        let pathLocCols = Set(try conn.query("PRAGMA table_info(ZPATHLOCATION)").compactMap { $0.string("name") })
        let hasEnt = pathLocCols.contains("Z_ENT")
        let hasOpt = pathLocCols.contains("Z_OPT")
        let defaultEnt: Int64 = (try? conn.scalarInt64("SELECT Z_ENT FROM ZPATHLOCATION LIMIT 1")) ?? 1

        var relinked = 0
        var oldToNewLocMap: [Int64: Set<Int64>] = [:]

        for item in relinkable {
            let targetLocPK: Int64
            if let existing = locPKByRelPath[item.newRelativeFolder] {
                targetLocPK = existing
            } else {
                let nextPK = (try conn.scalarInt64("SELECT COALESCE(MAX(Z_PK), 0) + 1 FROM ZPATHLOCATION")) ?? 1
                var insertCols = ["Z_PK", "ZISRELATIVE", "ZRELATIVEPATH"]
                var bindings: [SQLiteValue] = [.integer(nextPK), .integer(1), .text(item.newRelativeFolder)]
                if hasEnt {
                    insertCols.append("Z_ENT")
                    bindings.append(.integer(defaultEnt))
                }
                if hasOpt {
                    insertCols.append("Z_OPT")
                    bindings.append(.integer(1))
                }
                let placeholders = Array(repeating: "?", count: insertCols.count).joined(separator: ", ")
                try conn.execute(
                    "INSERT INTO ZPATHLOCATION (\(insertCols.joined(separator: ", "))) VALUES (\(placeholders))",
                    bindings: bindings
                )

                // Keep Core Data's Z_PRIMARYKEY in sync if present
                if existingTables.contains("Z_PRIMARYKEY") {
                    try? conn.execute(
                        "UPDATE Z_PRIMARYKEY SET Z_MAX = MAX(Z_MAX, ?) WHERE Z_NAME = 'PathLocation' OR Z_ENT = ?",
                        bindings: [.integer(nextPK), .integer(defaultEnt)]
                    )
                }

                locPKByRelPath[item.newRelativeFolder] = nextPK
                targetLocPK = nextPK
            }

            try conn.execute(
                "UPDATE ZIMAGE SET ZIMAGELOCATION = ? WHERE Z_PK = ?",
                bindings: [.integer(targetLocPK), .integer(item.imagePK)]
            )
            relinked += conn.changes()
            oldToNewLocMap[item.oldLocationPK, default: []].insert(targetLocPK)
        }

        // Update FolderCollection.ZFOLDERLOCATION when all relinked images from an old location moved to the same new location
        for (oldLocPK, newLocPKs) in oldToNewLocMap where newLocPKs.count == 1 {
            guard let newLocPK = newLocPKs.first else { continue }
            let remainingAtOld = (try conn.scalarInt64(
                "SELECT COUNT(*) FROM ZIMAGE WHERE ZIMAGELOCATION = ?",
                bindings: [.integer(oldLocPK)]
            ) ?? 0)
            if remainingAtOld == 0 {
                try conn.execute(
                    "UPDATE ZCOLLECTION SET ZFOLDERLOCATION = ? WHERE ZFOLDERLOCATION = ?",
                    bindings: [.integer(newLocPK), .integer(oldLocPK)]
                )
            }
        }

        return relinked
    }

    private func deleteUnusedLocations(conn: SQLiteConnection, candidateLocationPKs: [Int64]) throws -> Int {
        let colCols = Set(try conn.query("PRAGMA table_info(ZCOLLECTION)").compactMap { $0.string("name") })
        let locRefCols = [
            "ZFOLDERLOCATION", "ZCAPTUREDESTINATIONLOCATION", "ZPROCESSDESTINATIONLOCATION",
            "ZSELECTSDESTINATIONLOCATION", "ZTRASHDESTINATIONLOCATION"
        ].filter { colCols.contains($0) }

        var safeToDelete: [Int64] = []
        for lpk in candidateLocationPKs {
            let imgCount = try conn.scalarInt64("SELECT COUNT(*) FROM ZIMAGE WHERE ZIMAGELOCATION = ?", bindings: [.integer(lpk)]) ?? 0
            guard imgCount == 0 else { continue }

            var colCount: Int64 = 0
            for col in locRefCols {
                colCount += try conn.scalarInt64("SELECT COUNT(*) FROM ZCOLLECTION WHERE \(col) = ?", bindings: [.integer(lpk)]) ?? 0
            }
            if colCount == 0 {
                safeToDelete.append(lpk)
            }
        }
        return try deleteByInClause(conn: conn, table: "ZPATHLOCATION", column: "Z_PK", ids: safeToDelete)
    }
}
