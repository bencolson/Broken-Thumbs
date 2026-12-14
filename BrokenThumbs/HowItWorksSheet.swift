import SwiftUI

struct HowItWorksSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("How Broken Thumbs Works")
                    .font(.headline)
                Text("Every inspection is strictly read-only. Repairs run inside an atomic transaction after a verified off-sync backup.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                stepRow(
                    symbol: "magnifyingglass",
                    title: "1. Find missing records",
                    detail: "Resolves every image via its relative or absolute path in the session database and flags records whose file is no longer at that path."
                )
                stepRow(
                    symbol: "folder.badge.questionmark",
                    title: "2. Classify against disk & live rows",
                    detail: "Matches missing records against files inside the session folder using filename, UUID, file size, and capture date to separate orphaned duplicates, relinkable broken links, and missing or ambiguous files."
                )
                stepRow(
                    symbol: "checkmark.shield",
                    title: "3. Safety-diff before pruning",
                    detail: "Confirms identical variant count, star ratings, color tags, IPTC metadata, adjustment and retouching layers, and manual album links. Any difference is flagged as a conflict and skipped."
                )
                stepRow(
                    symbol: "externaldrive.badge.checkmark",
                    title: "4. Backup & atomic guarantee",
                    detail: "Verifies Capture One has closed the database, saves a size-verified backup to Application Support (outside sync folders), runs foreign-key checks before committing, then compacts and verifies integrity."
                )
            }

            Divider()

            HStack(spacing: 12) {
                Text("Tip: Run Verify Catalog or Session in Capture One afterwards.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private func stepRow(symbol: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(.tint)
                .frame(width: 20, alignment: .center)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
