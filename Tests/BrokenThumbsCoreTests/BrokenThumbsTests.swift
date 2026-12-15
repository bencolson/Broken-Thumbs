import CryptoKit
import Foundation
import Testing
@testable import BrokenThumbsCore

// MARK: - Deterministic Capture One Session Fixture Generator

struct SessionFixture {
    let rootURL: URL
    let dbURL: URL
    let backupRootURL: URL

    init(name: String = "TestSession") throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrokenThumbsTests-\(UUID().uuidString)", isDirectory: true)
        self.rootURL = base.appendingPathComponent(name, isDirectory: true)
        self.dbURL = rootURL.appendingPathComponent("\(name).cosessiondb")
        self.backupRootURL = base.appendingPathComponent("Backups", isDirectory: true)

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backupRootURL, withIntermediateDirectories: true)

        let conn = try SQLiteConnection(path: dbURL.path, mode: .readWriteCreate)
        defer { conn.close() }

        try conn.executeBatch("""
            PRAGMA foreign_keys = ON;

            CREATE TABLE ZVERSIONINFO (
                Z_PK INTEGER PRIMARY KEY,
                ZVERSION INTEGER,
                ZCOMPATIBLEVERSION INTEGER,
                ZFORMAT TEXT
            );
            INSERT INTO ZVERSIONINFO VALUES (1, 160800, 160800, '16.8.1.5 Studio Mac');

            CREATE TABLE ZENTITIES (
                Z_ENT INTEGER PRIMARY KEY,
                ZNAME TEXT
            );
            INSERT INTO ZENTITIES VALUES (2, 'AlbumCollection');
            INSERT INTO ZENTITIES VALUES (3, 'FolderCollection');
            INSERT INTO ZENTITIES VALUES (4, 'TempFolderCollection');
            INSERT INTO ZENTITIES VALUES (5, 'SmartCollection');
            INSERT INTO ZENTITIES VALUES (52, 'SessionFolderCollection');

            CREATE TABLE Z_PRIMARYKEY (
                Z_ENT INTEGER PRIMARY KEY,
                Z_NAME TEXT,
                Z_MAX INTEGER
            );
            INSERT INTO Z_PRIMARYKEY VALUES (1, 'PathLocation', 100);

            CREATE TABLE ZPATHLOCATION (
                Z_PK INTEGER PRIMARY KEY,
                Z_ENT INTEGER DEFAULT 1,
                Z_OPT INTEGER DEFAULT 1,
                ZISRELATIVE INTEGER NOT NULL,
                ZRELATIVEPATH TEXT,
                ZMACROOT TEXT
            );

            CREATE TABLE ZIMAGE (
                Z_PK INTEGER PRIMARY KEY,
                ZIMAGEFILENAME TEXT NOT NULL,
                ZIMAGEUUID TEXT,
                ZIMAGELOCATION INTEGER NOT NULL REFERENCES ZPATHLOCATION(Z_PK),
                ZFILE_SIZE INTEGER,
                ZEXP_DATE REAL,
                ZSETTINGSMODIFICATIONDATE REAL
            );

            CREATE TABLE ZVARIANT (
                Z_PK INTEGER PRIMARY KEY,
                ZIMAGE INTEGER NOT NULL REFERENCES ZIMAGE(Z_PK),
                ZVARIANTUUID TEXT,
                ZINDEX INTEGER DEFAULT 0,
                ZADJUSTMENTLAYER INTEGER,
                ZDEFAULTLAYER INTEGER,
                ZCOMBINEDSETTINGS INTEGER
            );

            CREATE TABLE ZVARIANTLAYER (
                Z_PK INTEGER PRIMARY KEY,
                ZVARIANT INTEGER NOT NULL REFERENCES ZVARIANT(Z_PK),
                ZEXPOSURE REAL DEFAULT 0.0,
                ZLENSLCCLIGHTFALLOFFAMOUNT REAL DEFAULT 0.0
            );

            CREATE TABLE ZVARIANTMETADATA (
                Z_PK INTEGER PRIMARY KEY,
                ZLAYER INTEGER NOT NULL REFERENCES ZVARIANTLAYER(Z_PK),
                ZBASIC_RATING INTEGER DEFAULT 0,
                ZCOLOR_TAG_INDEX INTEGER DEFAULT -1,
                ZBASIC_LABEL TEXT,
                ZCONTENT_KEYWORDS TEXT,
                ZCONTENT_DESCRIPTION TEXT
            );

            CREATE TABLE ZRETOUCHINGLAYER (
                Z_PK INTEGER PRIMARY KEY,
                ZVARIANT INTEGER NOT NULL REFERENCES ZVARIANT(Z_PK)
            );

            CREATE TABLE ZCOLLECTION (
                Z_PK INTEGER PRIMARY KEY,
                Z_ENT INTEGER NOT NULL,
                ZNAME TEXT,
                ZPARENT INTEGER,
                ZFOLDERLOCATION INTEGER REFERENCES ZPATHLOCATION(Z_PK),
                ZPRIMARYVARIANT INTEGER REFERENCES ZVARIANT(Z_PK),
                ZLASTCAPTUREDIMAGE INTEGER REFERENCES ZIMAGE(Z_PK)
            );

            CREATE TABLE ZIMAGEINCOLLECTION (
                ZCOLLECTION INTEGER NOT NULL REFERENCES ZCOLLECTION(Z_PK),
                ZIMAGE INTEGER NOT NULL REFERENCES ZIMAGE(Z_PK),
                PRIMARY KEY (ZCOLLECTION, ZIMAGE)
            );

            CREATE TABLE ZIMAGEINCOLLECTIONPROPERTIES (
                Z_PK INTEGER PRIMARY KEY,
                ZCOLLECTION INTEGER NOT NULL REFERENCES ZCOLLECTION(Z_PK),
                ZIMAGE INTEGER NOT NULL REFERENCES ZIMAGE(Z_PK)
            );

            CREATE TABLE ZVARIANTINCOLLECTION (
                ZCOLLECTION INTEGER NOT NULL REFERENCES ZCOLLECTION(Z_PK),
                ZVARIANT INTEGER NOT NULL REFERENCES ZVARIANT(Z_PK),
                PRIMARY KEY (ZCOLLECTION, ZVARIANT)
            );

            CREATE TABLE ZSELECTEDVARIANTS (
                ZSELECTEDINCOLLECTIONS INTEGER NOT NULL REFERENCES ZCOLLECTION(Z_PK),
                ZSELECTEDVARIANTS INTEGER NOT NULL REFERENCES ZVARIANT(Z_PK),
                PRIMARY KEY (ZSELECTEDINCOLLECTIONS, ZSELECTEDVARIANTS)
            );

            CREATE TABLE ZPROCESSHISTORY (
                Z_PK INTEGER PRIMARY KEY,
                ZVARIANT INTEGER NOT NULL REFERENCES ZVARIANT(Z_PK)
            );
        """)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL.deletingLastPathComponent())
    }

    func createDiskFile(relativeFolder: String, filename: String, content: String = "RAWDATA") throws {
        var dir = rootURL
        if !relativeFolder.isEmpty {
            for comp in relativeFolder.split(separator: "/", omittingEmptySubsequences: true) {
                dir = dir.appendingPathComponent(String(comp), isDirectory: true)
            }
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(filename)
        try content.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    func withDB(_ body: (SQLiteConnection) throws -> Void) throws {
        let conn = try SQLiteConnection(path: dbURL.path, mode: .readWrite)
        defer { conn.close() }
        try conn.execute("PRAGMA foreign_keys = ON;")
        try body(conn)
    }

    func addLocation(
        _ conn: SQLiteConnection,
        pk: Int64,
        isRelative: Bool = true,
        relativePath: String,
        macRoot: String? = nil
    ) throws {
        try conn.execute(
            "INSERT INTO ZPATHLOCATION (Z_PK, ZISRELATIVE, ZRELATIVEPATH, ZMACROOT) VALUES (?, ?, ?, ?)",
            bindings: [
                .integer(pk),
                .integer(isRelative ? 1 : 0),
                .text(relativePath),
                macRoot.map(SQLiteValue.text) ?? .null
            ]
        )
    }

    func addImageWithVariant(
        _ conn: SQLiteConnection,
        imagePK: Int64,
        variantPK: Int64,
        filename: String,
        imageUUID: String,
        variantUUID: String,
        locationPK: Int64,
        rating: Int64 = 0,
        colorTag: Int64 = -1,
        exposure: Double = 0.0,
        lensFalloffNoise: Double = 0.0,
        settingsModDate: Double = 1000.0,
        collectionPK: Int64? = nil
    ) throws {
        let defLayer = variantPK * 10 + 1
        let adjLayer = variantPK * 10 + 2
        let combLayer = variantPK * 10 + 3

        try conn.execute(
            "INSERT INTO ZIMAGE (Z_PK, ZIMAGEFILENAME, ZIMAGEUUID, ZIMAGELOCATION, ZFILE_SIZE, ZEXP_DATE, ZSETTINGSMODIFICATIONDATE) VALUES (?, ?, ?, ?, 1024, 5000.0, ?)",
            bindings: [.integer(imagePK), .text(filename), .text(imageUUID), .integer(locationPK), .real(settingsModDate)]
        )
        try conn.execute(
            "INSERT INTO ZVARIANT (Z_PK, ZIMAGE, ZVARIANTUUID, ZINDEX, ZDEFAULTLAYER, ZADJUSTMENTLAYER, ZCOMBINEDSETTINGS) VALUES (?, ?, ?, 0, ?, ?, ?)",
            bindings: [.integer(variantPK), .integer(imagePK), .text(variantUUID), .integer(defLayer), .integer(adjLayer), .integer(combLayer)]
        )
        for (lpk, exp, falloff) in [(defLayer, 0.0, 0.0), (adjLayer, exposure, lensFalloffNoise), (combLayer, exposure, lensFalloffNoise)] {
            try conn.execute(
                "INSERT INTO ZVARIANTLAYER (Z_PK, ZVARIANT, ZEXPOSURE, ZLENSLCCLIGHTFALLOFFAMOUNT) VALUES (?, ?, ?, ?)",
                bindings: [.integer(lpk), .integer(variantPK), .real(exp), .real(falloff)]
            )
            try conn.execute(
                "INSERT INTO ZVARIANTMETADATA (Z_PK, ZLAYER, ZBASIC_RATING, ZCOLOR_TAG_INDEX) VALUES (?, ?, ?, ?)",
                bindings: [.integer(lpk), .integer(lpk), .integer(rating), .integer(colorTag)]
            )
        }
        if let collectionPK {
            try conn.execute(
                "INSERT INTO ZIMAGEINCOLLECTION (ZCOLLECTION, ZIMAGE) VALUES (?, ?)",
                bindings: [.integer(collectionPK), .integer(imagePK)]
            )
        }
    }

    func sha256OfDatabase() throws -> String {
        let data = try Data(contentsOf: dbURL)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Test Suite (Section 7 of Spec)

@Suite("BrokenThumbsCore")
struct BrokenThumbsTests {

    @Test("1. Clean session reports 0 issues")
    func cleanSession() throws {
        let fixture = try SessionFixture(name: "CleanSession")
        defer { fixture.cleanup() }

        try fixture.createDiskFile(relativeFolder: "Capture/Studio", filename: "IMG_0001.CR3")
        try fixture.withDB { conn in
            try fixture.addLocation(conn, pk: 1, relativePath: "Capture/Studio")
            try conn.execute("INSERT INTO ZCOLLECTION (Z_PK, Z_ENT, ZNAME, ZFOLDERLOCATION) VALUES (10, 52, 'Studio', 1)")
            try fixture.addImageWithVariant(
                conn,
                imagePK: 1,
                variantPK: 1,
                filename: "IMG_0001.CR3",
                imageUUID: "IMG-UUID-1",
                variantUUID: "VAR-UUID-1",
                locationPK: 1,
                rating: 5,
                collectionPK: 10
            )
        }

        let report = try SessionInspector().audit(url: fixture.rootURL)
        #expect(report.totalImages == 1)
        #expect(report.validImages == 1)
        #expect(report.safeOrphans.isEmpty)
        #expect(report.conflicts.isEmpty)
        #expect(report.relinkable.isEmpty)
        #expect(report.missingOrAmbiguous.isEmpty)
        #expect(!report.hasWorkToDo)
    }

    @Test("2. Moved folder duplicates (with leading whitespace & selection repointing) are pruned and idempotent")
    func movedFolderDuplicatesPruned() throws {
        let fixture = try SessionFixture(name: "FactorySession")
        defer { fixture.cleanup() }

        // Preserve leading space in folder name!
        let newFolder = "Capture/Office/ Leadership Office"
        try fixture.createDiskFile(relativeFolder: newFolder, filename: "SAGE_11894.CR3")
        // Also create an orphaned .cot thumbnail matching the old variant UUID
        try fixture.createDiskFile(
            relativeFolder: "\(newFolder)/CaptureOne/Cache/Thumbnails",
            filename: "SAGE_11894.CR3.[old-var-uuid-1].cot",
            content: "THUMB"
        )

        try fixture.withDB { conn in
            try fixture.addLocation(conn, pk: 2, relativePath: "Capture/OldOffice")
            try fixture.addLocation(conn, pk: 14, relativePath: newFolder)
            // SmartCollection "All Images" (Z_ENT = 5)
            try conn.execute("INSERT INTO ZCOLLECTION (Z_PK, Z_ENT, ZNAME) VALUES (13, 5, 'All Images')")
            // Stale FolderCollection (Z_ENT = 3)
            try conn.execute("INSERT INTO ZCOLLECTION (Z_PK, Z_ENT, ZNAME, ZFOLDERLOCATION) VALUES (17, 3, 'OldOffice', 2)")
            // Active SessionFolderCollection (Z_ENT = 52)
            try conn.execute("INSERT INTO ZCOLLECTION (Z_PK, Z_ENT, ZNAME, ZFOLDERLOCATION) VALUES (25, 52, ' Leadership Office', 14)")

            // Old orphaned duplicate (note differing ignored lens falloff cache column!)
            try fixture.addImageWithVariant(
                conn,
                imagePK: 100,
                variantPK: 34,
                filename: "SAGE_11894.CR3",
                imageUUID: "UUID-11894",
                variantUUID: "OLD-VAR-UUID-1",
                locationPK: 2,
                rating: 5,
                exposure: 0.5,
                lensFalloffNoise: 12.3,
                settingsModDate: 1000.0,
                collectionPK: 17
            )
            // New live counterpart
            try fixture.addImageWithVariant(
                conn,
                imagePK: 200,
                variantPK: 3277,
                filename: "SAGE_11894.CR3",
                imageUUID: "UUID-11894",
                variantUUID: "NEW-VAR-UUID-1",
                locationPK: 14,
                rating: 5,
                exposure: 0.5,
                lensFalloffNoise: 0.0,
                settingsModDate: 1050.0,
                collectionPK: 25
            )

            // All Images selection points at the old variant 34
            try conn.execute("UPDATE ZCOLLECTION SET ZPRIMARYVARIANT = 34 WHERE Z_PK = 13")
            try conn.execute("INSERT INTO ZSELECTEDVARIANTS (ZSELECTEDINCOLLECTIONS, ZSELECTEDVARIANTS) VALUES (13, 34)")
        }

        let inspector = SessionInspector()
        let report = try inspector.audit(url: fixture.dbURL)

        #expect(report.safeOrphans.count == 1)
        #expect(report.conflicts.isEmpty)
        #expect(report.staleCollectionPKs == [17])
        #expect(report.stalePathLocationPKs == [2])
        #expect(report.orphanedThumbnails.count == 1)

        let backupManager = BackupManager(backupRootURL: fixture.backupRootURL)
        let repairer = SessionRepairer(backupManager: backupManager)
        let receipt = try repairer.repair(
            report: report,
            options: RepairOptions(trashOrphanedThumbnails: true)
        )

        #expect(receipt.orphansRemoved == 1)
        #expect(receipt.collectionsRemoved == 1)
        #expect(receipt.locationsRemoved == 1)
        #expect(receipt.thumbnailsTrashed == 1)
        #expect(receipt.integrityOK)
        #expect(FileManager.default.fileExists(atPath: receipt.backupRecord.url.path))

        // Verify selection was repointed to live variant 3277
        try fixture.withDB { conn in
            let primary = try conn.scalarInt64("SELECT ZPRIMARYVARIANT FROM ZCOLLECTION WHERE Z_PK = 13")
            #expect(primary == 3277)
            let selected = try conn.scalarInt64("SELECT ZSELECTEDVARIANTS FROM ZSELECTEDVARIANTS WHERE ZSELECTEDINCOLLECTIONS = 13")
            #expect(selected == 3277)
        }

        // Idempotency: re-auditing must report 0 issues
        let postReport = try inspector.audit(url: fixture.dbURL)
        #expect(!postReport.hasWorkToDo)
        #expect(postReport.totalImages == 1)
        #expect(postReport.validImages == 1)
    }

    @Test("3. Orphan with higher star rating or unique manual album is classified as Conflict and skipped")
    func conflictProtection() throws {
        let fixture = try SessionFixture(name: "ConflictSession")
        defer { fixture.cleanup() }

        try fixture.createDiskFile(relativeFolder: "Capture/New", filename: "RATED.CR3")
        try fixture.createDiskFile(relativeFolder: "Capture/New", filename: "ALBUM.CR3")

        try fixture.withDB { conn in
            try fixture.addLocation(conn, pk: 1, relativePath: "Capture/Old")
            try fixture.addLocation(conn, pk: 2, relativePath: "Capture/New")
            try conn.execute("INSERT INTO ZCOLLECTION (Z_PK, Z_ENT, ZNAME) VALUES (50, 2, 'Client Selects')")

            // Pair 1: Old has 5 stars, New has 0 stars
            try fixture.addImageWithVariant(conn, imagePK: 1, variantPK: 1, filename: "RATED.CR3", imageUUID: "U1", variantUUID: "V1", locationPK: 1, rating: 5)
            try fixture.addImageWithVariant(conn, imagePK: 2, variantPK: 2, filename: "RATED.CR3", imageUUID: "U1", variantUUID: "V2", locationPK: 2, rating: 0)

            // Pair 2: Old is in manual AlbumCollection 50
            try fixture.addImageWithVariant(conn, imagePK: 3, variantPK: 3, filename: "ALBUM.CR3", imageUUID: "U2", variantUUID: "V3", locationPK: 1, rating: 3)
            try fixture.addImageWithVariant(conn, imagePK: 4, variantPK: 4, filename: "ALBUM.CR3", imageUUID: "U2", variantUUID: "V4", locationPK: 2, rating: 3)
            try conn.execute("INSERT INTO ZVARIANTINCOLLECTION (ZCOLLECTION, ZVARIANT) VALUES (50, 3)")
        }

        let report = try SessionInspector().audit(url: fixture.dbURL)
        #expect(report.safeOrphans.isEmpty)
        #expect(report.conflicts.count == 2)
        #expect(!report.hasWorkToDo)
    }

    @Test("4. True broken link (folder moved, not re-indexed) is classified as Relinkable and relinked")
    func relinkBrokenLink() throws {
        let fixture = try SessionFixture(name: "RelinkSession")
        defer { fixture.cleanup() }

        try fixture.createDiskFile(relativeFolder: "Capture/MovedFolder", filename: "LONE_001.CR3")

        try fixture.withDB { conn in
            try fixture.addLocation(conn, pk: 1, relativePath: "Capture/OriginalFolder")
            try conn.execute("INSERT INTO ZCOLLECTION (Z_PK, Z_ENT, ZNAME, ZFOLDERLOCATION) VALUES (10, 3, 'OriginalFolder', 1)")
            try fixture.addImageWithVariant(
                conn,
                imagePK: 1,
                variantPK: 1,
                filename: "LONE_001.CR3",
                imageUUID: "U-LONE",
                variantUUID: "V-LONE",
                locationPK: 1,
                rating: 4,
                collectionPK: 10
            )
        }

        let inspector = SessionInspector()
        let report = try inspector.audit(url: fixture.dbURL)
        #expect(report.relinkable.count == 1)
        #expect(report.safeOrphans.isEmpty)

        let repairer = SessionRepairer(backupManager: BackupManager(backupRootURL: fixture.backupRootURL))
        let receipt = try repairer.repair(report: report)
        #expect(receipt.linksRelinked == 1)
        #expect(receipt.integrityOK)

        let postReport = try inspector.audit(url: fixture.dbURL)
        #expect(!postReport.hasWorkToDo)
        #expect(postReport.validImages == 1)
    }

    @Test("5. Ambiguous filename collision on disk is classified as Missing/Ambiguous and never modified")
    func ambiguousFilenameCollision() throws {
        let fixture = try SessionFixture(name: "AmbiguousSession")
        defer { fixture.cleanup() }

        try fixture.createDiskFile(relativeFolder: "Capture/FolderA", filename: "DUP.CR3")
        try fixture.createDiskFile(relativeFolder: "Capture/FolderB", filename: "DUP.CR3")

        try fixture.withDB { conn in
            try fixture.addLocation(conn, pk: 1, relativePath: "Capture/Gone")
            try fixture.addImageWithVariant(
                conn,
                imagePK: 1,
                variantPK: 1,
                filename: "DUP.CR3",
                imageUUID: "U-DUP",
                variantUUID: "V-DUP",
                locationPK: 1
            )
        }

        let report = try SessionInspector().audit(url: fixture.dbURL)
        #expect(report.safeOrphans.isEmpty)
        #expect(report.relinkable.isEmpty)
        #expect(report.missingOrAmbiguous.count == 1)
        #expect(report.missingOrAmbiguous[0].isAmbiguous)
        #expect(report.missingOrAmbiguous[0].candidateFolders.count == 2)
    }

    @Test("6. Active -wal sidecar file causes repair to refuse and leaves DB untouched")
    func activeWalSidecarRefused() throws {
        let fixture = try SessionFixture(name: "LockedSession")
        defer { fixture.cleanup() }

        try fixture.createDiskFile(relativeFolder: "Capture/New", filename: "IMG.CR3")
        try fixture.withDB { conn in
            try fixture.addLocation(conn, pk: 1, relativePath: "Capture/Old")
            try fixture.addLocation(conn, pk: 2, relativePath: "Capture/New")
            try fixture.addImageWithVariant(conn, imagePK: 1, variantPK: 1, filename: "IMG.CR3", imageUUID: "U1", variantUUID: "V1", locationPK: 1)
            try fixture.addImageWithVariant(conn, imagePK: 2, variantPK: 2, filename: "IMG.CR3", imageUUID: "U1", variantUUID: "V2", locationPK: 2)
        }

        let report = try SessionInspector().audit(url: fixture.dbURL)
        #expect(report.safeOrphans.count == 1)

        let beforeHash = try fixture.sha256OfDatabase()

        // Create a -wal sidecar file
        let walURL = URL(fileURLWithPath: fixture.dbURL.path + "-wal")
        try Data("wal".utf8).write(to: walURL)

        let repairer = SessionRepairer(backupManager: BackupManager(backupRootURL: fixture.backupRootURL))
        #expect(throws: BrokenThumbsError.activeSidecarFiles([walURL.lastPathComponent])) {
            _ = try repairer.repair(report: report)
        }

        let afterHash = try fixture.sha256OfDatabase()
        #expect(beforeHash == afterHash)
    }

    @Test("7. Simulated mid-transaction failure rolls back cleanly with identical DB checksum")
    func midTransactionFailureRollsBack() throws {
        let fixture = try SessionFixture(name: "RollbackSession")
        defer { fixture.cleanup() }

        try fixture.createDiskFile(relativeFolder: "Capture/New", filename: "IMG.CR3")
        try fixture.withDB { conn in
            try fixture.addLocation(conn, pk: 1, relativePath: "Capture/Old")
            try fixture.addLocation(conn, pk: 2, relativePath: "Capture/New")
            try fixture.addImageWithVariant(conn, imagePK: 1, variantPK: 1, filename: "IMG.CR3", imageUUID: "U1", variantUUID: "V1", locationPK: 1)
            try fixture.addImageWithVariant(conn, imagePK: 2, variantPK: 2, filename: "IMG.CR3", imageUUID: "U1", variantUUID: "V2", locationPK: 2)

            // Add an external referencing table with a strict FK to ZIMAGE that SessionRepairer doesn't touch,
            // guaranteeing a mid-transaction foreign key constraint failure when deleting ZIMAGE(1).
            try conn.executeBatch("""
                CREATE TABLE ZCUSTOMBLOCKER (
                    Z_PK INTEGER PRIMARY KEY,
                    ZIMAGE INTEGER NOT NULL REFERENCES ZIMAGE(Z_PK)
                );
                INSERT INTO ZCUSTOMBLOCKER VALUES (1, 1);
            """)
        }

        let report = try SessionInspector().audit(url: fixture.dbURL)
        #expect(report.safeOrphans.count == 1)

        let beforeHash = try fixture.sha256OfDatabase()
        let repairer = SessionRepairer(backupManager: BackupManager(backupRootURL: fixture.backupRootURL))

        do {
            _ = try repairer.repair(report: report)
            Issue.record("Expected repair to fail due to FK constraint")
        } catch {
            // Expected failure
        }

        let afterHash = try fixture.sha256OfDatabase()
        #expect(beforeHash == afterHash)
    }

    @Test("8. Pre-existing dangling ZRETOUCHINGLAYER rows left by Capture One do not block repair")
    func preExistingForeignKeyViolationsAllowed() throws {
        let fixture = try SessionFixture(name: "PreExistingFKSession")
        defer { fixture.cleanup() }

        try fixture.createDiskFile(relativeFolder: "Capture/New", filename: "PORTRAIT.CR3")
        try fixture.withDB { conn in
            try fixture.addLocation(conn, pk: 1, relativePath: "Capture/Old")
            try fixture.addLocation(conn, pk: 2, relativePath: "Capture/New")
            try fixture.addImageWithVariant(conn, imagePK: 1, variantPK: 1, filename: "PORTRAIT.CR3", imageUUID: "U1", variantUUID: "V1", locationPK: 1)
            try fixture.addImageWithVariant(conn, imagePK: 2, variantPK: 2, filename: "PORTRAIT.CR3", imageUUID: "U1", variantUUID: "V2", locationPK: 2)

            // Simulate Capture One 16.9.x leaving a dangling ZRETOUCHINGLAYER pointing to a non-existent ZVARIANT (PK 9999)
            try conn.execute("PRAGMA foreign_keys = OFF;")
            try conn.execute("INSERT INTO ZRETOUCHINGLAYER (Z_PK, ZVARIANT) VALUES (1, 9999)")
            try conn.execute("PRAGMA foreign_keys = ON;")
        }

        let report = try SessionInspector().audit(url: fixture.dbURL)
        #expect(report.safeOrphans.count == 1)

        let repairer = SessionRepairer(backupManager: BackupManager(backupRootURL: fixture.backupRootURL))
        let receipt = try repairer.repair(report: report)
        #expect(receipt.orphansRemoved == 1)
        #expect(receipt.integrityOK)
    }

    @Test("9. Matching ZPROCESSHISTORY on both copies is pruned safely; unique old ZPROCESSHISTORY is Conflict")
    func processHistoryComparison() throws {
        let fixture = try SessionFixture(name: "ProcessHistorySession")
        defer { fixture.cleanup() }

        try fixture.createDiskFile(relativeFolder: "Capture/New", filename: "EXPORTED_BOTH.CR3")
        try fixture.createDiskFile(relativeFolder: "Capture/New", filename: "EXPORTED_OLD_ONLY.CR3")

        try fixture.withDB { conn in
            try fixture.addLocation(conn, pk: 1, relativePath: "Capture/Old")
            try fixture.addLocation(conn, pk: 2, relativePath: "Capture/New")

            // Pair 1: Both old & new have 1 ZPROCESSHISTORY row -> safe to prune
            try fixture.addImageWithVariant(conn, imagePK: 1, variantPK: 1, filename: "EXPORTED_BOTH.CR3", imageUUID: "U1", variantUUID: "V1", locationPK: 1)
            try fixture.addImageWithVariant(conn, imagePK: 2, variantPK: 2, filename: "EXPORTED_BOTH.CR3", imageUUID: "U1", variantUUID: "V2", locationPK: 2)
            try conn.execute("INSERT INTO ZPROCESSHISTORY (Z_PK, ZVARIANT) VALUES (1, 1)")
            try conn.execute("INSERT INTO ZPROCESSHISTORY (Z_PK, ZVARIANT) VALUES (2, 2)")

            // Pair 2: Only old has ZPROCESSHISTORY -> conflict
            try fixture.addImageWithVariant(conn, imagePK: 3, variantPK: 3, filename: "EXPORTED_OLD_ONLY.CR3", imageUUID: "U2", variantUUID: "V3", locationPK: 1)
            try fixture.addImageWithVariant(conn, imagePK: 4, variantPK: 4, filename: "EXPORTED_OLD_ONLY.CR3", imageUUID: "U2", variantUUID: "V4", locationPK: 2)
            try conn.execute("INSERT INTO ZPROCESSHISTORY (Z_PK, ZVARIANT) VALUES (3, 3)")
        }

        let report = try SessionInspector().audit(url: fixture.dbURL)
        #expect(report.safeOrphans.count == 1)
        #expect(report.safeOrphans[0].filename == "EXPORTED_BOTH.CR3")
        #expect(report.conflicts.count == 1)
        #expect(report.conflicts[0].filename == "EXPORTED_OLD_ONLY.CR3")

        let repairer = SessionRepairer(backupManager: BackupManager(backupRootURL: fixture.backupRootURL))
        let receipt = try repairer.repair(report: report)
        #expect(receipt.orphansRemoved == 1)
        #expect(receipt.integrityOK)

        // Live variant 2's ZPROCESSHISTORY preserved; pruned variant 1's removed
        try fixture.withDB { conn in
            let remainingForV1 = try conn.scalarInt64("SELECT COUNT(*) FROM ZPROCESSHISTORY WHERE ZVARIANT = 1")
            let remainingForV2 = try conn.scalarInt64("SELECT COUNT(*) FROM ZPROCESSHISTORY WHERE ZVARIANT = 2")
            #expect(remainingForV1 == 0)
            #expect(remainingForV2 == 1)
        }
    }
}
