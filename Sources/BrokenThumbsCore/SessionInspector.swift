import Foundation

public struct SessionInspector: Sendable {
    public init() {}

    private static let ignoredAdjustmentColumns: Set<String> = [
        "Z_PK",
        "Z_ENT",
        "Z_OPT",
        "ZMETADATA",
        "ZVARIANT",
        "ZLENSLCCLIGHTFALLOFFAMOUNT",
        "ZCALCULATEDDEHAZECOLOR",
        "ZDEHAZELEVELHIGH",
        "ZDEHAZELEVELLOW",
    ]

    private static let requiredTables: [String: [String]] = [
        "ZPATHLOCATION": ["Z_PK", "ZISRELATIVE", "ZRELATIVEPATH"],
        "ZIMAGE": ["Z_PK", "ZIMAGEFILENAME", "ZIMAGELOCATION"],
        "ZVARIANT": ["Z_PK", "ZIMAGE", "ZADJUSTMENTLAYER", "ZCOMBINEDSETTINGS"],
        "ZVARIANTLAYER": ["Z_PK", "ZVARIANT"],
        "ZVARIANTMETADATA": ["Z_PK", "ZLAYER"],
        "ZCOLLECTION": ["Z_PK", "Z_ENT", "ZFOLDERLOCATION"],
        "ZIMAGEINCOLLECTION": ["ZCOLLECTION", "ZIMAGE"],
        "ZVARIANTINCOLLECTION": ["ZCOLLECTION", "ZVARIANT"],
    ]

    /// Resolves either a `.cosessiondb` file or a Session folder containing one.
    public static func resolveDatabaseURL(from droppedURL: URL) throws -> (databaseURL: URL, sessionRootURL: URL) {
        let fm = FileManager.default
        let standardized = droppedURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: standardized.path, isDirectory: &isDir) else {
            throw BrokenThumbsError.notASessionDatabase("File does not exist at \(standardized.path)")
        }

        if !isDir.boolValue {
            guard standardized.pathExtension.lowercased() == "cosessiondb" else {
                throw BrokenThumbsError.notASessionDatabase("Expected a .cosessiondb file or Session folder.")
            }
            return (standardized, standardized.deletingLastPathComponent())
        }

        // Dropped a directory: look for a .cosessiondb inside
        let contents = (try? fm.contentsOfDirectory(
            at: standardized,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        let candidates = contents
            .filter { $0.pathExtension.lowercased() == "cosessiondb" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !candidates.isEmpty else {
            throw BrokenThumbsError.noSessionDatabaseFound(standardized)
        }

        let preferredName = standardized.lastPathComponent + ".cosessiondb"
        if let exact = candidates.first(where: { $0.lastPathComponent == preferredName }) {
            return (exact, standardized)
        }
        return (candidates[0], standardized)
    }

    public func audit(
        url: URL,
        migrateManualAlbums: Bool = false
    ) throws -> AuditReport {
        let (dbURL, sessionRoot) = try Self.resolveDatabaseURL(from: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let sessionName = dbURL.deletingPathExtension().lastPathComponent

        let conn = try SQLiteConnection(path: dbURL.path, mode: .readOnly)
        defer { conn.close() }

        // 1. Schema Compatibility Guard
        let tableColumns = try validateSchema(conn: conn)
        let versionInfo = readVersionInfo(conn: conn, hasVersionTable: tableColumns["ZVERSIONINFO"] != nil)
        let schemaWarning: String?
        if let compat = versionInfo.compatibleVersion, !versionInfo.isTestedVersion {
            schemaWarning = "This session uses Capture One schema \(compat) (\(versionInfo.shortDisplayVersion)), which is newer or outside the tested 15.x–16.x range."
        } else {
            schemaWarning = nil
        }

        // 2. Walk Session Disk Tree (preserving exact whitespace & case)
        let diskIndex = scanSessionDisk(sessionRoot: sessionRoot)

        // 3. Load Path Locations & Entity names
        let pathLocations = try loadPathLocations(conn: conn, columns: tableColumns["ZPATHLOCATION"] ?? [])
        let entities = loadEntities(conn: conn, hasEntitiesTable: tableColumns["ZENTITIES"] != nil)

        // 4. Load all ZIMAGE rows
        let imageCols = tableColumns["ZIMAGE"] ?? []
        let hasUUID = imageCols.contains("ZIMAGEUUID")
        let hasFileSize = imageCols.contains("ZFILE_SIZE")
        let hasExpDate = imageCols.contains("ZEXP_DATE")
        let hasSettingsModDate = imageCols.contains("ZSETTINGSMODIFICATIONDATE")

        var selectImgCols = ["Z_PK", "ZIMAGEFILENAME", "ZIMAGELOCATION"]
        if hasUUID { selectImgCols.append("ZIMAGEUUID") }
        if hasFileSize { selectImgCols.append("ZFILE_SIZE") }
        if hasExpDate { selectImgCols.append("ZEXP_DATE") }
        if hasSettingsModDate { selectImgCols.append("ZSETTINGSMODIFICATIONDATE") }

        let imageRows = try conn.query("SELECT \(selectImgCols.joined(separator: ", ")) FROM ZIMAGE")

        var imagesByPK: [Int64: ImageRecord] = [:]
        imagesByPK.reserveCapacity(imageRows.count)

        var validImagesCount = 0
        var liveImagesByKey: [ImageLocationKey: [ImageRecord]] = [:]
        var missingRelativeImages: [ImageRecord] = []
        var externalReferences: [ExternalImage] = []

        let fm = FileManager.default

        for row in imageRows {
            guard let pk = row.int64("Z_PK"),
                  let filename = row.string("ZIMAGEFILENAME"),
                  let locPK = row.int64("ZIMAGELOCATION"),
                  let loc = pathLocations[locPK]
            else { continue }

            let rec = ImageRecord(
                pk: pk,
                filename: filename,
                locationPK: locPK,
                relativeFolder: loc.relativePath,
                uuid: hasUUID ? row.string("ZIMAGEUUID") : nil,
                fileSize: hasFileSize ? row.int64("ZFILE_SIZE") : nil,
                expDate: hasExpDate ? row.double("ZEXP_DATE") : nil,
                settingsModDate: hasSettingsModDate ? row.double("ZSETTINGSMODIFICATIONDATE") : nil
            )
            imagesByPK[pk] = rec

            if !loc.isRelative {
                let fullPath = Self.resolveAbsolutePath(macRoot: loc.macRoot, relativePath: loc.relativePath, filename: filename)
                let exists = fm.fileExists(atPath: fullPath)
                externalReferences.append(ExternalImage(
                    imagePK: pk,
                    filename: filename,
                    fullPath: fullPath,
                    existsOnDisk: exists
                ))
                if exists {
                    validImagesCount += 1
                }
                continue
            }

            let fullPath = Self.resolveRelativePath(sessionRoot: sessionRoot, relativeFolder: loc.relativePath, filename: filename)
            if fm.fileExists(atPath: fullPath) {
                validImagesCount += 1
                let key = ImageLocationKey(relativeFolder: loc.relativePath, filename: filename)
                liveImagesByKey[key, default: []].append(rec)
            } else {
                missingRelativeImages.append(rec)
            }
        }

        // 5. Partition missing relative images into candidate duplicate pairs, relinkable, missing/ambiguous
        var candidateDuplicatePairs: [(old: ImageRecord, new: ImageRecord)] = []
        var relinkable: [RelinkableImage] = []
        var missingOrAmbiguous: [MissingImage] = []

        for oldImg in missingRelativeImages {
            let diskMatches = diskIndex[oldImg.filename] ?? []
            if diskMatches.isEmpty {
                missingOrAmbiguous.append(MissingImage(
                    imagePK: oldImg.pk,
                    filename: oldImg.filename,
                    expectedRelativeFolder: oldImg.relativeFolder,
                    isAmbiguous: false,
                    candidateFolders: []
                ))
            } else if diskMatches.count > 1 {
                missingOrAmbiguous.append(MissingImage(
                    imagePK: oldImg.pk,
                    filename: oldImg.filename,
                    expectedRelativeFolder: oldImg.relativeFolder,
                    isAmbiguous: true,
                    candidateFolders: diskMatches.sorted()
                ))
            } else {
                let targetFolder = diskMatches[0]
                let key = ImageLocationKey(relativeFolder: targetFolder, filename: oldImg.filename)
                if let liveCandidates = liveImagesByKey[key], let liveMatch = liveCandidates.first {
                    candidateDuplicatePairs.append((old: oldImg, new: liveMatch))
                } else {
                    relinkable.append(RelinkableImage(
                        imagePK: oldImg.pk,
                        filename: oldImg.filename,
                        oldRelativeFolder: oldImg.relativeFolder,
                        newRelativeFolder: targetFolder,
                        oldLocationPK: oldImg.locationPK
                    ))
                }
            }
        }

        // 6. Run 7-point Safety Diff on candidate duplicate pairs
        let (safeOrphans, conflicts) = try evaluateDuplicatePairs(
            pairs: candidateDuplicatePairs,
            conn: conn,
            tableColumns: tableColumns,
            sessionRoot: sessionRoot,
            migrateManualAlbums: migrateManualAlbums
        )

        // 7. Detect stale FolderCollections and stale ZPATHLOCATIONs
        let prunedImagePKs = Set(safeOrphans.map(\.oldImagePK))
        let relinkedImagePKs = Set(relinkable.map(\.imagePK))
        let (staleCollectionPKs, stalePathLocationPKs) = try detectStaleCollectionsAndLocations(
            conn: conn,
            sessionRoot: sessionRoot,
            pathLocations: pathLocations,
            entities: entities,
            prunedImagePKs: prunedImagePKs,
            relinkedImagePKs: relinkedImagePKs,
            tableColumns: tableColumns
        )

        // 8. Detect orphaned .cot thumbnails
        let orphanedThumbnails = try detectOrphanedThumbnails(
            conn: conn,
            sessionRoot: sessionRoot,
            safeOrphans: safeOrphans,
            prunedImagePKs: prunedImagePKs,
            hasVariantUUID: (tableColumns["ZVARIANT"] ?? []).contains("ZVARIANTUUID")
        )

        // 9. Build folder-level summaries
        let folderSummaries = buildFolderSummaries(safeOrphans: safeOrphans, relinkable: relinkable)

        // 10. Sync folder advisory
        let syncHint = ProcessGuard.detectSyncFolderHint(for: sessionRoot)

        return AuditReport(
            sessionName: sessionName,
            databaseURL: dbURL,
            sessionRootURL: sessionRoot,
            databaseFileSize: fileSize,
            versionInfo: versionInfo,
            totalImages: imageRows.count,
            validImages: validImagesCount,
            safeOrphans: safeOrphans,
            conflicts: conflicts,
            relinkable: relinkable,
            missingOrAmbiguous: missingOrAmbiguous,
            externalReferences: externalReferences,
            staleCollectionPKs: staleCollectionPKs.sorted(),
            stalePathLocationPKs: stalePathLocationPKs.sorted(),
            orphanedThumbnails: orphanedThumbnails,
            folderSummaries: folderSummaries,
            isInSyncFolder: syncHint != nil,
            syncFolderHint: syncHint,
            schemaWarning: schemaWarning
        )
    }

    // MARK: - Schema Validation

    private func validateSchema(conn: SQLiteConnection) throws -> [String: Set<String>] {
        let tableRows = try conn.query("SELECT name FROM sqlite_master WHERE type = 'table'")
        let existingTables = Set(tableRows.compactMap { $0.string("name") })

        var tableColumns: [String: Set<String>] = [:]
        for table in existingTables {
            let cols = try conn.query("PRAGMA table_info(\"\(table)\")")
            tableColumns[table] = Set(cols.compactMap { $0.string("name") })
        }

        for (requiredTable, requiredCols) in Self.requiredTables {
            guard let cols = tableColumns[requiredTable] else {
                throw BrokenThumbsError.schemaIncompatible("Missing required table \(requiredTable).")
            }
            for col in requiredCols where !cols.contains(col) {
                throw BrokenThumbsError.schemaIncompatible("Missing column \(requiredTable).\(col).")
            }
        }
        return tableColumns
    }

    private func readVersionInfo(conn: SQLiteConnection, hasVersionTable: Bool) -> SessionVersionInfo {
        guard hasVersionTable else {
            return SessionVersionInfo(version: nil, compatibleVersion: nil, format: nil)
        }
        guard let row = (try? conn.query("SELECT * FROM ZVERSIONINFO LIMIT 1"))?.first else {
            return SessionVersionInfo(version: nil, compatibleVersion: nil, format: nil)
        }
        return SessionVersionInfo(
            version: row.int64("ZVERSION"),
            compatibleVersion: row.int64("ZCOMPATIBLEVERSION"),
            format: row.string("ZFORMAT")
        )
    }

    // MARK: - Disk Scanner

    private func scanSessionDisk(sessionRoot: URL) -> [String: [String]] {
        let fm = FileManager.default
        var index: [String: [String]] = [:]

        let resolvedRoot = sessionRoot.resolvingSymlinksInPath()
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: []
        ) else {
            return index
        }

        let rootPath = resolvedRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        for case let fileURL as URL in enumerator {
            let resolvedFile = fileURL.resolvingSymlinksInPath()
            let name = resolvedFile.lastPathComponent
            // Skip hidden dotfiles (.DS_Store, ._*, .git, etc.)
            if name.hasPrefix(".") {
                if (try? resolvedFile.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    enumerator.skipDescendants()
                }
                continue
            }

            let values = try? resolvedFile.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true {
                if name == "CaptureOne" {
                    enumerator.skipDescendants()
                }
                continue
            }

            // Skip *.cosessiondb*
            if name.contains(".cosessiondb") {
                continue
            }

            let parentPath = resolvedFile.deletingLastPathComponent().path
            let relFolder: String
            if parentPath == rootPath {
                relFolder = ""
            } else if parentPath.hasPrefix(rootPrefix) {
                relFolder = String(parentPath.dropFirst(rootPrefix.count))
            } else {
                continue
            }

            index[name, default: []].append(relFolder)
        }

        return index
    }

    // MARK: - Path & Entity Loading

    private func loadPathLocations(conn: SQLiteConnection, columns: Set<String>) throws -> [Int64: PathLocationRecord] {
        let hasMacRoot = columns.contains("ZMACROOT")
        let sql = hasMacRoot
            ? "SELECT Z_PK, ZISRELATIVE, ZRELATIVEPATH, ZMACROOT FROM ZPATHLOCATION"
            : "SELECT Z_PK, ZISRELATIVE, ZRELATIVEPATH FROM ZPATHLOCATION"

        let rows = try conn.query(sql)
        var map: [Int64: PathLocationRecord] = [:]
        map.reserveCapacity(rows.count)
        for r in rows {
            guard let pk = r.int64("Z_PK") else { continue }
            let isRel = (r.int64("ZISRELATIVE") ?? 0) != 0
            // Preserve exact whitespace and case! Never trim ZRELATIVEPATH.
            let rel = r.string("ZRELATIVEPATH") ?? ""
            let macRoot = hasMacRoot ? (r.string("ZMACROOT") ?? "/") : "/"
            map[pk] = PathLocationRecord(pk: pk, isRelative: isRel, relativePath: rel, macRoot: macRoot)
        }
        return map
    }

    private func loadEntities(conn: SQLiteConnection, hasEntitiesTable: Bool) -> [Int64: String] {
        guard hasEntitiesTable else { return [:] }
        guard let rows = try? conn.query("SELECT Z_ENT, ZNAME FROM ZENTITIES") else { return [:] }
        var map: [Int64: String] = [:]
        for r in rows {
            if let ent = r.int64("Z_ENT"), let name = r.string("ZNAME") {
                map[ent] = name
            }
        }
        return map
    }

    // MARK: - Safety Diff

    private func evaluateDuplicatePairs(
        pairs: [(old: ImageRecord, new: ImageRecord)],
        conn: SQLiteConnection,
        tableColumns: [String: Set<String>],
        sessionRoot: URL,
        migrateManualAlbums: Bool
    ) throws -> ([OrphanDuplicatePair], [ConflictDuplicatePair]) {
        guard !pairs.isEmpty else { return ([], []) }

        let allImagePKs = Set(pairs.flatMap { [$0.old.pk, $0.new.pk] })
        let variantCols = tableColumns["ZVARIANT"] ?? []
        let metaCols = tableColumns["ZVARIANTMETADATA"] ?? []
        let layerCols = tableColumns["ZVARIANTLAYER"] ?? []

        // Load variants for all candidate images
        let variantsByImage = try loadVariants(conn: conn, imagePKs: allImagePKs, variantCols: variantCols)
        let allVariantPKs = Set(variantsByImage.values.flatMap { $0.map(\.pk) })

        // Load combined metadata, layer counts, adjustment layers, retouching counts, album links, process history
        let combinedLayerPKs = Set(variantsByImage.values.flatMap { $0.compactMap(\.combinedLayerPK) })
        let adjustmentLayerPKs = Set(variantsByImage.values.flatMap { $0.compactMap(\.adjustmentLayerPK) })

        let metaCompareCols = Self.metadataCompareColumns(available: metaCols)
        let metadataByLayer = try loadMetadata(conn: conn, layerPKs: combinedLayerPKs, columns: metaCompareCols)

        let layerCounts = try loadCountsByVariant(conn: conn, table: "ZVARIANTLAYER", column: "ZVARIANT", variantPKs: allVariantPKs)

        let retouchCounts: [Int64: Int]
        if tableColumns["ZRETOUCHINGLAYER"]?.contains("ZVARIANT") == true {
            retouchCounts = try loadCountsByVariant(conn: conn, table: "ZRETOUCHINGLAYER", column: "ZVARIANT", variantPKs: allVariantPKs)
        } else {
            retouchCounts = [:]
        }

        let adjCompareCols = layerCols.subtracting(Self.ignoredAdjustmentColumns).sorted()
        let adjustmentData = try loadAdjustmentLayers(conn: conn, layerPKs: adjustmentLayerPKs, columns: adjCompareCols)

        let albumCounts = try loadCountsByVariant(conn: conn, table: "ZVARIANTINCOLLECTION", column: "ZVARIANT", variantPKs: allVariantPKs)

        let processHistoryCounts: [Int64: Int]
        if tableColumns["ZPROCESSHISTORY"]?.contains("ZVARIANT") == true {
            processHistoryCounts = try loadCountsByVariant(conn: conn, table: "ZPROCESSHISTORY", column: "ZVARIANT", variantPKs: allVariantPKs)
        } else {
            processHistoryCounts = [:]
        }

        var safe: [OrphanDuplicatePair] = []
        var conflicts: [ConflictDuplicatePair] = []

        for (oldImg, newImg) in pairs {
            var reasons: [String] = []

            // Identity sanity check
            if let oldUUID = oldImg.uuid, let newUUID = newImg.uuid, !oldUUID.isEmpty, !newUUID.isEmpty, oldUUID != newUUID {
                reasons.append("Different image UUID")
            }
            if let oldSize = oldImg.fileSize, let newSize = newImg.fileSize, oldSize > 0, newSize > 0, oldSize != newSize {
                reasons.append("Different file size")
            }
            if let oldExp = oldImg.expDate, let newExp = newImg.expDate, abs(oldExp - newExp) > 1.0 {
                reasons.append("Different capture timestamp")
            }

            let oldVars = variantsByImage[oldImg.pk] ?? []
            let newVars = variantsByImage[newImg.pk] ?? []

            // 1. Variant count
            if oldVars.count != newVars.count {
                reasons.append("Different variant count (\(oldVars.count) vs \(newVars.count))")
            }

            var variantMapping: [Int64: Int64] = [:]
            var hasManualAlbums = false

            if oldVars.count == newVars.count && !oldVars.isEmpty {
                let matchedPairs = matchVariants(oldVars: oldVars, newVars: newVars)

                for (ov, nv) in matchedPairs {
                    variantMapping[ov.pk] = nv.pk

                    // 2. Metadata (rating, color tag, label, IPTC/keywords)
                    let oldMeta = ov.combinedLayerPK.flatMap { metadataByLayer[$0] } ?? [:]
                    let newMeta = nv.combinedLayerPK.flatMap { metadataByLayer[$0] } ?? [:]
                    for col in metaCompareCols {
                        let oVal = normalizeMetaValue(oldMeta[col] ?? .null)
                        let nVal = normalizeMetaValue(newMeta[col] ?? .null)
                        if oVal != nVal {
                            reasons.append(Self.humanLabelForMetadataDiff(col))
                            break
                        }
                    }

                    // 3. Layer count
                    let oLayerCnt = layerCounts[ov.pk] ?? 0
                    let nLayerCnt = layerCounts[nv.pk] ?? 0
                    if oLayerCnt != nLayerCnt {
                        reasons.append("Different local adjustment layer count (\(oLayerCnt) vs \(nLayerCnt))")
                    }

                    // 4. Retouching layer count
                    let oRetouch = retouchCounts[ov.pk] ?? 0
                    let nRetouch = retouchCounts[nv.pk] ?? 0
                    if oRetouch > 0 && oRetouch != nRetouch {
                        reasons.append("Unique retouching layers on old copy (\(oRetouch) vs \(nRetouch))")
                    }

                    // 5. Adjustment layer columns
                    if !adjCompareCols.isEmpty {
                        let oAdj = ov.adjustmentLayerPK.flatMap { adjustmentData[$0] } ?? [:]
                        let nAdj = nv.adjustmentLayerPK.flatMap { adjustmentData[$0] } ?? [:]
                        for col in adjCompareCols {
                            if (oAdj[col] ?? .null) != (nAdj[col] ?? .null) {
                                reasons.append("Differing adjustments (\(col))")
                                break
                            }
                        }
                    }

                    // 6. Manual albums & process history
                    let oAlbums = albumCounts[ov.pk] ?? 0
                    if oAlbums > 0 {
                        hasManualAlbums = true
                        if !migrateManualAlbums {
                            reasons.append("In \(oAlbums) manual album(s)")
                        }
                    }
                    let oProc = processHistoryCounts[ov.pk] ?? 0
                    let nProc = processHistoryCounts[nv.pk] ?? 0
                    if oProc > nProc {
                        reasons.append("Has unique process history (\(oProc) vs \(nProc))")
                    }
                }
            }

            // 7. Settings modification date / .cos sidecar check
            if let oldMod = oldImg.settingsModDate, let newMod = newImg.settingsModDate, oldMod > newMod + 1.0 {
                // Allow if .cos sidecar UUID matches one of the live variant UUIDs
                let newUUIDs = Set(newVars.compactMap(\.uuid).filter { !$0.isEmpty })
                if !cosSidecarMatchesAnyUUID(
                    sessionRoot: sessionRoot,
                    relativeFolder: newImg.relativeFolder,
                    filename: newImg.filename,
                    uuids: newUUIDs
                ) {
                    reasons.append("Old record has newer settings timestamp")
                }
            }

            if reasons.isEmpty {
                safe.append(OrphanDuplicatePair(
                    oldImagePK: oldImg.pk,
                    newImagePK: newImg.pk,
                    filename: oldImg.filename,
                    oldRelativeFolder: oldImg.relativeFolder,
                    newRelativeFolder: newImg.relativeFolder,
                    oldLocationPK: oldImg.locationPK,
                    newLocationPK: newImg.locationPK,
                    variantMapping: variantMapping,
                    oldVariantUUIDs: oldVars.compactMap(\.uuid),
                    hasManualAlbumLinks: hasManualAlbums
                ))
            } else {
                // Deduplicate reasons preserving order
                var seen: Set<String> = []
                let uniqueReasons = reasons.filter { seen.insert($0).inserted }
                conflicts.append(ConflictDuplicatePair(
                    oldImagePK: oldImg.pk,
                    newImagePK: newImg.pk,
                    filename: oldImg.filename,
                    oldRelativeFolder: oldImg.relativeFolder,
                    newRelativeFolder: newImg.relativeFolder,
                    reasons: uniqueReasons
                ))
            }
        }

        return (safe, conflicts)
    }

    private func matchVariants(oldVars: [VariantRecord], newVars: [VariantRecord]) -> [(VariantRecord, VariantRecord)] {
        var remainingNew = newVars
        var result: [(VariantRecord, VariantRecord)] = []

        // First match by exact UUID
        var unmatchedOld: [VariantRecord] = []
        for ov in oldVars {
            if let uuid = ov.uuid, !uuid.isEmpty,
               let idx = remainingNew.firstIndex(where: { $0.uuid == uuid }) {
                result.append((ov, remainingNew.remove(at: idx)))
            } else {
                unmatchedOld.append(ov)
            }
        }

        // Next match by ZINDEX / sorted order
        let sortedOld = unmatchedOld.sorted { ($0.index, $0.pk) < ($1.index, $1.pk) }
        let sortedNew = remainingNew.sorted { ($0.index, $0.pk) < ($1.index, $1.pk) }
        for (ov, nv) in zip(sortedOld, sortedNew) {
            result.append((ov, nv))
        }
        return result
    }

    private static func metadataCompareColumns(available: Set<String>) -> [String] {
        let base = [
            "ZBASIC_RATING",
            "ZCOLOR_TAG_INDEX",
            "ZBASIC_LABEL",
            "ZCONTENT_KEYWORDS",
            "ZCONTENT_DESCRIPTION",
            "ZCONTENT_HEADLINE",
            "ZCONTENT_CATEGORY",
        ]
        var cols = base.filter { available.contains($0) }
        let extra = available.filter { $0.hasPrefix("ZIPTC_") && !cols.contains($0) }.sorted()
        cols.append(contentsOf: extra)
        return cols
    }

    private func normalizeMetaValue(_ value: SQLiteValue) -> SQLiteValue {
        switch value {
        case .text(let s) where s.isEmpty:
            return .null
        case .integer(0):
            return .integer(0)
        default:
            return value
        }
    }

    private static func humanLabelForMetadataDiff(_ column: String) -> String {
        switch column {
        case "ZBASIC_RATING": return "Different star rating"
        case "ZCOLOR_TAG_INDEX": return "Different color tag"
        case "ZBASIC_LABEL": return "Different label"
        case "ZCONTENT_KEYWORDS": return "Different keywords"
        case "ZCONTENT_DESCRIPTION": return "Different description"
        default: return "Different metadata (\(column))"
        }
    }

    private func cosSidecarMatchesAnyUUID(
        sessionRoot: URL,
        relativeFolder: String,
        filename: String,
        uuids: Set<String>
    ) -> Bool {
        guard !uuids.isEmpty else { return false }
        let folderURL = relativeFolder.isEmpty
            ? sessionRoot
            : sessionRoot.appendingPathComponent(relativeFolder, isDirectory: true)
        let c1Dir = folderURL.appendingPathComponent("CaptureOne", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: c1Dir, includingPropertiesForKeys: nil) else {
            return false
        }
        for dir in entries where dir.lastPathComponent.hasPrefix("Settings") {
            let cosURL = dir.appendingPathComponent(filename + ".cos")
            if let text = try? String(contentsOf: cosURL, encoding: .utf8) {
                for uuid in uuids where text.localizedCaseInsensitiveContains(uuid) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Stale Collections & Locations

    private func detectStaleCollectionsAndLocations(
        conn: SQLiteConnection,
        sessionRoot: URL,
        pathLocations: [Int64: PathLocationRecord],
        entities: [Int64: String],
        prunedImagePKs: Set<Int64>,
        relinkedImagePKs: Set<Int64>,
        tableColumns: [String: Set<String>]
    ) throws -> (staleCollections: [Int64], staleLocations: [Int64]) {
        let fm = FileManager.default

        let collections = try conn.query("SELECT Z_PK, Z_ENT, ZFOLDERLOCATION FROM ZCOLLECTION")
        let imgInColRows = try conn.query("SELECT ZCOLLECTION, ZIMAGE FROM ZIMAGEINCOLLECTION")

        var imagesPerCollection: [Int64: Set<Int64>] = [:]
        for row in imgInColRows {
            if let cpk = row.int64("ZCOLLECTION"), let ipk = row.int64("ZIMAGE") {
                imagesPerCollection[cpk, default: []].insert(ipk)
            }
        }

        // Check special ZCOLLECTION references (ZPARENT, etc.) so we never delete a referenced parent
        let colTableCols = tableColumns["ZCOLLECTION"] ?? []
        let refColNames = [
            "ZPARENT", "ZCAPTURECOLLECTION", "ZMOVETOCOLLECTION", "ZPROCESSCOLLECTION",
            "ZPROJECT", "ZTRASHCOLLECTION", "ZALLIMAGESCOLLECTION",
            "ZLASTCAPTURESCOLLECTION", "ZLASTIMPORTSCOLLECTION"
        ].filter { colTableCols.contains($0) }

        var referencedCollectionPKs: Set<Int64> = []
        if !refColNames.isEmpty {
            let refRows = try conn.query("SELECT \(refColNames.joined(separator: ", ")) FROM ZCOLLECTION")
            for row in refRows {
                for name in refColNames {
                    if let refPK = row.int64(name) {
                        referencedCollectionPKs.insert(refPK)
                    }
                }
            }
        }

        var staleCollections: Set<Int64> = []
        for col in collections {
            guard let cpk = col.int64("Z_PK"), let ent = col.int64("Z_ENT") else { continue }
            let entName = entities[ent]
            let isFolderCollection = (entName == "FolderCollection") || (entName == nil && ent == 3)
            guard isFolderCollection else { continue }
            guard !referencedCollectionPKs.contains(cpk) else { continue }

            let memberImages = imagesPerCollection[cpk] ?? []
            let remainingImages = memberImages.subtracting(prunedImagePKs)
            guard remainingImages.isEmpty else { continue }

            let locPK = col.int64("ZFOLDERLOCATION")
            let folderMissingOnDisk: Bool
            if let locPK, let loc = pathLocations[locPK], loc.isRelative {
                let folderPath = Self.resolveRelativePath(sessionRoot: sessionRoot, relativeFolder: loc.relativePath, filename: nil)
                folderMissingOnDisk = !fm.fileExists(atPath: folderPath)
            } else {
                folderMissingOnDisk = false
            }

            let hadOnlyPrunedImages = !memberImages.isEmpty && remainingImages.isEmpty
            if folderMissingOnDisk || hadOnlyPrunedImages {
                staleCollections.insert(cpk)
            }
        }

        // Now find stale ZPATHLOCATIONs that will have 0 remaining ZIMAGE and 0 remaining ZCOLLECTION references
        let allImages = try conn.query("SELECT Z_PK, ZIMAGELOCATION FROM ZIMAGE")
        var remainingImageLocs: Set<Int64> = []
        for row in allImages {
            guard let ipk = row.int64("Z_PK"), let locPK = row.int64("ZIMAGELOCATION") else { continue }
            if prunedImagePKs.contains(ipk) || relinkedImagePKs.contains(ipk) { continue }
            remainingImageLocs.insert(locPK)
        }

        let locRefCols = [
            "ZFOLDERLOCATION", "ZCAPTUREDESTINATIONLOCATION", "ZPROCESSDESTINATIONLOCATION",
            "ZSELECTSDESTINATIONLOCATION", "ZTRASHDESTINATIONLOCATION"
        ].filter { colTableCols.contains($0) }

        var remainingCollectionLocs: Set<Int64> = []
        if !locRefCols.isEmpty {
            let colLocRows = try conn.query("SELECT Z_PK, \(locRefCols.joined(separator: ", ")) FROM ZCOLLECTION")
            for row in colLocRows {
                guard let cpk = row.int64("Z_PK") else { continue }
                if staleCollections.contains(cpk) { continue }
                for colName in locRefCols {
                    if let lpk = row.int64(colName) {
                        remainingCollectionLocs.insert(lpk)
                    }
                }
            }
        }

        var staleLocations: [Int64] = []
        for (lpk, loc) in pathLocations {
            guard loc.isRelative else { continue }
            guard !remainingImageLocs.contains(lpk) && !remainingCollectionLocs.contains(lpk) else { continue }
            let folderPath = Self.resolveRelativePath(sessionRoot: sessionRoot, relativeFolder: loc.relativePath, filename: nil)
            if !fm.fileExists(atPath: folderPath) {
                staleLocations.append(lpk)
            }
        }

        return (Array(staleCollections), staleLocations)
    }

    // MARK: - Orphaned .cot Thumbnails

    private func detectOrphanedThumbnails(
        conn: SQLiteConnection,
        sessionRoot: URL,
        safeOrphans: [OrphanDuplicatePair],
        prunedImagePKs: Set<Int64>,
        hasVariantUUID: Bool
    ) throws -> [URL] {
        guard hasVariantUUID, !safeOrphans.isEmpty else { return [] }

        let prunedUUIDs = Set(safeOrphans.flatMap(\.oldVariantUUIDs).map { $0.lowercased() }.filter { !$0.isEmpty })
        guard !prunedUUIDs.isEmpty else { return [] }

        // Collect all remaining live variant UUIDs so we never touch a thumbnail still in use
        let varRows = try conn.query("SELECT ZIMAGE, ZVARIANTUUID FROM ZVARIANT WHERE ZVARIANTUUID IS NOT NULL")
        var liveUUIDs: Set<String> = []
        for row in varRows {
            guard let imgPK = row.int64("ZIMAGE"), !prunedImagePKs.contains(imgPK) else { continue }
            if let uuid = row.string("ZVARIANTUUID"), !uuid.isEmpty {
                liveUUIDs.insert(uuid.lowercased())
            }
        }

        let targetUUIDs = prunedUUIDs.subtracting(liveUUIDs)
        guard !targetUUIDs.isEmpty else { return [] }

        // Scan thumbnails inside the folders of the live counterparts
        let candidateFolders = Set(safeOrphans.map(\.newRelativeFolder))
        let fm = FileManager.default
        var matchedURLs: [URL] = []

        for relFolder in candidateFolders {
            let folderURL = relFolder.isEmpty
                ? sessionRoot
                : sessionRoot.appendingPathComponent(relFolder, isDirectory: true)
            let thumbDir = folderURL
                .appendingPathComponent("CaptureOne", isDirectory: true)
                .appendingPathComponent("Cache", isDirectory: true)
                .appendingPathComponent("Thumbnails", isDirectory: true)

            guard let files = try? fm.contentsOfDirectory(at: thumbDir, includingPropertiesForKeys: nil) else {
                continue
            }

            for file in files where file.pathExtension.lowercased() == "cot" {
                let name = file.lastPathComponent.lowercased()
                // Format: <Filename>.[<lowercase-ZVARIANTUUID>].cot
                if let openBracket = name.lastIndex(of: "["),
                   let closeBracket = name.lastIndex(of: "]"),
                   openBracket < closeBracket {
                    let embeddedUUID = String(name[name.index(after: openBracket)..<closeBracket])
                    if targetUUIDs.contains(embeddedUUID) {
                        matchedURLs.append(file)
                    }
                }
            }
        }

        return matchedURLs.sorted { $0.path < $1.path }
    }

    // MARK: - Batch Query Helpers

    private func loadVariants(
        conn: SQLiteConnection,
        imagePKs: Set<Int64>,
        variantCols: Set<String>
    ) throws -> [Int64: [VariantRecord]] {
        let hasUUID = variantCols.contains("ZVARIANTUUID")
        let hasIndex = variantCols.contains("ZINDEX")
        var cols = ["Z_PK", "ZIMAGE", "ZADJUSTMENTLAYER", "ZCOMBINEDSETTINGS"]
        if hasUUID { cols.append("ZVARIANTUUID") }
        if hasIndex { cols.append("ZINDEX") }

        var byImage: [Int64: [VariantRecord]] = [:]
        for chunk in chunked(Array(imagePKs), size: 500) {
            let inClause = chunk.map(String.init).joined(separator: ",")
            let rows = try conn.query("SELECT \(cols.joined(separator: ", ")) FROM ZVARIANT WHERE ZIMAGE IN (\(inClause))")
            for r in rows {
                guard let pk = r.int64("Z_PK"), let imgPK = r.int64("ZIMAGE") else { continue }
                let rec = VariantRecord(
                    pk: pk,
                    imagePK: imgPK,
                    uuid: hasUUID ? r.string("ZVARIANTUUID") : nil,
                    index: hasIndex ? (r.int64("ZINDEX") ?? 0) : 0,
                    adjustmentLayerPK: r.int64("ZADJUSTMENTLAYER"),
                    combinedLayerPK: r.int64("ZCOMBINEDSETTINGS")
                )
                byImage[imgPK, default: []].append(rec)
            }
        }
        return byImage
    }

    private func loadMetadata(
        conn: SQLiteConnection,
        layerPKs: Set<Int64>,
        columns: [String]
    ) throws -> [Int64: [String: SQLiteValue]] {
        guard !layerPKs.isEmpty, !columns.isEmpty else { return [:] }
        var map: [Int64: [String: SQLiteValue]] = [:]
        let selectCols = (["ZLAYER"] + columns).joined(separator: ", ")
        for chunk in chunked(Array(layerPKs), size: 500) {
            let inClause = chunk.map(String.init).joined(separator: ",")
            let rows = try conn.query("SELECT \(selectCols) FROM ZVARIANTMETADATA WHERE ZLAYER IN (\(inClause))")
            for r in rows {
                guard let lpk = r.int64("ZLAYER") else { continue }
                var dict: [String: SQLiteValue] = [:]
                for col in columns { dict[col] = r[col] }
                map[lpk] = dict
            }
        }
        return map
    }

    private func loadAdjustmentLayers(
        conn: SQLiteConnection,
        layerPKs: Set<Int64>,
        columns: [String]
    ) throws -> [Int64: [String: SQLiteValue]] {
        guard !layerPKs.isEmpty, !columns.isEmpty else { return [:] }
        var map: [Int64: [String: SQLiteValue]] = [:]
        let selectCols = (["Z_PK"] + columns).joined(separator: ", ")
        for chunk in chunked(Array(layerPKs), size: 500) {
            let inClause = chunk.map(String.init).joined(separator: ",")
            let rows = try conn.query("SELECT \(selectCols) FROM ZVARIANTLAYER WHERE Z_PK IN (\(inClause))")
            for r in rows {
                guard let lpk = r.int64("Z_PK") else { continue }
                var dict: [String: SQLiteValue] = [:]
                for col in columns { dict[col] = r[col] }
                map[lpk] = dict
            }
        }
        return map
    }

    private func loadCountsByVariant(
        conn: SQLiteConnection,
        table: String,
        column: String,
        variantPKs: Set<Int64>
    ) throws -> [Int64: Int] {
        guard !variantPKs.isEmpty else { return [:] }
        var counts: [Int64: Int] = [:]
        for chunk in chunked(Array(variantPKs), size: 500) {
            let inClause = chunk.map(String.init).joined(separator: ",")
            let rows = try conn.query("SELECT \(column), COUNT(*) AS cnt FROM \(table) WHERE \(column) IN (\(inClause)) GROUP BY \(column)")
            for r in rows {
                if let vpk = r.int64(column), let cnt = r.int("cnt") {
                    counts[vpk] = cnt
                }
            }
        }
        return counts
    }

    private func buildFolderSummaries(
        safeOrphans: [OrphanDuplicatePair],
        relinkable: [RelinkableImage]
    ) -> [FolderChangeSummary] {
        struct GroupKey: Hashable {
            let kind: FolderChangeSummary.Kind
            let oldFolder: String
            let newFolder: String
        }

        var counts: [GroupKey: Int] = [:]
        for item in safeOrphans {
            let key = GroupKey(kind: .duplicateOrphans, oldFolder: item.oldRelativeFolder, newFolder: item.newRelativeFolder)
            counts[key, default: 0] += 1
        }
        for item in relinkable {
            let key = GroupKey(kind: .relinkable, oldFolder: item.oldRelativeFolder, newFolder: item.newRelativeFolder)
            counts[key, default: 0] += 1
        }

        return counts.map { key, count in
            FolderChangeSummary(
                kind: key.kind,
                oldRelativeFolder: key.oldFolder,
                newRelativeFolder: key.newFolder,
                imageCount: count
            )
        }
        .sorted {
            if $0.imageCount != $1.imageCount { return $0.imageCount > $1.imageCount }
            return $0.oldRelativeFolder < $1.oldRelativeFolder
        }
    }

    // MARK: - Path Resolution Helpers

    static func resolveRelativePath(sessionRoot: URL, relativeFolder: String, filename: String?) -> String {
        var url = sessionRoot
        if !relativeFolder.isEmpty {
            for component in relativeFolder.split(separator: "/", omittingEmptySubsequences: true) {
                url = url.appendingPathComponent(String(component), isDirectory: true)
            }
        }
        if let filename {
            url = url.appendingPathComponent(filename, isDirectory: false)
        }
        return url.path
    }

    static func resolveAbsolutePath(macRoot: String, relativePath: String, filename: String) -> String {
        let base = macRoot.isEmpty ? "/" : macRoot
        var url = URL(fileURLWithPath: base, isDirectory: true)
        if !relativePath.isEmpty {
            for component in relativePath.split(separator: "/", omittingEmptySubsequences: true) {
                url = url.appendingPathComponent(String(component), isDirectory: true)
            }
        }
        url = url.appendingPathComponent(filename, isDirectory: false)
        return url.path
    }
}

// MARK: - Internal Records

private struct PathLocationRecord {
    let pk: Int64
    let isRelative: Bool
    let relativePath: String
    let macRoot: String
}

private struct ImageRecord {
    let pk: Int64
    let filename: String
    let locationPK: Int64
    let relativeFolder: String
    let uuid: String?
    let fileSize: Int64?
    let expDate: Double?
    let settingsModDate: Double?
}

private struct VariantRecord {
    let pk: Int64
    let imagePK: Int64
    let uuid: String?
    let index: Int64
    let adjustmentLayerPK: Int64?
    let combinedLayerPK: Int64?
}

private struct ImageLocationKey: Hashable {
    let relativeFolder: String
    let filename: String
}

func chunked<T>(_ items: [T], size: Int) -> [[T]] {
    guard size > 0, !items.isEmpty else { return [] }
    var result: [[T]] = []
    var start = 0
    while start < items.count {
        let end = min(start + size, items.count)
        result.append(Array(items[start..<end]))
        start = end
    }
    return result
}
