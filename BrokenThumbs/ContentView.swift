import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var viewModel: BrokenThumbsViewModel
    @State private var isDropTargeted = false
    @State private var isFolderListExpanded = false
    @State private var isConflictListExpanded = false

    var body: some View {
        Group {
            switch viewModel.state {
            case .dropZone:
                dropZoneView
            case .auditing(let name):
                auditingView(name: name)
            case .ready(let report):
                readyView(report: report)
            case .repairing(let report, let progress):
                repairingView(report: report, progress: progress)
            case .done(let report, let receipt):
                doneView(report: report, receipt: receipt)
            case .error(let report):
                errorView(report: report)
            }
        }
        .frame(width: 420, height: 360)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    viewModel.showingHowItWorks = true
                } label: {
                    Label("How It Works", systemImage: "questionmark.circle")
                }
                .help("How Broken Thumbs Works")
            }
        }
        .sheet(isPresented: $viewModel.showingHowItWorks) {
            HowItWorksSheet()
        }
        .alert("Restore Backup?", isPresented: $viewModel.showingRestoreConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Restore", role: .destructive) {
                viewModel.restoreLatestBackup()
            }
        } message: {
            Text("This replaces the repaired .cosessiondb with the backup created just before repair.")
        }
    }

    // MARK: - 1. Drop Zone

    private var dropZoneView: some View {
        VStack(spacing: 12) {
            Spacer()

            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary)

            VStack(spacing: 4) {
                Text("Drop a .cosessiondb file here")
                    .font(.headline)
                Text("or a Capture One Session folder")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Button("Choose…") {
                viewModel.chooseFile()
            }
            .buttonStyle(.link)
            .controlSize(.regular)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                    style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                )
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isDropTargeted ? Color.accentColor.opacity(0.06) : Color.clear)
                )
        }
        .padding(16)
        .animation(.easeInOut(duration: 0.15), value: isDropTargeted)
    }

    // MARK: - Auditing

    private func auditingView(name: String) -> some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("Inspecting \(name)…")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 2. Ready to Repair

    private func readyView(report: AuditReport) -> some View {
        let lock = viewModel.lockStatus
        let isLocked = lock?.canRepair == false
        let needsSchemaAck = report.schemaWarning != nil && !viewModel.allowUntestedSchema
        let canRepairNow = report.hasWorkToDo && !isLocked && !needsSchemaAck

        return VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.sessionName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(report.versionInfo.shortDisplayVersion) · \(formattedSize(report.databaseFileSize))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Button {
                    isFolderListExpanded = false
                    isConflictListExpanded = false
                    viewModel.reset()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Drop another session")
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // Primary diagnosis
                    if !report.hasWorkToDo && report.conflicts.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text("No unavailable duplicates or broken links found.")
                                .font(.callout)
                        }
                        Text("\(report.validImages.formatted()) of \(report.totalImages.formatted()) images verified on disk.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        diagnosisHeadline(for: report)

                        if !report.folderSummaries.isEmpty {
                            DisclosureGroup(
                                isExpanded: $isFolderListExpanded,
                                content: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ForEach(report.folderSummaries) { folder in
                                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                                Text(folder.oldRelativeFolder.isEmpty ? "(Root)" : folder.oldRelativeFolder)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.head)
                                                Spacer()
                                                Text("\(folder.imageCount.formatted())")
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(.primary)
                                            }
                                        }
                                    }
                                    .padding(.top, 4)
                                },
                                label: {
                                    Text(isFolderListExpanded ? "Hide folder details" : "Show folder details")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            )
                        }
                    }

                    // Conflict note with expandable details
                    if !report.conflicts.isEmpty {
                        DisclosureGroup(isExpanded: $isConflictListExpanded) {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(report.conflicts) { conflict in
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(conflict.filename)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(conflict.reasons.joined(separator: " · "))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                                    .padding(.top, 1)
                                Text("\(report.conflicts.count.formatted()) \(report.conflicts.count == 1 ? "image has" : "images have") unique edits or albums and will be skipped.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    // Schema warning (if newer/untested C1 version)
                    if let schemaWarning = report.schemaWarning {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                                    .padding(.top, 1)
                                Text(schemaWarning)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Toggle("Proceed anyway (backup is still created)", isOn: $viewModel.allowUntestedSchema)
                                .toggleStyle(.checkbox)
                                .font(.caption)
                        }
                    }

                    // Capture One lock banner
                    if let lock, !lock.canRepair {
                        HStack(spacing: 8) {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                            Text("Quit Capture One to repair")
                                .font(.caption.weight(.medium))
                            Spacer()
                            if lock.isCaptureOneRunning {
                                Button("Quit Capture One") {
                                    viewModel.quitCaptureOne()
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.orange.opacity(0.12))
                        )
                    } else if lock?.isCaptureOneRunning == true {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            Text("Capture One is running. Close this session before repairing.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Sync folder advisory
                    if let hint = report.syncFolderHint, report.hasWorkToDo {
                        HStack(spacing: 6) {
                            Image(systemName: "icloud")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            Text("\(hint) detected — pause syncing while repairing.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Optional thumbnail trash toggle
                    if !report.orphanedThumbnails.isEmpty {
                        Toggle(
                            "Also move \(report.orphanedThumbnails.count.formatted()) stale .cot thumbnails to Trash",
                            isOn: $viewModel.trashThumbnails
                        )
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .padding(.top, 2)
                    }

                    if let notice = viewModel.statusNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Divider()

            // Primary action bar
            HStack {
                Spacer()
                Button("Back Up & Repair") {
                    viewModel.startRepair()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canRepairNow)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private func diagnosisHeadline(for report: AuditReport) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !report.safeOrphans.isEmpty {
                let count = report.safeOrphans.count
                let folders = Set(report.safeOrphans.map(\.oldRelativeFolder)).count
                Text("\(count.formatted()) unavailable \(count == 1 ? "duplicate" : "duplicates") across \(folders) moved \(folders == 1 ? "folder" : "folders")")
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
            }
            if !report.relinkable.isEmpty {
                let count = report.relinkable.count
                Text("\(count.formatted()) broken \(count == 1 ? "link" : "links") ready to relink")
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
            }
            if report.safeOrphans.isEmpty && report.relinkable.isEmpty && report.hasWorkToDo {
                Text("Stale folder references ready to clean up")
                    .font(.callout.weight(.medium))
            }
        }
    }

    // MARK: - 3. Repairing

    private func repairingView(report: AuditReport, progress: RepairProgress) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Text(report.sessionName)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)

            ProgressView(value: progress.fractionCompleted, total: 1.0)
                .progressViewStyle(.linear)
                .frame(maxWidth: 280)

            Text(progress.message)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 4. Done

    private func doneView(report: AuditReport, receipt: RepairReceipt) -> some View {
        VStack(spacing: 14) {
            Spacer()

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 36))
                .foregroundStyle(.green)

            VStack(spacing: 4) {
                Text(receiptHeadline(receipt))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .monospacedDigit()

                Text("\(formattedSize(receipt.originalSize)) → \(formattedSize(receipt.newSize))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                Text("Integrity: \(receipt.integrityOK ? "OK (0 errors)" : "Check failed")")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button("Reveal Backup") {
                        viewModel.revealBackup()
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)

                    Button("Restore Backup") {
                        viewModel.showingRestoreConfirmation = true
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }

            Spacer()

            Divider()

            HStack {
                Button("Drop Another") {
                    viewModel.reset()
                }

                Spacer()

                Button("Open in Capture One") {
                    viewModel.openInCaptureOne()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    // MARK: - Error

    private func errorView(report: BrokenThumbsViewModel.DiagnosticReport) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 32))
                .foregroundStyle(.orange)
            Text("Unable to Process Session")
                .font(.headline)
            Text(report.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Spacer()
            Divider()
            HStack {
                Menu("Send Error Log…") {
                    Button("Open GitHub Issue…") {
                        viewModel.openGitHubIssue(for: report)
                    }
                    Button("Email Developer…") {
                        viewModel.emailDeveloper(for: report)
                    }
                    Divider()
                    Button("Copy Log to Clipboard") {
                        viewModel.copyDiagnosticLog(for: report)
                    }
                }
                .fixedSize()

                Spacer()

                Button("Try Again") {
                    viewModel.reset()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    // MARK: - Helpers

    private func receiptHeadline(_ receipt: RepairReceipt) -> String {
        var parts: [String] = []
        if receipt.orphansRemoved > 0 {
            let n = receipt.orphansRemoved
            parts.append("\(n.formatted()) \(n == 1 ? "orphan" : "orphans") removed")
        }
        if receipt.linksRelinked > 0 {
            let n = receipt.linksRelinked
            parts.append("\(n.formatted()) \(n == 1 ? "link" : "links") relinked")
        }
        if parts.isEmpty {
            return "Repaired — session cleaned"
        }
        return "Repaired — " + parts.joined(separator: ", ")
    }

    private func formattedSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let droppedURL = item as? URL {
                url = droppedURL
            } else {
                url = nil
            }
            if let url {
                Task { @MainActor in
                    viewModel.handleDroppedURLs([url])
                }
            }
        }
        return true
    }
}

#Preview {
    ContentView(viewModel: BrokenThumbsViewModel())
}
