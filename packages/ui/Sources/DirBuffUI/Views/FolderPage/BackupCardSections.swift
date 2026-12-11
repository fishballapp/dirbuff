import SwiftUI

/// The foot of Backup's card: the folder's latest backups, newest first. What the backups leave
/// out is a page of its own, What's Left Out….
struct BackupCardSections: View {
  var detail: BackupCardDetail

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Latest Backups")
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Palette.inkTertiary)
        .accessibilityAddTraits(.isHeader)
      if detail.recent.isEmpty {
        Text("None yet.")
          .font(.subheadline)
          .foregroundStyle(Palette.inkTertiary)
      } else {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
          ForEach(detail.recent) { run in
            GridRow {
              Text(run.when)
                .foregroundStyle(Palette.inkTertiary)
              Text(run.summary)
                .foregroundStyle(run.outcome == .failed ? Palette.ink : Palette.inkSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
          }
        }
        .font(.subheadline)
        .monospacedDigit()
      }
    }
  }
}
