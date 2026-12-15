<div align="center">
  <img src="docs/icon.png" alt="Broken Thumbs app icon" width="128" />
  <h1>Broken Thumbs</h1>
  <p>A macOS utility for repairing Capture One sessions filled with orphaned references to relocated/renamed/removed images. "The selected image is either unavailable, in an unsupported format or corrupted". Fixing a bug present in Capture One since ~2012?</p>
  <p>Drop your cosessiondb file on Broken Thumbs, it will backup the session DB, and delete references to images that are no longer inside your session directories. It does not touch <em>any</em> Capture/Selects/Output/Trash files themselves – the only file edited is the <code>.cosessiondb</code>.</p>
  <p>Upon reopening the session, Capture One may ask you to verify &amp; repair the session – this is normal.</p>
  <p>
    <a href="https://github.com/bencolson/Broken-Thumbs/releases/latest"><img src="https://img.shields.io/github/v/release/bencolson/Broken-Thumbs?label=Release" alt="Latest Release" /></a>
    <a href="https://github.com/bencolson/Broken-Thumbs/releases"><img src="https://img.shields.io/github/downloads/bencolson/Broken-Thumbs/total?label=Downloads" alt="Downloads" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/github/license/bencolson/Broken-Thumbs?label=License&color=blue" alt="License" /></a>
    <img src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple" alt="macOS 14+" />
  </p>
  <p>
    <img src="docs/screenshot.png" alt="Broken Thumbs screenshot" width="460" />
  </p>
</div>

Target platform: macOS 14+ (Apple Silicon and Intel). Validated against Capture One Session schema `160800` (Capture One 16.8.x). Capture One Catalogs (`.cocatalogdb`) are not supported.

---

## Plain English

### What goes wrong

When a folder inside a Capture One Session (for example under `Capture/`) is moved or renamed in Finder or by a sync tool instead of inside Capture One, Capture One discovers the files at their new location using their `.cos` sidecar files and creates fresh database records for them. It does not remove the old records pointing to the previous folder path.

As a result, Smart Albums such as **All Images** or **Five Stars** show every moved image twice:

1. A working entry pointing to the file at its current path.
2. An orphaned entry pointing to the old path that displays **"Selected image is unavailable"**.

<p align="center">
  <img src="docs/c1-orphans.jpg" alt="Capture One Smart Album showing alternating orphaned unavailable thumbnails and live duplicates" width="560" />
</p>

If the folder was moved and has not yet been reopened in Capture One, the database instead holds a single broken link pointing to the old path.

### What Broken Thumbs does

1. **Read-only inspection:** Drop a `.cosessiondb` file (or its parent Session folder) onto the window. The app opens the database in strict read-only mode, walks the session folder on disk, and compares every database record against the actual files.
2. **Classification and conflict protection:**
   - **Orphaned duplicates:** Missing records that have an identical live counterpart at the new path. Before marking one safe to remove, the app verifies that variant counts, star ratings, color tags, labels, keywords/IPTC metadata, adjustment layers, retouching layers, and manual album memberships match. If the old record contains any unique work, it is flagged as a conflict and skipped.
   - **Broken links:** Missing records that match a single file on disk with no live duplicate in the database. These are relinked to the new path.
   - **Missing, external, or ambiguous files:** Files not found on disk, references on external volumes, or filenames that appear in more than one folder are reported only and never modified.
3. **Backup and repair:** Repair is blocked while Capture One (or any other process) has the database open or while SQLite journal files (`-wal`, `-shm`, `-journal`) are present. Before writing anything, the app copies the `.cosessiondb` to `~/Library/Application Support/Broken Thumbs/Backups/<SessionName>/` (outside the session folder so sync tools do not upload it) and verifies the byte size. All database changes run inside a single SQLite transaction with foreign-key enforcement, followed by `VACUUM` and `PRAGMA integrity_check`.
4. **Optional thumbnail cleanup:** Stale `.cot` cache files whose embedded variant UUID belongs exclusively to removed orphans can optionally be moved to the macOS Trash.

Raw image files and `.cos` adjustment sidecars are never modified or moved. Running Capture One's built-in **Verify Catalog or Session** after repair is recommended.

---

## Technical Outline

### Database Model (`.cosessiondb`, schema `160800`)

Capture One Sessions use a Core Data–backed SQLite database. The relevant tables and columns are:

- `ZVERSIONINFO` — `ZVERSION`, `ZCOMPATIBLEVERSION` (tested range `150000`–`169999`), `ZFORMAT`.
- `ZENTITIES` — maps `Z_ENT` to entity names (`AlbumCollection` = 2, `FolderCollection` = 3, `TempFolderCollection` = 4, `SmartCollection` = 5, `SessionFolderCollection` = 52).
- `ZPATHLOCATION` — `Z_PK`, `ZISRELATIVE`, `ZRELATIVEPATH`, `ZMACROOT`.
  - When `ZISRELATIVE = 1`, paths resolve as `<SessionRoot>/<ZRELATIVEPATH>/<ZIMAGEFILENAME>`. Exact case and leading/trailing whitespace in `ZRELATIVEPATH` are preserved without trimming.
  - When `ZISRELATIVE = 0`, paths resolve as `<ZMACROOT>/<ZRELATIVEPATH>/<ZIMAGEFILENAME>` and are classified separately as external references.
- `ZIMAGE` — `Z_PK`, `ZIMAGEFILENAME`, `ZIMAGEUUID`, `ZIMAGELOCATION` (FK → `ZPATHLOCATION.Z_PK`), `ZFILE_SIZE`, `ZEXP_DATE`, `ZSETTINGSMODIFICATIONDATE`.
- `ZVARIANT` — `Z_PK`, `ZIMAGE` (FK → `ZIMAGE.Z_PK`), `ZVARIANTUUID`, `ZINDEX`, `ZDEFAULTLAYER`, `ZADJUSTMENTLAYER`, `ZCOMBINEDSETTINGS`.
- `ZVARIANTLAYER` — `Z_PK`, `ZVARIANT` (FK → `ZVARIANT.Z_PK`), plus per-adjustment columns.
- `ZVARIANTMETADATA` — `Z_PK`, `ZLAYER` (FK → `ZVARIANTLAYER.Z_PK`), `ZBASIC_RATING`, `ZCOLOR_TAG_INDEX`, `ZBASIC_LABEL`, `ZCONTENT_KEYWORDS`, `ZCONTENT_DESCRIPTION`, `ZCONTENT_HEADLINE`, `ZCONTENT_CATEGORY`, and `ZIPTC_*`.
- `ZRETOUCHINGLAYER` — `Z_PK`, `ZVARIANT` (FK → `ZVARIANT.Z_PK`).
- `ZCOLLECTION` — `Z_PK`, `Z_ENT`, `ZNAME`, `ZPARENT`, `ZFOLDERLOCATION` (FK → `ZPATHLOCATION.Z_PK`), `ZPRIMARYVARIANT` (FK → `ZVARIANT.Z_PK`), `ZLASTCAPTUREDIMAGE` (FK → `ZIMAGE.Z_PK`).
- Join and auxiliary tables: `ZIMAGEINCOLLECTION` (`ZCOLLECTION`, `ZIMAGE`), `ZIMAGEINCOLLECTIONPROPERTIES` (`ZCOLLECTION`, `ZIMAGE`), `ZVARIANTINCOLLECTION` (`ZCOLLECTION`, `ZVARIANT`), `ZSELECTEDVARIANTS` (`ZSELECTEDINCOLLECTIONS`, `ZSELECTEDVARIANTS`), `ZPROCESSHISTORY` (`ZVARIANT`), `Z_PRIMARYKEY` (`Z_ENT`, `Z_NAME`, `Z_MAX`).

### Audit & Classification (`SQLITE_OPEN_READONLY`)

1. **Schema guard:** Introspects `sqlite_master` and `PRAGMA table_info(...)` to confirm all required tables and columns exist. If `ZVERSIONINFO.ZCOMPATIBLEVERSION` falls outside `150000...169999`, a warning is raised and explicit opt-in is required before writing.
2. **Disk index:** Walks `<SessionRoot>` recursively (skipping `CaptureOne` directories, hidden dotfiles, and `*.cosessiondb*`) to build `filename -> [relativeFolder]`.
3. **Row classification:** Every `ZIMAGE` with `ZISRELATIVE = 1` whose resolved file is absent on disk is matched against `diskIndex[ZIMAGEFILENAME]`:
   - `0` or `>1` disk matches → **Missing / Ambiguous** (read-only report).
   - `1` disk match with no live `ZIMAGE` at that `(relativeFolder, filename)` → **Relinkable Broken Link**.
   - `1` disk match with an existing live `ZIMAGE` at that path → **Candidate Duplicate Pair**, evaluated by the safety diff below.
4. **Safety diff (old vs. live counterpart):** A pair is marked safe to prune only if all checks pass; otherwise it is marked **Conflict** and skipped:
   - Identity match: `ZIMAGEFILENAME`, `ZIMAGEUUID` (when present), `ZFILE_SIZE`, and `ZEXP_DATE`.
   - Equal `ZVARIANT` count; variants are paired by `ZVARIANTUUID`, falling back to `ZINDEX`.
   - Equal combined-layer metadata (`ZVARIANTMETADATA` joined via `ZLAYER = ZVARIANT.ZCOMBINEDSETTINGS`) across `ZBASIC_RATING`, `ZCOLOR_TAG_INDEX`, `ZBASIC_LABEL`, `ZCONTENT_*`, and `ZIPTC_*`.
   - Equal total `ZVARIANTLAYER` count per variant (`WHERE ZVARIANT = ?`).
   - Equal `ZRETOUCHINGLAYER` count (or `0` on the old variant).
   - Equal `ZVARIANTLAYER` adjustment columns on `ZADJUSTMENTLAYER`, excluding structural keys (`Z_PK`, `Z_ENT`, `Z_OPT`, `ZMETADATA`, `ZVARIANT`) and auto-generated cache columns (`ZLENSLCCLIGHTFALLOFFAMOUNT`, `ZCALCULATEDDEHAZECOLOR`, `ZDEHAZELEVELHIGH`, `ZDEHAZELEVELLOW`).
   - Zero rows in `ZVARIANTINCOLLECTION` and `ZPROCESSHISTORY` for the old variant (unless manual album migration is explicitly enabled).
   - `new.ZSETTINGSMODIFICATIONDATE >= old.ZSETTINGSMODIFICATIONDATE`, or a `.cos` sidecar under `<NewFolder>/CaptureOne/Settings*/<Filename>.cos` containing `new.ZVARIANTUUID`.
5. **Stale collections, locations, and thumbnails:**
   - Stale `FolderCollection`s (`Z_ENT = 3`): collections not referenced by another collection whose `ZFOLDERLOCATION` is missing on disk or whose `ZIMAGEINCOLLECTION` rows belong exclusively to pruned images, leaving zero remaining live images.
   - Stale `ZPATHLOCATION`s: missing relative paths with zero remaining references in `ZIMAGE.ZIMAGELOCATION` and `ZCOLLECTION.*LOCATION` after pruning and relinking.
   - Orphaned thumbnails: `*.cot` files in `<NewFolder>/CaptureOne/Cache/Thumbnails/` whose bracketed UUID (`<Filename>.[<uuid>].cot`) matches a pruned `ZVARIANTUUID` and no remaining live `ZVARIANTUUID`.

### Pre-Flight Guards & Atomic Repair (`SQLITE_OPEN_READWRITE`)

1. **Guards:** Rejects repair if any `<db>-wal`, `<db>-shm`, or `<db>-journal` file exists, or if `/usr/sbin/lsof -F pc -- <db>` reports an open descriptor from another process.
2. **Backup:** Copies the live database to `~/Library/Application Support/Broken Thumbs/Backups/<SessionName>/<YYYYMMDD-HHMMSS>.cosessiondb`, verifies `backupSize == originalSize`, and retains the 10 most recent backups per session.
3. **Transaction:** Executes under `PRAGMA foreign_keys = ON;` and `BEGIN IMMEDIATE;`:
   - **Selection repointing:** Updates `ZCOLLECTION.ZPRIMARYVARIANT` and `ZSELECTEDVARIANTS.ZSELECTEDVARIANTS` from pruned variant PKs to their live counterparts (or `NULL` / delete if already selected). Clears `ZCOLLECTION.ZLASTCAPTUREDIMAGE` if it references a pruned image.
   - **Child → parent deletion order** (with exact row-count assertions on `ZVARIANTMETADATA`, `ZVARIANTLAYER`, `ZVARIANT`, and `ZIMAGE`):
     1. `ZRETOUCHINGLAYER`
     2. `ZSELECTEDVARIANTS`
     3. `ZVARIANTINCOLLECTION`
     4. `ZIMAGEINCOLLECTIONPROPERTIES`
     5. `ZIMAGEINCOLLECTION`
     6. `ZVARIANTMETADATA`
     7. `ZVARIANTLAYER`
     8. `ZVARIANT`
     9. `ZIMAGE`
     10. Stale `ZCOLLECTION` rows (re-verified to hold 0 remaining live images)
     11. Unused stale `ZPATHLOCATION` rows (re-verified to hold 0 remaining `ZIMAGE` and `ZCOLLECTION` references)
   - **Relinking:** Reuses an existing `ZISRELATIVE = 1` `ZPATHLOCATION` for the target folder or inserts a new row (updating `Z_PRIMARYKEY.Z_MAX` when present), then updates `ZIMAGE.ZIMAGELOCATION` and any `ZCOLLECTION.ZFOLDERLOCATION` whose images all moved to that location.
   - **Pre-commit check:** Runs `PRAGMA foreign_key_check;`. Any non-empty result triggers an immediate `ROLLBACK`.
4. **Post-commit:** Runs `VACUUM;` and `PRAGMA integrity_check;` (must return `ok`). If thumbnail cleanup is enabled, matched `.cot` files are moved to Trash via `FileManager.trashItem(at:resultingItemURL:)`.

---

## Building & Testing

```bash
# Run the core unit test suite
swift test

# Build the macOS app
xcodebuild -project Broken-Thumbs.xcodeproj -target "Broken Thumbs" -configuration Release build
```

---

## License

Licensed under the MIT License. See [LICENSE](LICENSE) for the full text.
